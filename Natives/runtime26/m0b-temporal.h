#pragma once

#import <Metal/Metal.h>

NS_ASSUME_NONNULL_BEGIN

// Encode on the render thread and serialize uses of this scaler on one GPU queue.
@interface RAYM0bTemporal : NSObject

@property(nonatomic, strong, readonly) id<MTLTexture> color;
@property(nonatomic, strong, readonly) id<MTLTexture> motion;
@property(nonatomic, strong, readonly) id<MTLTexture> reactiveMask;
@property(nonatomic, strong, readonly) id<MTLTexture> depth;
@property(nonatomic, strong, readonly) id<MTLTexture> output;

- (instancetype)init NS_UNAVAILABLE;
- (nullable instancetype)initWithDevice:(id<MTLDevice>)device
                           depthLibrary:(id<MTLLibrary>)library
                                  width:(NSUInteger)width
                                 height:(NSUInteger)height
                            depthFormat:(MTLPixelFormat)depthFormat;

- (void)addAllocationsToResidencySet:(id<MTLResidencySet>)residency;
- (BOOL)prepareDepthFrom:(id<MTLTexture>)source
                    into:(id<MTL4CommandBuffer>)commands
              retainedBy:(NSMutableArray *)inFlight;
- (void)encodeInto:(id<MTL4CommandBuffer>)commands reset:(BOOL)reset
           jitterX:(float)jitterX jitterY:(float)jitterY;

@end

NS_ASSUME_NONNULL_END
