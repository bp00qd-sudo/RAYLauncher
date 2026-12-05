#include <dlfcn.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#include "jni.h"

static bool (*beginCapture)(int, int, int, int, uint64_t[9]);
static void (*abortCapture)(uint64_t, bool);
static void (*recording)(uint64_t, uintptr_t, bool, bool);
static void (*markHandoff)(uint64_t, uintptr_t, bool);
static void (*setEnhancement)(uint64_t, uint32_t, uint64_t, const float *, const double *, const float *);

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
    setEnhancement = dlsym(shim, "RAYVulkanM0bSetEnhancement");
    recording = dlsym(shim, "RAYVulkanM0bRecording");
    return JNI_TRUE;
}

JNIEXPORT void JNICALL Java_dev_amethyst_metal4_M0bFrame_nativeRecording(JNIEnv *env, jclass cls,
        jlong ticket, jlong commands, jboolean color, jboolean discarded) {
    (void)env;
    (void)cls;
    if (recording) recording((uint64_t)ticket, (uintptr_t)commands, color == JNI_TRUE, discarded == JNI_TRUE);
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

JNIEXPORT jboolean JNICALL Java_dev_amethyst_metal4_M0bFrame_nativeSetEnhancement(JNIEnv *env, jclass cls,
        jlong id, jint mode, jlong worldFrame, jfloatArray cameraMatrix, jdoubleArray cameraPosition, jfloatArray lightDirection) {
    (void)cls;
    if (!setEnhancement || !cameraMatrix || !cameraPosition || !lightDirection ||
        (*env)->GetArrayLength(env, cameraMatrix) != 16 || (*env)->GetArrayLength(env, cameraPosition) != 3 ||
        (*env)->GetArrayLength(env, lightDirection) != 3) return JNI_FALSE;
    jfloat matrix[16];
    jdouble position[3];
    jfloat light[3];
    (*env)->GetFloatArrayRegion(env, cameraMatrix, 0, 16, matrix);
    (*env)->GetDoubleArrayRegion(env, cameraPosition, 0, 3, position);
    (*env)->GetFloatArrayRegion(env, lightDirection, 0, 3, light);
    if ((*env)->ExceptionCheck(env)) return JNI_FALSE;
    setEnhancement((uint64_t)id, (uint32_t)mode, (uint64_t)worldFrame, matrix, position, light);
    return JNI_TRUE;
}
