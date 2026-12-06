package dev.amethyst.metal4;

import com.mojang.blaze3d.pipeline.RenderTarget;
import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.renderpearl.backend.vulkan.VulkanCommandEncoder;
import com.mojang.renderpearl.backend.vulkan.VulkanConst;
import com.mojang.renderpearl.backend.vulkan.VulkanGpuTexture;
import com.mojang.renderpearl.frontend.FrontendCommandEncoder;
import net.fabricmc.loader.api.FabricLoader;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.renderer.state.level.CameraRenderState;
import net.minecraft.client.renderer.state.level.LevelRenderState;
import net.minecraft.client.renderer.state.level.SkyRenderState;
import net.minecraft.world.level.dimension.DimensionType;
import net.minecraft.world.phys.Vec3;
import org.joml.Matrix4f;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.vulkan.VkCommandBuffer;
import org.lwjgl.vulkan.VkImageCopy;
import org.lwjgl.vulkan.VkImageMemoryBarrier;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.lang.ref.WeakReference;
import java.lang.reflect.Method;
import java.util.Arrays;

import static com.mojang.renderpearl.api.textures.GpuTexture.USAGE_COPY_SRC;
import static org.lwjgl.vulkan.VK10.*;

/** Records diagnostics into the game's Vulkan submission on the render thread. */
public final class M0bFrame {
    private static final Logger LOGGER = LoggerFactory.getLogger("amethyst-metal4");
    private static final String MODE = System.getProperty("ray.m0b", "off");
    private static final boolean BASELINE = MODE.equals("baseline");
    private static final boolean VERIFY_REUSE = Boolean.getBoolean("ray.m0b.verifyReuse");
    private static final long ALL_COMMANDS = VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
    private static final Matrix4f CAMERA_TO_CLIP = new Matrix4f();
    private static final float[] CAMERA_MATRIX = new float[16];
    private static final double[] CAMERA_POSITION = new double[3];
    private static final float[] LIGHT_DIRECTION = new float[3];

    private static Method noPackWanted;
    private static Method drawingPack;
    private static boolean enabled;
    private static boolean measureHandoff = MODE.equals("pipeline") && Boolean.getBoolean("ray.m0b.measureHandoff")
        && !VERIFY_REUSE;
    private static int enhancementMode;
    private static WeakReference<ClientLevel> enhancementLevel = new WeakReference<>(null);
    private static long worldFrame;
    private static boolean hasEnhancementCamera;
    private static boolean eligible;
    private static boolean reachedDepth;
    private static boolean loggedMissingDepth;
    private static boolean loggedMissingColor;
    private static boolean loggedAttachments;
    private static boolean loggedInvalidProjection;
    private static boolean loggedProjection;
    private static Matrix4f projection;
    private static Frame frame;

    private record Ticket(long id, long color, long depth, long ready, long release,
                          long depthDoneValue, long readyValue, long waitReleaseValue, boolean initialize) {
        static Ticket from(long[] values) {
            if (values.length != 9) throw new IllegalStateException("Unexpected native frame ticket layout");
            return new Ticket(values[0], values[1], values[2], values[3], values[4], values[5], values[6],
                values[7], values[8] != 0);
        }
    }

    private record Frame(Ticket ticket, VulkanCommandEncoder encoder, VulkanGpuTexture color,
                         VulkanGpuTexture depth, int width, int height) {}

    private M0bFrame() {}

    static void initialize() {
        if (!BASELINE && !MODE.equals("pipeline") && !MODE.equals("wait")) return;
        try {
            if (!BASELINE) {
                String shimPath = System.getProperty("raylauncher.vulkanShim");
                if (shimPath == null || !nativeOpen(shimPath)) {
                    LOGGER.warn("[M0b] Vulkan capture is unavailable in this launcher runtime");
                    return;
                }
            }
            if (FabricLoader.getInstance().isModLoaded("vitrail")) {
                ClassLoader loader = M0bFrame.class.getClassLoader();
                noPackWanted = Class.forName("dev.vitrail.render.PackChoice", false, loader).getMethod("noPackWanted");
                drawingPack = Class.forName("dev.vitrail.render.PackChain", false, loader).getMethod("drawingPack");
            }
            enabled = true;
            LOGGER.info("[M0b] World capture mode {}", MODE);
            if (MODE.equals("pipeline") && !VERIFY_REUSE) {
                String enhancement = System.getProperty("ray.m0b.enhance", "off");
                enhancementMode = switch (enhancement) {
                    case "shadow" -> 1;
                    case "temporal-d32" -> 2;
                    case "temporal-d32s8" -> 3;
                    default -> 0;
                };
                if (enhancementMode != 0) {
                    LOGGER.info("[M0b] Offscreen enhancement requested: {}", enhancement);
                } else if (!enhancement.equals("off")) {
                    LOGGER.warn("[M0b] Unknown offscreen enhancement: {}", enhancement);
                }
            }
        } catch (ReflectiveOperationException | RuntimeException | LinkageError error) {
            disable(error);
        }
    }

    public static void beginWorldFrame(boolean panoramic) {
        if (!enabled) return;
        endWorldFrame();
        Minecraft game = Minecraft.getInstance();
        if (enhancementMode != 0) {
            ++worldFrame;
            if (enhancementLevel.get() != game.level) {
                enhancementLevel = new WeakReference<>(game.level);
                // The gap invalidates history even when a new dimension renders the next ticket.
                ++worldFrame;
            }
        }
        if (panoramic || game.level == null || !game.gameRenderer.useImprovedTransparency()) return;
        try {
            // A selected pack may begin drawing partway through startup or a reload.
            eligible = noPackWanted == null || ((boolean) noPackWanted.invoke(null) && !(boolean) drawingPack.invoke(null));
        } catch (ReflectiveOperationException | RuntimeException | LinkageError error) {
            disable(error);
        }
    }

    public static void recordProjection(Matrix4f worldProjection, LevelRenderState levelState) {
        if (!eligible) return;
        if (!loggedProjection) projection = new Matrix4f(worldProjection);
        if (enhancementMode == 0) return;

        CameraRenderState camera = levelState.cameraRenderState;
        Vec3 position = camera.pos;
        if (!camera.initialized || position == null ||
                !Double.isFinite(position.x) || !Double.isFinite(position.y) || !Double.isFinite(position.z)) return;
        // LevelRenderer multiplies the existing model-view stack by the camera rotation.
        CAMERA_TO_CLIP.set(worldProjection).mul(RenderSystem.getModelViewStack()).mul(camera.viewRotationMatrix);
        if (!CAMERA_TO_CLIP.isFinite()) return;
        CAMERA_TO_CLIP.get(CAMERA_MATRIX);
        CAMERA_POSITION[0] = position.x;
        CAMERA_POSITION[1] = position.y;
        CAMERA_POSITION[2] = position.z;

        SkyRenderState sky = levelState.skyRenderState;
        float elevation = (float) Math.cos(sky.sunAngle);
        boolean sunUp = sky.skybox == DimensionType.Skybox.OVERWORLD && sky.rainBrightness > 0.0f && elevation > 0.0f;
        // SkyRenderer rotates +Y by the sun angle about X, then by -90 degrees about Y.
        LIGHT_DIRECTION[0] = sunUp ? -(float) Math.sin(sky.sunAngle) : 0.0f;
        LIGHT_DIRECTION[1] = sunUp ? elevation : 0.0f;
        hasEnhancementCamera = true;
    }

    public static void captureDepth(RenderTarget target) {
        if (!eligible || reachedDepth) return;
        reachedDepth = true;
        if (!(target.getColorTexture() instanceof VulkanGpuTexture color)
                || !(target.getDepthTexture() instanceof VulkanGpuTexture depth)) return;
        int width = target.width;
        int height = target.height;
        if (!canCopy(color, width, height) || !canCopy(depth, width, height)) return;
        int colorFormat = VulkanConst.toVk(color.getFormat());
        int depthFormat = VulkanConst.toVk(depth.getFormat());
        if (colorFormat != VK_FORMAT_R8G8B8A8_UNORM
                || (depthFormat != VK_FORMAT_D32_SFLOAT && depthFormat != VK_FORMAT_D32_SFLOAT_S8_UINT)) return;
        if (!(RenderSystem.getDevice().createCommandEncoder() instanceof FrontendCommandEncoder frontend)
                || !(frontend.backend() instanceof VulkanCommandEncoder encoder) || frontend.isInRenderPass()) return;

        if (BASELINE) {
            logCapture(color, depth, width, height);
            return;
        }

        Ticket ticket = null;
        VkCommandBuffer commands;
        try {
            long[] values = nativeBegin(colorFormat, depthFormat, width, height);
            if (values == null) return;
            ticket = Ticket.from(values);
            long ticketId = ticket.id();
            commands = VulkanCaptureRecording.allocate(encoder,
                address -> recordingDiscarded(ticketId, address, false));
            try (MemoryStack stack = MemoryStack.stackPush()) {
                if (ticket.initialize()) {
                    int depthAspects = VK_IMAGE_ASPECT_DEPTH_BIT;
                    if (depth.getFormat().hasStencilAspect()) depthAspects |= VK_IMAGE_ASPECT_STENCIL_BIT;
                    initializeSlot(commands, stack, ticket, depthAspects);
                }
                copyImage(commands, stack, depth.vkImage(), ticket.depth(), VK_IMAGE_ASPECT_DEPTH_BIT, width, height);
            }
            checkEnd(commands);
        } catch (RuntimeException | LinkageError error) {
            if (ticket != null) nativeAbort(ticket.id(), true);
            disable(error);
            return;
        }

        if (ticket.waitReleaseValue() != 0) {
            encoder.waitSemaphore(ticket.release(), ticket.waitReleaseValue(), ALL_COMMANDS);
        }
        // Once attached to the game submission, the copy must have a retirement signal.
        recordAttached(ticket.id(), commands, false);
        encoder.execute(commands);
        encoder.signalSemaphore(ticket.ready(), ticket.depthDoneValue(), ALL_COMMANDS);
        frame = new Frame(ticket, encoder, color, depth, width, height);
    }

    public static void captureColor(RenderTarget target) {
        if (frame == null) return;
        Frame capture = frame;
        frame = null;
        Ticket ticket = capture.ticket();
        if (target.getColorTexture() != capture.color() || !canCopy(capture.color(), capture.width(), capture.height())) {
            nativeAbort(ticket.id(), false);
            return;
        }

        VulkanCommandEncoder encoder = capture.encoder();
        VkCommandBuffer commands;
        try {
            commands = VulkanCaptureRecording.allocate(encoder,
                address -> recordingDiscarded(ticket.id(), address, true));
            try (MemoryStack stack = MemoryStack.stackPush()) {
                if (measureHandoff) markHandoff(ticket, commands, false);
                copyImage(commands, stack, capture.color().vkImage(), ticket.color(), VK_IMAGE_ASPECT_COLOR_BIT,
                    capture.width(), capture.height());
            }
            if (measureHandoff) markHandoff(ticket, commands, true);
            checkEnd(commands);
        } catch (RuntimeException | LinkageError error) {
            nativeAbort(ticket.id(), false);
            disable(error);
            return;
        }

        if (hasEnhancementCamera) setEnhancement(ticket);
        recordAttached(ticket.id(), commands, true);
        encoder.execute(commands);
        encoder.signalSemaphore(ticket.ready(), ticket.readyValue(), ALL_COMMANDS);
        logCapture(capture.color(), capture.depth(), capture.width(), capture.height());
    }

    public static void endWorldFrame() {
        if (eligible && !reachedDepth && !loggedMissingDepth) {
            LOGGER.warn("[M0b] Eligible world frame did not reach executeOit");
            loggedMissingDepth = true;
        }
        if (frame != null) {
            if (!loggedMissingColor) {
                LOGGER.warn("[M0b] Captured depth without a matching pre-HUD color capture");
                loggedMissingColor = true;
            }
            nativeAbort(frame.ticket().id(), false);
            frame = null;
        }
        eligible = false;
        reachedDepth = false;
        hasEnhancementCamera = false;
        projection = null;
    }

    private static boolean canCopy(VulkanGpuTexture texture, int width, int height) {
        return !texture.isClosed() && (texture.usage() & USAGE_COPY_SRC) != 0 && texture.getDepthOrLayers() == 1
            && texture.getWidth(0) == width && texture.getHeight(0) == height;
    }

    private static void initializeSlot(VkCommandBuffer commands, MemoryStack stack, Ticket ticket, int depthAspects) {
        VkImageMemoryBarrier.Buffer barriers = VkImageMemoryBarrier.calloc(2, stack);
        initializeImage(barriers.position(0), ticket.depth(), depthAspects);
        initializeImage(barriers.position(1), ticket.color(), VK_IMAGE_ASPECT_COLOR_BIT);
        vkCmdPipelineBarrier(commands, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0,
            null, null, barriers.rewind());
    }

    private static void initializeImage(VkImageMemoryBarrier.Buffer imageBarrier, long image, int aspects) {
        imageBarrier.sType$Default().oldLayout(VK_IMAGE_LAYOUT_UNDEFINED).newLayout(VK_IMAGE_LAYOUT_GENERAL)
            .dstAccessMask(VK_ACCESS_TRANSFER_WRITE_BIT).srcQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED)
            .dstQueueFamilyIndex(VK_QUEUE_FAMILY_IGNORED).image(image);
        imageBarrier.subresourceRange().aspectMask(aspects).levelCount(1).layerCount(1);
    }

    private static void copyImage(VkCommandBuffer commands, MemoryStack stack, long source, long destination,
                                  int aspect, int width, int height) {
        VulkanCommandEncoder.memoryBarrier(commands, stack);
        VkImageCopy.Buffer regions = VkImageCopy.calloc(1, stack);
        regions.srcSubresource().aspectMask(aspect).layerCount(1);
        regions.dstSubresource().aspectMask(aspect).layerCount(1);
        regions.extent().set(width, height, 1);
        vkCmdCopyImage(commands, source, VK_IMAGE_LAYOUT_GENERAL, destination, VK_IMAGE_LAYOUT_GENERAL, regions);
        VulkanCommandEncoder.memoryBarrier(commands, stack);
    }

    private static void checkEnd(VkCommandBuffer buffer) {
        int result = vkEndCommandBuffer(buffer);
        if (result != VK_SUCCESS) throw new IllegalStateException("vkEndCommandBuffer failed (" + result + ")");
    }

    private static void logCapture(VulkanGpuTexture color, VulkanGpuTexture depth, int width, int height) {
        M0bTiming.recordWorldCapture();
        if (!loggedAttachments) {
            LOGGER.info("[M0b] World attachments mode={} color={} solidDepth={} size={}x{}",
                MODE, color.getFormat(), depth.getFormat(), width, height);
            loggedAttachments = true;
        }
        if (loggedProjection) return;
        if (projection == null || !projection.isFinite()) {
            if (!loggedInvalidProjection) {
                LOGGER.warn("[M0b] World projection {}. Waiting for a frame with a finite projection",
                    projection == null ? "unavailable" : Arrays.toString(projection.get(new float[16])));
                loggedInvalidProjection = true;
            }
            return;
        }
        LOGGER.info("[M0b] World projection={}", Arrays.toString(projection.get(new float[16])));
        loggedProjection = true;
    }

    private static void disable(Throwable error) {
        enabled = false;
        eligible = false;
        LOGGER.warn("[M0b] World capture disabled", error);
    }

    private static void markHandoff(Ticket ticket, VkCommandBuffer commands, boolean afterCopy) {
        try {
            if (nativeMarkHandoff(ticket.id(), commands.address(), afterCopy)) return;
        } catch (UnsatisfiedLinkError ignored) {
            // Earlier launcher builds only expose the capture JNI methods.
        }
        measureHandoff = false;
        LOGGER.warn("[M0b Handoff] GPU timestamps require a launcher build with handoff measurement support");
    }

    private static void setEnhancement(Ticket ticket) {
        try {
            if (nativeSetEnhancement(ticket.id(), enhancementMode, worldFrame,
                    CAMERA_MATRIX, CAMERA_POSITION, LIGHT_DIRECTION)) return;
        } catch (UnsatisfiedLinkError ignored) {
            // The probe can continue capturing through earlier launcher builds.
        }
        enhancementMode = 0;
        LOGGER.warn("[M0b] Offscreen enhancement requires a launcher build with MetalFX support");
    }

    private static native boolean nativeOpen(String shimPath);
    private static native long[] nativeBegin(int colorFormat, int depthFormat, int width, int height);
    private static boolean supportsRecordingProof = true;

    private static void recordAttached(long ticket, VkCommandBuffer commands, boolean color) {
        if (supportsRecordingProof) {
            try {
                nativeRecording(ticket, commands.address(), color, false);
            } catch (UnsatisfiedLinkError olderLauncher) {
                supportsRecordingProof = false;
            }
        }
    }

    private static void recordingDiscarded(long ticket, long commandBuffer, boolean color) {
        if (supportsRecordingProof) nativeRecording(ticket, commandBuffer, color, true);
    }

    private static native void nativeRecording(long ticket, long commandBuffer, boolean color, boolean discarded);
    private static native void nativeAbort(long id, boolean recordingDiscarded);
    private static native boolean nativeMarkHandoff(long id, long commandBuffer, boolean afterCopy);
    private static native boolean nativeSetEnhancement(long id, int mode, long worldFrame,
                                                        float[] cameraMatrix, double[] cameraPosition,
                                                        float[] lightDirection);
}
