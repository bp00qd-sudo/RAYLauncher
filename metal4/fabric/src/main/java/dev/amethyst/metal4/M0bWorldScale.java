package dev.amethyst.metal4;

import com.mojang.blaze3d.pipeline.RenderTarget;
import com.mojang.renderpearl.backend.vulkan.VulkanGpuTexture;
import net.fabricmc.loader.api.FabricLoader;
import net.minecraft.client.Minecraft;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.lang.reflect.Method;

public final class M0bWorldScale {
    private static final Logger LOGGER = LoggerFactory.getLogger("amethyst-metal4");
    private static Method noPackWanted;
    private static Method drawingPack;
    private static boolean active;
    private static int loggedWidth;
    private static int loggedHeight;

    private M0bWorldScale() {}

    static void initialize() {
        String scale = System.getProperty("ray.m0b.worldScale", "100");
        if (scale.equals("100")) {
            if (M1Surface.scaleRequested()) LOGGER.info("[M1] Full-resolution copy with world scale {}", scale);
            return;
        }
        if (!scale.equals("50")) {
            LOGGER.warn("[M0b World Scale] Unsupported scale {}. Expected 50 or 100.", scale);
            return;
        }
        String version = FabricLoader.getInstance().getModContainer("vitrail")
            .map(mod -> mod.getMetadata().getVersion().getFriendlyString())
            .orElse("missing");
        if (!version.equals("0.13.0-beta")) {
            LOGGER.warn("[M0b World Scale] Vulkan bilinear diagnostic requires Vitrail 0.13.0-beta for 26.3. Found {}.", version);
            return;
        }
        try {
            drawingPack = Class.forName("dev.vitrail.render.PackChain").getMethod("drawingPack");
            noPackWanted = Class.forName("dev.vitrail.render.PackChoice").getMethod("noPackWanted");
            LOGGER.info("[M0b World Scale] Vulkan bilinear diagnostic requested at 50%");
        } catch (ReflectiveOperationException | LinkageError error) {
            LOGGER.warn("[M0b World Scale] Vitrail world state unavailable", error);
        }
    }

    public static boolean eligible(RenderTarget main) {
        if (noPackWanted == null || main == null || main.width < 4 || main.height < 4 ||
                !(main.getColorTexture() instanceof VulkanGpuTexture)) return false;
        if (M1Surface.isActive() && !M1Surface.worldCanScale(Minecraft.getInstance())) return false;
        try {
            return (boolean) noPackWanted.invoke(null) && !(boolean) drawingPack.invoke(null);
        } catch (ReflectiveOperationException | LinkageError error) {
            noPackWanted = null;
            LOGGER.warn("[M0b World Scale] Vitrail world state unavailable", error);
            return false;
        }
    }

    public static boolean isActive() {
        return active;
    }

    public static void setActive(boolean scaled) {
        active = scaled;
    }

    public static void recordBilinear(int width, int height, int outputWidth, int outputHeight) {
        M0bTiming.recordVulkanBilinear();
        if (outputWidth != loggedWidth || outputHeight != loggedHeight) {
            LOGGER.info("[M0b World Scale] Vulkan bilinear source={}x{} output={}x{} GUI={}x{}",
                width, height, outputWidth, outputHeight, outputWidth, outputHeight);
            loggedWidth = outputWidth;
            loggedHeight = outputHeight;
        }
    }
}
