#import "MetalFXProbe.h"
#import "ProbeLog.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <dispatch/dispatch.h>
#import <simd/simd.h>

#include <cmath>
#include <cstdint>
#include <cstring>
#include <vector>

namespace {

struct Extent {
    NSUInteger width;
    NSUInteger height;
};

constexpr Extent kInput2x = {936, 432};
constexpr Extent kInput3x = {852, 393};
constexpr float kNear = 0.1f;
constexpr float kFar = 128.0f;
constexpr float kFov = 70.0f;
constexpr float kDepth = kNear * (kFar - 1.0f) / (kFar - kNear);
constexpr float kChart[] = {0.25f, 0.50f, 0.75f};

struct Probe {
    id<MTLDevice> device;
    id<MTL4Compiler> compiler;
    id<MTL4CommandQueue> queue;
    id<MTLCommandQueue> transferQueue;
    bool stopped = false;
    bool timedOut = false;
};

static bool Check(NSString *name, bool passed, NSString *detail) {
    AmethystM0Log(@"[M0a/MetalFX] %@ %@ %@", name, passed ? @"PASS" : @"FAIL", detail);
    return passed;
}

static bool CanRun(Probe &probe) {
    if (!probe.stopped && !AmethystM0ShouldRun()) {
        probe.stopped = true;
        AmethystM0Log(@"[M0a/MetalFX] stopped because the app became inactive");
    }
    return !probe.stopped;
}

static bool Wait(Probe &probe, dispatch_semaphore_t completed, NSString *name) {
    if (dispatch_semaphore_wait(completed, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)) == 0) {
        return true;
    }
    probe.stopped = true;
    probe.timedOut = true;
    return Check(name, false, @"GPU completion timed out, stopping submissions");
}

static id<MTLTexture> Texture(Probe &probe, Extent size, MTLPixelFormat format,
                               MTLTextureUsage usage, MTLStorageMode storage) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
        width:size.width height:size.height mipmapped:NO];
    desc.usage = usage;
    desc.storageMode = storage;
    return [probe.device newTextureWithDescriptor:desc];
}

template<typename Pixel>
static void Upload(id<MTLTexture> texture, Extent size, const std::vector<Pixel> &pixels) {
    [texture replaceRegion:MTLRegionMake2D(0, 0, size.width, size.height)
        mipmapLevel:0 withBytes:pixels.data() bytesPerRow:size.width * sizeof(Pixel)];
}

template<typename Pixel>
static id<MTLTexture> ConstantTexture(Probe &probe, Extent size, MTLPixelFormat format,
                                     MTLTextureUsage usage, Pixel pixel) {
    id<MTLTexture> texture = Texture(probe, size, format, usage, MTLStorageModeShared);
    if (texture) {
        Upload(texture, size, std::vector<Pixel>(size.width * size.height, pixel));
    }
    return texture;
}

struct Half4 {
    __fp16 r, g, b, a;
};

struct UNorm8x4 {
    uint8_t r, g, b, a;
};

static id<MTLTexture> Chart(Probe &probe, Extent size, MTLPixelFormat format, MTLTextureUsage usage) {
    id<MTLTexture> texture = Texture(probe, size, format, usage, MTLStorageModeShared);
    if (!texture) {
        return nil;
    }
    if (format == MTLPixelFormatRGBA16Float) {
        std::vector<Half4> pixels(size.width * size.height);
        for (NSUInteger y = 0; y < size.height; ++y) {
            for (NSUInteger x = 0; x < size.width; ++x) {
                const __fp16 shade = static_cast<__fp16>(kChart[x * 3 / size.width]);
                pixels[y * size.width + x] = {shade, shade, shade, 1.0f};
            }
        }
        Upload(texture, size, pixels);
    } else {
        std::vector<uint32_t> pixels(size.width * size.height);
        for (NSUInteger y = 0; y < size.height; ++y) {
            for (NSUInteger x = 0; x < size.width; ++x) {
                const auto shade = static_cast<uint32_t>(std::lround(kChart[x * 3 / size.width] * 255));
                pixels[y * size.width + x] = 0xFF000000u | shade * 0x00010101u;
            }
        }
        Upload(texture, size, pixels);
    }
    return texture;
}

static bool Transfer(Probe &probe, id<MTLCommandBuffer> buffer, NSString *name) {
    if (!CanRun(probe)) {
        return false;
    }
    dispatch_semaphore_t completed = dispatch_semaphore_create(0);
    [buffer addCompletedHandler:^(id<MTLCommandBuffer> finished) {
        if (finished.error) {
            AmethystM0Log(@"[M0a/MetalFX] %@ transfer error %@", name, finished.error);
        }
        dispatch_semaphore_signal(completed);
    }];
    [buffer commit];
    return Wait(probe, completed, name) && buffer.status == MTLCommandBufferStatusCompleted;
}

static bool Execute(Probe &probe, NSString *name, id effect, NSArray<id<MTLTexture>> *textures,
                    void (^encode)(id<MTL4CommandBuffer>)) {
    if (!CanRun(probe)) {
        return false;
    }
    NSError *error = nil;
    MTLResidencySetDescriptor *desc = [MTLResidencySetDescriptor new];
    desc.initialCapacity = textures.count;
    id<MTLResidencySet> residency = [probe.device newResidencySetWithDescriptor:desc error:&error];
    id<MTL4CommandAllocator> allocator = [probe.device newCommandAllocator];
    id<MTL4CommandBuffer> buffer = [probe.device newCommandBuffer];
    if (!residency || !allocator || !buffer) {
        return Check(name, false, [NSString stringWithFormat:@"Metal 4 allocation failed %@", error ?: @""]);
    }
    for (id<MTLTexture> texture in textures) {
        [residency addAllocation:texture];
    }
    [residency commit];
    [buffer beginCommandBufferWithAllocator:allocator];
    [buffer useResidencySet:residency];
    encode(buffer);
    [buffer endCommandBuffer];

    dispatch_semaphore_t completed = dispatch_semaphore_create(0);
    // Metal 4 does not implicitly retain all resources. The callback owns the
    // command list and all referenced allocations even after a CPU timeout.
    NSArray *inFlight = @[probe.queue, allocator, buffer, residency, effect, textures];
    __block NSError *gpuError = nil;
    __block CFTimeInterval gpuTime = 0.0;
    MTL4CommitOptions *options = [MTL4CommitOptions new];
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
        // Keep the allocations alive through Metal's completion callback.
        (void)inFlight.count;
        gpuError = feedback.error;
        gpuTime = feedback.GPUEndTime - feedback.GPUStartTime;
        dispatch_semaphore_signal(completed);
    }];
    id<MTL4CommandBuffer> commands[] = {buffer};
    if (!CanRun(probe)) {
        return false;
    }
    [probe.queue commit:commands count:1 options:options];
    if (!Wait(probe, completed, name)) {
        return false;
    }
    if (gpuError) {
        return Check(name, false, [NSString stringWithFormat:@"GPU error %@", gpuError]);
    }
    AmethystM0Log(@"[M0a/MetalFX] %@ GPU %.3f ms", name, gpuTime * 1000.0);
    return true;
}

static bool VerifyChart(Probe &probe, NSString *name, id<MTLTexture> output) {
    constexpr NSUInteger stride = 256;
    id<MTLBuffer> readback = [probe.device newBufferWithLength:stride * 3 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [probe.transferQueue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    if (!readback || !commands || !blit) {
        [blit endEncoding];
        return Check(name, false, @"readback allocation failed");
    }
    std::memset(readback.contents, 0, stride * 3);
    for (NSUInteger i = 0; i < 3; ++i) {
        const MTLOrigin origin = MTLOriginMake(output.width * (2 * i + 1) / 6, output.height / 2, 0);
        [blit copyFromTexture:output sourceSlice:0 sourceLevel:0 sourceOrigin:origin
            sourceSize:MTLSizeMake(1, 1, 1) toBuffer:readback destinationOffset:i * stride
            destinationBytesPerRow:stride destinationBytesPerImage:0];
    }
    [blit endEncoding];
    if (!Transfer(probe, commands, name)) {
        return Check(name, false, @"readback transfer failed");
    }

    bool valid = true;
    for (NSUInteger i = 0; i < 3; ++i) {
        const auto *bytes = static_cast<const uint8_t *>(readback.contents) + i * stride;
        float sample[3];
        if (output.pixelFormat == MTLPixelFormatRGBA16Float) {
            Half4 pixel;
            std::memcpy(&pixel, bytes, sizeof(pixel));
            sample[0] = pixel.r;
            sample[1] = pixel.g;
            sample[2] = pixel.b;
        } else {
            for (NSUInteger channel = 0; channel < 3; ++channel) {
                sample[channel] = bytes[channel] / 255.0f;
            }
        }
        for (float value : sample) {
            valid &= std::isfinite(value) && std::abs(value - kChart[i]) <= 0.08f;
        }
        AmethystM0Log(@"[M0a/MetalFX] %@ expected %.2f, read %.4f %.4f %.4f",
              name, kChart[i], sample[0], sample[1], sample[2]);
    }
    return Check(name, valid, @"color ramp readback");
}

static id<MTLTexture> Depth(Probe &probe, Extent size, MTLPixelFormat format,
                            MTLTextureUsage usage, NSString *name) {
    if (format == MTLPixelFormatR32Float) {
        return ConstantTexture(probe, size, format, usage, kDepth);
    }
    id<MTLTexture> texture = Texture(probe, size, format, usage | MTLTextureUsageRenderTarget,
                                    MTLStorageModePrivate);
    if (!texture) {
        return nil;
    }
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.depthAttachment.texture = texture;
    pass.depthAttachment.loadAction = MTLLoadActionClear;
    pass.depthAttachment.storeAction = MTLStoreActionStore;
    pass.depthAttachment.clearDepth = kDepth;
    if (format == MTLPixelFormatDepth32Float_Stencil8) {
        pass.stencilAttachment.texture = texture;
        pass.stencilAttachment.loadAction = MTLLoadActionClear;
        pass.stencilAttachment.storeAction = MTLStoreActionDontCare;
    }
    id<MTLCommandBuffer> commands = [probe.transferQueue commandBuffer];
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    if (!encoder) {
        return nil;
    }
    [encoder endEncoding];
    return Transfer(probe, commands, name) ? texture : nil;
}

static bool RunSpatial(Probe &probe, Extent input, Extent output, NSUInteger factor, bool linear) {
    NSString *name = [NSString stringWithFormat:@"spatial %lux %@", (unsigned long)factor,
                      linear ? @"RGBA16Float linear" : @"RGBA8Unorm perceptual"];
    const MTLPixelFormat format = linear ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA8Unorm;
    MTLFXSpatialScalerDescriptor *desc = [MTLFXSpatialScalerDescriptor new];
    if (![MTLFXSpatialScalerDescriptor supportsMetal4FX:probe.device]) {
        return Check(name, false, @"supportsMetal4FX returned NO");
    }
    desc.inputWidth = input.width;
    desc.inputHeight = input.height;
    desc.outputWidth = output.width;
    desc.outputHeight = output.height;
    desc.colorTextureFormat = format;
    desc.outputTextureFormat = format;
    desc.colorProcessingMode = linear ? MTLFXSpatialScalerColorProcessingModeLinear
                                      : MTLFXSpatialScalerColorProcessingModePerceptual;

    id<MTL4FXSpatialScaler> scaler = [desc newSpatialScalerWithDevice:probe.device compiler:probe.compiler];
    if (!scaler) {
        return Check(name, false, @"descriptor rejected");
    }
    id<MTLTexture> color = Chart(probe, input, format, scaler.colorTextureUsage);
    id<MTLTexture> scaled = Texture(probe, output, format, scaler.outputTextureUsage, MTLStorageModePrivate);
    if (!color || !scaled) {
        return Check(name, false, @"texture allocation failed");
    }
    scaler.colorTexture = color;
    scaler.outputTexture = scaled;
    scaler.inputContentWidth = input.width;
    scaler.inputContentHeight = input.height;
    return Execute(probe, name, scaler, @[color, scaled], ^(id<MTL4CommandBuffer> buffer) {
        [scaler encodeToCommandBuffer:buffer];
    }) && VerifyChart(probe, name, scaled);
}

struct TemporalTextures {
    id<MTLTexture> color, depth, motion;
    id<MTLTexture> previous, current, next;
};

struct Motion {
    __fp16 x, y;
};

static TemporalTextures MakeTemporalTextures(Probe &probe, Extent input, Extent output,
    MTLPixelFormat depthFormat, MTLTextureUsage colorUsage, MTLTextureUsage depthUsage,
    MTLTextureUsage motionUsage, MTLTextureUsage outputUsage, NSString *name) {
    TemporalTextures textures = {};
    textures.color = Chart(probe, input, MTLPixelFormatRGBA16Float, colorUsage);
    textures.depth = Depth(probe, input, depthFormat, depthUsage | MTLTextureUsageShaderRead, name);
    textures.motion = ConstantTexture(probe, input, MTLPixelFormatRG16Float,
                                      motionUsage | MTLTextureUsageShaderRead, Motion{0, 0});
    outputUsage |= MTLTextureUsageShaderRead;
    textures.previous = Texture(probe, output, MTLPixelFormatRGBA16Float, outputUsage, MTLStorageModePrivate);
    textures.current = Texture(probe, output, MTLPixelFormatRGBA16Float, outputUsage, MTLStorageModePrivate);
    textures.next = Texture(probe, output, MTLPixelFormatRGBA16Float, outputUsage, MTLStorageModePrivate);
    return textures;
}

static id<MTL4FXFrameInterpolator> MakeInterpolator(Probe &probe, Extent input, Extent output, NSString *name,
    id<MTLFXFrameInterpolatableScaler> scaler, const TemporalTextures &textures) {
    if (![MTLFXFrameInterpolatorDescriptor supportsMetal4FX:probe.device]) {
        Check(name, false, @"supportsMetal4FX returned NO");
        return nil;
    }

    MTLFXFrameInterpolatorDescriptor *desc = [MTLFXFrameInterpolatorDescriptor new];
    desc.inputWidth = input.width;
    desc.inputHeight = input.height;
    desc.outputWidth = output.width;
    desc.outputHeight = output.height;
    desc.colorTextureFormat = MTLPixelFormatRGBA16Float;
    desc.outputTextureFormat = MTLPixelFormatRGBA16Float;
    desc.depthTextureFormat = textures.depth.pixelFormat;
    desc.motionTextureFormat = MTLPixelFormatRG16Float;
    desc.scaler = scaler;
    id<MTL4FXFrameInterpolator> effect = [desc newFrameInterpolatorWithDevice:probe.device compiler:probe.compiler];
    if (!effect) {
        Check(name, false, @"scaler binding or descriptor rejected");
        return nil;
    }
    if ((textures.previous.usage & effect.colorTextureUsage) != effect.colorTextureUsage ||
        (textures.depth.usage & effect.depthTextureUsage) != effect.depthTextureUsage ||
        (textures.motion.usage & effect.motionTextureUsage) != effect.motionTextureUsage) {
        Check(name, false, @"scaler textures lack interpolator usage flags");
        return nil;
    }
    effect.depthTexture = textures.depth;
    effect.motionTexture = textures.motion;
    effect.nearPlane = kNear;
    effect.farPlane = kFar;
    effect.fieldOfView = kFov;
    effect.aspectRatio = static_cast<float>(input.width) / input.height;
    effect.deltaTime = 1.0f / 30.0f;
    effect.depthReversed = YES;
    effect.motionVectorScaleX = 1.0f;
    effect.motionVectorScaleY = 1.0f;
    effect.jitterOffsetX = 0.0f;
    effect.jitterOffsetY = 0.0f;
    return effect;
}

static bool RunInterpolatedFrame(Probe &probe, Extent output, NSString *name, id<MTL4FXFrameInterpolator> effect,
    id<MTLTexture> previous, id<MTLTexture> current, BOOL reset) {
    id<MTLTexture> generated = Texture(probe, output, MTLPixelFormatRGBA16Float,
                                       effect.outputTextureUsage, MTLStorageModePrivate);
    if (!generated) {
        return Check(name, false, @"interpolator output allocation failed");
    }
    effect.prevColorTexture = previous;
    effect.colorTexture = current;
    effect.shouldResetHistory = reset;
    effect.outputTexture = generated;
    const bool completed = Execute(probe, name, effect,
        @[previous, current, effect.depthTexture, effect.motionTexture, generated],
        ^(id<MTL4CommandBuffer> buffer) {
            [effect encodeToCommandBuffer:buffer];
        });
    // The first invocation establishes history. Verify a new, separate texture
    // written by the second invocation with a valid previous frame.
    return completed && (reset || VerifyChart(probe, name, generated));
}

using TemporalEncoder = void (^)(id<MTL4CommandBuffer>, id<MTLTexture>, BOOL);

static bool RunTemporalFrames(Probe &probe, Extent input, Extent output, NSString *name,
    id<MTLFXFrameInterpolatableScaler> scaler, const TemporalTextures &textures,
    NSArray<id<MTLTexture>> *extra, TemporalEncoder encode, bool *interpolation) {
    if (!CanRun(probe) || !textures.color || !textures.depth || !textures.motion || !textures.previous ||
        !textures.current || !textures.next) {
        return Check(name, false, @"texture allocation or initialization failed");
    }
    id<MTLTexture> real[] = {textures.previous, textures.current, textures.next};
    NSArray<id<MTLTexture>> *inputs = [@[textures.color, textures.depth, textures.motion]
        arrayByAddingObjectsFromArray:extra];
    NSString *interpolationName = [@"interpolator with " stringByAppendingString:name];
    id<MTL4FXFrameInterpolator> effect = interpolation ?
        MakeInterpolator(probe, input, output, interpolationName, scaler, textures) : nil;
    bool interpolationPassed = false;
    for (NSUInteger i = 0; i < 3; ++i) {
        id<MTLTexture> target = real[i];
        const BOOL reset = (i == 0);
        NSString *frameName = [NSString stringWithFormat:@"%@ real frame %lu", name, (unsigned long)i];
        if (!Execute(probe, frameName, scaler, [inputs arrayByAddingObject:target], ^(id<MTL4CommandBuffer> buffer) {
            encode(buffer, target, reset);
        })) {
            return false;
        }
        if (i > 0 && effect) {
            NSString *pairName = [NSString stringWithFormat:@"%@ pair %lu→%lu",
                interpolationName, (unsigned long)i - 1, (unsigned long)i];
            if (!RunInterpolatedFrame(probe, output, pairName, effect, real[i - 1], target, i == 1)) {
                effect = nil;
            }
            interpolationPassed = i == 2 && effect != nil;
        }
    }
    if (!VerifyChart(probe, name, textures.next)) {
        return false;
    }
    if (interpolation) {
        *interpolation = interpolationPassed;
    }
    return true;
}

static bool RunTemporal(Probe &probe, Extent input, Extent output, MTLPixelFormat depthFormat,
    NSString *name, bool &interpolation) {
    MTLFXTemporalScalerDescriptor *desc = [MTLFXTemporalScalerDescriptor new];
    desc.inputWidth = input.width;
    desc.inputHeight = input.height;
    desc.outputWidth = output.width;
    desc.outputHeight = output.height;
    desc.colorTextureFormat = MTLPixelFormatRGBA16Float;
    desc.outputTextureFormat = MTLPixelFormatRGBA16Float;
    desc.motionTextureFormat = MTLPixelFormatRG16Float;
    desc.depthTextureFormat = depthFormat;
    desc.requiresSynchronousInitialization = YES;
    id<MTL4FXTemporalScaler> scaler = [desc newTemporalScalerWithDevice:probe.device compiler:probe.compiler];
    if (!scaler) {
        return Check(name, false, @"descriptor rejected");
    }
    const TemporalTextures textures = MakeTemporalTextures(probe, input, output, depthFormat,
        scaler.colorTextureUsage, scaler.depthTextureUsage, scaler.motionTextureUsage, scaler.outputTextureUsage, name);
    scaler.colorTexture = textures.color;
    scaler.depthTexture = textures.depth;
    scaler.motionTexture = textures.motion;
    scaler.preExposure = 1.0f;
    scaler.inputContentWidth = input.width;
    scaler.inputContentHeight = input.height;
    scaler.depthReversed = YES;
    scaler.motionVectorScaleX = 1.0f;
    scaler.motionVectorScaleY = 1.0f;
    scaler.jitterOffsetX = 0.0f;
    scaler.jitterOffsetY = 0.0f;
    return RunTemporalFrames(probe, input, output, name, scaler, textures, @[],
        ^(id<MTL4CommandBuffer> buffer, id<MTLTexture> target, BOOL reset) {
            scaler.outputTexture = target;
            scaler.reset = reset;
            [scaler encodeToCommandBuffer:buffer];
        }, &interpolation);
}

static simd_float4x4 Projection(Extent input) {
    const float yScale = 1.0f / std::tan(kFov * 3.14159265358979323846f / 360.0f);
    const float xScale = yScale * input.height / input.width;
    return simd_matrix(simd_make_float4(xScale, 0, 0, 0),
        simd_make_float4(0, yScale, 0, 0),
        simd_make_float4(0, 0, kNear / (kFar - kNear), -1),
        simd_make_float4(0, 0, kNear * kFar / (kFar - kNear), 0));
}

static bool RunDenoised(Probe &probe, Extent input, Extent output, MTLPixelFormat depthFormat,
    MTLPixelFormat materialFormat, NSString *name, bool *interpolation) {
    MTLFXTemporalDenoisedScalerDescriptor *desc = [MTLFXTemporalDenoisedScalerDescriptor new];
    desc.inputWidth = input.width;
    desc.inputHeight = input.height;
    desc.outputWidth = output.width;
    desc.outputHeight = output.height;
    desc.colorTextureFormat = MTLPixelFormatRGBA16Float;
    desc.outputTextureFormat = MTLPixelFormatRGBA16Float;
    desc.motionTextureFormat = MTLPixelFormatRG16Float;
    desc.depthTextureFormat = depthFormat;
    desc.diffuseAlbedoTextureFormat = materialFormat;
    desc.specularAlbedoTextureFormat = materialFormat;
    desc.normalTextureFormat = materialFormat;
    desc.roughnessTextureFormat = MTLPixelFormatR16Float;
    desc.requiresSynchronousInitialization = YES;
    id<MTL4FXTemporalDenoisedScaler> scaler = [desc newTemporalDenoisedScalerWithDevice:probe.device compiler:probe.compiler];
    if (!scaler) {
        return Check(name, false, @"descriptor rejected");
    }
    const TemporalTextures textures = MakeTemporalTextures(probe, input, output, depthFormat,
        scaler.colorTextureUsage, scaler.depthTextureUsage, scaler.motionTextureUsage, scaler.outputTextureUsage, name);
    if (!CanRun(probe)) {
        return false;
    }
    const id<MTLTexture> diffuse = Chart(probe, input, desc.diffuseAlbedoTextureFormat, scaler.diffuseAlbedoTextureUsage);
    id<MTLTexture> specular;
    id<MTLTexture> normal;
    if (materialFormat == MTLPixelFormatRGBA8Unorm) {
        specular = ConstantTexture(probe, input, materialFormat, scaler.specularAlbedoTextureUsage,
                                   UNorm8x4{0, 0, 0, 255});
        // The synthetic chart uses +Z, which is representable in either format.
        normal = ConstantTexture(probe, input, materialFormat, scaler.normalTextureUsage,
                                 UNorm8x4{0, 0, 255, 0});
    } else {
        specular = ConstantTexture(probe, input, materialFormat, scaler.specularAlbedoTextureUsage,
                                   Half4{0, 0, 0, 1});
        normal = ConstantTexture(probe, input, materialFormat, scaler.normalTextureUsage,
                                 Half4{0, 0, 1, 0});
    }
    const __fp16 roughnessValue = 1.0f;
    const id<MTLTexture> roughness = ConstantTexture(probe, input, desc.roughnessTextureFormat,
                                                    scaler.roughnessTextureUsage, roughnessValue);
    if (!diffuse || !specular || !normal || !roughness) {
        return Check(name, false, @"material texture allocation failed");
    }
    scaler.colorTexture = textures.color;
    scaler.depthTexture = textures.depth;
    scaler.motionTexture = textures.motion;
    scaler.diffuseAlbedoTexture = diffuse;
    scaler.specularAlbedoTexture = specular;
    scaler.normalTexture = normal;
    scaler.roughnessTexture = roughness;
    scaler.preExposure = 1.0f;
    scaler.depthReversed = YES;
    scaler.motionVectorScaleX = 1.0f;
    scaler.motionVectorScaleY = 1.0f;
    scaler.jitterOffsetX = 0.0f;
    scaler.jitterOffsetY = 0.0f;
    scaler.worldToViewMatrix = matrix_identity_float4x4;
    scaler.viewToClipMatrix = Projection(input);
    return RunTemporalFrames(probe, input, output, name, scaler, textures, @[diffuse, specular, normal, roughness],
        ^(id<MTL4CommandBuffer> buffer, id<MTLTexture> target, BOOL reset) {
            scaler.outputTexture = target;
            scaler.shouldResetHistory = reset;
            [scaler encodeToCommandBuffer:buffer];
        }, interpolation);
}

struct TemporalResults {
    bool scaler = false;
    bool interpolator = false;
};

static TemporalResults TemporalCandidates(Probe &probe, Extent input, Extent output, NSUInteger factor,
                                           bool denoised) {
    NSString *kind = denoised ? @"denoised" : @"temporal";
    const bool supported = denoised ? [MTLFXTemporalDenoisedScalerDescriptor supportsMetal4FX:probe.device]
                                    : [MTLFXTemporalScalerDescriptor supportsMetal4FX:probe.device];
    if (!supported) {
        Check(kind, false, @"supportsMetal4FX returned NO");
        return {};
    }
    const float maxScale = denoised ?
        [MTLFXTemporalDenoisedScalerDescriptor supportedInputContentMaxScaleForDevice:probe.device] :
        [MTLFXTemporalScalerDescriptor supportedInputContentMaxScaleForDevice:probe.device];
    AmethystM0Log(@"[M0a/MetalFX] %@ reports maximum dynamic input content scale %.3f", kind, maxScale);

    struct DepthCandidate {
        MTLPixelFormat format;
        NSString *label;
    };
    const DepthCandidate depths[] = {
        {MTLPixelFormatDepth32Float, @"Depth32Float"},
        {MTLPixelFormatDepth32Float_Stencil8, @"Depth32Float_Stencil8"},
        {MTLPixelFormatR32Float, @"R32Float"},
    };
    TemporalResults result;
    for (const DepthCandidate &depth : depths) {
        @autoreleasepool {
            if (!CanRun(probe)) {
                break;
            }
            NSString *name = [NSString stringWithFormat:@"%@ %lux %@", kind, (unsigned long)factor, depth.label];
            bool interpolationPassed = false;
            const bool passed = denoised ?
                RunDenoised(probe, input, output, depth.format, MTLPixelFormatRGBA16Float, name, &interpolationPassed) :
                RunTemporal(probe, input, output, depth.format, name, interpolationPassed);
            result.scaler |= passed;
            result.interpolator |= interpolationPassed;
        }
    }
    return result;
}

} // namespace

int AmethystRunMetalFXProbe(void) {
    @autoreleasepool {
        Probe probe = {};
        probe.device = MTLCreateSystemDefaultDevice();
        if (!probe.device || ![probe.device supportsFamily:MTLGPUFamilyMetal4]) {
            Check(@"device", false, @"Metal 4 device unavailable");
            return 5;
        }
        AmethystM0Log(@"[M0a/MetalFX] %@, OS %@", probe.device.name, NSProcessInfo.processInfo.operatingSystemVersionString);
        NSError *error = nil;
        probe.compiler = [probe.device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
        probe.queue = [probe.device newMTL4CommandQueue];
        probe.transferQueue = [probe.device newCommandQueue];
        if (!probe.compiler || !probe.queue || !probe.transferQueue) {
            Check(@"device", false, [NSString stringWithFormat:@"initialization failed %@", error ?: @""]);
            return 5;
        }

        const Extent output2x = {2 * kInput2x.width, 2 * kInput2x.height};
        const Extent output3x = {3 * kInput3x.width, 3 * kInput3x.height};
        const bool spatial = CanRun(probe) && RunSpatial(probe, kInput2x, output2x, 2, false);
        if (CanRun(probe)) {
            RunSpatial(probe, kInput2x, output2x, 2, true);
        }
        TemporalResults temporal, denoised;
        if (CanRun(probe)) {
            temporal = TemporalCandidates(probe, kInput2x, output2x, 2, false);
        }
        if (CanRun(probe)) {
            denoised = TemporalCandidates(probe, kInput2x, output2x, 2, true);
        }
        if (CanRun(probe) && [MTLFXTemporalDenoisedScalerDescriptor supportsMetal4FX:probe.device]) {
            @autoreleasepool {
                RunDenoised(probe, kInput2x, output2x, MTLPixelFormatDepth32Float, MTLPixelFormatRGBA8Unorm,
                            @"denoised 2x Depth32Float RGBA8Unorm materials", nullptr);
            }
        }
        if (CanRun(probe)) {
            RunSpatial(probe, kInput3x, output3x, 3, false);
        }
        if (CanRun(probe)) {
            RunSpatial(probe, kInput3x, output3x, 3, true);
        }
        if (CanRun(probe)) {
            TemporalCandidates(probe, kInput3x, output3x, 3, false);
        }
        if (CanRun(probe)) {
            TemporalCandidates(probe, kInput3x, output3x, 3, true);
        }
        const int failed = !spatial + !temporal.scaler + !denoised.scaler +
            !temporal.interpolator + !denoised.interpolator;
        AmethystM0Log(@"[M0a/MetalFX] %d of 5 required 2x paths did not pass", failed);
        return probe.timedOut ? -1 : failed;
    }
}
