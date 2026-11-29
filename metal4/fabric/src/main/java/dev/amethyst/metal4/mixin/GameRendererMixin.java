package dev.amethyst.metal4.mixin;

import dev.amethyst.metal4.Metal4Diagnostics;
import net.minecraft.client.renderer.GameRenderer;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(value = GameRenderer.class, remap = false)
public class GameRendererMixin {
    @Inject(method = "renderLevel()V", at = @At("TAIL"), require = 0)
    private void amethyst$onWorldRendered(CallbackInfo callback) {
        Metal4Diagnostics.onWorldRendered();
    }
}
