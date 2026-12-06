package dev.amethyst.metal4;

import com.mojang.renderpearl.backend.vulkan.VulkanCommandEncoder;
import java.util.function.LongConsumer;
import org.lwjgl.vulkan.VkCommandBuffer;

/** Connects a diagnostic recording to the command pool that owns its buffer. */
public final class VulkanCaptureRecording {
    private static final ThreadLocal<LongConsumer> ALLOCATING = new ThreadLocal<>();

    public record Recording(long commandBuffer, LongConsumer onDiscard) {
        public void discard() {
            onDiscard.accept(commandBuffer);
        }
    }

    private VulkanCaptureRecording() {}

    public static VkCommandBuffer allocate(VulkanCommandEncoder encoder, LongConsumer onDiscard) {
        ALLOCATING.set(onDiscard);
        try {
            return encoder.allocateAndBeginTransientCommandBuffer();
        } finally {
            ALLOCATING.remove();
        }
    }

    public static LongConsumer currentAllocation() {
        return ALLOCATING.get();
    }
}
