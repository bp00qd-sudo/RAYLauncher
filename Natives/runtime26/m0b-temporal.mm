#import "m0b-temporal.h"

#import <MetalFX/MetalFX.h>

#include <cstdint>
#include <cstdio>

namespace {

id<MTLTexture> newTexture(id<MTLDevice> device, NSUInteger width, NSUInteger height,
                          MTLPixelFormat format, MTLTextureUsage usage, NSString *label) {
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
        width:width height:height mipmapped:NO];
    descriptor.storageMode = MTLStorageModePrivate;
    descriptor.usage = usage;
    id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];
    texture.label = label;
    return texture;
}

} // namespace

@implementation RAYM0bTemporal {
    id<MTL4FXTemporalScaler> _scaler;
    id<MTLRenderPipelineState> _depthPipeline;
    id<MTLDepthStencilState> _depthState;
    id<MTLBuffer> _inputSize;
}

- (nullable instancetype)initWithDevice:(id<MTLDevice>)device
                           depthLibrary:(id<MTLLibrary>)library
                                  width:(NSUInteger)width
                                 height:(NSUInteger)height
                            depthFormat:(MTLPixelFormat)depthFormat {
    self = [super init];
    if (!self || width < 2 || height < 2 ||
            (depthFormat != MTLPixelFormatDepth32Float && depthFormat != MTLPixelFormatDepth32Float_Stencil8)) {
        return nil;
    }
    if (![MTLFXTemporalScalerDescriptor supportsMetal4FX:device]) {
        fprintf(stderr, "[M0b Temporal] MetalFX temporal scaling unavailable\n");
        return nil;
    }

    const NSUInteger inputWidth = width / 2;
    const NSUInteger inputHeight = height / 2;
    MTLFXTemporalScalerDescriptor *descriptor = [MTLFXTemporalScalerDescriptor new];
    descriptor.inputWidth = inputWidth;
    descriptor.inputHeight = inputHeight;
    descriptor.outputWidth = inputWidth * 2;
    descriptor.outputHeight = inputHeight * 2;
    descriptor.colorTextureFormat = MTLPixelFormatRGBA16Float;
    descriptor.motionTextureFormat = MTLPixelFormatRG16Float;
    descriptor.depthTextureFormat = depthFormat;
    descriptor.outputTextureFormat = MTLPixelFormatRGBA16Float;
    descriptor.reactiveMaskTextureEnabled = YES;
    descriptor.reactiveMaskTextureFormat = MTLPixelFormatR8Unorm;
    descriptor.requiresSynchronousInitialization = YES;

    NSError *error = nil;
    id<MTL4Compiler> compiler = [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
    if (!compiler) {
        fprintf(stderr, "[M0b Temporal] Metal 4 compiler unavailable: %s\n", error.localizedDescription.UTF8String ?: "unknown");
        return nil;
    }
    _scaler = [descriptor newTemporalScalerWithDevice:device compiler:compiler];
    if (!_scaler) {
        fprintf(stderr, "[M0b Temporal] MetalFX rejected %lux%lu to %lux%lu, depth format %lu\n",
                (unsigned long)inputWidth, (unsigned long)inputHeight,
                (unsigned long)descriptor.outputWidth, (unsigned long)descriptor.outputHeight,
                (unsigned long)depthFormat);
        return nil;
    }

    const MTLTextureUsage computeInput = MTLTextureUsageShaderWrite;
    _color = newTexture(device, inputWidth, inputHeight, descriptor.colorTextureFormat,
                        _scaler.colorTextureUsage | computeInput, @"M0b temporal color");
    _motion = newTexture(device, inputWidth, inputHeight, descriptor.motionTextureFormat,
                         _scaler.motionTextureUsage | computeInput, @"M0b temporal motion");
    _reactiveMask = newTexture(device, inputWidth, inputHeight, descriptor.reactiveMaskTextureFormat,
                               _scaler.reactiveMaskTextureUsage | computeInput, @"M0b temporal reactive mask");
    _depth = newTexture(device, inputWidth, inputHeight, depthFormat,
                        _scaler.depthTextureUsage | MTLTextureUsageRenderTarget, @"M0b temporal depth");
    _output = newTexture(device, descriptor.outputWidth, descriptor.outputHeight, descriptor.outputTextureFormat,
                         _scaler.outputTextureUsage | MTLTextureUsageShaderRead, @"M0b temporal output");

    const uint32_t dimensions[] = {static_cast<uint32_t>(inputWidth), static_cast<uint32_t>(inputHeight)};
    _inputSize = [device newBufferWithBytes:dimensions length:sizeof(dimensions) options:MTLResourceStorageModeShared];
    if (!_color || !_motion || !_reactiveMask || !_depth || !_output || !_inputSize) {
        fprintf(stderr, "[M0b Temporal] Input or output allocation failed\n");
        return nil;
    }

    MTL4LibraryFunctionDescriptor *vertex = [MTL4LibraryFunctionDescriptor new];
    vertex.library = library;
    vertex.name = @"m0bDepthTriangle";
    MTL4LibraryFunctionDescriptor *fragment = [MTL4LibraryFunctionDescriptor new];
    fragment.library = library;
    fragment.name = @"m0bReduceDepth";
    MTL4RenderPipelineDescriptor *depthPipeline = [MTL4RenderPipelineDescriptor new];
    depthPipeline.label = @"M0b Reverse-Z depth reduction";
    depthPipeline.vertexFunctionDescriptor = vertex;
    depthPipeline.fragmentFunctionDescriptor = fragment;
    depthPipeline.rasterizationEnabled = YES;
    _depthPipeline = [compiler newRenderPipelineStateWithDescriptor:depthPipeline compilerTaskOptions:nil error:&error];
    MTLDepthStencilDescriptor *depthState = [MTLDepthStencilDescriptor new];
    depthState.depthWriteEnabled = YES;
    depthState.depthCompareFunction = MTLCompareFunctionAlways;
    _depthState = [device newDepthStencilStateWithDescriptor:depthState];
    if (!_depthPipeline || !_depthState) {
        fprintf(stderr, "[M0b Temporal] Depth pipeline creation failed: %s\n", error.localizedDescription.UTF8String ?: "unknown");
        return nil;
    }

    _scaler.colorTexture = _color;
    _scaler.motionTexture = _motion;
    _scaler.reactiveMaskTexture = _reactiveMask;
    _scaler.depthTexture = _depth;
    _scaler.outputTexture = _output;
    _scaler.inputContentWidth = inputWidth;
    _scaler.inputContentHeight = inputHeight;
    _scaler.depthReversed = YES;
    _scaler.preExposure = 1.0f;
    _scaler.motionVectorScaleX = 1.0f;
    _scaler.motionVectorScaleY = 1.0f;
    return self;
}

- (void)addAllocationsToResidencySet:(id<MTLResidencySet>)residency {
    [residency addAllocation:_color];
    [residency addAllocation:_motion];
    [residency addAllocation:_reactiveMask];
    [residency addAllocation:_depth];
    [residency addAllocation:_output];
    [residency addAllocation:_inputSize];
}

- (BOOL)prepareDepthFrom:(id<MTLTexture>)source into:(id<MTL4CommandBuffer>)commands
              retainedBy:(NSMutableArray *)inFlight {
    MTL4ArgumentTableDescriptor *argumentDescriptor = [MTL4ArgumentTableDescriptor new];
    argumentDescriptor.maxBufferBindCount = 1;
    argumentDescriptor.maxTextureBindCount = 1;
    NSError *error = nil;
    id<MTL4ArgumentTable> arguments = [_depth.device newArgumentTableWithDescriptor:argumentDescriptor error:&error];
    if (!arguments) {
        fprintf(stderr, "[M0b Temporal] Depth arguments unavailable: %s\n", error.localizedDescription.UTF8String ?: "unknown");
        return NO;
    }
    [arguments setAddress:_inputSize.gpuAddress atIndex:0];
    [arguments setTexture:source.gpuResourceID atIndex:0];

    MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
    pass.depthAttachment.texture = _depth;
    pass.depthAttachment.loadAction = MTLLoadActionDontCare;
    pass.depthAttachment.storeAction = MTLStoreActionStore;
    if (_depth.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) {
        pass.stencilAttachment.texture = _depth;
        pass.stencilAttachment.loadAction = MTLLoadActionDontCare;
        pass.stencilAttachment.storeAction = MTLStoreActionDontCare;
    }
    id<MTL4RenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    if (!encoder) return NO;

    [inFlight addObject:arguments];
    const MTLViewport viewport = {0.0, 0.0, static_cast<double>(_depth.width), static_cast<double>(_depth.height), 0.0, 1.0};
    [encoder setRenderPipelineState:_depthPipeline];
    [encoder setDepthStencilState:_depthState];
    [encoder setViewport:viewport];
    [encoder setArgumentTable:arguments atStages:MTLRenderStageFragment];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
    [encoder endEncoding];
    return YES;
}

- (void)encodeInto:(id<MTL4CommandBuffer>)commands reset:(BOOL)reset
           jitterX:(float)jitterX jitterY:(float)jitterY {
    _scaler.reset = reset;
    _scaler.jitterOffsetX = jitterX;
    _scaler.jitterOffsetY = jitterY;
    [_scaler encodeToCommandBuffer:commands];
}

@end
