#import "m1-present.h"

#import <CoreGraphics/CoreGraphics.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/QuartzCore.h>
#import <dispatch/dispatch.h>
#include "m0b-enhancement-library.inc"

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <shared_mutex>

@interface RAYM1DisplayDelegate : NSObject <CAMetalDisplayLinkDelegate>
@end

namespace {

constexpr size_t sampleCount = 120;
constexpr size_t maxPendingFrames = 2;
constexpr size_t workSlotCount = 2;
constexpr auto acquireBudget = std::chrono::milliseconds(17);
constexpr double hitchInterval = 0.025;
constexpr double presentationTolerance = 0.008;
constexpr size_t hitchTraceLimit = 192;
constexpr MTLPixelFormat drawableFormat = MTLPixelFormatBGRA8Unorm;
constexpr MTLPixelFormat spatialFormat = MTLPixelFormatRGBA8Unorm;
std::atomic<uint64_t> hitchTraceScene{0};

struct Extent {
    uint32_t inputWidth = 0;
    uint32_t inputHeight = 0;
    uint32_t outputWidth = 0;
    uint32_t outputHeight = 0;

    bool operator==(const Extent &other) const {
        return inputWidth == other.inputWidth && inputHeight == other.inputHeight &&
            outputWidth == other.outputWidth && outputHeight == other.outputHeight;
    }
};

// Written by the serial presentation callbacks. A dropped upscale has no present sample.
struct SpatialSample {
    double spatialMs = 0.0;
    double presentMs = 0.0;
};

struct Frame {
    id<MTLTexture> color;
    id<MTLResidencySet> residency;
    id<MTLSharedEvent> ready;
    id<MTLSharedEvent> release;
    uint64_t readyValue;
    uint64_t releaseValue;
    uint64_t id;
    uint64_t generation;
    Extent extent;
    uint32_t mode;
    double publishedAt;
    int spatialSlot = -1;
    std::shared_ptr<SpatialSample> sample;
};

struct WorkSlot {
    id<MTL4CommandBuffer> commands = nil;
    id<MTL4CommandAllocator> allocator = nil;
    id<MTLBuffer> viewport = nil;
    id<MTL4ArgumentTable> arguments = nil;
    id<MTLResidencySet> residency = nil;
    MTL4RenderPassDescriptor *pass = nil;
    uint64_t doneValue = 0;
    bool encoding = false;
};

struct QueueWork {
    id<MTL4CommandQueue> queue = nil;
    id<MTLSharedEvent> done = nil;
    uint64_t submitted = 0;
    std::array<WorkSlot, workSlotCount> slots;
};

struct SpatialSlot {
    bool pending = false;
    uint64_t presentValue = 0;
};

struct SpatialResources {
    id<MTL4FXSpatialScaler> scaler = nil;
    id<MTLResidencySet> residency = nil;
    MTLTextureUsage inputUsage = MTLTextureUsageUnknown;
    std::array<id<MTLTexture>, workSlotCount> colors{};
};

struct DisplayTiming {
    uint64_t scene = 0;
    uint64_t sequence = 0;
    double arrival = 0.0;
    double deadline = 0.0;
    double target = 0.0;
    double targetGap = 0.0;
};

struct FrameTiming {
    DisplayTiming display;
    uint64_t frame = 0;
    double published = 0.0;
    double prepared = 0.0;
    bool producerReady = false;
};

struct FrameFeedback {
    uint64_t sequence = 0;
    double gpuStart = 0.0;
    double gpuEnd = 0.0;
    double presented = 0.0;
    double interval = 0.0;
    bool gotGPU = false;
    bool gotPresent = false;
};

struct Statistics {
    uint64_t submitted = 0;
    uint64_t repeated = 0;
    uint64_t dropped = 0;
    uint64_t acquireTimeouts = 0;
    uint64_t queueBusy = 0;
    uint64_t noDrawable = 0;
    uint64_t noFrame = 0;
    uint64_t producerWaitSkipped = 0;
    uint64_t submittedWaitingForProducer = 0;
    uint64_t drawRejected = 0;
    uint64_t encodeLate = 0;
    uint64_t spatialSlotsBusy = 0;
    uint32_t lastDrawMode = 0;
    bool loggedSpatialFallback = false;
};

struct GpuSamples {
    std::array<double, sampleCount> ms{};
    size_t count = 0;
    uint32_t mode = 0;
};

struct CompletionStatistics {
    uint64_t presented = 0;
    uint64_t deadlineMisses = 0;
    double lastPresented = 0;
    std::array<double, sampleCount> displayMs{};
    size_t displayCount = 0;
    GpuSamples gpu;
    GpuSamples spatial;
    GpuSamples present;
};

struct CompletionState {
    std::mutex mutex;
    CompletionStatistics stats;
    uint64_t generation = 0;
    bool active = false;
    bool benchmark = false;
};

struct Presenter {
    std::mutex mutex;
    // Closure takes this gate exclusively. The two queues can submit independently.
    std::shared_mutex submissionGate;
    std::condition_variable displayTick;
    CAMetalLayer *hostLayer = nil;
    CAMetalDisplayLink *link = nil;
    RAYM1DisplayDelegate *delegate = nil;
    id<MTLDevice> device = nil;
    id<MTLRenderPipelineState> pipeline = nil;
    QueueWork present;
    QueueWork spatial;
    std::array<SpatialSlot, workSlotCount> scaled;
    std::shared_ptr<SpatialResources> spatialResources;
    bool spatialEncoding = false;
    Extent spatialExtent;
    uint64_t preparation = 0;
    bool spatialPrepared = false;
    std::deque<Frame> pending;
    Statistics stats;
    CompletionState completion;
    std::atomic<uint64_t> lockMisses{0};
    std::atomic<uint64_t> benchmarkEpoch{0};
    uint64_t generation = 0;
    uint64_t lastSelected = 0;
    bool active = false;
    bool claimed = false;
    bool failed = false;
    bool token = false;
    bool traceHitches = false;
    bool traceArmed = false;
};

Presenter &presenter() {
    // The process owns Metal completion callbacks even if the scene closes with work in flight.
    static Presenter *state = new Presenter;
    return *state;
}

const char *modeName(uint32_t mode) {
    switch (mode) {
        case RAYM1PresentCopy: return "copy";
        case RAYM1PresentBilinear: return "bilinear";
        case RAYM1PresentSpatial: return "spatial";
        default: return "unknown";
    }
}

bool idle(const Presenter &state) {
    for (const QueueWork *work : {&state.present, &state.spatial}) {
        if (work->done && work->done.signaledValue < work->submitted) return false;
        for (const WorkSlot &slot : work->slots) {
            if (slot.encoding) return false;
        }
    }
    return std::none_of(state.scaled.begin(), state.scaled.end(), [](const SpatialSlot &slot) { return slot.pending; });
}

// Private outputs are reusable after their queue tails. Raw Vulkan frames still need a drop notification.
void discard(Presenter &state, const Frame &frame, std::deque<uint64_t> &drops, bool countDrop = true) {
    if (frame.spatialSlot >= 0) state.scaled[frame.spatialSlot].pending = false;
    else drops.push_back(frame.id);
    if (countDrop) ++state.stats.dropped;
}

void discardPending(Presenter &state, std::deque<uint64_t> &drops) {
    for (const Frame &frame : state.pending) discard(state, frame, drops);
    state.pending.clear();
}

void dropSourceFrames(const std::deque<uint64_t> &drops) {
    for (uint64_t id : drops) RAYM1PresentDropFrame(id);
}

bool prepareQueue(QueueWork &work, id<MTLDevice> device, bool composites, NSError **error) {
    work.queue = [device newMTL4CommandQueue];
    work.done = [device newSharedEvent];
    if (!work.queue || !work.done) return false;
    MTL4ArgumentTableDescriptor *arguments = [MTL4ArgumentTableDescriptor new];
    arguments.maxBufferBindCount = 1;
    arguments.maxTextureBindCount = 1;
    MTLResidencySetDescriptor *residency = [MTLResidencySetDescriptor new];
    residency.initialCapacity = 1;
    for (WorkSlot &slot : work.slots) {
        slot.commands = [device newCommandBuffer];
        slot.allocator = [device newCommandAllocator];
        if (!slot.commands || !slot.allocator) return false;
        if (!composites) continue;
        slot.viewport = [device newBufferWithLength:2 * sizeof(float) options:MTLResourceStorageModeShared];
        slot.arguments = [device newArgumentTableWithDescriptor:arguments error:error];
        slot.residency = [device newResidencySetWithDescriptor:residency error:error];
        slot.pass = [MTL4RenderPassDescriptor new];
        if (!slot.viewport || !slot.arguments || !slot.residency || !slot.pass) return false;
        [slot.residency addAllocation:slot.viewport];
        [slot.residency commit];
        [slot.arguments setAddress:slot.viewport.gpuAddress atIndex:0];
        slot.pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        slot.pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    }
    return true;
}

dispatch_queue_t presentationCallbacks() {
    static dispatch_queue_t queue = dispatch_queue_create("dev.raylauncher.m1.presented", DISPATCH_QUEUE_SERIAL);
    return queue;
}

// These counters and feedback records are used only on presentationCallbacks().
size_t hitchTraceLines = 0;
std::array<FrameFeedback, sampleCount> hitchFeedback;
uint64_t lastTraceScene = 0;
double lastTracePresent = 0.0;

bool reserveTraceLine() {
    if (hitchTraceLines >= hitchTraceLimit) return false;
    ++hitchTraceLines;
    return true;
}

void traceDisplayOutcome(DisplayTiming timing, const char *outcome) {
    if (!timing.scene) return;
    dispatch_async(presentationCallbacks(), ^{
        if (!reserveTraceLine()) return;
        fprintf(stderr, "[M1 Hitch] display=%s scene=%llu callback=%llu arrival=%.6f deadline=%.6f "
            "target=%.6f targetGapMs=%.3f\n", outcome, (unsigned long long)timing.scene,
            (unsigned long long)timing.sequence, timing.arrival, timing.deadline, timing.target,
            timing.targetGap * 1000.0);
    });
}

DisplayTiming displayTiming(CAMetalDisplayLinkUpdate *update) {
    // The display link calls its delegate on the UIKit main run loop.
    static uint64_t sequence = 0;
    static uint64_t previousScene = 0;
    static double previousTarget = 0.0;
    const uint64_t scene = hitchTraceScene.load(std::memory_order_relaxed);
    if (!scene) return {};
    const double target = update.targetPresentationTimestamp;
    const double gap = previousScene == scene && previousTarget > 0.0 ? target - previousTarget : 0.0;
    previousScene = scene;
    previousTarget = target;
    return {scene, ++sequence, CACurrentMediaTime(), update.targetTimestamp, target, gap};
}

FrameFeedback &frameFeedback(const FrameTiming &timing) {
    FrameFeedback &feedback = hitchFeedback[timing.display.sequence % hitchFeedback.size()];
    if (feedback.sequence != timing.display.sequence) {
        feedback = {};
        feedback.sequence = timing.display.sequence;
    }
    return feedback;
}

void traceFrame(const FrameTiming &timing, const FrameFeedback &feedback) {
    if (!feedback.gotGPU || !feedback.gotPresent) return;
    const DisplayTiming &display = timing.display;
    const double late = feedback.presented > 0.0 && display.target > 0.0 ? feedback.presented - display.target : 0.0;
    if (feedback.presented > 0.0 && late < presentationTolerance &&
            feedback.interval < hitchInterval && display.targetGap < hitchInterval) return;
    if (!reserveTraceLine()) return;
    fprintf(stderr, "[M1 Hitch] presented scene=%llu callback=%llu frame=%llu arrival=%.6f deadline=%.6f target=%.6f "
        "targetGapMs=%.3f published=%.6f prepared=%.6f producerReadyAtPrepare=%s gpuStart=%.6f gpuEnd=%.6f "
        "actual=%.6f intervalMs=%.3f lateMs=%.3f\n",
        (unsigned long long)display.scene, (unsigned long long)display.sequence, (unsigned long long)timing.frame,
        display.arrival, display.deadline, display.target, display.targetGap * 1000.0, timing.published,
        timing.prepared, timing.producerReady ? "yes" : "no", feedback.gpuStart, feedback.gpuEnd,
        feedback.presented, feedback.interval * 1000.0, late * 1000.0);
}

void tracePresented(const FrameTiming &timing, double presented) {
    if (timing.display.scene != hitchTraceScene.load(std::memory_order_relaxed)) return;
    FrameFeedback &feedback = frameFeedback(timing);
    if (lastTraceScene != timing.display.scene) {
        lastTraceScene = timing.display.scene;
        lastTracePresent = 0.0;
    }
    feedback.gotPresent = true;
    feedback.presented = std::isfinite(presented) ? presented : 0.0;
    if (feedback.presented > lastTracePresent) {
        if (lastTracePresent > 0.0) feedback.interval = feedback.presented - lastTracePresent;
        lastTracePresent = feedback.presented;
    }
    traceFrame(timing, feedback);
}

void updatePausedOnMain() {
    Presenter &state = presenter();
    std::lock_guard lock(state.mutex);
    state.link.paused = !state.active || state.failed || !state.claimed;
}

void updatePaused() {
    if (NSThread.isMainThread) updatePausedOnMain();
    else dispatch_async(dispatch_get_main_queue(), ^{ updatePausedOnMain(); });
}

void reportFailure(const char *reason) {
    Presenter &state = presenter();
    std::deque<uint64_t> dropped;
    {
        std::unique_lock gate(state.submissionGate);
        std::lock_guard lock(state.mutex);
        if (state.failed) return;
        state.failed = true;
        state.token = false;
        discardPending(state, dropped);
    }
    state.displayTick.notify_all();
    fprintf(stderr, "[M1 Present] %s\n", reason);
    dropSourceFrames(dropped);
    updatePaused();
    RAYM1PresentFailed();
}

id<MTLRenderPipelineState> makePresentationPipeline(id<MTLDevice> device, NSError **error) {
    id<MTL4Compiler> compiler = [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:error];
    if (!compiler) return nil;
    dispatch_data_t binary = dispatch_data_create(m0b_enhancement_metallib, m0b_enhancement_metallib_len,
        dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    id<MTLLibrary> library = [device newLibraryWithData:binary error:error];
    if (!library) return nil;

    MTL4LibraryFunctionDescriptor *vertex = [MTL4LibraryFunctionDescriptor new];
    vertex.library = library;
    vertex.name = @"rayM1PresentVertex";
    MTL4LibraryFunctionDescriptor *fragment = [MTL4LibraryFunctionDescriptor new];
    fragment.library = library;
    fragment.name = @"rayM1PresentFragment";

    MTL4RenderPipelineDescriptor *descriptor = [MTL4RenderPipelineDescriptor new];
    descriptor.label = @"RAYLauncher Metal presenter";
    descriptor.vertexFunctionDescriptor = vertex;
    descriptor.fragmentFunctionDescriptor = fragment;
    descriptor.colorAttachments[0].pixelFormat = drawableFormat;
    descriptor.rasterizationEnabled = YES;
    return [compiler newRenderPipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:error];
}

void installDisplayLink(CAMetalLayer *layer, id<MTLDevice> device) {
    Presenter &state = presenter();
    std::lock_guard lock(state.mutex);
    if (state.hostLayer != layer || state.device != device || state.failed || !state.claimed) return;

    layer.device = device;
    layer.pixelFormat = drawableFormat;
    layer.framebufferOnly = YES;
    layer.presentsWithTransaction = NO;
    CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (colorSpace) {
        layer.colorspace = colorSpace;
        CGColorSpaceRelease(colorSpace);
    }
    state.delegate = [RAYM1DisplayDelegate new];
    state.link = [[CAMetalDisplayLink alloc] initWithMetalLayer:layer];
    state.link.delegate = state.delegate;
    state.link.preferredFrameLatency = 1.0f;
    state.link.preferredFrameRateRange = CAFrameRateRangeMake(60, 60, 60);
    state.link.paused = !state.active;
    [state.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

id<MTL4FXSpatialScaler> makeSpatial(id<MTLDevice> device, id<MTL4Compiler> compiler, Extent extent) {
    MTLFXSpatialScalerDescriptor *descriptor = [MTLFXSpatialScalerDescriptor new];
    descriptor.inputWidth = extent.inputWidth;
    descriptor.inputHeight = extent.inputHeight;
    descriptor.outputWidth = extent.outputWidth;
    descriptor.outputHeight = extent.outputHeight;
    descriptor.colorTextureFormat = spatialFormat;
    descriptor.outputTextureFormat = spatialFormat;
    descriptor.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
    return [descriptor newSpatialScalerWithDevice:device compiler:compiler];
}

void prepareSpatial(id<MTLDevice> device, Extent extent, uint64_t preparation) {
    NSError *error = nil;
    id<MTL4Compiler> compiler = [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
    Extent scalerExtent = extent;
    id<MTL4FXSpatialScaler> scaler = compiler ? makeSpatial(device, compiler, extent) : nil;
    if (compiler && !scaler &&
            (extent.outputWidth != extent.inputWidth * 2 || extent.outputHeight != extent.inputHeight * 2)) {
        scalerExtent.outputWidth = extent.inputWidth * 2;
        scalerExtent.outputHeight = extent.inputHeight * 2;
        scaler = makeSpatial(device, compiler, scalerExtent);
    }
    std::shared_ptr<SpatialResources> resources;
    if (scaler) {
        MTLTextureDescriptor *textureDescriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:spatialFormat
            width:scalerExtent.outputWidth height:scalerExtent.outputHeight mipmapped:NO];
        textureDescriptor.usage = scaler.outputTextureUsage | MTLTextureUsageShaderRead;
        textureDescriptor.storageMode = MTLStorageModePrivate;
        scaler.inputContentWidth = extent.inputWidth;
        scaler.inputContentHeight = extent.inputHeight;
        resources = std::make_shared<SpatialResources>();
        resources->scaler = scaler;
        resources->inputUsage = scaler.colorTextureUsage;
        MTLResidencySetDescriptor *descriptor = [MTLResidencySetDescriptor new];
        descriptor.initialCapacity = workSlotCount;
        resources->residency = [device newResidencySetWithDescriptor:descriptor error:&error];
        for (id<MTLTexture> __strong &texture : resources->colors) {
            texture = [device newTextureWithDescriptor:textureDescriptor];
            texture.label = @"RAYLauncher MetalFX spatial output";
            if (texture) [resources->residency addAllocation:texture];
        }
        if (!resources->residency ||
            std::any_of(resources->colors.begin(), resources->colors.end(), [](id<MTLTexture> texture) { return !texture; })) {
            resources.reset();
        } else {
            [resources->residency commit];
        }
    }

    const bool available = bool(resources);
    Presenter &state = presenter();
    {
        std::lock_guard lock(state.mutex);
        if (state.device != device || state.preparation != preparation) return;
        state.spatialResources = std::move(resources);
        state.spatialPrepared = true;
    }
    fprintf(stderr, "[M1 Present] MetalFX spatial %s input=%ux%u output=%ux%u viewport=%ux%u\n",
        available ? "ready" : "unavailable, using Metal bilinear", extent.inputWidth, extent.inputHeight,
        available ? scalerExtent.outputWidth : 0, available ? scalerExtent.outputHeight : 0,
        extent.outputWidth, extent.outputHeight);
}

double p95(std::array<double, sampleCount> &samples) {
    constexpr size_t index = (sampleCount * 95 + 99) / 100 - 1;
    std::nth_element(samples.begin(), samples.begin() + index, samples.end());
    return samples[index];
}

void recordPresented(uint64_t frameID, uint64_t generation, double timestamp, double expected) {
    Presenter &state = presenter();
    bool first = false;
    bool report = false;
    uint64_t presented = 0;
    uint64_t deadlineMisses = 0;
    std::array<double, sampleCount> samples;
    {
        // Completion callbacks accumulate samples independently of the display and render threads.
        std::lock_guard lock(state.completion.mutex);
        if (generation != state.completion.generation || !state.completion.active) return;

        CompletionStatistics &stats = state.completion.stats;
        if (!std::isfinite(timestamp) || timestamp <= 0.0) {
            ++stats.deadlineMisses;
            return;
        }
        first = ++stats.presented == 1;
        if (expected > 0.0 && timestamp - expected > presentationTolerance) ++stats.deadlineMisses;
        if (state.completion.benchmark && stats.lastPresented > 0.0 && timestamp > stats.lastPresented) {
            stats.displayMs[stats.displayCount++] = (timestamp - stats.lastPresented) * 1000.0;
            if (stats.displayCount == sampleCount) {
                samples = stats.displayMs;
                presented = stats.presented;
                deadlineMisses = stats.deadlineMisses;
                stats.displayCount = 0;
                report = true;
            }
        }
        stats.lastPresented = std::max(stats.lastPresented, timestamp);
    }
    if (first) {
        fprintf(stderr, "[M1 Present] Drawable presented frame=%llu time=%.6f target=%.6f\n",
            (unsigned long long)frameID, timestamp, expected);
    }
    if (!report) return;

    Statistics stats;
    uint64_t lockMisses;
    {
        std::lock_guard lock(state.mutex);
        if (generation != state.generation || !state.active) return;
        stats = state.stats;
        lockMisses = state.lockMisses.load(std::memory_order_relaxed);
    }
    fprintf(stderr, "[M1 Present] Display interval P95=%.3f ms n=%zu submitted=%llu presented=%llu "
        "repeated=%llu deadline-miss=%llu dropped=%llu acquire-timeout=%llu\n",
        p95(samples), sampleCount, (unsigned long long)stats.submitted,
        (unsigned long long)presented, (unsigned long long)stats.repeated,
        (unsigned long long)(deadlineMisses + stats.encodeLate), (unsigned long long)stats.dropped,
        (unsigned long long)stats.acquireTimeouts);
    fprintf(stderr, "[M1 Present] Scene totals queue-busy=%llu no-drawable=%llu no-frame=%llu "
        "producer-wait-skipped=%llu submitted-waiting-for-producer=%llu draw-rejected=%llu encode-late=%llu lock-miss=%llu "
        "spatial-slots-busy=%llu\n",
        (unsigned long long)stats.queueBusy, (unsigned long long)stats.noDrawable,
        (unsigned long long)stats.noFrame, (unsigned long long)stats.producerWaitSkipped,
        (unsigned long long)stats.submittedWaitingForProducer, (unsigned long long)stats.drawRejected,
        (unsigned long long)stats.encodeLate, (unsigned long long)lockMisses, (unsigned long long)stats.spatialSlotsBusy);
}

bool addGpuSample(GpuSamples &series, uint32_t mode, double ms, std::array<double, sampleCount> &result) {
    if (series.mode != mode) {
        series.mode = mode;
        series.count = 0;
    }
    series.ms[series.count++] = ms;
    if (series.count != sampleCount) return false;
    result = series.ms;
    series.count = 0;
    return true;
}

void recordGPU(const Frame &frame, uint64_t epoch, bool spatialStage, double ms, NSError *error) {
    if (error) {
        reportFailure(error.localizedDescription.UTF8String ?: "Metal presentation failed");
        return;
    }
    if (!epoch || !std::isfinite(ms) || ms <= 0.0) return;

    Presenter &state = presenter();
    std::array<double, sampleCount> stageSamples;
    std::array<double, sampleCount> totalSamples;
    bool stageReady = false;
    bool totalReady = false;
    {
        std::lock_guard lock(state.completion.mutex);
        if (frame.generation != state.completion.generation || !state.completion.active ||
            !state.completion.benchmark || epoch != state.benchmarkEpoch.load(std::memory_order_relaxed)) return;

        CompletionStatistics &stats = state.completion.stats;
        GpuSamples &series = spatialStage ? stats.spatial : stats.present;
        stageReady = addGpuSample(series, frame.mode, ms, stageSamples);
        if (frame.sample) {
            (spatialStage ? frame.sample->spatialMs : frame.sample->presentMs) = ms;
            if (frame.sample->spatialMs > 0.0 && frame.sample->presentMs > 0.0) {
                totalReady = addGpuSample(stats.gpu, frame.mode, frame.sample->spatialMs + frame.sample->presentMs,
                                          totalSamples);
            }
        } else if (frame.mode != RAYM1PresentSpatial) {
            totalReady = addGpuSample(stats.gpu, frame.mode, ms, totalSamples);
        }
    }
    if (stageReady) {
        fprintf(stderr, "[M1 Present] Metal GPU stage=%s P95=%.3f ms n=%zu mode=%s\n",
            spatialStage ? "spatial" : "present", p95(stageSamples), sampleCount, modeName(frame.mode));
    }
    if (totalReady) {
        fprintf(stderr, "[M1 Present] Metal GPU P95=%.3f ms n=%zu mode=%s\n",
            p95(totalSamples), sampleCount, modeName(frame.mode));
    }
}

void beginWork(WorkSlot &slot) {
    // The queue tail for this slot has signaled, including any GPU use of its argument table.
    [slot.allocator reset];
    [slot.commands beginCommandBufferWithAllocator:slot.allocator];
}

void enqueueFrame(Presenter &state, Frame frame, std::deque<uint64_t> &drops) {
    if (state.pending.size() == maxPendingFrames) {
        discard(state, state.pending.front(), drops);
        state.pending.pop_front();
    }
    state.pending.push_back(std::move(frame));
}

bool enqueueSpatial(Presenter &state, Frame frame, int index, std::shared_ptr<SpatialResources> resources) {
    QueueWork &work = state.spatial;
    WorkSlot &slot = work.slots[index];
    id<MTLTexture> output = resources->colors[index];
    id<MTL4FXSpatialScaler> scaler = resources->scaler;
    const uint64_t epoch = state.benchmarkEpoch.load(std::memory_order_relaxed);
    if (epoch) frame.sample = std::make_shared<SpatialSample>();
    beginWork(slot);
    [slot.commands useResidencySet:frame.residency];
    [slot.commands useResidencySet:resources->residency];
    scaler.colorTexture = frame.color;
    scaler.outputTexture = output;
    [scaler encodeToCommandBuffer:slot.commands];
    scaler.colorTexture = nil;
    scaler.outputTexture = nil;
    [slot.commands endCommandBuffer];

    MTL4CommitOptions *options = [MTL4CommitOptions new];
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
        NSError *error = feedback.error;
        const double ms = (feedback.GPUEndTime - feedback.GPUStartTime) * 1000.0;
        dispatch_async(presentationCallbacks(), ^{
            (void)resources;
            recordGPU(frame, epoch, true, ms, error);
        });
    }];

    std::deque<uint64_t> dropped;
    {
        std::shared_lock gate(state.submissionGate);
        uint64_t previous;
        {
            std::lock_guard lock(state.mutex);
            if (!state.active || state.failed || !state.claimed || state.generation != frame.generation ||
                state.spatialResources != resources || frame.id <= state.lastSelected ||
                (!state.pending.empty() && frame.id <= state.pending.back().id)) {
                slot.encoding = false;
                state.spatialEncoding = false;
                return false;
            }
            previous = work.submitted;
        }

        const uint64_t value = previous + 1;
        const id<MTL4CommandBuffer> batch[] = {slot.commands};
        [work.queue waitForEvent:frame.ready value:frame.readyValue];
        // The scaler's internal resources can be reused only after its preceding encode has executed.
        if (previous) [work.queue waitForEvent:work.done value:previous];
        [work.queue commit:batch count:1 options:options];
        [work.queue signalEvent:frame.release value:frame.releaseValue];
        [work.queue signalEvent:work.done value:value];

        frame.color = output;
        frame.residency = resources->residency;
        frame.ready = work.done;
        frame.readyValue = value;
        frame.release = nil;
        frame.releaseValue = 0;
        frame.spatialSlot = index;
        {
            std::lock_guard lock(state.mutex);
            work.submitted = slot.doneValue = value;
            slot.encoding = false;
            state.spatialEncoding = false;
            // A newer raw fallback could have arrived while this command buffer was enqueued.
            if (frame.id > state.lastSelected && (state.pending.empty() || frame.id > state.pending.back().id)) {
                state.scaled[index].pending = true;
                enqueueFrame(state, std::move(frame), dropped);
            } else {
                ++state.stats.dropped;
            }
        }
    }
    dropSourceFrames(dropped);
    return true;
}

enum class DrawResult { Submitted, EncodeLate, Rejected, Inactive };

DrawResult draw(Presenter &state, const Frame &frame, WorkSlot &slot, CAMetalDisplayLinkUpdate *update,
                const DisplayTiming &display, bool waitingForProducer) {
    id<CAMetalDrawable> drawable = update.drawable;
    id<MTLTexture> destination = drawable.texture;
    id<MTLResidencySet> drawableResidency = drawable.layer.residencySet;
    if (!destination || destination.pixelFormat != drawableFormat || !drawableResidency ||
        destination.width != frame.extent.outputWidth ||
        destination.height != frame.extent.outputHeight) return DrawResult::Rejected;

    id<MTLTexture> source = frame.color;
    const double relativeAspect = (double)destination.width * source.height /
        ((double)destination.height * source.width);
    const float visibleFraction[] = { (float)std::min(relativeAspect, 1.0), (float)std::min(1.0 / relativeAspect, 1.0) };
    std::memcpy(slot.viewport.contents, visibleFraction, sizeof(visibleFraction));
    [slot.arguments setTexture:source.gpuResourceID atIndex:0];
    beginWork(slot);
    [slot.commands useResidencySet:slot.residency];
    [slot.commands useResidencySet:frame.residency];
    [slot.commands useResidencySet:drawableResidency];
    slot.pass.colorAttachments[0].texture = destination;
    id<MTL4RenderCommandEncoder> encoder = [slot.commands renderCommandEncoderWithDescriptor:slot.pass];
    if (!encoder) {
        slot.pass.colorAttachments[0].texture = nil;
        [slot.commands endCommandBuffer];
        return DrawResult::Rejected;
    }
    const MTLViewport viewport = {0.0, 0.0, (double)destination.width, (double)destination.height, 0.0, 1.0};
    [encoder setViewport:viewport];
    [encoder setRenderPipelineState:state.pipeline];
    [encoder setArgumentTable:slot.arguments atStages:MTLRenderStageFragment];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    slot.pass.colorAttachments[0].texture = nil;
    [slot.commands endCommandBuffer];

    const uint64_t frameID = frame.id;
    const uint64_t generation = frame.generation;
    const uint64_t epoch = state.benchmarkEpoch.load(std::memory_order_relaxed);
    const double targetPresentation = update.targetPresentationTimestamp;
    const FrameTiming timing{display, frameID, frame.publishedAt, display.scene ? CACurrentMediaTime() : 0.0,
        display.scene && frame.ready.signaledValue >= frame.readyValue};
    const Frame retainedFrame = frame;
    MTL4CommitOptions *options = [MTL4CommitOptions new];
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
        NSError *error = feedback.error;
        const double gpuStart = feedback.GPUStartTime;
        const double gpuEnd = feedback.GPUEndTime;
        dispatch_async(presentationCallbacks(), ^{
            (void)drawable;
            (void)drawableResidency;
            if (timing.display.scene && timing.display.scene == hitchTraceScene.load(std::memory_order_relaxed)) {
                FrameFeedback &sample = frameFeedback(timing);
                sample.gotGPU = true;
                sample.gpuStart = gpuStart;
                sample.gpuEnd = gpuEnd;
                traceFrame(timing, sample);
            }
            recordGPU(retainedFrame, epoch, false, (gpuEnd - gpuStart) * 1000.0, error);
        });
    }];

    bool modeChanged;
    {
        std::shared_lock gate(state.submissionGate);
        QueueWork &work = state.present;
        uint64_t value;
        {
            std::lock_guard lock(state.mutex);
            if (state.link == nil || !state.active || state.failed || frame.generation != state.generation) {
                return DrawResult::Inactive;
            }
            if (update.targetTimestamp > 0.0 && CACurrentMediaTime() >= update.targetTimestamp) {
                return DrawResult::EncodeLate;
            }
            value = work.submitted + 1;
        }

        [drawable addPresentedHandler:^(id<MTLDrawable> presented) {
            const double time = presented.presentedTime;
            dispatch_async(presentationCallbacks(), ^{
                if (timing.display.scene) tracePresented(timing, time);
                recordPresented(frameID, generation, time, targetPresentation);
            });
        }];
        const id<MTL4CommandBuffer> batch[] = {slot.commands};
        [work.queue waitForEvent:frame.ready value:frame.readyValue];
        [work.queue waitForDrawable:drawable];
        [work.queue commit:batch count:1 options:options];
        [work.queue signalDrawable:drawable];
        if (frame.release) [work.queue signalEvent:frame.release value:frame.releaseValue];
        [work.queue signalEvent:work.done value:value];
        [drawable present];

        {
            std::lock_guard lock(state.mutex);
            work.submitted = slot.doneValue = value;
            slot.encoding = false;
            if (frame.spatialSlot >= 0) state.scaled[frame.spatialSlot] = {false, value};
            ++state.stats.submitted;
            if (waitingForProducer) ++state.stats.submittedWaitingForProducer;
            modeChanged = state.stats.lastDrawMode != frame.mode;
            state.stats.lastDrawMode = frame.mode;
        }
    }
    if (modeChanged) {
        fprintf(stderr, "[M1 Present] Drawable submitted mode=%s input=%ux%u output=%ux%u drawable=%lux%lu frame=%llu\n",
            modeName(frame.mode), frame.extent.inputWidth, frame.extent.inputHeight, frame.extent.outputWidth,
            frame.extent.outputHeight, (unsigned long)destination.width, (unsigned long)destination.height,
            (unsigned long long)frame.id);
    }
    return DrawResult::Submitted;
}

void display(CAMetalDisplayLink *link, CAMetalDisplayLinkUpdate *update) {
    Presenter &state = presenter();
    const DisplayTiming timing = displayTiming(update);
    std::deque<uint64_t> dropped;
    Frame frame{};
    WorkSlot *slot = nullptr;
    bool waitingForProducer = false;
    const char *outcome = nullptr;
    {
        std::unique_lock lock(state.mutex, std::try_to_lock);
        if (!lock.owns_lock()) {
            state.lockMisses.fetch_add(1, std::memory_order_relaxed);
            traceDisplayOutcome(timing, "lock-miss");
            return;
        }
        if (link != state.link || !state.active || state.failed) return;
        state.token = true;
        if (!update.drawable) {
            ++state.stats.noDrawable;
            outcome = "no-drawable";
        } else if (state.pending.empty()) {
            ++state.stats.noFrame;
            outcome = "no-vulkan-frame";
        } else {
            QueueWork &work = state.present;
            const uint64_t completed = work.done.signaledValue;
            const auto available = std::find_if(work.slots.begin(), work.slots.end(), [&](const WorkSlot &candidate) {
                return !candidate.encoding && candidate.doneValue <= completed;
            });
            const auto selected = std::find_if(state.pending.rbegin(), state.pending.rend(), [](const Frame &candidate) {
                return candidate.ready.signaledValue >= candidate.readyValue;
            });
            waitingForProducer = selected == state.pending.rend();
            if (available == work.slots.end()) {
                ++state.stats.queueBusy;
                outcome = "metal-queue-busy";
            } else if (waitingForProducer && completed < work.submitted) {
                ++state.stats.producerWaitSkipped;
                outcome = "producer-wait-skipped";
            } else {
                slot = &*available;
                slot->encoding = true;
                frame = waitingForProducer ? state.pending.front() : *selected;
                while (state.pending.front().id != frame.id) {
                    discard(state, state.pending.front(), dropped);
                    state.pending.pop_front();
                }
                state.pending.pop_front();
                state.lastSelected = frame.id;
            }
        }
        if (outcome) ++state.stats.repeated;
    }
    state.displayTick.notify_all();
    if (outcome) traceDisplayOutcome(timing, outcome);

    const DrawResult result = slot ? draw(state, frame, *slot, update, timing, waitingForProducer) : DrawResult::Inactive;
    if (slot && result != DrawResult::Submitted) {
        const char *drawOutcome = nullptr;
        {
            std::lock_guard lock(state.mutex);
            slot->encoding = false;
            const bool currentScene = state.active && !state.failed &&
                frame.generation == state.generation && link == state.link;
            if (currentScene && result != DrawResult::Inactive) {
                if (result == DrawResult::EncodeLate) {
                    ++state.stats.encodeLate;
                    drawOutcome = "encode-late";
                } else {
                    ++state.stats.drawRejected;
                    drawOutcome = "draw-rejected";
                }
                ++state.stats.repeated;
            }
            discard(state, frame, dropped, currentScene && result == DrawResult::Rejected);
        }
        if (drawOutcome) traceDisplayOutcome(timing, drawOutcome);
    }
    dropSourceFrames(dropped);
}

} // namespace

@implementation RAYM1DisplayDelegate
- (void)metalDisplayLink:(CAMetalDisplayLink *)link needsUpdate:(CAMetalDisplayLinkUpdate *)update {
    display(link, update);
}
@end

void RAYM1PresentSetLayer(CAMetalLayer *layer) {
    Presenter &state = presenter();
    std::deque<uint64_t> dropped;
    {
        std::unique_lock gate(state.submissionGate);
        std::lock_guard lock(state.mutex);
        if (state.hostLayer == layer) return;
        [state.link invalidate];
        state.link = nil;
        state.delegate = nil;
        state.hostLayer = layer;
        state.active = false;
        state.claimed = false;
        {
            std::lock_guard completionLock(state.completion.mutex);
            state.completion.active = false;
        }
        discardPending(state, dropped);
        state.token = false;
    }
    state.displayTick.notify_all();
    dropSourceFrames(dropped);
}

bool RAYM1PresentClaim(id<MTLDevice> device) {
    if (![device supportsFamily:MTLGPUFamilyMetal4]) return false;
    Presenter &state = presenter();
    {
        std::lock_guard lock(state.mutex);
        if (!state.hostLayer || state.failed) return false;
        if (state.claimed) return state.device == device;
        if (!idle(state)) return false;
    }

    NSError *error = nil;
    id<MTLRenderPipelineState> pipeline = makePresentationPipeline(device, &error);
    QueueWork present;
    QueueWork spatial;
    if (!pipeline || !prepareQueue(present, device, true, &error) || !prepareQueue(spatial, device, false, &error)) {
        fprintf(stderr, "[M1 Present] Presenter preparation failed: %s\n",
            error.localizedDescription.UTF8String ?: "allocation failed");
        return false;
    }

    CAMetalLayer *layer = nil;
    {
        std::lock_guard lock(state.mutex);
        if (!state.hostLayer || state.failed || !idle(state)) return false;
        if (state.claimed) return state.device == device;
        layer = state.hostLayer;
        state.device = device;
        state.pipeline = pipeline;
        state.present = std::move(present);
        state.spatial = std::move(spatial);
        state.scaled = {};
        state.spatialResources.reset();
        state.spatialExtent = {};
        state.spatialPrepared = false;
        ++state.preparation;
        state.claimed = true;
    }
    if (NSThread.isMainThread) installDisplayLink(layer, device);
    else dispatch_async(dispatch_get_main_queue(), ^{ installDisplayLink(layer, device); });
    fprintf(stderr, "[M1 Present] Claimed the game layer for Metal 4\n");
    return true;
}

bool RAYM1PresentIsReady(id<MTLDevice> device) {
    Presenter &state = presenter();
    std::lock_guard lock(state.mutex);
    return state.claimed && device && state.device == device && !state.failed;
}

bool RAYM1PresentCanScale(uint32_t inputWidth, uint32_t inputHeight,
    uint32_t outputWidth, uint32_t outputHeight, uint32_t mode) {
    if (!inputWidth || !inputHeight || inputWidth > outputWidth || inputHeight > outputHeight) return false;
    Presenter &state = presenter();
    std::lock_guard lock(state.mutex);
    if (!state.claimed || !state.active || state.failed) return false;
    if (mode == RAYM1PresentCopy) return inputWidth == outputWidth && inputHeight == outputHeight;
    if (mode == RAYM1PresentBilinear) return true;
    if (mode != RAYM1PresentSpatial) return false;
    if (![MTLFXSpatialScalerDescriptor supportsMetal4FX:state.device]) return true;

    const Extent extent{inputWidth, inputHeight, outputWidth, outputHeight};
    if (state.spatialExtent == extent) return state.spatialPrepared;
    state.spatialExtent = extent;
    state.spatialResources.reset();
    state.spatialPrepared = false;
    id<MTLDevice> device = state.device;
    const uint64_t preparation = ++state.preparation;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ prepareSpatial(device, extent, preparation); });
    return false;
}

bool RAYM1PresentPublish(id<MTLTexture> color, id<MTLResidencySet> residency, id<MTLSharedEvent> ready, uint64_t readyValue,
    id<MTLSharedEvent> release, uint64_t releaseValue, uint64_t frameID, uint64_t generation,
    uint32_t outputWidth, uint32_t outputHeight, uint32_t mode) {
    if (!color || !residency || !ready || !readyValue || !release || !releaseValue || !frameID || !outputWidth || !outputHeight ||
            !(color.usage & MTLTextureUsageShaderRead) || color.sampleCount != 1 || color.storageMode == MTLStorageModeMemoryless ||
            mode < RAYM1PresentCopy || mode > RAYM1PresentSpatial) {
        return false;
    }
    Presenter &state = presenter();
    std::deque<uint64_t> dropped;
    std::shared_ptr<SpatialResources> resources;
    const Extent extent{(uint32_t)color.width, (uint32_t)color.height, outputWidth, outputHeight};
    Frame frame{color, residency, ready, release, readyValue, releaseValue, frameID, generation, extent, mode, 0.0, -1, {}};
    int index = -1;
    {
        std::lock_guard lock(state.mutex);
        if (!state.active || state.failed || !state.claimed || state.device != color.device ||
                state.generation != generation || frameID <= state.lastSelected ||
                (!state.pending.empty() && frameID <= state.pending.back().id)) {
            return false;
        }
        frame.publishedAt = state.traceArmed ? CACurrentMediaTime() : 0.0;
        if (frame.mode == RAYM1PresentSpatial) {
            resources = state.spatialExtent == extent ? state.spatialResources : nullptr;
            if (!resources || color.pixelFormat != spatialFormat ||
                (color.usage & resources->inputUsage) != resources->inputUsage) {
                frame.mode = RAYM1PresentBilinear;
                resources.reset();
                if (!state.stats.loggedSpatialFallback) {
                    state.stats.loggedSpatialFallback = true;
                    fprintf(stderr, "[M1 Present] Spatial scaler unavailable, drawing bilinear (format=%lu usage=%lu)\n",
                        (unsigned long)color.pixelFormat, (unsigned long)color.usage);
                }
            }
        }
        if (resources) {
            if (!state.spatialEncoding) {
                const uint64_t spatialDone = state.spatial.done.signaledValue;
                const uint64_t presentDone = state.present.done.signaledValue;
                const auto completed = [&](size_t slot) {
                    return state.spatial.slots[slot].doneValue <= spatialDone &&
                        state.scaled[slot].presentValue <= presentDone;
                };
                for (size_t i = 0; i < workSlotCount; ++i) {
                    if (!state.scaled[i].pending && completed(i)) {
                        index = static_cast<int>(i);
                        break;
                    }
                }
                if (index < 0) {
                    // Display removes a frame from pending before it starts encoding.
                    const auto oldest = std::find_if(state.pending.begin(), state.pending.end(), [&](const Frame &queued) {
                        return queued.spatialSlot >= 0 && completed(static_cast<size_t>(queued.spatialSlot));
                    });
                    if (oldest != state.pending.end()) {
                        index = oldest->spatialSlot;
                        discard(state, *oldest, dropped);
                        state.pending.erase(oldest);
                    }
                }
            }
            if (index < 0) {
                ++state.stats.spatialSlotsBusy;
                ++state.stats.dropped;
                return false;
            }
            state.spatial.slots[index].encoding = true;
            state.spatialEncoding = true;
        } else {
            enqueueFrame(state, std::move(frame), dropped);
        }
    }
    dropSourceFrames(dropped);
    return index < 0 || enqueueSpatial(state, std::move(frame), index, resources);
}

bool RAYM1PresentAcquire(bool pace) {
    if (!pace || NSThread.isMainThread) return false;
    Presenter &state = presenter();
    const uint64_t traceScene = hitchTraceScene.load(std::memory_order_relaxed);
    const double started = traceScene ? CACurrentMediaTime() : 0.0;
    std::unique_lock lock(state.mutex);
    const uint64_t generation = state.generation;
    const auto interrupted = [&] {
        return !state.active || state.failed || !state.claimed || generation != state.generation;
    };
    if (interrupted()) return false;
    if (!state.displayTick.wait_for(lock, acquireBudget, [&] { return state.token || interrupted(); })) {
        ++state.stats.acquireTimeouts;
        if (traceScene == generation && started > 0.0) {
            const double ended = CACurrentMediaTime();
            dispatch_async(presentationCallbacks(), ^{
                if (!reserveTraceLine()) return;
                fprintf(stderr, "[M1 Hitch] pacing-timeout scene=%llu started=%.6f ended=%.6f waitMs=%.3f\n",
                    (unsigned long long)generation, started, ended, (ended - started) * 1000.0);
            });
        }
        return false;
    }
    if (interrupted()) return false;
    state.token = false;
    return true;
}

void RAYM1PresentSetActive(bool active, uint64_t generation) {
    Presenter &state = presenter();
    std::deque<uint64_t> dropped;
    {
        std::unique_lock gate(state.submissionGate);
        std::lock_guard lock(state.mutex);
        if (state.active == active && state.generation == generation) return;
        if (active && generation != state.generation) {
            state.stats = {};
            state.lockMisses.store(0, std::memory_order_relaxed);
            state.lastSelected = 0;
        }
        {
            std::lock_guard completionLock(state.completion.mutex);
            if (active && generation != state.completion.generation) state.completion.stats = {};
            state.completion.active = active;
            state.completion.generation = generation;
        }
        state.active = active;
        state.generation = generation;
        hitchTraceScene.store(active && state.traceArmed ? generation : 0, std::memory_order_relaxed);
        state.token = false;
        discardPending(state, dropped);
    }
    state.displayTick.notify_all();
    dropSourceFrames(dropped);
    updatePaused();
}

void RAYM1PresentSetBenchmark(bool active) {
    Presenter &state = presenter();
    {
        std::lock_guard lock(state.completion.mutex);
        // Zero denotes an inactive window. A new epoch excludes callbacks already in flight.
        static uint64_t nextBenchmarkEpoch = 0;
        state.benchmarkEpoch.store(active ? ++nextBenchmarkEpoch : 0, std::memory_order_relaxed);
        state.completion.benchmark = active;
        state.completion.stats.displayCount = 0;
        state.completion.stats.gpu = {};
        state.completion.stats.spatial = {};
        state.completion.stats.present = {};
    }
    if (!active) return;
    std::lock_guard lock(state.mutex);
    if (active && state.traceHitches && !state.traceArmed) {
        state.traceArmed = true;
        const double host = CACurrentMediaTime();
        const double epochMs = NSDate.date.timeIntervalSince1970 * 1000.0;
        dispatch_async(presentationCallbacks(), ^{
            fprintf(stderr, "[M1 Hitch] clock host=%.6f epoch-ms=%.3f\n", host, epochMs);
        });
        hitchTraceScene.store(state.active ? state.generation : 0, std::memory_order_relaxed);
    }
}

void RAYM1PresentSetHitchTrace(bool enabled) {
    Presenter &state = presenter();
    std::lock_guard lock(state.mutex);
    state.traceHitches = enabled;
    state.traceArmed = false;
    hitchTraceScene.store(0, std::memory_order_relaxed);
    if (enabled) {
        dispatch_async(presentationCallbacks(), ^{
            hitchTraceLines = 0;
            lastTraceScene = 0;
            lastTracePresent = 0.0;
        });
    }
}

bool RAYM1PresentDrainComplete(void) {
    Presenter &state = presenter();
    std::lock_guard lock(state.mutex);
    return state.pending.empty() && idle(state);
}
