#include <dlfcn.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#include "jni.h"

static bool (*beginCapture)(int, int, int, int, uint64_t[9]);
static void (*abortCapture)(uint64_t, bool);
static void (*markHandoff)(uint64_t, uintptr_t, bool);

JNIEXPORT jboolean JNICALL Java_dev_amethyst_metal4_M0bFrame_nativeOpen(JNIEnv *env, jclass cls, jstring path) {
    (void)cls;
    if (beginCapture) return JNI_TRUE;
    if (!path) return JNI_FALSE;
    const char *nativePath = (*env)->GetStringUTFChars(env, path, NULL);
    if (!nativePath) return JNI_FALSE;
    // The Java agent owns the shim's JVM load. Open the image through dyld for Fabric's JNI bridge.
    void *shim = dlopen(nativePath, RTLD_LOCAL | RTLD_NOW | RTLD_FIRST);
    (*env)->ReleaseStringUTFChars(env, path, nativePath);
    if (!shim) return JNI_FALSE;
    abortCapture = dlsym(shim, "RAYVulkanM0bAbort");
    if (abortCapture) beginCapture = dlsym(shim, "RAYVulkanM0bBegin");
    if (!beginCapture) {
        abortCapture = NULL;
        dlclose(shim);
        return JNI_FALSE;
    }
    markHandoff = dlsym(shim, "RAYVulkanM0bMarkHandoff");
    return JNI_TRUE;
}

JNIEXPORT jlongArray JNICALL Java_dev_amethyst_metal4_M0bFrame_nativeBegin(JNIEnv *env, jclass cls,
        jint colorFormat, jint depthFormat, jint width, jint height) {
    (void)cls;
    uint64_t values[9];
    if (!beginCapture || !beginCapture(colorFormat, depthFormat, width, height, values)) return NULL;
    jlongArray result = (*env)->NewLongArray(env, 9);
    if (!result) {
        abortCapture(values[0], true);
        return NULL;
    }
    jlong payload[9];
    _Static_assert(sizeof(payload) == sizeof(values), "Unexpected JNI long size");
    memcpy(payload, values, sizeof(payload));
    (*env)->SetLongArrayRegion(env, result, 0, 9, payload);
    return result;
}

JNIEXPORT void JNICALL Java_dev_amethyst_metal4_M0bFrame_nativeAbort(JNIEnv *env, jclass cls, jlong id,
        jboolean recordingDiscarded) {
    (void)env;
    (void)cls;
    if (abortCapture) abortCapture((uint64_t)id, recordingDiscarded == JNI_TRUE);
}

JNIEXPORT jboolean JNICALL Java_dev_amethyst_metal4_M0bFrame_nativeMarkHandoff(JNIEnv *env, jclass cls, jlong id,
        jlong commandBuffer, jboolean afterCopy) {
    (void)env;
    (void)cls;
    if (!markHandoff) return JNI_FALSE;
    markHandoff((uint64_t)id, (uintptr_t)commandBuffer, afterCopy == JNI_TRUE);
    return JNI_TRUE;
}
