package dev.amethyst.metal4;

import com.mojang.renderpearl.backend.vulkan.VulkanCommandEncoder;
import org.lwjgl.vulkan.VkCommandBuffer;

/** Connects a diagnostic recording to the command pool that owns its buffer. */
public final class VulkanCaptureRecording {
    private static final ThreadLocal<Attribution> ALLOCATING = new ThreadLocal<>();

    public record Attribution(long ticket, boolean color) {}

    public record Recording(long ticket, long commandBuffer, boolean color) {}

    private VulkanCaptureRecording() {}

    public static VkCommandBuffer allocate(VulkanCommandEncoder encoder, long ticket, boolean color) {
        ALLOCATING.set(new Attribution(ticket, color));
        try {
            return encoder.allocateAndBeginTransientCommandBuffer();
        } finally {
            ALLOCATING.remove();
        }
    }

    public static Attribution currentAllocation() {
        return ALLOCATING.get();
    }
}
