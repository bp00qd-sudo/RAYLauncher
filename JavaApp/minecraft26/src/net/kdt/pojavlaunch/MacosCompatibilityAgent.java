package net.kdt.pojavlaunch;

import java.io.File;
import java.lang.classfile.ClassFile;
import java.lang.classfile.ClassHierarchyResolver;
import java.lang.classfile.ClassTransform;
import java.lang.classfile.CodeBuilder;
import java.lang.classfile.CodeElement;
import java.lang.classfile.CodeTransform;
import java.lang.classfile.MethodModel;
import java.lang.classfile.Opcode;
import java.lang.classfile.instruction.FieldInstruction;
import java.lang.classfile.instruction.InvokeInstruction;
import java.lang.constant.ClassDesc;
import java.lang.constant.MethodTypeDesc;
import java.lang.instrument.ClassFileTransformer;
import java.lang.instrument.Instrumentation;
import java.net.URISyntaxException;
import java.nio.file.Path;
import java.security.ProtectionDomain;

import static java.lang.constant.ConstantDescs.CD_String;
import static java.lang.constant.ConstantDescs.CD_Throwable;
import static java.lang.constant.ConstantDescs.CD_boolean;
import static java.lang.constant.ConstantDescs.CD_void;

public final class MacosCompatibilityAgent implements ClassFileTransformer {
    private static final String MACOS_UTIL = "com/mojang/blaze3d/platform/MacosUtil";
    private static final String MINECRAFT = "net/minecraft/client/Minecraft";
    private static final String INTEGRATED_SERVER = "net/minecraft/client/server/IntegratedServer";
    private static final String LWJGL_OPENGL = "org/lwjgl/opengl/GL";
    private static final ClassDesc INTEGRATED_SERVER_DESC = ClassDesc.ofInternalName(INTEGRATED_SERVER);
    private static final ClassDesc SCENE_GATE = ClassDesc.of("net.kdt.pojavlaunch.SceneGate");
    private static final ClassDesc SYSTEM = ClassDesc.of("java.lang.System");
    private static final ClassDesc PRINT_STREAM = ClassDesc.of("java.io.PrintStream");
    private static final MethodTypeDesc NO_ARGS_VOID = MethodTypeDesc.of(CD_void);
    private static final MethodTypeDesc NO_ARGS_BOOLEAN = MethodTypeDesc.of(CD_boolean);
    private static final MethodTypeDesc SERVER_PAUSE = MethodTypeDesc.of(CD_boolean, CD_boolean, CD_boolean);

    public static void premain(String args, Instrumentation instrumentation) throws URISyntaxException {
        // Fabric's Knot loader restricts which parent JARs transformed game classes can see.
        Path agentJar = Path.of(MacosCompatibilityAgent.class.getProtectionDomain().getCodeSource().getLocation().toURI());
        String systemLibraries = System.getProperty("fabric.systemLibraries", "");
        System.setProperty("fabric.systemLibraries", systemLibraries.isEmpty()
                ? agentJar.toString() : systemLibraries + File.pathSeparator + agentJar);
        SceneGate.initialize();
        instrumentation.addTransformer(new MacosCompatibilityAgent());
    }

    @Override
    public byte[] transform(ClassLoader loader, String className, Class<?> classBeingRedefined,
                            ProtectionDomain protectionDomain, byte[] classBytes) {
        if (MACOS_UTIL.equals(className)) {
            // Keep the original initializer and replace only the value it stores for the AppKit menu hooks.
            byte[] patched = patch(loader, classBytes, ClassTransform.transformingMethodBodies(
                    method -> matches(method, "<clinit>", "()V"), MacosCompatibilityAgent::disableMacosFlag));
            System.out.println("[RAYLauncher] Disabled Minecraft's macOS menu hooks for iOS");
            return patched;
        }
        if (MINECRAFT.equals(className)) {
            byte[] patched = patch(loader, classBytes, ClassTransform.transformingMethodBodies(
                    method -> matches(method, "runTick", "(Z)V") || matches(method, "renderFrame", "(Z)V"),
                    prependCall(SCENE_GATE, "awaitActive")));
            System.out.println("[RAYLauncher] Installed Minecraft runTick/renderFrame scene gate");
            return patched;
        }
        if (INTEGRATED_SERVER.equals(className)) {
            byte[] patched = patch(loader, classBytes, ClassTransform.transformingMethodBodies(
                    method -> matches(method, "tickServer", "(Ljava/util/function/BooleanSupplier;)V"),
                    MacosCompatibilityAgent::checkServerPause));
            System.out.println("[RAYLauncher] Private integrated server can save and pause while the render thread is parked");
            return patched;
        }
        if (LWJGL_OPENGL.equals(className) && Boolean.getBoolean("raylauncher.traceOpenGL")) {
            return patch(loader, classBytes, ClassTransform.transformingMethodBodies(
                    method -> matches(method, "<clinit>", "()V"), new CodeTransform() {
                        @Override
                        public void atStart(CodeBuilder code) {
                            // LWJGL can be defined by the parent of the loader that loaded this agent.
                            code.new_(CD_Throwable).dup()
                                    .ldc("[RAYLauncher] LWJGL OpenGL initialization caller")
                                    .invokespecial(CD_Throwable, "<init>", MethodTypeDesc.of(CD_void, CD_String))
                                    .getstatic(SYSTEM, "out", PRINT_STREAM)
                                    .invokevirtual(CD_Throwable, "printStackTrace", MethodTypeDesc.of(CD_void, PRINT_STREAM));
                        }

                        @Override
                        public void accept(CodeBuilder code, CodeElement element) {
                            code.with(element);
                        }
                    }));
        }
        return null;
    }

    private static byte[] patch(ClassLoader loader, byte[] classBytes, ClassTransform transform) {
        ClassFile classFile = ClassFile.of(ClassFile.ClassHierarchyResolverOption.of(
                ClassHierarchyResolver.ofResourceParsing(loader)));
        return classFile.transformClass(classFile.parse(classBytes), transform);
    }

    private static boolean matches(MethodModel method, String name, String descriptor) {
        return method.methodName().equalsString(name) && method.methodType().equalsString(descriptor);
    }

    private static CodeTransform prependCall(ClassDesc owner, String name) {
        return new CodeTransform() {
            @Override
            public void atStart(CodeBuilder code) {
                code.invokestatic(owner, name, NO_ARGS_VOID);
            }

            @Override
            public void accept(CodeBuilder code, CodeElement element) {
                code.with(element);
            }
        };
    }

    private static void disableMacosFlag(CodeBuilder code, CodeElement element) {
        if (element instanceof FieldInstruction field && field.opcode() == Opcode.PUTSTATIC
                && field.owner().asInternalName().equals(MACOS_UTIL)
                && field.name().equalsString("IS_MACOS") && field.type().equalsString("Z")) {
            code.pop().iconst_0();
        }
        code.with(element);
    }

    private static void checkServerPause(CodeBuilder code, CodeElement element) {
        code.with(element);
        if (element instanceof InvokeInstruction call && call.opcode() == Opcode.INVOKEVIRTUAL
                && call.owner().asInternalName().equals(MINECRAFT)
                && call.name().equalsString("isPaused") && call.type().equalsString("()Z")) {
            // The server already saves on the transition to paused. Keep that path on its own thread.
            code.aload(0).invokevirtual(INTEGRATED_SERVER_DESC, "isPublished", NO_ARGS_BOOLEAN)
                    .invokestatic(SCENE_GATE, "shouldPauseServer", SERVER_PAUSE);
        }
    }
}
