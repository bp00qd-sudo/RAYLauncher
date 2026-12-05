package dev.amethyst.metal4.mixin;

import com.mojang.renderpearl.backend.api.GpuSurfaceBackend;
import com.mojang.renderpearl.backend.vulkan.VulkanDevice;
import dev.amethyst.metal4.M1Surface;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

import java.util.function.BooleanSupplier;

@Mixin(value = VulkanDevice.class, remap = false)
public class VulkanDeviceMixin {
    @Inject(method = "createSurface", at = @At("HEAD"), cancellable = true, require = 0)
    private void amethyst$useMetalSurface(long window, BooleanSupplier windowClosing,
            CallbackInfoReturnable<GpuSurfaceBackend> callback) {
        VulkanDevice device = (VulkanDevice) (Object) this;
        M1Surface surface = M1Surface.create(window, device.vkDevice().address(), windowClosing);
        if (surface != null) callback.setReturnValue(surface);
    }
}
