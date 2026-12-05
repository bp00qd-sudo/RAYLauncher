#import <Metal/Metal.h>
#include <simd/simd.h>

struct RAYM0bCamera {
    simd_float4x4 worldToClip;
    simd_double3 position;
    simd_float3 sun;
    uint64_t worldFrame;
};

@interface RAYM0bEnhancement : NSObject
- (instancetype)initWithDevice:(id<MTLDevice>)device width:(NSUInteger)width height:(NSUInteger)height mode:(uint32_t)mode;
- (id<MTLBuffer>)encodeColor:(id<MTLTexture>)color
                       depth:(id<MTLTexture>)depth
                      camera:(const RAYM0bCamera &)camera
                      ticket:(uint64_t)ticket
                        into:(id<MTL4CommandBuffer>)commands
                  retainedBy:(NSMutableArray *)resources;
- (void)recordReadback:(id<MTLBuffer>)readback ticket:(uint64_t)ticket gpuMs:(double)gpuMs;
@end
