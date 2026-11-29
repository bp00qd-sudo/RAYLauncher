package dev.amethyst.metal4;

import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.renderpearl.api.device.DeviceInfo;
import com.mojang.renderpearl.api.device.GpuDevice;
import net.fabricmc.api.ClientModInitializer;
import net.fabricmc.loader.api.FabricLoader;
import net.minecraft.SharedConstants;
import net.minecraft.client.Minecraft;
import org.lwjgl.Version;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public final class Metal4Diagnostics implements ClientModInitializer {
    private static final Logger LOGGER = LoggerFactory.getLogger("amethyst-metal4");
    private static final long JNI_MASK = 0x9E3779B97F4A7C15L;
    private static boolean loggedWorld;

    private static native long nativeProbeXor(long value);

    @Override
    public void onInitializeClient() {
        try {
            System.loadLibrary("amethyst_metal4");
            long input = 0x123456789abcdef0L;
            boolean passed = nativeProbeXor(input) == (input ^ JNI_MASK);
            LOGGER.info("[AmethystM0a] Native ABI no-op (passed={})", passed);
        } catch (LinkageError | SecurityException | IllegalCallerException error) {
            LOGGER.info("[AmethystM0a] Native JNI unavailable ({})", error.toString());
        }
    }

    public static void onWorldRendered() {
        if (loggedWorld || Minecraft.getInstance().level == null) return;
        GpuDevice device = RenderSystem.tryGetDevice();
        if (device == null) return;

        DeviceInfo info = device.getDeviceInfo();
        LOGGER.info(
            "[AmethystM0a] Live world render (minecraft={}, backend={}, driver={}, gpu={}, java={}, "
                + "lwjgl={}, fabricLoader={}, fabricApi={}, sodium={}, vitrail={})",
            SharedConstants.getCurrentVersion().id(), info.backendName(), info.driverInfo(), info.name(),
            Runtime.version(), Version.getVersion(), modVersion("fabricloader"), modVersion("fabric-api"),
            modVersion("sodium"), modVersion("vitrail")
        );
        loggedWorld = true;
    }

    private static String modVersion(String id) {
        return FabricLoader.getInstance().getModContainer(id)
            .map(mod -> mod.getMetadata().getVersion().getFriendlyString())
            .orElse("missing");
    }
}
