#include <stdint.h>

#include "jni.h"

JNIEXPORT jlong JNICALL Java_dev_amethyst_metal4_Metal4Diagnostics_nativeProbeXor(
    JNIEnv *env, jclass type, jlong value
) {
    (void)env;
    (void)type;
    return (jlong)((uint64_t)value ^ UINT64_C(0x9E3779B97F4A7C15));
}
