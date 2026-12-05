package dev.amethyst.metal4;

final class M1Native {
    private M1Native() {}

    static native boolean nativeOpen(String shimPath);
    static native long nativeCreate(long window, long device);
    static native boolean nativeConfigure(long surface, int width, int height, int mode);
    static native boolean nativeIsSuboptimal(long surface);
    static native boolean nativeAcquire(long surface, boolean pace);
    static native boolean nativeCanScale(long surface, int inputWidth, int inputHeight, int outputWidth, int outputHeight);
    static native long[] nativeBegin(long surface, int width, int height, int mode);
    static native void nativeAbort(long surface, long ticket, boolean discarded);
    static native void nativeSetBenchmark(long surface, boolean active);
    static native void nativeClose(long surface);
}
