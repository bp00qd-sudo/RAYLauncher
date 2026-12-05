package net.minecraft.util;

// The real MacosUtil initializer calls this; the test can check its behavior without the full game runtime.
public final class Util {
    public enum OS {
        OSX
    }

    public static int platformQueries;

    public static OS getPlatform() {
        platformQueries++;
        return OS.OSX;
    }
}
