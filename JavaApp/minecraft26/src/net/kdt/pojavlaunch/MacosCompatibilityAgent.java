package net.kdt.pojavlaunch;

import java.lang.classfile.ClassFile;
import java.lang.classfile.MethodModel;
import java.lang.constant.ClassDesc;
import java.lang.constant.ConstantDescs;
import java.lang.instrument.ClassFileTransformer;
import java.lang.instrument.Instrumentation;
import java.security.ProtectionDomain;

public final class MacosCompatibilityAgent implements ClassFileTransformer {
    private static final String MACOS_UTIL = "com/mojang/blaze3d/platform/MacosUtil";
    private static final ClassDesc MACOS_UTIL_DESC = ClassDesc.ofInternalName(MACOS_UTIL);

    public static void premain(String args, Instrumentation instrumentation) {
        instrumentation.addTransformer(new MacosCompatibilityAgent());
    }

    @Override
    public byte[] transform(ClassLoader loader, String className, Class<?> classBeingRedefined,
                            ProtectionDomain protectionDomain, byte[] classBytes) {
        if (!MACOS_UTIL.equals(className)) {
            return null;
        }

        // The iOS runtime reports Darwin as macOS so LWJGL can select its native ABI.
        // Keep that platform selection and disable only Minecraft's AppKit menu hooks.
        ClassFile classFile = ClassFile.of();
        byte[] patched = classFile.transformClass(classFile.parse(classBytes), (builder, element) -> {
            if (element instanceof MethodModel method && method.methodName().equalsString("<clinit>")) {
                builder.withMethodBody(method.methodName(), method.methodType(), method.flags().flagsMask(), code -> {
                    code.iconst_0();
                    code.putstatic(MACOS_UTIL_DESC, "IS_MACOS", ConstantDescs.CD_boolean);
                    code.return_();
                });
            } else {
                builder.with(element);
            }
        });
        System.out.println("[RAYLauncher] Disabled Minecraft's macOS menu hooks for iOS");
        return patched;
    }
}
