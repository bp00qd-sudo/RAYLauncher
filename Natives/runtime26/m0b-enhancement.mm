#import "m0b-enhancement.h"
#import "m0b-temporal.h"
#include "m0b-enhancement-library.inc"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstring>

namespace {
constexpr NSUInteger grid = 16;
constexpr size_t sampleCount = grid * grid;
constexpr uint64_t warmupFrames = 240;
constexpr size_t timingCount = 120;

struct Uniforms {
    simd_float4x4 worldToClip;
    simd_float4x4 clipToWorld;
    simd_float4x4 clipToPreviousClip;
    simd_float4 sunAndHistory;
};
static_assert(sizeof(Uniforms) == 208);

struct Sample {
    uint32_t color;
    float visibility;
    float reactive;
    float motion;
};
static_assert(sizeof(Sample) == 16);

id<MTLTexture> makeTexture(id<MTLDevice> device, MTLPixelFormat format, NSUInteger width, NSUInteger height) {
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
        width:width height:height mipmapped:NO];
    descriptor.storageMode = MTLStorageModePrivate;
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    return [device newTextureWithDescriptor:descriptor];
}

id<MTLComputePipelineState> makePipeline(id<MTL4Compiler> compiler, id<MTLLibrary> library, NSString *name, NSError **error) {
    MTL4LibraryFunctionDescriptor *function = [MTL4LibraryFunctionDescriptor new];
    function.library = library;
    function.name = name;
    MTL4ComputePipelineDescriptor *pipeline = [MTL4ComputePipelineDescriptor new];
    pipeline.computeFunctionDescriptor = function;
    return [compiler newComputePipelineStateWithDescriptor:pipeline compilerTaskOptions:nil error:error];
}
}

@implementation RAYM0bEnhancement {
    id<MTLDevice> _device;
    RAYM0bTemporal *_temporal;
    id<MTLComputePipelineState> _prepare;
    id<MTLComputePipelineState> _sample;
    id<MTLTexture> _color;
    id<MTLTexture> _motion;
    id<MTLTexture> _reactive;
    id<MTLTexture> _visibility;
    id<MTLTexture> _history[2];
    const char *_mode;
    RAYM0bCamera _previousCamera;
    uint64_t _lastTicket;
    uint64_t _completed;
    uint64_t _resetTicket;
    bool _loggedInvalid;
    size_t _historyIndex;
    size_t _timingIndex;
    std::array<double, timingCount> _gpuTimes;
}

- (instancetype)initWithDevice:(id<MTLDevice>)device width:(NSUInteger)width height:(NSUInteger)height mode:(uint32_t)mode {
    self = [super init];
    if (!self || width < 2 || height < 2 || mode < 1 || mode > 3) return nil;

    _device = device;
    _mode = mode == 1 ? "shadow" : (mode == 2 ? "temporal-d32" : "temporal-d32s8");
    dispatch_data_t data = dispatch_data_create(m0b_enhancement_metallib, m0b_enhancement_metallib_len,
        dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithData:data error:&error];
    id<MTL4Compiler> compiler = library ? [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error] : nil;
    if (compiler) _prepare = makePipeline(compiler, library, @"rayPrepareEnhancement", &error);
    if (_prepare) _sample = makePipeline(compiler, library, @"raySampleEnhancement", &error);
    if (!_sample) {
        fprintf(stderr, "[M0b Enhance] %s pipeline creation failed: %s\n",
                _mode, error.localizedDescription.UTF8String ?: "unknown");
        return nil;
    }

    const NSUInteger inputWidth = width / 2;
    const NSUInteger inputHeight = height / 2;
    if (mode != 1) {
        const MTLPixelFormat format = mode == 2 ? MTLPixelFormatDepth32Float : MTLPixelFormatDepth32Float_Stencil8;
        _temporal = [[RAYM0bTemporal alloc] initWithDevice:device depthLibrary:library width:width height:height depthFormat:format];
        if (!_temporal) return nil;
    }
    _color = _temporal ? _temporal.color : makeTexture(device, MTLPixelFormatRGBA16Float, inputWidth, inputHeight);
    _motion = _temporal ? _temporal.motion : makeTexture(device, MTLPixelFormatRG16Float, inputWidth, inputHeight);
    _reactive = _temporal ? _temporal.reactiveMask : makeTexture(device, MTLPixelFormatR8Unorm, inputWidth, inputHeight);
    _visibility = makeTexture(device, MTLPixelFormatR8Unorm, inputWidth, inputHeight);
    for (id<MTLTexture> __strong &history : _history) {
        history = makeTexture(device, MTLPixelFormatRGBA16Float, inputWidth, inputHeight);
    }
    if (!_color || !_motion || !_reactive || !_visibility || !_history[0] || !_history[1]) {
        fprintf(stderr, "[M0b Enhance] %s texture allocation failed\n", _mode);
        return nil;
    }
    id<MTLTexture> output = _temporal ? _temporal.output : _color;
    fprintf(stderr, "[M0b Enhance] %s offscreen source=%lux%lu input=%lux%lu output=%lux%lu jitter=0\n", _mode,
            (unsigned long)width, (unsigned long)height, (unsigned long)inputWidth, (unsigned long)inputHeight,
            (unsigned long)output.width, (unsigned long)output.height);
    return self;
}

- (id<MTLBuffer>)encodeColor:(id<MTLTexture>)source
                       depth:(id<MTLTexture>)depth
                      camera:(const RAYM0bCamera &)camera
                      ticket:(uint64_t)ticket
                        into:(id<MTL4CommandBuffer>)commands
                  retainedBy:(NSMutableArray *)resources {
    const simd_float4x4 clipToWorld = simd_inverse(camera.worldToClip);
    Uniforms uniforms{camera.worldToClip, clipToWorld, matrix_identity_float4x4,
                      simd_make_float4(camera.sun.x, camera.sun.y, camera.sun.z, 0)};
    bool history = _temporal && _lastTicket && ticket == _lastTicket + 1 &&
        camera.worldFrame == _previousCamera.worldFrame + 1;
    if (history) {
        const simd_double3 translation = camera.position - _previousCamera.position;
        simd_float4x4 toPreviousWorld = matrix_identity_float4x4;
        toPreviousWorld.columns[3] = simd_make_float4((float)translation.x, (float)translation.y, (float)translation.z, 1);
        uniforms.clipToPreviousClip = simd_mul(simd_mul(_previousCamera.worldToClip, toPreviousWorld), clipToWorld);
        const simd_float4 center = simd_mul(uniforms.clipToPreviousClip, simd_make_float4(0, 0, 0.001f, 1));
        history = simd_length_squared(translation) < 64.0 && center.w > 0 &&
            std::abs(center.x) < 0.75f * center.w && std::abs(center.y) < 0.75f * center.w;
    }
    uniforms.sunAndHistory.w = history ? 1 : 0;

    MTL4ArgumentTableDescriptor *arguments = [MTL4ArgumentTableDescriptor new];
    arguments.maxBufferBindCount = 1;
    arguments.maxTextureBindCount = 8;
    id<MTL4ArgumentTable> prepareArgs = [_device newArgumentTableWithDescriptor:arguments error:nullptr];
    arguments.maxTextureBindCount = 4;
    id<MTL4ArgumentTable> sampleArgs = [_device newArgumentTableWithDescriptor:arguments error:nullptr];
    id<MTLBuffer> parameters = [_device newBufferWithBytes:&uniforms length:sizeof(uniforms) options:MTLResourceStorageModeShared];
    id<MTLBuffer> result = [_device newBufferWithLength:sizeof(Sample) * sampleCount options:MTLResourceStorageModeShared];
    MTLResidencySetDescriptor *residencyDescriptor = [MTLResidencySetDescriptor new];
    residencyDescriptor.initialCapacity = 12;
    id<MTLResidencySet> residency = [_device newResidencySetWithDescriptor:residencyDescriptor error:nullptr];
    if (!prepareArgs || !sampleArgs || !parameters || !result || !residency) return nil;
    std::memset(result.contents, 0xff, result.length);

    const size_t nextIndex = 1 - _historyIndex;
    NSArray<id<MTLTexture>> *inputs = @[source, depth, _history[_historyIndex], _history[nextIndex],
        _color, _motion, _reactive, _visibility];
    [_temporal addAllocationsToResidencySet:residency];
    for (NSUInteger i = 0; i < inputs.count; ++i) {
        [residency addAllocation:inputs[i]];
        [prepareArgs setTexture:inputs[i].gpuResourceID atIndex:i];
    }
    [residency addAllocation:parameters];
    [residency addAllocation:result];
    [residency commit];
    [commands useResidencySet:residency];
    [prepareArgs setAddress:parameters.gpuAddress atIndex:0];
    [sampleArgs setAddress:result.gpuAddress atIndex:0];
    id<MTLTexture> output = _temporal ? _temporal.output : _color;
    [sampleArgs setTexture:output.gpuResourceID atIndex:0];
    [sampleArgs setTexture:_visibility.gpuResourceID atIndex:1];
    [sampleArgs setTexture:_reactive.gpuResourceID atIndex:2];
    [sampleArgs setTexture:_motion.gpuResourceID atIndex:3];
    [resources addObjectsFromArray:@[self, residency, prepareArgs, sampleArgs, parameters, result]];

    if (_temporal && ![_temporal prepareDepthFrom:depth into:commands retainedBy:resources]) return nil;
    id<MTL4ComputeCommandEncoder> prepare = [commands computeCommandEncoder];
    if (!prepare) return nil;
    [prepare setComputePipelineState:_prepare];
    [prepare setArgumentTable:prepareArgs];
    [prepare dispatchThreads:MTLSizeMake(_color.width, _color.height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [prepare barrierAfterStages:MTLStageDispatch beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
    [prepare endEncoding];
    [_temporal encodeInto:commands reset:!history jitterX:0 jitterY:0];

    id<MTL4ComputeCommandEncoder> sample = [commands computeCommandEncoder];
    if (!sample) return nil;
    [sample barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
    [sample setComputePipelineState:_sample];
    [sample setArgumentTable:sampleArgs];
    [sample dispatchThreads:MTLSizeMake(grid, grid, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [sample endEncoding];
    if (_temporal && !history && (_resetTicket == 0 || ticket - _resetTicket >= timingCount)) {
        _resetTicket = ticket;
        fprintf(stderr, "[M0b Enhance] %s history reset at frame %llu\n", _mode, (unsigned long long)ticket);
    }
    _lastTicket = ticket;
    _previousCamera = camera;
    _historyIndex = nextIndex;
    return result;
}

- (void)recordReadback:(id<MTLBuffer>)readback ticket:(uint64_t)ticket gpuMs:(double)gpuMs {
    const Sample *samples = static_cast<const Sample *>(readback.contents);
    unsigned shadowed = 0;
    unsigned reactive = 0;
    float maxMotion = 0;
    uint32_t hash = 2166136261u;
    for (size_t i = 0; i < sampleCount; ++i) {
        const Sample &sample = samples[i];
        if (!(sample.visibility >= 0.0f && sample.visibility <= 1.0f) ||
            !(sample.reactive >= 0.0f && sample.reactive <= 1.0f) || !std::isfinite(sample.motion)) {
            if (!_loggedInvalid || ticket % timingCount == 0) {
                _loggedInvalid = true;
                fprintf(stderr, "[M0b Enhance] %s invalid readback at frame %llu sample %zu\n",
                    _mode, (unsigned long long)ticket, i);
            }
            return;
        }
        shadowed += sample.visibility < 0.99f;
        reactive += sample.reactive > 0.5f;
        maxMotion = std::max(maxMotion, sample.motion);
        hash = (hash ^ sample.color) * 16777619u;
    }
    ++_completed;
    if (_completed <= 4 || _completed % timingCount == 0 || (maxMotion > 0.5f && ticket % 30 == 0)) {
        fprintf(stderr, "[M0b Enhance] %s frame=%llu hash=%08x shadowed=%u/%zu reactive=%u maxMotion=%.3f px GPU=%.3f ms\n",
                _mode, (unsigned long long)ticket, hash, shadowed, sampleCount, reactive, maxMotion, gpuMs);
    }
    if (_completed <= warmupFrames || !std::isfinite(gpuMs) || gpuMs <= 0.0) return;
    _gpuTimes[_timingIndex++] = gpuMs;
    if (_timingIndex == _gpuTimes.size()) {
        std::sort(_gpuTimes.begin(), _gpuTimes.end());
        fprintf(stderr, "[M0b Enhance] %s Metal consumer GPU P95=%.3f ms n=%zu\n",
                _mode, _gpuTimes[timingCount * 95 / 100 - 1], timingCount);
        _timingIndex = 0;
    }
}
@end
