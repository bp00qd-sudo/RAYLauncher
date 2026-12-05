package dev.amethyst.metal4;

import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.renderpearl.api.commands.CommandEncoder;
import com.mojang.renderpearl.api.commands.GpuQueryPool;
import com.mojang.renderpearl.api.device.GpuDevice;
import com.mojang.renderpearl.backend.vulkan.VulkanCommandEncoder;
import com.mojang.renderpearl.frontend.FrontendCommandEncoder;
import net.minecraft.client.Minecraft;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.util.Arrays;
import java.util.Locale;
import java.util.OptionalLong;
import java.util.concurrent.TimeUnit;

/** One opt-in measurement window around Vulkan rendering and the surface transfer. */
public final class M0bTiming {
    private static final Logger LOGGER = LoggerFactory.getLogger("amethyst-metal4");
    private static final String MODE = System.getProperty("ray.m0b", "off");
    private static final boolean M1_REQUESTED = Boolean.getBoolean("ray.m1.benchmark");
    private static final boolean REQUESTED = M1_REQUESTED || Boolean.getBoolean("ray.m0b.benchmark");
    private static final int SAMPLE_EVERY = 4;
    private static final int FRAME_COUNT = 960;
    private static final int QUERY_COUNT = 2 * FRAME_COUNT / SAMPLE_EVERY;
    private static final long WARMUP_NS = TimeUnit.SECONDS.toNanos(15);
    private static final long QUERY_POLL_NS = TimeUnit.MILLISECONDS.toNanos(100);
    private static final long QUERY_TIMEOUT_NS = TimeUnit.SECONDS.toNanos(2);
    private static final long PRESENT_GAP_NS = TimeUnit.SECONDS.toNanos(2);
    private static final long[] presentIntervals = new long[FRAME_COUNT];

    private static boolean finished;
    private static boolean captureRecorded;
    private static boolean scaledCaptureRecorded;
    private static boolean recordingFrame;
    private static boolean collecting;
    private static boolean waitingForQueries;
    private static long firstPresent;
    private static long lastPresent;
    private static long queryDeadline;
    private static long nextQueryPoll;
    private static int width;
    private static int height;
    private static int frames;
    private static int capturedFrames;
    private static int scaledFrames;
    private static int lateGuiFallbackFrames;
    private static int vulkanBilinearCount;
    private static int queryCount;
    private static float timestampPeriod;
    private static GpuQueryPool queryPool;
    private static CommandEncoder timestampEncoder;
    private static String benchmarkMode;
    private static String benchmarkTag;
    private static boolean metalPresentation;
    private static boolean m1Benchmark;

    private M0bTiming() {}

    public static void beforeRender(Minecraft game) {
        if (!REQUESTED || finished) return;
        if (benchmarkMode == null) {
            metalPresentation = M1Surface.isActive();
            m1Benchmark = M1_REQUESTED || metalPresentation;
            benchmarkMode = metalPresentation ? M1Surface.modeName() : (m1Benchmark ? "off" : MODE);
            benchmarkTag = m1Benchmark ? "[M1 Benchmark]" : "[M0b Benchmark]";
        }
        if (!m1Benchmark && (!(MODE.equals("baseline") || MODE.equals("pipeline")) ||
                Boolean.getBoolean("ray.m0b.verifyReuse"))) {
            LOGGER.warn("[M0b Benchmark] Use baseline or pipeline with slot reuse verification disabled");
            finished = true;
            return;
        }
        long now = System.nanoTime();
        if (waitingForQueries) {
            collectQueries(now);
            return;
        }
        boolean missedPresent = recordingFrame;
        recordingFrame = false;
        captureRecorded = false;
        scaledCaptureRecorded = false;
        int frameWidth = game.getWindow().getWidth();
        int frameHeight = game.getWindow().getHeight();
        boolean eligible = game.level != null && !game.isPaused() && game.isWindowActive()
            && game.windowSurface().isAcquired() && (m1Benchmark || game.gameRenderer.useImprovedTransparency())
            && frameWidth > 0 && frameHeight > 0;
        if (!eligible || missedPresent || width != frameWidth || height != frameHeight
                || (lastPresent != 0 && now - lastPresent > PRESENT_GAP_NS)) {
            if (collecting) {
                LOGGER.warn("{} Run interrupted after {} frames. Restart and keep the world in the foreground", benchmarkTag, frames);
                finish();
                return;
            }
            firstPresent = lastPresent = 0;
            width = frameWidth;
            height = frameHeight;
            if (!eligible) return;
        }
        if (!collecting && firstPresent != 0 && now - firstPresent >= WARMUP_NS) {
            start(game);
        }
        if (queryPool != null && frames % SAMPLE_EVERY == 0) {
            try {
                CommandEncoder encoder = RenderSystem.getDevice().createCommandEncoder();
                encoder.writeTimestamp(queryPool, queryCount);
                timestampEncoder = encoder;
            } catch (RuntimeException | LinkageError error) {
                disableQueries(error);
            }
        }
        recordingFrame = !finished;
    }

    public static void recordWorldCapture() {
        captureRecorded = collecting && recordingFrame;
    }

    static void recordMetalCapture(boolean scaled) {
        captureRecorded = collecting && recordingFrame;
        scaledCaptureRecorded = captureRecorded && scaled;
    }

    static void recordLateGuiFallback() {
        if (m1Benchmark && recordingFrame && collecting) ++lateGuiFallbackFrames;
    }

    static void recordVulkanBilinear() {
        if (m1Benchmark && recordingFrame && collecting) ++vulkanBilinearCount;
    }

    public static void beforeSubmit() {
        if (timestampEncoder == null) return;
        try {
            timestampEncoder.writeTimestamp(queryPool, queryCount + 1);
            queryCount += 2;
        } catch (RuntimeException | LinkageError error) {
            disableQueries(error);
        } finally {
            timestampEncoder = null;
        }
    }

    public static void afterPresent() {
        if (!recordingFrame) return;
        recordingFrame = false;
        long now = System.nanoTime();
        if (firstPresent == 0) firstPresent = now;
        if (collecting) {
            presentIntervals[frames++] = now - lastPresent;
            if (captureRecorded) ++capturedFrames;
            if (scaledCaptureRecorded) ++scaledFrames;
        }
        lastPresent = now;
        if (frames == FRAME_COUNT) {
            Arrays.sort(presentIntervals);
            LOGGER.info("{} mode={} presentReturnIntervalMs p50={} p95={} n={} captureRecordedFrames={}",
                benchmarkTag, benchmarkMode, milliseconds(percentile(presentIntervals, 50)),
                milliseconds(percentile(presentIntervals, 95)), frames, capturedFrames);
            if (m1Benchmark) {
                int fullResFrames = metalPresentation ? capturedFrames - scaledFrames : frames;
                int skippedFrames = metalPresentation ? frames - capturedFrames : 0;
                LOGGER.info("[M1 Benchmark] mode={} lowResBypassFrames={} fullResFrames={} lateGuiFallbackFrames={} vulkanBilinearCount={} skippedFrames={}",
                    benchmarkMode, scaledFrames, fullResFrames, lateGuiFallbackFrames, vulkanBilinearCount, skippedFrames);
            }
            if (metalPresentation) M1Surface.setBenchmark(false);
            waitingForQueries = true;
            queryDeadline = now + QUERY_TIMEOUT_NS;
            nextQueryPoll = now + QUERY_POLL_NS;
        }
    }

    private static void start(Minecraft game) {
        GpuDevice device = RenderSystem.getDevice();
        try {
            if (!(device.createCommandEncoder() instanceof FrontendCommandEncoder frontend)
                    || !(frontend.backend() instanceof VulkanCommandEncoder)) {
                LOGGER.warn("{} Vulkan renderer unavailable", benchmarkTag);
                finish();
                return;
            }
            timestampPeriod = device.getDeviceInfo().timestampPeriod();
            if (timestampPeriod > 0 && Float.isFinite(timestampPeriod)) {
                queryPool = device.createTimestampQueryPool(QUERY_COUNT);
            }
        } catch (RuntimeException | LinkageError error) {
            disableQueries(error);
        }
        collecting = true;
        if (metalPresentation) M1Surface.setBenchmark(true);
        LOGGER.info("{} Started mode={} size={}x{} renderer={} vsync={} fpsLimit={} cadence={}",
            benchmarkTag, benchmarkMode, width, height, device.getDeviceInfo().driverInfo(), game.options.enableVsync().get(),
            game.getFramerateLimitTracker().getFramerateLimit(), SAMPLE_EVERY);
    }

    private static void collectQueries(long now) {
        if (queryPool == null) {
            LOGGER.warn("{} mode={} Vulkan GPU timestamps unavailable", benchmarkTag, benchmarkMode);
            finish();
            return;
        }
        if (now < nextQueryPoll) return;
        nextQueryPoll = now + QUERY_POLL_NS;
        try {
            OptionalLong[] values = queryPool.getValues(0, queryCount);
            long[] spans = new long[queryCount / 2];
            int available = 0;
            int positive = 0;
            for (int i = 0; i < values.length; i += 2) {
                if (values[i].isEmpty() || values[i + 1].isEmpty()) continue;
                ++available;
                long span = values[i + 1].getAsLong() - values[i].getAsLong();
                if (span > 0) spans[positive++] = span;
            }
            if (available < spans.length && now < queryDeadline) return;
            if (positive == QUERY_COUNT / 2) {
                Arrays.sort(spans);
                LOGGER.info("{} mode={} vulkanRenderBlitGpuMs p50={} p95={} n={}", benchmarkTag, benchmarkMode,
                    milliseconds(percentile(spans, 50) * (double) timestampPeriod),
                    milliseconds(percentile(spans, 95) * (double) timestampPeriod), positive);
            } else {
                LOGGER.warn("{} mode={} Vulkan GPU timestamps incomplete or invalid positive={} available={} expected={}",
                    benchmarkTag, benchmarkMode, positive, available, QUERY_COUNT / 2);
            }
        } catch (RuntimeException | LinkageError error) {
            disableQueries(error);
        }
        finish();
    }

    private static long percentile(long[] sorted, int percent) {
        return sorted[(sorted.length * percent + 99) / 100 - 1];
    }

    private static String milliseconds(double nanos) {
        return String.format(Locale.ROOT, "%.3f", nanos / 1_000_000.0);
    }

    private static void disableQueries(Throwable error) {
        LOGGER.warn("{} Vulkan GPU query failed", benchmarkTag, error);
        closeQueries();
    }

    private static void finish() {
        if (metalPresentation && collecting && !waitingForQueries) M1Surface.setBenchmark(false);
        finished = true;
        closeQueries();
    }

    private static void closeQueries() {
        GpuQueryPool old = queryPool;
        queryPool = null;
        if (old == null) return;
        try {
            old.close();
        } catch (RuntimeException | LinkageError error) {
            LOGGER.warn("{} Vulkan GPU query cleanup failed", benchmarkTag, error);
        }
    }
}
