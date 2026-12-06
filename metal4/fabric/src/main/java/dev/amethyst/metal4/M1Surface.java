package dev.amethyst.metal4;

import com.mojang.renderpearl.api.GpuFormat;
import com.mojang.renderpearl.api.device.GpuSurface;
import com.mojang.renderpearl.api.device.GpuSurface.PresentMode;
import com.mojang.renderpearl.api.device.SurfaceException;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import com.mojang.renderpearl.backend.api.CommandEncoderBackend;
import com.mojang.renderpearl.backend.api.GpuSurfaceBackend;
import com.mojang.renderpearl.backend.vulkan.VulkanCommandEncoder;
import com.mojang.renderpearl.backend.vulkan.VulkanGpuTexture;
import dev.amethyst.metal4.mixin.LevelRendererAccessor;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.state.GameRenderState;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.vulkan.VkCommandBuffer;
import org.lwjgl.vulkan.VkImageCopy;
import org.lwjgl.vulkan.VkImageMemoryBarrier;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.util.Collection;
import java.util.Set;
import java.util.function.BooleanSupplier;

import static com.mojang.renderpearl.api.textures.GpuTexture.USAGE_COPY_SRC;
import static org.lwjgl.vulkan.VK10.*;

/** RenderPearl's surface state stays in its frontend. The display link owns the physical drawable. */
public final class M1Surface implements GpuSurfaceBackend {
    private static final Logger LOGGER = LoggerFactory.getLogger("amethyst-metal4");
    private static final String REQUEST = System.getProperty("ray.m1.present", "off");
    private static final int COPY = 1;
    private static final int BILINEAR = 2;
    private static final int SPATIAL = 3;
    private static final int DISPLAY_FPS = 60;
    private static final int VANILLA_UNLIMITED_FPS = 260;
    private static final int MODE = switch (REQUEST) {
        case "copy" -> COPY;
        case "bilinear" -> BILINEAR;
        case "spatial" -> SPATIAL;
        default -> 0;
    };
    private static final Set<PresentMode> MODES = Set.of(PresentMode.FIFO);
    private static M1Surface current;

    private final long handle;
    private final BooleanSupplier windowClosing;
    private GpuSurface.Configuration configuration;
    private DeferredWorld deferredWorld;
    private boolean guiChecked;
    private boolean paced;
    private boolean loggedCopyError;
    private boolean loggedNativeError;
    private String lastWorldScaleStatus;
    private String lastHandoffStatus;

    private record DeferredWorld(GpuTextureView source, Runnable drawBilinear) {}

    private M1Surface(long handle, BooleanSupplier windowClosing) {
        this.handle = handle;
        this.windowClosing = windowClosing;
    }

    public static M1Surface create(long window, long device, BooleanSupplier windowClosing) {
        if (MODE == 0 || current != null) return null;
        String shimPath = System.getProperty("raylauncher.vulkanShim");
        if (shimPath == null) return null;
        try {
            System.loadLibrary("amethyst_metal4");
            if (M1Native.nativeOpen(shimPath)) {
                long handle = M1Native.nativeCreate(window, device);
                if (handle != 0) {
                    current = new M1Surface(handle, windowClosing);
                    LOGGER.info("[M1] Metal presentation selected mode={}", REQUEST);
                    return current;
                }
            }
        } catch (LinkageError | SecurityException error) {
            LOGGER.warn("[M1] Native surface unavailable", error);
        }
        LOGGER.warn("[M1] Using Vulkan surface after native preflight");
        return null;
    }

    public static boolean isActive() {
        return current != null;
    }

    public static boolean scaleRequested() {
        return MODE == BILINEAR || MODE == SPATIAL;
    }

    public static String modeName() {
        return REQUEST;
    }

    public static void beginFrame() {
        if (current != null) {
            current.deferredWorld = null;
            current.guiChecked = false;
        }
    }

    public static boolean worldCanScale(Minecraft game) {
        M1Surface surface = current;
        if (surface == null || !scaleRequested()) return false;
        String blocker = worldScaleBlocker(game);
        if (M0bTiming.SCALED_M1_BENCHMARK && game.level != null) {
            String status = blocker == null ? "eligible" : blocker;
            if (!status.equals(surface.lastWorldScaleStatus)) {
                surface.lastWorldScaleStatus = status;
                LOGGER.info("[M1 Scale] mode={} world={}", REQUEST, status);
            }
        }
        return blocker == null;
    }

    private static String worldScaleBlocker(Minecraft game) {
        GameRenderState state = game.gameRenderer.gameRenderState();
        if (!state.shouldRenderLevel) return "world not rendered";
        if (game.gui.screen() != null) return "screen open";
        if (game.gui.overlay() != null) return "overlay open";
        if (!state.guiRenderState.isHudHidden) return "Minecraft HUD visible";
        if (state.guiRenderState.panoramaRenderState != null || state.levelRenderState.cameraRenderState.isPanoramicMode) {
            return "panorama frame";
        }
        return null;
    }

    public static boolean deferBilinear(GpuTextureView source, GpuTextureView output, Runnable drawBilinear) {
        M1Surface surface = current;
        Minecraft game = Minecraft.getInstance();
        if (surface == null || !worldCanScale(game)) return false;
        if (!canCopy(source)) return surface.reportHandoff(false, "scaled source unavailable for Vulkan copy");
        if (!game.gameRenderer.getAppliedPostEffects().isEmpty()) return surface.reportHandoff(false, "post effect active");
        if (((LevelRendererAccessor) game.levelRenderer).amethyst$hasEntityOutline()) {
            return surface.reportHandoff(false, "entity outline active");
        }
        int width = output.getWidth(0);
        int height = output.getHeight(0);
        GpuSurface.Configuration configuration = surface.configuration;
        if (configuration == null || width != configuration.width() || height != configuration.height()) {
            return surface.reportHandoff(false, "surface size not ready");
        }
        if (!M1Native.nativeCanScale(surface.handle, source.getWidth(0), source.getHeight(0), width, height)) {
            return surface.reportHandoff(false, "Metal surface or scaler not ready");
        }
        surface.deferredWorld = new DeferredWorld(source, drawBilinear);
        return surface.reportHandoff(true, "ready");
    }

    private boolean reportHandoff(boolean ready, String status) {
        if (M0bTiming.SCALED_M1_BENCHMARK && !status.equals(lastHandoffStatus)) {
            lastHandoffStatus = status;
            LOGGER.info("[M1 Scale] mode={} lowResHandoff={}", REQUEST, status);
        }
        return ready;
    }

    public static void beforeGuiDraw(boolean hasDraws) {
        M1Surface surface = current;
        if (surface == null) return;
        if (hasDraws && surface.deferredWorld != null) {
            surface.drawVulkanFallback();
            M0bTiming.recordLateGuiFallback();
        }
        surface.guiChecked = true;
    }

    public static void beforeWorldScreenshot() {
        M1Surface surface = current;
        if (surface == null || surface.deferredWorld == null) return;
        surface.drawVulkanFallback();
        surface.reportHandoff(false, "world thumbnail capture");
    }

    public static boolean usesScaledPresentation() {
        return current != null && scaleRequested();
    }

    public static void setBenchmark(boolean active) {
        if (current != null) M1Native.nativeSetBenchmark(current.handle, active);
    }

    public static int frameLimit(int vanillaLimit) {
        M1Surface surface = current;
        if (surface == null) return vanillaLimit;
        boolean paced = surface.paced;
        surface.paced = false;
        if (paced && vanillaLimit >= DISPLAY_FPS) return VANILLA_UNLIMITED_FPS;
        return Math.min(vanillaLimit, DISPLAY_FPS);
    }

    @Override
    public void configure(GpuSurface.Configuration requested) throws SurfaceException {
        if (!M1Native.nativeConfigure(handle, requested.width(), requested.height(), MODE)) {
            throw new SurfaceException("Metal display surface is unavailable");
        }
        configuration = requested;
    }

    @Override
    public boolean isSuboptimal() {
        return M1Native.nativeIsSuboptimal(handle);
    }

    @Override
    public void acquireNextTexture() throws SurfaceException {
        paced = false;
        if (configuration == null || windowClosing.getAsBoolean()) {
            throw new SurfaceException("Metal display surface is unavailable");
        }
        Minecraft game = Minecraft.getInstance();
        boolean synchronize = game.options.enableVsync().get() &&
            game.getFramerateLimitTracker().getFramerateLimit() >= DISPLAY_FPS;
        paced = M1Native.nativeAcquire(handle, synchronize) && synchronize;
    }

    @Override
    public void blitFromTexture(CommandEncoderBackend encoder, GpuTextureView fullFrame) {
        DeferredWorld world = deferredWorld;
        deferredWorld = null;
        if (world != null && !guiChecked) {
            if (!loggedNativeError) {
                LOGGER.warn("[M1] GUI draw check missing, skipping this frame");
                loggedNativeError = true;
            }
            return;
        }
        if (world != null && !canCopy(world.source())) {
            world.drawBilinear().run();
            world = null;
        }
        GpuTextureView chosen = world == null ? fullFrame : world.source();
        if (!(encoder instanceof VulkanCommandEncoder vulkan) || !canCopy(chosen)) {
            if (!loggedCopyError) {
                LOGGER.warn("[M1] Vulkan source is unavailable");
                loggedCopyError = true;
            }
            return;
        }
        int width = chosen.getWidth(0);
        int height = chosen.getHeight(0);
        int mode = world == null ? COPY : MODE;
        long[] ticket = M1Native.nativeBegin(handle, width, height, mode);
        if (ticket == null) return;
        if (ticket.length != 5) throw new IllegalStateException("Unexpected Metal surface frame ticket");
        long id = ticket[0];
        VkCommandBuffer commands;
        try {
            commands = VulkanCaptureRecording.allocate(vulkan,
                address -> M1Native.nativeAbort(handle, id, true));
            copy(commands, ((VulkanGpuTexture) chosen.texture()).vkImage(), ticket[1], width, height, ticket[4] != 0);
            int result = vkEndCommandBuffer(commands);
            if (result != VK_SUCCESS) throw new IllegalStateException("vkEndCommandBuffer failed (" + result + ")");
        } catch (RuntimeException | LinkageError error) {
            M1Native.nativeAbort(handle, id, true);
            if (!loggedCopyError) {
                LOGGER.warn("[M1] Could not record Vulkan frame copy", error);
                loggedCopyError = true;
            }
            return;
        }
        try {
            vulkan.execute(commands);
            vulkan.signalSemaphore(ticket[2], ticket[3], VK_PIPELINE_STAGE_ALL_COMMANDS_BIT);
        } catch (RuntimeException | LinkageError error) {
            M1Native.nativeAbort(handle, id, false);
            throw error;
        }
        M0bTiming.recordMetalCapture(mode != COPY);
    }

    @Override
    public void present() {
        // The accepted Vulkan ready signal publishes the Metal frame.
    }

    @Override
    public Collection<PresentMode> supportedPresentModes() {
        return MODES;
    }

    @Override
    public void close() {
        deferredWorld = null;
        if (current == this) {
            current = null;
            M1Native.nativeClose(handle);
        }
    }

    private void drawVulkanFallback() {
        DeferredWorld world = deferredWorld;
        deferredWorld = null;
        if (world != null) world.drawBilinear().run();
    }

    private static boolean canCopy(GpuTextureView view) {
        return view != null && !view.isClosed() && view.baseMipLevel() == 0 &&
            view.texture() instanceof VulkanGpuTexture texture && !texture.isClosed() &&
            texture.getFormat() == GpuFormat.RGBA8_UNORM && texture.getDepthOrLayers() == 1 &&
            (texture.usage() & USAGE_COPY_SRC) != 0 && view.getWidth(0) > 0 && view.getHeight(0) > 0 &&
            view.getWidth(0) == texture.getWidth(0) && view.getHeight(0) == texture.getHeight(0);
    }

    private static void copy(VkCommandBuffer commands, long source, long destination, int width, int height,
                             boolean initialize) {
        try (MemoryStack stack = MemoryStack.stackPush()) {
            if (initialize) {
                VkImageMemoryBarrier.Buffer barrier = VkImageMemoryBarrier.calloc(1, stack);
                barrier.sType$Default().oldLayout(VK_IMAGE_LAYOUT_UNDEFINED).newLayout(VK_IMAGE_LAYOUT_GENERAL)
                    .dstAccessMask(VK_ACCESS_TRANSFER_WRITE_BIT).srcQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED)
                    .dstQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED).image(destination);
                barrier.subresourceRange().aspectMask(VK_IMAGE_ASPECT_COLOR_BIT).levelCount(1).layerCount(1);
                vkCmdPipelineBarrier(commands, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT,
                    0, null, null, barrier);
            }
            VulkanCommandEncoder.memoryBarrier(commands, stack);
            VkImageCopy.Buffer regions = VkImageCopy.calloc(1, stack);
            regions.srcSubresource().aspectMask(VK_IMAGE_ASPECT_COLOR_BIT).layerCount(1);
            regions.dstSubresource().aspectMask(VK_IMAGE_ASPECT_COLOR_BIT).layerCount(1);
            regions.extent().set(width, height, 1);
            vkCmdCopyImage(commands, source, VK_IMAGE_LAYOUT_GENERAL, destination, VK_IMAGE_LAYOUT_GENERAL, regions);
            VulkanCommandEncoder.memoryBarrier(commands, stack);
        }
    }
}
