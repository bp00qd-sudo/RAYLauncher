package dev.amethyst.metal4.mixin;

import com.llamalad7.mixinextras.injector.ModifyExpressionValue;
import dev.amethyst.metal4.M0bTiming;
import dev.amethyst.metal4.M1Surface;
import net.minecraft.client.Minecraft;
import org.objectweb.asm.Opcodes;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(value = Minecraft.class, remap = false)
public class MinecraftTimingMixin {
    private static final String ACQUIRE = "Lcom/mojang/renderpearl/api/device/GpuSurface;acquireNextTexture()V";
    private static final String RENDER = "Lnet/minecraft/client/renderer/GameRenderer;render()V";
    private static final String BLIT = "Lcom/mojang/renderpearl/api/device/GpuSurface;blitFromTexture"
        + "(Lcom/mojang/renderpearl/api/commands/CommandEncoder;Lcom/mojang/renderpearl/api/textures/GpuTextureView;)V";
    private static final String SUBMIT = "Lcom/mojang/renderpearl/api/commands/CommandEncoder;submit()V";
    private static final String PRESENT = "Lcom/mojang/renderpearl/api/device/GpuSurface;present()V";

    @Inject(method = "renderFrame(Z)V", require = 0, at = @At("HEAD"))
    private void amethyst$traceFrameStart(boolean tick, CallbackInfo callback) {
        M0bTiming.traceFrameStart();
    }

    @Inject(method = "renderFrame(Z)V", require = 0, at = @At(value = "INVOKE", target = ACQUIRE))
    private void amethyst$traceBeforeAcquire(boolean tick, CallbackInfo callback) {
        M0bTiming.traceBeforeAcquire((Minecraft) (Object) this);
    }

    @Inject(method = "renderFrame(Z)V", require = 0, at = @At(value = "INVOKE", shift = At.Shift.AFTER, target = ACQUIRE))
    private void amethyst$traceAfterAcquire(boolean tick, CallbackInfo callback) {
        M0bTiming.traceAfterAcquire();
    }

    @Inject(method = "renderFrame(Z)V", require = 0, at = @At(value = "INVOKE",
        target = RENDER))
    private void amethyst$beginTiming(boolean tick, CallbackInfo callback) {
        M0bTiming.beforeRender((Minecraft) (Object) this);
    }

    @Inject(method = "renderFrame(Z)V", require = 0, at = @At(value = "INVOKE", shift = At.Shift.AFTER, target = RENDER))
    private void amethyst$traceAfterRender(boolean tick, CallbackInfo callback) {
        M0bTiming.traceAfterRender();
    }

    @Inject(method = "renderFrame(Z)V", require = 0, at = @At(value = "INVOKE", target = BLIT))
    private void amethyst$traceBeforeBlit(boolean tick, CallbackInfo callback) {
        M0bTiming.traceBeforeBlit();
    }

    @Inject(method = "renderFrame(Z)V", require = 0, at = @At(value = "INVOKE", shift = At.Shift.AFTER, target = BLIT))
    private void amethyst$traceAfterBlit(boolean tick, CallbackInfo callback) {
        M0bTiming.traceAfterBlit();
    }

    @Inject(method = "renderFrame(Z)V", require = 0, at = @At(value = "INVOKE",
        target = SUBMIT))
    private void amethyst$endGpuTiming(boolean tick, CallbackInfo callback) {
        M0bTiming.beforeSubmit();
    }

    @Inject(method = "renderFrame(Z)V", require = 0, at = @At(value = "INVOKE", shift = At.Shift.AFTER, target = SUBMIT))
    private void amethyst$traceAfterSubmit(boolean tick, CallbackInfo callback) {
        M0bTiming.traceAfterSubmit();
    }

    @Inject(method = "renderFrame(Z)V", require = 0, at = @At(value = "INVOKE", target = PRESENT))
    private void amethyst$traceBeforePresent(boolean tick, CallbackInfo callback) {
        M0bTiming.traceBeforePresent();
    }

    @Inject(method = "renderFrame(Z)V", require = 0, at = @At(value = "INVOKE", shift = At.Shift.AFTER,
        target = PRESENT))
    private void amethyst$recordPresentInterval(boolean tick, CallbackInfo callback) {
        M0bTiming.afterPresent();
    }

    @ModifyExpressionValue(method = "renderFrame(Z)V", require = 0, at = @At(value = "FIELD",
        target = "Lnet/minecraft/client/renderer/state/GameRenderState;framerateLimit:I", opcode = Opcodes.GETFIELD))
    private int amethyst$limitMetalFrameRate(int vanillaLimit) {
        return M1Surface.frameLimit(vanillaLimit);
    }
}
