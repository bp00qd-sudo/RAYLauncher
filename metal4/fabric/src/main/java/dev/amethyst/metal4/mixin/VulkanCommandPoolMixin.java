package dev.amethyst.metal4.mixin;

import com.llamalad7.mixinextras.injector.wrapoperation.Operation;
import com.llamalad7.mixinextras.injector.wrapoperation.WrapOperation;
import com.mojang.renderpearl.backend.vulkan.VulkanCommandPool;
import dev.amethyst.metal4.M0bFrame;
import dev.amethyst.metal4.VulkanCaptureRecording;
import dev.amethyst.metal4.VulkanCaptureRecording.Recording;
import java.util.ArrayList;
import org.lwjgl.PointerBuffer;
import org.lwjgl.vulkan.VkAllocationCallbacks;
import org.lwjgl.vulkan.VkCommandBuffer;
import org.lwjgl.vulkan.VkDevice;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

import static org.lwjgl.vulkan.VK10.VK_SUCCESS;

@Mixin(value = VulkanCommandPool.class, remap = false)
public class VulkanCommandPoolMixin {
    @Unique
    private ArrayList<Recording> amethyst$recordings;

    @Inject(method = "allocateBuffer", at = @At("RETURN"), require = 0)
    private void amethyst$attributeRecording(CallbackInfoReturnable<VkCommandBuffer> callback) {
        VulkanCaptureRecording.Attribution capture = VulkanCaptureRecording.currentAllocation();
        if (capture == null) return;
        if (amethyst$recordings == null) amethyst$recordings = new ArrayList<>();
        amethyst$recordings.add(new Recording(capture.ticket(), callback.getReturnValue().address(), capture.color()));
    }

    @WrapOperation(method = {"reset", "release"}, at = @At(value = "INVOKE",
        target = "Lorg/lwjgl/vulkan/VK12;vkResetCommandPool(Lorg/lwjgl/vulkan/VkDevice;JI)I"), require = 0)
    private int amethyst$recordReset(VkDevice device, long pool, int flags, Operation<Integer> original) {
        int result = original.call(device, pool, flags);
        if (result == VK_SUCCESS) amethyst$discarded();
        return result;
    }

    @WrapOperation(method = "release", at = @At(value = "INVOKE",
        target = "Lorg/lwjgl/vulkan/VK12;vkFreeCommandBuffers(Lorg/lwjgl/vulkan/VkDevice;JLorg/lwjgl/PointerBuffer;)V"),
        require = 0)
    private void amethyst$recordFree(VkDevice device, long pool, PointerBuffer buffers, Operation<Void> original) {
        original.call(device, pool, buffers);
        // RenderPearl release frees all of this pool's allocated buffers.
        amethyst$discarded();
    }

    @WrapOperation(method = "destroy", at = @At(value = "INVOKE",
        target = "Lorg/lwjgl/vulkan/VK12;vkDestroyCommandPool(Lorg/lwjgl/vulkan/VkDevice;JLorg/lwjgl/vulkan/VkAllocationCallbacks;)V"),
        require = 0)
    private void amethyst$recordDestroy(VkDevice device, long pool, VkAllocationCallbacks allocator,
            Operation<Void> original) {
        original.call(device, pool, allocator);
        amethyst$discarded();
    }

    @Unique
    private void amethyst$discarded() {
        if (amethyst$recordings == null) return;
        for (Recording recording : amethyst$recordings) {
            M0bFrame.recordingDiscarded(recording.ticket(), recording.commandBuffer(), recording.color());
        }
        amethyst$recordings.clear();
    }
}
