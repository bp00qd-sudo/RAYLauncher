package net.kdt.pojavlaunch;

public final class SceneGate {
    private static final boolean ENABLED = loadShim();

    private SceneGate() {
    }

    public static void initialize() {
        // Class initialization loads the shim once on the JVM startup thread.
    }

    private static boolean loadShim() {
        String path = System.getProperty("raylauncher.vulkanShim");
        if (path == null) {
            return false;
        }
        System.load(path);
        return true;
    }

    public static void awaitActive() {
        if (ENABLED) {
            awaitForeground();
        }
    }

    public static boolean shouldPauseServer(boolean paused, boolean published) {
        return paused || (ENABLED && !published && isSceneInactive());
    }

    private static native boolean isSceneInactive();
    private static native void awaitForeground();
}
