public class MacosCompatibilityTest {
    public static void main(String[] args) throws ReflectiveOperationException {
        Class<?> macosUtil = Class.forName("com.mojang.blaze3d.platform.MacosUtil");
        if (macosUtil.getField("IS_MACOS").getBoolean(null)) {
            throw new AssertionError("Minecraft's macOS menu hooks are active");
        }
        // The temporary test classpath omits LWJGL and the desktop Objective-C bridge.
        macosUtil.getMethod("disableCloseWindowMenuItem").invoke(null);
        macosUtil.getMethod("setFullscreenMenuVisibility", boolean.class).invoke(null, true);
        macosUtil.getMethod("setCtrlClickEmulatesRightClick", boolean.class).invoke(null, true);
    }
}
