package dev.amethyst.metal4;

import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.io.IOException;
import java.nio.file.Path;
import java.time.Duration;

import static dev.amethyst.metal4.ShaderActivationState.Mode.IRIS;
import static dev.amethyst.metal4.ShaderActivationState.Mode.METAL4;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

class ShaderActivationStateTest {
    private static final long SECOND = Duration.ofSeconds(1).toNanos();
    private static final ShaderActivationState.Key PACK = new ShaderActivationState.Key(
        "survival", IRIS, "complementary-unbound", "pack-hash", "LOW"
    );

    @TempDir
    Path directory;

    @Test
    void titleCrashIsChargedOnceAndQuarantinesAnUnverifiedPack() throws IOException {
        ShaderActivationState.Attempt original;
        try (var state = open()) {
            original = state.begin(PACK, false).orElseThrow();
        }
        try (var state = open()) {
            assertEquals(original, state.recoveredAttempt().orElseThrow());
            assertEquals(1, state.status(PACK).interruptions());
            assertTrue(state.status(PACK).quarantined());
            assertTrue(state.begin(PACK, false).isEmpty());
        }
        try (var state = open()) {
            assertTrue(state.recoveredAttempt().isEmpty());
            assertEquals(1, state.status(PACK).interruptions());
            var retry = state.begin(PACK, true).orElseThrow();
            assertNotEquals(original.generation(), retry.generation());
            assertEquals(1, state.status(PACK).interruptions());
            var reloaded = state.reloadAfterDrain(retry, PACK, false).orElseThrow();
            assertEquals(1, state.status(PACK).interruptions());
            assertNotEquals(retry.generation(), reloaded.generation());
            assertFalse(state.finishAfterDrain(retry));
        }
        try (var state = open()) {
            assertEquals(2, state.status(PACK).interruptions());
            assertTrue(state.finishAfterDrain(state.begin(PACK, true).orElseThrow()));
            assertEquals(0, state.status(PACK).interruptions());
            assertFalse(state.status(PACK).quarantined());
        }
    }

    @Test
    void idleTitleScreenClearsMarkerAndWorldWorkReservesANewGeneration() throws IOException {
        ShaderActivationState.Attempt world;
        try (var state = open()) {
            var preload = state.begin(PACK, false).orElseThrow();
            assertTrue(state.titleIdleAfterDrain(preload));
        }
        try (var state = open()) {
            assertTrue(state.recoveredAttempt().isEmpty());
            assertEquals(0, state.status(PACK).interruptions());
            var preload = state.begin(PACK, false).orElseThrow();
            assertTrue(state.enterWorld(preload).isEmpty());
            assertTrue(state.titleIdleAfterDrain(preload));
            world = state.enterWorld(preload).orElseThrow();
            assertNotEquals(preload.generation(), world.generation());
            assertFalse(state.finishAfterDrain(preload));
        }
        try (var state = open()) {
            assertEquals(world, state.recoveredAttempt().orElseThrow());
            assertTrue(state.status(PACK).quarantined());
        }
    }

    @Test
    void verificationUsesPrewarmedForegroundTimeAndDistinctPresentedFramesInOneGeneration() throws IOException {
        try (var state = open()) {
            var previous = enterWorld(state, false);
            var world = state.reloadAfterDrain(previous, PACK, false).orElseThrow();
            state.setForegroundWorld(world, true, 0);
            assertFalse(state.presentedRealWorldFrame(world, 120, 9 * SECOND));
            state.prewarmSucceeded(world, 10 * SECOND);
            for (int frame = 0; frame < 119; frame++) {
                assertFalse(state.presentedRealWorldFrame(world, frame, 10 * SECOND + frame));
            }
            assertFalse(state.setForegroundWorld(world, false, 14 * SECOND));
            assertFalse(state.presentedRealWorldFrame(world, 120, 20 * SECOND));
            assertFalse(state.setForegroundWorld(world, true, 30 * SECOND));
            assertFalse(state.presentedRealWorldFrame(previous, 120, 36 * SECOND));
            assertFalse(state.presentedRealWorldFrame(world, 118, 36 * SECOND));
            assertFalse(state.presentedRealWorldFrame(world, 119, 35 * SECOND));
            assertTrue(state.presentedRealWorldFrame(world, 119, 36 * SECOND));
            assertTrue(state.status(PACK).verified());
            assertEquals(0, state.status(PACK).interruptions());
        }
        try (var state = open()) {
            assertTrue(state.recoveredAttempt().isEmpty());
            assertTrue(state.status(PACK).verified());
        }
    }

    @Test
    void aVerifiedPackIsQuarantinedOnSecondInterruptionAndRetryCanRequalifyIt() throws IOException {
        try (var state = open()) {
            var world = enterWorld(state, false);
            verify(state, world);
            assertTrue(state.finishAfterDrain(world));
            state.begin(PACK, false).orElseThrow();
        }
        try (var state = open()) {
            assertTrue(state.status(PACK).verified());
            assertEquals(1, state.status(PACK).interruptions());
            assertFalse(state.status(PACK).quarantined());
            state.begin(PACK, false).orElseThrow();
        }
        try (var state = open()) {
            assertEquals(2, state.status(PACK).interruptions());
            assertTrue(state.status(PACK).quarantined());
            assertTrue(state.begin(PACK, false).isEmpty());
            var retry = enterWorld(state, true);
            assertEquals(2, state.status(PACK).interruptions());
            verify(state, retry);
            assertFalse(state.status(PACK).quarantined());
            assertEquals(0, state.status(PACK).interruptions());
        }
    }

    @Test
    void compileFailureIsImmediateAndOnlyBlocksTheExactKey() throws IOException {
        try (var state = open()) {
            var preload = state.begin(PACK, false).orElseThrow();
            assertTrue(state.loadingFailed(preload));
            assertTrue(state.status(PACK).loadingFailed());
            assertFalse(state.titleIdleAfterDrain(preload));
            assertTrue(state.finishAfterDrain(preload));
        }
        try (var state = open()) {
            assertTrue(state.recoveredAttempt().isEmpty());
            assertTrue(state.begin(PACK, false).isEmpty());
            for (var key : new ShaderActivationState.Key[] {
                new ShaderActivationState.Key("creative", IRIS, PACK.packId(), PACK.contentHash(), PACK.preset()),
                new ShaderActivationState.Key(PACK.instance(), METAL4, PACK.packId(), PACK.contentHash(), PACK.preset()),
                new ShaderActivationState.Key(PACK.instance(), IRIS, "other", PACK.contentHash(), PACK.preset()),
                new ShaderActivationState.Key(PACK.instance(), IRIS, PACK.packId(), "different-hash", PACK.preset()),
                new ShaderActivationState.Key(PACK.instance(), IRIS, PACK.packId(), PACK.contentHash(), "MEDIUM"),
            }) {
                assertTrue(state.finishAfterDrain(state.begin(key, false).orElseThrow()));
            }
            verify(state, enterWorld(state, true));
            assertFalse(state.status(PACK).loadingFailed());
        }
    }

    @Test
    void aSecondStoreCannotChargeAnAttemptWhileItsOwnerIsLive() throws IOException {
        try (var state = open()) {
            var attempt = state.begin(PACK, false).orElseThrow();
            assertThrows(IOException.class, this::open);
            assertEquals(0, state.status(PACK).interruptions());
            assertTrue(state.finishAfterDrain(attempt));
        }
        try (var state = open()) {
            assertTrue(state.recoveredAttempt().isEmpty());
        }
    }

    private ShaderActivationState open() throws IOException {
        return ShaderActivationState.open(directory.resolve("shaders.bin"));
    }

    private static ShaderActivationState.Attempt enterWorld(ShaderActivationState state, boolean retry) throws IOException {
        var preload = state.begin(PACK, retry).orElseThrow();
        assertTrue(state.titleIdleAfterDrain(preload));
        return state.enterWorld(preload).orElseThrow();
    }

    private static void verify(ShaderActivationState state, ShaderActivationState.Attempt world) throws IOException {
        state.setForegroundWorld(world, true, 0);
        state.prewarmSucceeded(world, 0);
        for (int frame = 0; frame < 120; frame++) {
            assertFalse(state.presentedRealWorldFrame(world, frame, frame));
        }
        assertTrue(state.setForegroundWorld(world, false, 10 * SECOND));
    }
}
