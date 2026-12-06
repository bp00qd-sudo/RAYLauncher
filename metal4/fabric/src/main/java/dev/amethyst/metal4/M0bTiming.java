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
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;

/** One opt-in measurement window around Vulkan rendering and the surface transfer. */
public final class M0bTiming {
    private static final Logger LOGGER = LoggerFactory.getLogger("amethyst-metal4");
    private static final String MODE = System.getProperty("ray.m0b", "off");
    private static final boolean M1_REQUESTED = Boolean.getBoolean("ray.m1.benchmark");
    static final boolean SCALED_M1_BENCHMARK = M1_REQUESTED && "50".equals(System.getProperty("ray.m0b.worldScale"));
    private static final boolean HIDE_BENCHMARK_HUD = SCALED_M1_BENCHMARK && Boolean.getBoolean("ray.m1.benchmark.hideHud");
    private static final boolean REQUESTED = M1_REQUESTED || Boolean.getBoolean("ray.m0b.benchmark");
    private static final boolean TRACE_HITCHES = Boolean.getBoolean("ray.m1.traceHitches");
    private static final int SAMPLE_EVERY = 4;
    private static final int FRAME_COUNT = 960;
    private static final int QUERY_SAMPLES = FRAME_COUNT / SAMPLE_EVERY;
    // Preserve the existing start and end query offsets. Trace appends an optional pre-blit marker.
    private static final int QUERIES_PER_SAMPLE = TRACE_HITCHES ? 3 : 2;
    private static final int QUERY_COUNT = QUERIES_PER_SAMPLE * QUERY_SAMPLES;
    private static final int DEFAULT_WARMUP_SECONDS = 15;
    private static final int WARMUP_SECONDS = M1_REQUESTED
        ? Math.max(DEFAULT_WARMUP_SECONDS, Integer.getInteger("ray.m1.benchmark.warmupSeconds", DEFAULT_WARMUP_SECONDS))
        : DEFAULT_WARMUP_SECONDS;
    private static final long WARMUP_NS = TimeUnit.SECONDS.toNanos(WARMUP_SECONDS);
    private static final long QUERY_POLL_NS = TimeUnit.MILLISECONDS.toNanos(100);
    private static final long QUERY_TIMEOUT_NS = TimeUnit.SECONDS.toNanos(2);
    private static final long PRESENT_GAP_NS = TimeUnit.SECONDS.toNanos(2);
    private static final long HITCH_NS = TimeUnit.MILLISECONDS.toNanos(25);
    private static final long GPU_OUTLIER_NS = TimeUnit.MILLISECONDS.toNanos(20);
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
    private static boolean benchmarkHudPrepared;

    private static final HitchTrace hitchTrace = TRACE_HITCHES ? new HitchTrace() : null;

    private M0bTiming() {}

    public static void prepareBenchmarkHud(Minecraft game, boolean renderLevel) {
        if (!HIDE_BENCHMARK_HUD || benchmarkHudPrepared || !renderLevel || game.level == null ||
                !game.isGameLoadFinished() || !game.isWindowActive() || game.isPaused() ||
                game.gui.screen() != null || game.gui.overlay() != null) return;
        benchmarkHudPrepared = true;
        if (!game.gui.hud.isHidden()) game.gui.hud.toggle();
        LOGGER.info("[M1 Benchmark] Minecraft HUD hidden for the half-resolution comparison");
    }

    public static void traceFrameStart() {
        if (hitchTrace != null) hitchTrace.beginFrame();
    }

    public static void traceBeforeAcquire(Minecraft game) {
        if (hitchTrace != null) hitchTrace.beforeAcquire(game);
    }

    public static void traceAfterAcquire() {
        if (hitchTrace != null && hitchTrace.active) hitchTrace.acquireEnd = System.nanoTime();
    }

    public static void traceAfterRender() {
        if (hitchTrace != null && hitchTrace.active) hitchTrace.renderEnd = System.nanoTime();
    }

    public static void traceBeforeBlit() {
        if (hitchTrace == null) return;
        if (hitchTrace.active) hitchTrace.blitStart = System.nanoTime();
        if (timestampEncoder != null && !hitchTrace.splitFailed) {
            try {
                timestampEncoder.writeTimestamp(queryPool, queryCount + 2);
            } catch (RuntimeException | LinkageError error) {
                hitchTrace.splitFailed = true;
                hitchTrace.logging.execute(() -> LOGGER.warn("[M1 Hitch] Pre-blit Vulkan timestamp unavailable", error));
            }
        }
    }

    public static void traceAfterBlit() {
        if (hitchTrace != null && hitchTrace.active) hitchTrace.blitEnd = System.nanoTime();
    }

    public static void traceAfterSubmit() {
        if (hitchTrace != null && hitchTrace.active) hitchTrace.submitEnd = System.nanoTime();
    }

    public static void traceBeforePresent() {
        if (hitchTrace != null && hitchTrace.active) hitchTrace.presentStart = System.nanoTime();
    }

    public static void beforeRender(Minecraft game) {
        if (hitchTrace != null && hitchTrace.active) hitchTrace.renderStart = System.nanoTime();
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
        if (timestampEncoder != null) {
            try {
                timestampEncoder.writeTimestamp(queryPool, queryCount + 1);
                if (hitchTrace != null) {
                    int index = queryCount / QUERIES_PER_SAMPLE;
                    hitchTrace.gpuFrameIds[index] = hitchTrace.frameId;
                    hitchTrace.gpuRenderStarts[index] = hitchTrace.renderStart;
                }
                queryCount += QUERIES_PER_SAMPLE;
            } catch (RuntimeException | LinkageError error) {
                disableQueries(error);
            } finally {
                timestampEncoder = null;
            }
        }
        if (hitchTrace != null && hitchTrace.active) hitchTrace.submitStart = System.nanoTime();
    }

    public static void afterPresent() {
        boolean tracing = hitchTrace != null && hitchTrace.active;
        if (!recordingFrame && !tracing) return;
        long now = System.nanoTime();
        if (tracing) hitchTrace.afterPresent(now);
        if (!recordingFrame) return;
        recordingFrame = false;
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
                if (SCALED_M1_BENCHMARK && M1Surface.scaleRequested() && scaledFrames == 0) {
                    LOGGER.warn("[M1 Benchmark] No half-resolution frames reached the requested {} mode. See the [M1 Scale] diagnostics.",
                        M1Surface.modeName());
                }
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
        LOGGER.info("{} Started mode={} size={}x{} renderer={} vsync={} fpsLimit={} cadence={} warmupSeconds={}",
            benchmarkTag, benchmarkMode, width, height, device.getDeviceInfo().driverInfo(), game.options.enableVsync().get(),
            game.getFramerateLimitTracker().getFramerateLimit(), SAMPLE_EVERY, WARMUP_SECONDS);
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
            long[] spans = new long[queryCount / QUERIES_PER_SAMPLE];
            int available = 0;
            int positive = 0;
            for (int i = 0; i < values.length; i += QUERIES_PER_SAMPLE) {
                if (values[i].isEmpty() || values[i + 1].isEmpty()) continue;
                ++available;
                long span = values[i + 1].getAsLong() - values[i].getAsLong();
                if (span > 0) spans[positive++] = span;
            }
            if (available < spans.length && now < queryDeadline) return;
            if (positive == QUERY_SAMPLES) {
                Arrays.sort(spans);
                LOGGER.info("{} mode={} vulkanRenderBlitGpuMs p50={} p95={} n={}", benchmarkTag, benchmarkMode,
                    milliseconds(percentile(spans, 50) * (double) timestampPeriod),
                    milliseconds(percentile(spans, 95) * (double) timestampPeriod), positive);
            } else {
                LOGGER.warn("{} mode={} Vulkan GPU timestamps incomplete or invalid positive={} available={} expected={}",
                    benchmarkTag, benchmarkMode, positive, available, QUERY_SAMPLES);
            }
            if (hitchTrace != null) {
                float nanosPerTick = timestampPeriod;
                hitchTrace.logging.execute(() -> hitchTrace.dumpGpu(values, nanosPerTick));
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

    private static final class HitchTrace {
        private static final int WARMUP = 0;
        private static final int MEASURED = 1;
        private static final int AFTER_BENCHMARK = 2;
        private static final int STANDALONE = 3;
        private static final String[] PHASES = {"warmup", "benchmark", "after-benchmark", "standalone"};
        private static final int[] LOG_LIMITS = {8, 32, 32, 32};
        private static final int GPU_LOG_LIMIT = 32;
        // Phase limits cap queued hitch records for the lifetime of the process.
        private final ExecutorService logging = Executors.newSingleThreadExecutor(task -> {
            Thread thread = new Thread(task, "Amethyst hitch trace");
            thread.setDaemon(true);
            return thread;
        });
        private final int[] emitted = new int[PHASES.length];
        private final long[] gpuFrameIds = new long[QUERY_SAMPLES];
        private final long[] gpuRenderStarts = new long[QUERY_SAMPLES];
        private long anchorNs;
        private long anchorMs;
        private long frameId;
        private long frameStart;
        private long lastReturn;
        private long acquireStart;
        private long acquireEnd;
        private long renderStart;
        private long renderEnd;
        private long blitStart;
        private long blitEnd;
        private long submitStart;
        private long submitEnd;
        private long presentStart;
        private boolean active;
        private boolean splitFailed;

        void beginFrame() {
            if (active) lastReturn = 0;
            active = false;
            frameStart = System.nanoTime();
            acquireStart = acquireEnd = renderStart = renderEnd = blitStart = blitEnd = 0;
            submitStart = submitEnd = presentStart = 0;
        }

        void beforeAcquire(Minecraft game) {
            if (game.level == null || game.isPaused() || !game.isWindowActive()) {
                lastReturn = 0;
                return;
            }
            if (frameId == 0) {
                long beforeClock = System.nanoTime();
                anchorMs = System.currentTimeMillis();
                long afterClock = System.nanoTime();
                anchorNs = beforeClock + (afterClock - beforeClock) / 2;
                logging.execute(() -> LOGGER.info("[M1 Hitch] Java clock anchor wallMs={} monoNs={}", anchorMs, anchorNs));
            }
            ++frameId;
            active = true;
            acquireStart = System.nanoTime();
        }

        void afterPresent(long now) {
            long interval = lastReturn == 0 ? 0 : now - lastReturn;
            long previousReturn = lastReturn;
            lastReturn = now;
            active = false;
            if ((interval < HITCH_NS && now - frameStart < HITCH_NS) || interval > PRESENT_GAP_NS) return;

            int phase = !REQUESTED ? STANDALONE : collecting
                ? (waitingForQueries || finished ? AFTER_BENCHMARK : MEASURED) : WARMUP;
            if (emitted[phase] >= LOG_LIMITS[phase]) return;
            ++emitted[phase];
            FrameHitch frame = new FrameHitch(M1Surface.isActive() ? M1Surface.modeName() : "off", PHASES[phase],
                frameId, phase == MEASURED ? frames + 1 : 0, wallMs(frameStart), wallMs(now), interval, frameStart,
                previousReturn, acquireStart, acquireEnd, renderStart, renderEnd, blitStart, blitEnd, submitStart,
                submitEnd, presentStart, now);
            logging.execute(frame::log);
        }

        private record FrameHitch(String mode, String phase, long frameId, int benchmarkFrame, long wallStartMs,
                                  long wallReturnMs, long interval, long frameStart, long previousReturn,
                                  long acquireStart, long acquireEnd, long renderStart, long renderEnd, long blitStart,
                                  long blitEnd, long submitStart, long submitEnd, long presentStart, long now) {
            void log() {
                LOGGER.info("[M1 Hitch] Java mode={} phase={} frame={} benchmarkFrame={} wallStartMs={} wallReturnMs={} "
                        + "intervalMs={} frameMs={} priorReturnToFrameMs={} beforeAcquireMs={} acquireMs={} beforeRenderMs={} "
                        + "renderMs={} renderToBlitMs={} blitMs={} blitToSubmitMs={} submitMs={} submitToPresentMs={} presentMs={}",
                    mode, phase, frameId, benchmarkFrame, wallStartMs, wallReturnMs,
                    milliseconds(interval), milliseconds(now - frameStart), elapsed(previousReturn, frameStart),
                    elapsed(frameStart, acquireStart), elapsed(acquireStart, acquireEnd), elapsed(acquireEnd, renderStart),
                    elapsed(renderStart, renderEnd), elapsed(renderEnd, blitStart), elapsed(blitStart, blitEnd),
                    elapsed(blitEnd, submitStart), elapsed(submitStart, submitEnd), elapsed(submitEnd, presentStart),
                    elapsed(presentStart, now));
            }
        }

        void dumpGpu(OptionalLong[] values, float nanosPerTick) {
            int outliers = 0;
            int splitCount = 0;
            int samples = values.length / QUERIES_PER_SAMPLE;
            long[] renderSpans = new long[samples];
            long[] transferSpans = new long[samples];
            for (int sample = 0; sample < samples; ++sample) {
                int index = sample * QUERIES_PER_SAMPLE;
                if (values[index].isEmpty() || values[index + 1].isEmpty()) continue;
                long start = values[index].getAsLong();
                long end = values[index + 1].getAsLong();
                long split = values[index + 2].orElse(start);
                boolean splitValid = split > start && split < end;
                if (splitValid) {
                    renderSpans[splitCount] = split - start;
                    transferSpans[splitCount++] = end - split;
                }
                double total = (end - start) * (double)nanosPerTick;
                if (total < GPU_OUTLIER_NS) continue;
                if (++outliers <= GPU_LOG_LIMIT) {
                    LOGGER.info("[M1 Hitch] Vulkan mode={} frame={} benchmarkFrame={} javaRenderWallMs={} "
                            + "totalGpuMs={} preBlitGpuMs={} blitToEndGpuMs={}",
                        benchmarkMode, gpuFrameIds[sample], sample * SAMPLE_EVERY + 1, wallMs(gpuRenderStarts[sample]),
                        milliseconds(total), splitValid ? milliseconds((split - start) * (double)nanosPerTick) : "n/a",
                        splitValid ? milliseconds((end - split) * (double)nanosPerTick) : "n/a");
                }
            }
            LOGGER.info("[M1 Hitch] Vulkan mode={} outliers={} logged={} splitSamples={}",
                benchmarkMode, outliers, Math.min(outliers, GPU_LOG_LIMIT), splitCount);
            if (splitCount != 0) {
                Arrays.sort(renderSpans, 0, splitCount);
                Arrays.sort(transferSpans, 0, splitCount);
                int p95 = (splitCount * 95 + 99) / 100 - 1;
                LOGGER.info("[M1 Hitch] Vulkan mode={} preBlitGpuP95Ms={} blitToEndGpuP95Ms={} n={}",
                    benchmarkMode, milliseconds(renderSpans[p95] * (double)nanosPerTick),
                    milliseconds(transferSpans[p95] * (double)nanosPerTick), splitCount);
            }
        }

        private long wallMs(long nanos) {
            return nanos == 0 ? 0 : anchorMs + (nanos - anchorNs) / 1_000_000;
        }

        private static String elapsed(long start, long end) {
            return start == 0 || end == 0 ? "n/a" : milliseconds(end - start);
        }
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
