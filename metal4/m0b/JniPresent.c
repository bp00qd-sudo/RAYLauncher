#include "jni.h"
#include <dlfcn.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

static uint64_t (*createSurface)(uintptr_t, uintptr_t);
static bool (*configure)(uint64_t, int, int, int);
static bool (*acquire)(uint64_t, bool);
static bool (*canScale)(uint64_t, int, int, int, int);
static bool (*begin)(uint64_t, int, int, int, uint64_t[5]);
static void (*abortFrame)(uint64_t, uint64_t, bool);
static void (*setBenchmark)(uint64_t, bool);
static void (*closeSurface)(uint64_t);

#define M1_JNI(name) Java_dev_amethyst_metal4_M1Native_##name

JNIEXPORT jboolean JNICALL M1_JNI(nativeOpen)(JNIEnv *env, jclass cls, jstring path) {
    (void)cls;
    if (!path) return JNI_FALSE;
    const char *name = (*env)->GetStringUTFChars(env, path, NULL);
    if (!name) return JNI_FALSE;
    void *shim = dlopen(name, RTLD_NOW | RTLD_LOCAL);
    (*env)->ReleaseStringUTFChars(env, path, name);
    if (!shim) return JNI_FALSE;
    createSurface = dlsym(shim, "RAYVulkanM1Create");
    configure = dlsym(shim, "RAYVulkanM1Configure");
    acquire = dlsym(shim, "RAYVulkanM1Acquire");
    canScale = dlsym(shim, "RAYVulkanM1CanScale");
    begin = dlsym(shim, "RAYVulkanM1Begin");
    abortFrame = dlsym(shim, "RAYVulkanM1Abort");
    setBenchmark = dlsym(shim, "RAYVulkanM1SetBenchmark");
    closeSurface = dlsym(shim, "RAYVulkanM1Close");
    return createSurface && configure && acquire && canScale && begin && abortFrame && setBenchmark && closeSurface;
}

JNIEXPORT jlong JNICALL M1_JNI(nativeCreate)(JNIEnv *env, jclass cls, jlong window, jlong device) {
    (void)env; (void)cls;
    return createSurface ? (jlong)createSurface((uintptr_t)window, (uintptr_t)device) : 0;
}

JNIEXPORT jboolean JNICALL M1_JNI(nativeConfigure)(JNIEnv *env, jclass cls, jlong surface,
                                                   jint width, jint height, jint mode) {
    (void)env; (void)cls;
    return configure && configure((uint64_t)surface, width, height, mode);
}

JNIEXPORT jboolean JNICALL M1_JNI(nativeIsSuboptimal)(JNIEnv *env, jclass cls, jlong surface) {
    (void)env; (void)cls; (void)surface;
    // The SDL window state drives RenderPearl's configuration updates.
    return JNI_FALSE;
}

JNIEXPORT jboolean JNICALL M1_JNI(nativeAcquire)(JNIEnv *env, jclass cls, jlong surface, jboolean pace) {
    (void)env; (void)cls;
    return acquire && acquire((uint64_t)surface, pace == JNI_TRUE);
}

JNIEXPORT jboolean JNICALL M1_JNI(nativeCanScale)(JNIEnv *env, jclass cls, jlong surface, jint width, jint height,
                                                  jint outputWidth, jint outputHeight) {
    (void)env; (void)cls;
    return canScale && canScale((uint64_t)surface, width, height, outputWidth, outputHeight);
}

JNIEXPORT jlongArray JNICALL M1_JNI(nativeBegin)(JNIEnv *env, jclass cls, jlong surface,
                                                 jint width, jint height, jint mode) {
    (void)cls;
    uint64_t values[5];
    jlongArray array = (*env)->NewLongArray(env, 5);
    if (!array || !begin || !begin((uint64_t)surface, width, height, mode, values)) return NULL;
    jlong encoded[5];
    for (unsigned i = 0; i < 5; ++i) encoded[i] = (jlong)values[i];
    (*env)->SetLongArrayRegion(env, array, 0, 5, encoded);
    if ((*env)->ExceptionCheck(env)) {
        abortFrame((uint64_t)surface, values[0], true);
        return NULL;
    }
    return array;
}

JNIEXPORT void JNICALL M1_JNI(nativeAbort)(JNIEnv *env, jclass cls, jlong surface, jlong ticket, jboolean discarded) {
    (void)env; (void)cls;
    if (abortFrame) abortFrame((uint64_t)surface, (uint64_t)ticket, discarded == JNI_TRUE);
}

JNIEXPORT void JNICALL M1_JNI(nativeSetBenchmark)(JNIEnv *env, jclass cls, jlong surface, jboolean active) {
    (void)env; (void)cls;
    if (setBenchmark) setBenchmark((uint64_t)surface, active == JNI_TRUE);
}

JNIEXPORT void JNICALL M1_JNI(nativeClose)(JNIEnv *env, jclass cls, jlong surface) {
    (void)env; (void)cls;
    if (closeSurface) closeSurface((uint64_t)surface);
}
