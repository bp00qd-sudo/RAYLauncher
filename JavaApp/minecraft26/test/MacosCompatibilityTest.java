import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.IOException;
import java.io.PrintStream;
import java.lang.classfile.ClassFile;
import java.lang.classfile.MethodModel;
import java.lang.classfile.instruction.InvokeInstruction;
import java.net.URISyntaxException;
import java.nio.file.Path;
import java.util.Arrays;
import java.util.regex.Pattern;

import net.kdt.pojavlaunch.MacosCompatibilityAgent;
import net.minecraft.util.Util;

public class MacosCompatibilityTest {
    public static void main(String[] args) throws ReflectiveOperationException, IOException, URISyntaxException {
        if (args.length == 1 && args[0].equals("opengl-only")) {
            verifyOpenGLTrace(true);
            return;
        }
        Class<?> macosUtil = Class.forName("com.mojang.blaze3d.platform.MacosUtil");
        if (macosUtil.getField("IS_MACOS").getBoolean(null)) {
            throw new AssertionError("Minecraft's macOS menu hooks are active");
        }
        if (Util.platformQueries != 1) {
            throw new AssertionError("Minecraft's original MacosUtil initializer did not run");
        }
        // The temporary test classpath omits LWJGL and the desktop Objective-C bridge.
        macosUtil.getMethod("disableCloseWindowMenuItem").invoke(null);
        macosUtil.getMethod("setFullscreenMenuVisibility", boolean.class).invoke(null, true);
        macosUtil.getMethod("setCtrlClickEmulatesRightClick", boolean.class).invoke(null, true);

        Class<?> sceneGate = Class.forName("net.kdt.pojavlaunch.SceneGate");
        if (sceneGate.getClassLoader() != macosUtil.getClassLoader()) {
            throw new AssertionError("SceneGate is not visible to the startup class loader");
        }
        Path gateJar = Path.of(sceneGate.getProtectionDomain().getCodeSource().getLocation().toURI());
        String[] systemLibraries = System.getProperty("fabric.systemLibraries").split(Pattern.quote(File.pathSeparator));
        if (!Arrays.asList(systemLibraries).contains(gateJar.toString())) {
            throw new AssertionError("Fabric's isolated game loader cannot reach the scene gate");
        }

        verifyHook("net/minecraft/client/Minecraft", "runTick", "awaitActive");
        verifyHook("net/minecraft/client/Minecraft", "renderFrame", "awaitActive");
        verifyHook("net/minecraft/client/server/IntegratedServer", "tickServer", "shouldPauseServer");
        verifyOpenGLTrace(false);
    }

    private static void verifyOpenGLTrace(boolean agentOnChildLoader) throws ReflectiveOperationException {
        PrintStream original = System.out;
        ByteArrayOutputStream output = new ByteArrayOutputStream();
        try (PrintStream capture = new PrintStream(output)) {
            System.setOut(capture);
            Class<?> openGL = Class.forName("org.lwjgl.opengl.GL");
            if (agentOnChildLoader) {
                ClassLoader systemLoader = ClassLoader.getSystemClassLoader();
                Class<?> agent = systemLoader.loadClass("net.kdt.pojavlaunch.MacosCompatibilityAgent");
                if (openGL.getClassLoader() != systemLoader.getParent() || agent.getClassLoader() != systemLoader) {
                    throw new AssertionError("Expected LWJGL in Pojav's parent and the agent in the child");
                }
            }
            if (openGL.getField("INITIALIZED").getInt(null) != 42) {
                throw new AssertionError("LWJGL's original OpenGL initializer did not run");
            }
            Class.forName("org.lwjgl.opengl.GL");
        } finally {
            System.setOut(original);
        }
        String trace = output.toString();
        if (trace.lines().filter(line -> line.contains("LWJGL OpenGL initialization caller")).count() != 1
                || !trace.contains("MacosCompatibilityTest.verifyOpenGLTrace")) {
            throw new AssertionError("Expected one OpenGL initialization trace with its caller");
        }
    }

    private static void verifyHook(String className, String methodName, String hook) throws IOException {
        ClassLoader loader = ClassLoader.getSystemClassLoader();
        byte[] patched;
        try (var bytes = loader.getResourceAsStream(className + ".class")) {
            patched = new MacosCompatibilityAgent().transform(loader, className, null, null, bytes.readAllBytes());
        }
        MethodModel method = ClassFile.of().parse(patched).methods().stream()
                .filter(candidate -> candidate.methodName().equalsString(methodName))
                .findFirst().orElseThrow();
        long hooks = method.code().orElseThrow().elementStream()
                .filter(element -> element instanceof InvokeInstruction call
                        && call.owner().asInternalName().equals("net/kdt/pojavlaunch/SceneGate")
                        && call.name().equalsString(hook))
                .count();
        if (hooks != 1) {
            throw new AssertionError(className + "." + methodName + " should call SceneGate." + hook + " once");
        }
    }
}
