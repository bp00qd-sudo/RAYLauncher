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

import java.lang.reflect.InvocationTargetException;

public final class Metal4Diagnostics implements ClientModInitializer {
    private static final Logger LOGGER = LoggerFactory.getLogger("amethyst-metal4");
    private static final long JNI_MASK = 0x9E3779B97F4A7C15L;
    private static boolean loggedWorld;
    private static boolean loggedSodium;
    private static int sodiumSamples;

    private static native long nativeProbeXor(long value);

    @Override
    public void onInitializeClient() {
        M0bWorldScale.initialize();
        try {
            System.loadLibrary("amethyst_metal4");
            long input = 0x123456789abcdef0L;
            boolean passed = nativeProbeXor(input) == (input ^ JNI_MASK);
            LOGGER.info("[AmethystM0a] Native ABI no-op (passed={})", passed);
            if (!M1Surface.isActive()) M0bFrame.initialize();
        } catch (LinkageError | SecurityException | IllegalCallerException error) {
            LOGGER.info("[AmethystM0a] Native JNI unavailable ({})", error.toString());
        }
    }

    public static void onWorldRendered() {
        Minecraft minecraft = Minecraft.getInstance();
        if (minecraft.level == null || (loggedWorld && loggedSodium)) return;
        GpuDevice device = RenderSystem.tryGetDevice();
        if (device == null) return;

        if (!loggedWorld) {
            DeviceInfo info = device.getDeviceInfo();
            LOGGER.info(
                "[AmethystM0a] Live world render (minecraft={}, backend={}, driver={}, gpu={}, java={}, "
                    + "lwjgl={}, fabricLoader={}, fabricApi={}, sodium={}, vitrail={})",
                SharedConstants.getCurrentVersion().id(), info.backendName(), info.driverInfo(), info.name(),
                Runtime.version(), Version.getVersion(), modVersion("fabricloader"), modVersion("fabric-api"),
                modVersion("sodium"), modVersion("vitrail")
            );
            LOGGER.info("[AmethystM0a] World transparency (effectiveOit={})", minecraft.gameRenderer.useImprovedTransparency());
            logVitrail();
            loggedWorld = true;
        }
        if (!loggedSodium) logSodium();
    }

    private static void logVitrail() {
        if (!FabricLoader.getInstance().isModLoaded("vitrail")) return;
        try {
            Object bypass = Class.forName("dev.vitrail.render.PackChoice").getMethod("noPackWanted").invoke(null);
            Object drawing = Class.forName("dev.vitrail.render.PackChain").getMethod("drawingPack").invoke(null);
            LOGGER.info("[AmethystM0a] Vitrail world state (noPackWanted={}, drawingPack={})", bypass, drawing);
        } catch (ReflectiveOperationException | LinkageError error) {
            logUnavailable("Vitrail", error);
        }
    }

    private static void logSodium() {
        if (!FabricLoader.getInstance().isModLoaded("sodium")) {
            loggedSodium = true;
            return;
        }
        if (++sodiumSamples % 20 != 1) return;
        try {
            Class<?> type = Class.forName("net.caffeinemc.mods.sodium.client.render.SodiumWorldRenderer");
            Object renderer = type.getMethod("instanceNullable").invoke(null);
            int visibleChunks = renderer == null ? 0 : (int) type.getMethod("getVisibleChunkCount").invoke(renderer);
            if (visibleChunks > 0 || sodiumSamples >= 301) {
                LOGGER.info("[AmethystM0a] Sodium world state (initialized={}, visibleChunks={})", renderer != null, visibleChunks);
                loggedSodium = true;
            }
        } catch (ReflectiveOperationException | LinkageError error) {
            logUnavailable("Sodium", error);
            loggedSodium = true;
        }
    }

    private static void logUnavailable(String name, Throwable error) {
        Throwable cause = error instanceof InvocationTargetException && error.getCause() != null ? error.getCause() : error;
        LOGGER.warn("[AmethystM0a] {} world state unavailable ({})", name, cause.toString());
    }

    private static String modVersion(String id) {
        return FabricLoader.getInstance().getModContainer(id)
            .map(mod -> mod.getMetadata().getVersion().getFriendlyString())
            .orElse("missing");
    }
}
