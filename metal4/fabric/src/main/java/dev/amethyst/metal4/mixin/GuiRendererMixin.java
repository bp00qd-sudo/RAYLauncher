package dev.amethyst.metal4.mixin;

import dev.amethyst.metal4.M1Surface;
import net.minecraft.client.gui.render.GuiRenderer;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

import java.util.List;

@Mixin(value = GuiRenderer.class, remap = false)
public class GuiRendererMixin {
    @Shadow @Final private List<?> draws;

    @Inject(method = "draw()V", at = @At("HEAD"), require = 0)
    private void amethyst$restoreCompositedWorld(CallbackInfo callback) {
        M1Surface.beforeGuiDraw(!draws.isEmpty());
    }
}
