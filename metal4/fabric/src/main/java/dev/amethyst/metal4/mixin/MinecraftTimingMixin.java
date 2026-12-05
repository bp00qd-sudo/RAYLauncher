package dev.amethyst.metal4.mixin;

import dev.amethyst.metal4.M0bTiming;
import net.minecraft.client.Minecraft;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(value = Minecraft.class, remap = false)
public class MinecraftTimingMixin {
    @Inject(method = "renderFrame(Z)V", require = 0, at = @At(value = "INVOKE",
        target = "Lnet/minecraft/client/renderer/GameRenderer;render()V"))
    private void amethyst$beginTiming(boolean tick, CallbackInfo callback) {
        M0bTiming.beforeRender((Minecraft) (Object) this);
    }

    @Inject(method = "renderFrame(Z)V", require = 0, at = @At(value = "INVOKE",
        target = "Lcom/mojang/renderpearl/api/commands/CommandEncoder;submit()V"))
    private void amethyst$endGpuTiming(boolean tick, CallbackInfo callback) {
        M0bTiming.beforeSubmit();
    }

    @Inject(method = "renderFrame(Z)V", require = 0, at = @At(value = "INVOKE", shift = At.Shift.AFTER,
        target = "Lcom/mojang/renderpearl/api/device/GpuSurface;present()V"))
    private void amethyst$recordPresentInterval(boolean tick, CallbackInfo callback) {
        M0bTiming.afterPresent();
    }
}
