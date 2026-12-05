package dev.amethyst.metal4.mixin;

import dev.amethyst.metal4.M1Surface;
import net.minecraft.SharedConstants;
import net.minecraft.client.Minecraft;
import net.minecraft.client.Screenshot;
import net.minecraft.network.chat.Component;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(value = Screenshot.class, remap = false)
public class ScreenshotMixin {
    @Inject(method = "grab(Lnet/minecraft/client/Minecraft;Z)V", at = @At("HEAD"), cancellable = true, require = 0)
    private static void amethyst$showMetalScreenshotShortcut(Minecraft game, boolean debug, CallbackInfo callback) {
        if (M1Surface.usesScaledPresentation() && !(debug && SharedConstants.DEBUG_PANORAMA_SCREENSHOT)) {
            game.showDebugChat(Component.literal("Use the iOS screenshot shortcut to capture Metal presentation."));
            callback.cancel();
        }
    }
}
