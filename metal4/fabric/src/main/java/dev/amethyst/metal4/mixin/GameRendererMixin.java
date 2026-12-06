package dev.amethyst.metal4.mixin;

import com.mojang.blaze3d.pipeline.RenderTarget;
import dev.amethyst.metal4.M0bFrame;
import dev.amethyst.metal4.M0bTiming;
import dev.amethyst.metal4.M0bWorldScale;
import dev.amethyst.metal4.M1Surface;
import dev.amethyst.metal4.Metal4Diagnostics;
import net.minecraft.client.DeltaTracker;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.GameRenderer;
import net.minecraft.client.renderer.state.GameRenderState;
import net.minecraft.client.renderer.state.OptionsRenderState;
import net.minecraft.client.renderer.state.level.CameraRenderState;
import net.minecraft.client.renderer.state.level.PlayerRenderState;
import org.joml.Matrix4f;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.ModifyArg;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(value = GameRenderer.class, remap = false)
public class GameRendererMixin {
    @Shadow @Final private GameRenderState gameRenderState;
    @Shadow @Final private RenderTarget hud3DTarget;
    @Unique private boolean amethyst$scaledHudDepth;

    @Inject(method = "extract(Lnet/minecraft/client/DeltaTracker;Z)V", at = @At("HEAD"), require = 0)
    private void amethyst$prepareBenchmarkHud(DeltaTracker deltaTracker, boolean renderLevel, CallbackInfo callback) {
        M0bTiming.prepareBenchmarkHud(Minecraft.getInstance(), renderLevel);
    }

    @Inject(method = "render()V", at = @At("HEAD"), require = 0)
    private void amethyst$beginMetalFrame(CallbackInfo callback) {
        M1Surface.beginFrame();
    }

    @Inject(method = "takeAutoScreenshot(Ljava/nio/file/Path;)V", at = @At(value = "INVOKE",
        target = "Lnet/minecraft/client/Screenshot;takeScreenshot(Lcom/mojang/blaze3d/pipeline/RenderTarget;Ljava/util/function/Consumer;)V"),
        require = 1)
    private void amethyst$restoreWorldForThumbnail(CallbackInfo callback) {
        M1Surface.beforeWorldScreenshot();
    }

    @Inject(method = "render3dHud", at = @At("HEAD"), require = 0)
    private void amethyst$matchScaledHudDepth(CameraRenderState camera, PlayerRenderState player,
            OptionsRenderState options, boolean separateDepth, CallbackInfo callback) {
        boolean scaleDepth = separateDepth && M0bWorldScale.isActive();
        if (!scaleDepth && !amethyst$scaledHudDepth) return;
        RenderTarget main = ((GameRenderer) (Object) this).mainRenderTarget();
        int width = scaleDepth ? main.width : gameRenderState.windowRenderState.width;
        int height = scaleDepth ? main.height : gameRenderState.windowRenderState.height;
        if (hud3DTarget.width != width || hud3DTarget.height != height) {
            hud3DTarget.resize(width, height);
        }
        amethyst$scaledHudDepth = scaleDepth;
    }

    @Inject(method = "renderLevel()V", at = @At("HEAD"), require = 0)
    private void amethyst$beginWorldFrame(CallbackInfo callback) {
        M0bFrame.beginWorldFrame(gameRenderState.levelRenderState.cameraRenderState.isPanoramicMode);
    }

    @ModifyArg(method = "renderLevel()V", require = 0, index = 0, at = @At(value = "INVOKE",
        target = "Lnet/minecraft/client/renderer/ProjectionMatrixBuffer;getBuffer(Lorg/joml/Matrix4f;)Lcom/mojang/renderpearl/api/buffers/GpuBufferSlice;"))
    private Matrix4f amethyst$recordProjection(Matrix4f projection) {
        M0bFrame.recordProjection(projection, gameRenderState.levelRenderState);
        return projection;
    }

    @Inject(method = "renderLevel()V", require = 0, at = @At(value = "INVOKE",
        target = "Lnet/minecraft/client/renderer/GameRenderer;render3dHud(Lnet/minecraft/client/renderer/state/level/CameraRenderState;Lnet/minecraft/client/renderer/state/level/PlayerRenderState;Lnet/minecraft/client/renderer/state/OptionsRenderState;Z)V"))
    private void amethyst$captureWorldColor(CallbackInfo callback) {
        M0bFrame.captureColor(((GameRenderer) (Object) this).mainRenderTarget());
    }

    @Inject(method = "renderLevel()V", at = @At("TAIL"), require = 0)
    private void amethyst$onWorldRendered(CallbackInfo callback) {
        M0bFrame.endWorldFrame();
        Metal4Diagnostics.onWorldRendered();
    }
}
