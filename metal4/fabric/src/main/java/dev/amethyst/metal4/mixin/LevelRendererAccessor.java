package dev.amethyst.metal4.mixin;

import net.minecraft.client.renderer.LevelRenderer;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.gen.Accessor;

@Mixin(value = LevelRenderer.class, remap = false)
public interface LevelRendererAccessor {
    @Accessor("currentFrameRendersEntityOutline")
    boolean amethyst$hasEntityOutline();
}
