package dev.amethyst.metal4.mixin;

import com.llamalad7.mixinextras.injector.ModifyExpressionValue;
import com.llamalad7.mixinextras.injector.wrapoperation.Operation;
import com.llamalad7.mixinextras.injector.wrapoperation.WrapOperation;
import com.mojang.blaze3d.pipeline.RenderTarget;
import com.mojang.renderpearl.api.commands.CommandEncoder;
import com.mojang.renderpearl.api.device.GpuDevice;
import com.mojang.renderpearl.api.pipeline.RenderPipeline;
import com.mojang.renderpearl.api.textures.FilterMode;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import dev.amethyst.metal4.M0bWorldScale;
import dev.amethyst.metal4.M1Surface;
import org.objectweb.asm.Opcodes;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Pseudo;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Coerce;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

@Pseudo
@Mixin(targets = "dev.vitrail.render.RenderScale", remap = false)
public abstract class VitrailRenderScaleMixin {
    @Unique private static boolean amethyst$scaleRequested;

    @Inject(method = "beginWorld", at = @At("HEAD"), require = 0)
    private static void amethyst$chooseWorldScale(RenderTarget main, CallbackInfoReturnable<Boolean> callback) {
        amethyst$scaleRequested = M0bWorldScale.eligible(main);
        M0bWorldScale.setActive(false);
    }

    @ModifyExpressionValue(method = "beginWorld", at = @At(value = "FIELD",
        target = "Ldev/vitrail/render/RenderScale;percent:I", opcode = Opcodes.GETSTATIC), require = 0)
    private static int amethyst$worldScalePercent(int original) {
        return amethyst$scaleRequested ? 50 : original;
    }

    @ModifyExpressionValue(method = "beginWorld", at = @At(value = "INVOKE",
        target = "Ldev/vitrail/render/PackChain;drawingPack()Z"), require = 0)
    private static boolean amethyst$allowUnshadedScale(boolean original) {
        return original || amethyst$scaleRequested;
    }

    @Inject(method = "ensure", at = @At(value = "FIELD", ordinal = 0, opcode = Opcodes.GETSTATIC,
        target = "Ldev/vitrail/render/RenderScale;upscaled:Ldev/vitrail/render/TargetSurface;"),
        cancellable = true, require = 0)
    private static void amethyst$skipEasuIntermediate(int width, int height, int outputWidth, int outputHeight,
            CallbackInfoReturnable<Boolean> callback) {
        if (amethyst$scaleRequested) callback.setReturnValue(true);
    }

    @Inject(method = "beginWorld", at = @At("RETURN"), require = 0)
    private static void amethyst$recordScaleState(RenderTarget main, CallbackInfoReturnable<Boolean> callback) {
        M0bWorldScale.setActive(amethyst$scaleRequested && callback.getReturnValueZ());
    }

    @WrapOperation(method = "endWorld", at = @At(value = "INVOKE", ordinal = 0,
        target = "Ldev/vitrail/render/RenderScale$Pass;get(Lcom/mojang/renderpearl/api/device/GpuDevice;)Lcom/mojang/renderpearl/api/pipeline/RenderPipeline;"),
        require = 0)
    private static RenderPipeline amethyst$useBilinear(@Coerce Object pass, GpuDevice device, Operation<RenderPipeline> original) {
        return M0bWorldScale.isActive() ? null : original.call(pass, device);
    }

    @WrapOperation(method = "endWorld", at = @At(value = "INVOKE", ordinal = 2,
        target = "Ldev/vitrail/render/RenderScale;draw(Lcom/mojang/renderpearl/api/commands/CommandEncoder;Lcom/mojang/renderpearl/api/device/GpuDevice;Lcom/mojang/renderpearl/api/pipeline/RenderPipeline;Lcom/mojang/renderpearl/api/textures/GpuTextureView;Lcom/mojang/renderpearl/api/textures/GpuTextureView;Lcom/mojang/renderpearl/api/textures/FilterMode;Ljava/lang/String;)V"),
        require = 0)
    private static void amethyst$drawOrDeferBilinear(CommandEncoder encoder, GpuDevice device, RenderPipeline pipeline,
            GpuTextureView source, GpuTextureView output, FilterMode filter, String label, Operation<Void> original) {
        if (!M0bWorldScale.isActive()) {
            original.call(encoder, device, pipeline, source, output, filter, label);
            return;
        }
        Runnable draw = () -> {
            original.call(encoder, device, pipeline, source, output, filter, label);
            M0bWorldScale.recordBilinear(source.getWidth(0), source.getHeight(0), output.getWidth(0), output.getHeight(0));
        };
        if (!M1Surface.deferBilinear(source, output, draw)) draw.run();
    }

    @Inject(method = "endWorld", at = @At("RETURN"), require = 0)
    private static void amethyst$endScale(RenderTarget main, CommandEncoder encoder, CallbackInfo callback) {
        M0bWorldScale.setActive(false);
    }
}
