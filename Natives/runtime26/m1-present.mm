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
#include <deque>
#include <mutex>

@interface RAYM1DisplayDelegate : NSObject <CAMetalDisplayLinkDelegate>
@end

namespace {

constexpr size_t sampleCount = 120;
constexpr size_t maxPendingFrames = 2;
constexpr uint64_t maxInFlightPresents = 2;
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

struct Frame {
    id<MTLTexture> color;
    id<MTLSharedEvent> ready;
    id<MTLSharedEvent> release;
    uint64_t readyValue;
    uint64_t releaseValue;
    uint64_t id;
    uint64_t generation;
    Extent extent;
    uint32_t mode;
    double publishedAt;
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
    uint32_t lastDrawMode = 0;
    bool loggedSpatialFallback = false;
};

struct CompletionStatistics {
    uint64_t presented = 0;
    uint64_t deadlineMisses = 0;
    double lastPresented = 0;
    std::array<double, sampleCount> displayMs{};
    std::array<double, sampleCount> gpuMs{};
    size_t displayCount = 0;
    size_t gpuCount = 0;
    uint32_t gpuMode = 0;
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
    std::condition_variable displayTick;
    CAMetalLayer *hostLayer = nil;
    CAMetalDisplayLink *link = nil;
    RAYM1DisplayDelegate *delegate = nil;
    id<MTLDevice> device = nil;
    id<MTL4CommandQueue> queue = nil;
    id<MTLRenderPipelineState> pipeline = nil;
    id<MTLSharedEvent> workDone = nil;
    uint64_t workSubmitted = 0;
    id<MTLSharedEvent> lastRelease = nil;
    uint64_t lastReleaseValue = 0;
    id<MTL4FXSpatialScaler> scaler = nil;
    id<MTLTexture> scaledColor = nil;
    Extent spatialExtent;
    uint64_t preparation = 0;
    bool spatialPrepared = false;
    std::deque<Frame> pending;
    Statistics stats;
    CompletionState completion;
    std::atomic<uint64_t> lockMisses{0};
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
    return (!state.workDone || state.workDone.signaledValue >= state.workSubmitted) &&
        (!state.lastRelease || state.lastRelease.signaledValue >= state.lastReleaseValue);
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
    std::deque<Frame> dropped;
    {
        std::lock_guard lock(state.mutex);
        if (state.failed) return;
        state.failed = true;
        state.token = false;
        state.pending.swap(dropped);
        state.displayTick.notify_all();
    }
    fprintf(stderr, "[M1 Present] %s\n", reason);
    for (const Frame &frame : dropped) RAYM1PresentDropFrame(frame.id);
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
    id<MTLTexture> texture = nil;
    if (scaler) {
        MTLTextureDescriptor *textureDescriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:spatialFormat
            width:scalerExtent.outputWidth height:scalerExtent.outputHeight mipmapped:NO];
        textureDescriptor.usage = scaler.outputTextureUsage | MTLTextureUsageShaderRead;
        textureDescriptor.storageMode = MTLStorageModePrivate;
        texture = [device newTextureWithDescriptor:textureDescriptor];
        texture.label = @"RAYLauncher MetalFX spatial output";
        scaler.inputContentWidth = extent.inputWidth;
        scaler.inputContentHeight = extent.inputHeight;
        scaler.outputTexture = texture;
    }

    Presenter &state = presenter();
    {
        std::lock_guard lock(state.mutex);
        if (state.device != device || state.preparation != preparation) return;
        state.scaler = texture ? scaler : nil;
        state.scaledColor = texture;
        state.spatialPrepared = true;
    }
    fprintf(stderr, "[M1 Present] MetalFX spatial %s input=%ux%u output=%ux%u viewport=%ux%u\n",
        texture ? "ready" : "unavailable, using Metal bilinear", extent.inputWidth, extent.inputHeight,
        texture ? scalerExtent.outputWidth : 0, texture ? scalerExtent.outputHeight : 0,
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
        "producer-wait-skipped=%llu submitted-waiting-for-producer=%llu draw-rejected=%llu encode-late=%llu lock-miss=%llu\n",
        (unsigned long long)stats.queueBusy, (unsigned long long)stats.noDrawable,
        (unsigned long long)stats.noFrame, (unsigned long long)stats.producerWaitSkipped,
        (unsigned long long)stats.submittedWaitingForProducer, (unsigned long long)stats.drawRejected,
        (unsigned long long)stats.encodeLate, (unsigned long long)lockMisses);
}

void recordGPU(uint64_t generation, uint32_t mode, double gpuMs, NSError *error) {
    if (error) {
        reportFailure(error.localizedDescription.UTF8String ?: "Metal presentation failed");
        return;
    }
    if (!std::isfinite(gpuMs) || gpuMs <= 0.0) return;

    CompletionState &completion = presenter().completion;
    std::array<double, sampleCount> samples;
    {
        std::lock_guard lock(completion.mutex);
        if (generation != completion.generation || !completion.benchmark) return;

        CompletionStatistics &stats = completion.stats;
        if (stats.gpuMode != mode) {
            stats.gpuMode = mode;
            stats.gpuCount = 0;
        }
        stats.gpuMs[stats.gpuCount++] = gpuMs;
        if (stats.gpuCount != sampleCount) return;
        samples = stats.gpuMs;
        stats.gpuCount = 0;
    }
    fprintf(stderr, "[M1 Present] Metal GPU P95=%.3f ms n=%zu mode=%s\n",
        p95(samples), sampleCount, modeName(mode));
}

bool draw(Presenter &state, const Frame &frame, CAMetalDisplayLinkUpdate *update, const DisplayTiming &display) {
    id<CAMetalDrawable> drawable = update.drawable;
    id<MTLTexture> destination = drawable.texture;
    if (!destination || destination.pixelFormat != drawableFormat) return false;
    id<MTLResidencySet> drawableResidency = state.hostLayer.residencySet;
    if (!drawableResidency) return false;

    id<MTL4FXSpatialScaler> scaler = nil;
    id<MTLTexture> source = frame.color;
    uint32_t mode = frame.mode;
    if (mode == RAYM1PresentSpatial) {
        bool usable = state.scaler && state.spatialExtent == frame.extent &&
            frame.color.pixelFormat == spatialFormat &&
            (frame.color.usage & state.scaler.colorTextureUsage) == state.scaler.colorTextureUsage;
        if (usable) {
            scaler = state.scaler;
            source = state.scaledColor;
        } else {
            mode = RAYM1PresentBilinear;
            if (!state.stats.loggedSpatialFallback) {
                state.stats.loggedSpatialFallback = true;
                fprintf(stderr, "[M1 Present] Spatial input unavailable, drawing bilinear (format=%lu usage=%lu)\n",
                    (unsigned long)frame.color.pixelFormat, (unsigned long)frame.color.usage);
            }
        }
    }

    id<MTL4CommandBuffer> commands = [state.device newCommandBuffer];
    id<MTL4CommandAllocator> allocator = [state.device newCommandAllocator];
    const double relativeAspect = (double)destination.width * source.height /
        ((double)destination.height * source.width);
    const float visibleFraction[] = { (float)std::min(relativeAspect, 1.0), (float)std::min(1.0 / relativeAspect, 1.0) };
    id<MTLBuffer> viewportUniforms = [state.device newBufferWithBytes:visibleFraction length:sizeof(visibleFraction)
        options:MTLResourceStorageModeShared];
    MTL4ArgumentTableDescriptor *argumentDescriptor = [MTL4ArgumentTableDescriptor new];
    argumentDescriptor.maxBufferBindCount = 1;
    argumentDescriptor.maxTextureBindCount = 1;
    NSError *error = nil;
    id<MTL4ArgumentTable> arguments = [state.device newArgumentTableWithDescriptor:argumentDescriptor error:&error];
    MTLResidencySetDescriptor *residencyDescriptor = [MTLResidencySetDescriptor new];
    residencyDescriptor.initialCapacity = scaler ? 3 : 2;
    id<MTLResidencySet> residency = [state.device newResidencySetWithDescriptor:residencyDescriptor error:&error];
    if (!commands || !allocator || !viewportUniforms || !arguments || !residency) return false;

    [residency addAllocation:frame.color];
    [residency addAllocation:viewportUniforms];
    if (scaler) [residency addAllocation:source];
    [residency commit];
    [arguments setAddress:viewportUniforms.gpuAddress atIndex:0];
    [arguments setTexture:source.gpuResourceID atIndex:0];
    [commands beginCommandBufferWithAllocator:allocator];
    [commands useResidencySet:residency];
    [commands useResidencySet:drawableResidency];
    if (scaler) {
        scaler.colorTexture = frame.color;
        [scaler encodeToCommandBuffer:commands];
        // Each encoded scaler pass has captured its resources. The callback retains the source.
        scaler.colorTexture = nil;
    }

    MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
    pass.colorAttachments[0].texture = destination;
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTL4RenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    if (!encoder) {
        [commands endCommandBuffer];
        return false;
    }
    if (scaler) {
        [encoder barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageFragment
            visibilityOptions:MTL4VisibilityOptionDevice];
    }
    const MTLViewport viewport = {0.0, 0.0, (double)destination.width, (double)destination.height, 0.0, 1.0};
    [encoder setViewport:viewport];
    [encoder setRenderPipelineState:state.pipeline];
    [encoder setArgumentTable:arguments atStages:MTLRenderStageFragment];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    [commands endCommandBuffer];

    // The display callback can miss its submission window while encoding.
    if (update.targetTimestamp > 0.0 && CACurrentMediaTime() >= update.targetTimestamp) {
        ++state.stats.encodeLate;
        traceDisplayOutcome(display, "encode-late");
        return false;
    }

    NSMutableArray *retained = [NSMutableArray arrayWithArray:@[state.queue, state.pipeline, commands, allocator,
        arguments, viewportUniforms, residency, drawableResidency, drawable, frame.color, frame.ready, frame.release, state.workDone]];
    if (scaler) [retained addObjectsFromArray:@[scaler, source]];
    const uint64_t frameID = frame.id;
    const uint64_t generation = frame.generation;
    const double targetPresentation = update.targetPresentationTimestamp;
    const FrameTiming timing{display, frameID, frame.publishedAt, display.scene ? CACurrentMediaTime() : 0.0,
        display.scene && frame.ready.signaledValue >= frame.readyValue};
    MTL4CommitOptions *options = [MTL4CommitOptions new];
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
        NSError *completionError = feedback.error;
        const double gpuStart = feedback.GPUStartTime;
        const double gpuEnd = feedback.GPUEndTime;
        dispatch_queue_t callbacks = timing.display.scene ? presentationCallbacks() : dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
        dispatch_async(callbacks, ^{
            (void)retained.count;
            if (timing.display.scene && timing.display.scene == hitchTraceScene.load(std::memory_order_relaxed)) {
                FrameFeedback &sample = frameFeedback(timing);
                sample.gotGPU = true;
                sample.gpuStart = gpuStart;
                sample.gpuEnd = gpuEnd;
                traceFrame(timing, sample);
            }
            recordGPU(generation, mode, (gpuEnd - gpuStart) * 1000.0, completionError);
        });
    }];
    [drawable addPresentedHandler:^(id<MTLDrawable> presented) {
        const double time = presented.presentedTime;
        dispatch_async(presentationCallbacks(), ^{
            if (timing.display.scene) tracePresented(timing, time);
            recordPresented(frameID, generation, time, targetPresentation);
        });
    }];

    const id<MTL4CommandBuffer> batch[] = {commands};
    [state.queue waitForEvent:frame.ready value:frame.readyValue];
    [state.queue waitForDrawable:drawable];
    [state.queue commit:batch count:1 options:options];
    [state.queue signalEvent:frame.release value:frame.releaseValue];
    [state.queue signalDrawable:drawable];
    [state.queue signalEvent:state.workDone value:++state.workSubmitted];
    [drawable present];
    state.lastRelease = frame.release;
    state.lastReleaseValue = frame.releaseValue;
    ++state.stats.submitted;
    if (state.stats.lastDrawMode != mode) {
        state.stats.lastDrawMode = mode;
        fprintf(stderr, "[M1 Present] Drawable submitted mode=%s input=%ux%u output=%ux%u drawable=%lux%lu frame=%llu\n",
            modeName(mode), frame.extent.inputWidth, frame.extent.inputHeight, frame.extent.outputWidth, frame.extent.outputHeight,
            (unsigned long)destination.width, (unsigned long)destination.height, (unsigned long long)frame.id);
    }
    return true;
}

void display(CAMetalDisplayLink *link, CAMetalDisplayLinkUpdate *update) {
    Presenter &state = presenter();
    const DisplayTiming timing = displayTiming(update);
    std::deque<Frame> dropped;
    {
        std::unique_lock lock(state.mutex, std::try_to_lock);
        if (!lock.owns_lock()) {
            state.lockMisses.fetch_add(1, std::memory_order_relaxed);
            traceDisplayOutcome(timing, "lock-miss");
            return;
        }
        if (link != state.link || !state.active || state.failed) return;
        state.token = true;
        state.displayTick.notify_all();
        if (!update.drawable) {
            ++state.stats.noDrawable;
            ++state.stats.repeated;
            traceDisplayOutcome(timing, "no-drawable");
            return;
        }
        if (state.pending.empty()) {
            ++state.stats.noFrame;
            ++state.stats.repeated;
            traceDisplayOutcome(timing, "no-vulkan-frame");
            return;
        }

        // Prefer the newest completed source. An idle queue can wait for one accepted Vulkan submission.
        const auto selected = std::find_if(state.pending.rbegin(), state.pending.rend(), [](const Frame &frame) {
            return frame.ready.signaledValue >= frame.readyValue;
        });
        const bool waitingForProducer = selected == state.pending.rend();
        const Frame &candidate = waitingForProducer ? state.pending.front() : *selected;

        const uint64_t completed = state.workDone.signaledValue;
        const uint64_t inFlight = state.workSubmitted - std::min(state.workSubmitted, completed);
        const bool spatial = candidate.mode == RAYM1PresentSpatial;
        if (inFlight >= maxInFlightPresents || (spatial && !idle(state))) {
            ++state.stats.queueBusy;
            ++state.stats.repeated;
            traceDisplayOutcome(timing, "metal-queue-busy");
            return;
        }
        if (waitingForProducer && (spatial || inFlight != 0)) {
            ++state.stats.producerWaitSkipped;
            ++state.stats.repeated;
            traceDisplayOutcome(timing, "producer-wait-skipped");
            return;
        }

        const Frame frame = candidate;
        while (state.pending.front().id != frame.id) {
            dropped.push_back(state.pending.front());
            state.pending.pop_front();
        }
        state.pending.pop_front();
        state.lastSelected = frame.id;
        if (!draw(state, frame, update, timing)) {
            ++state.stats.drawRejected;
            ++state.stats.repeated;
            dropped.push_back(frame);
            traceDisplayOutcome(timing, "draw-rejected");
        } else if (waitingForProducer) {
            ++state.stats.submittedWaitingForProducer;
        }
        state.stats.dropped += dropped.size();
    }
    for (const Frame &frame : dropped) RAYM1PresentDropFrame(frame.id);
}

} // namespace

@implementation RAYM1DisplayDelegate
- (void)metalDisplayLink:(CAMetalDisplayLink *)link needsUpdate:(CAMetalDisplayLinkUpdate *)update {
    display(link, update);
}
@end

void RAYM1PresentSetLayer(CAMetalLayer *layer) {
    Presenter &state = presenter();
    std::deque<Frame> dropped;
    {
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
        state.pending.swap(dropped);
        state.token = false;
        state.displayTick.notify_all();
    }
    for (const Frame &frame : dropped) RAYM1PresentDropFrame(frame.id);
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
    id<MTL4CommandQueue> queue = [device newMTL4CommandQueue];
    id<MTLSharedEvent> event = [device newSharedEvent];
    if (!pipeline || !queue || !event) {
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
        state.queue = queue;
        state.pipeline = pipeline;
        state.workDone = event;
        state.workSubmitted = 0;
        state.lastRelease = nil;
        state.lastReleaseValue = 0;
        state.scaler = nil;
        state.scaledColor = nil;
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
    state.scaler = nil;
    state.scaledColor = nil;
    state.spatialPrepared = false;
    id<MTLDevice> device = state.device;
    const uint64_t preparation = ++state.preparation;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ prepareSpatial(device, extent, preparation); });
    return false;
}

bool RAYM1PresentPublish(id<MTLTexture> color, id<MTLSharedEvent> ready, uint64_t readyValue,
    id<MTLSharedEvent> release, uint64_t releaseValue, uint64_t frameID, uint64_t generation,
    uint32_t outputWidth, uint32_t outputHeight, uint32_t mode) {
    if (!color || !ready || !readyValue || !release || !releaseValue || !frameID || !outputWidth || !outputHeight ||
            !(color.usage & MTLTextureUsageShaderRead) || color.sampleCount != 1 || color.storageMode == MTLStorageModeMemoryless ||
            mode < RAYM1PresentCopy || mode > RAYM1PresentSpatial) {
        return false;
    }
    Presenter &state = presenter();
    uint64_t dropped = 0;
    {
        std::lock_guard lock(state.mutex);
        if (!state.active || state.failed || !state.claimed || state.device != color.device ||
                state.generation != generation || frameID <= state.lastSelected ||
                (!state.pending.empty() && frameID <= state.pending.back().id)) {
            return false;
        }
        if (state.pending.size() == maxPendingFrames) {
            dropped = state.pending.front().id;
            state.pending.pop_front();
            ++state.stats.dropped;
        }
        const Extent extent{(uint32_t)color.width, (uint32_t)color.height, outputWidth, outputHeight};
        const double published = state.traceArmed ? CACurrentMediaTime() : 0.0;
        state.pending.push_back({color, ready, release, readyValue, releaseValue, frameID, generation, extent, mode, published});
    }
    if (dropped) RAYM1PresentDropFrame(dropped);
    return true;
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
    std::deque<Frame> dropped;
    {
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
        state.pending.swap(dropped);
        state.displayTick.notify_all();
    }
    for (const Frame &frame : dropped) RAYM1PresentDropFrame(frame.id);
    updatePaused();
}

void RAYM1PresentSetBenchmark(bool active) {
    Presenter &state = presenter();
    {
        std::lock_guard lock(state.completion.mutex);
        state.completion.benchmark = active;
        state.completion.stats.displayCount = 0;
        state.completion.stats.gpuCount = 0;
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
