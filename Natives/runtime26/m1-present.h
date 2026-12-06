#pragma once

#include <stdbool.h>
#include <stdint.h>

#ifdef __OBJC__
#import <Metal/Metal.h>
@class CAMetalLayer;
#endif

#ifdef __cplusplus
extern "C" {
#endif

enum {
    RAYM1PresentCopy = 1,
    RAYM1PresentBilinear = 2,
    RAYM1PresentSpatial = 3,
};

#ifdef __OBJC__
// The display layer is installed and removed by the UIKit main thread.
void RAYM1PresentSetLayer(CAMetalLayer *layer);
bool RAYM1PresentClaim(id<MTLDevice> device);
bool RAYM1PresentIsReady(id<MTLDevice> device);
// On success the presenter owns the GPU release. Otherwise the caller retires the frame.
bool RAYM1PresentPublish(id<MTLTexture> color, id<MTLResidencySet> residency, id<MTLSharedEvent> ready, uint64_t readyValue,
    id<MTLSharedEvent> release, uint64_t releaseValue, uint64_t frameID, uint64_t generation,
    uint32_t outputWidth, uint32_t outputHeight, uint32_t mode);
#endif

bool RAYM1PresentCanScale(uint32_t inputWidth, uint32_t inputHeight,
    uint32_t outputWidth, uint32_t outputHeight, uint32_t mode);
bool RAYM1PresentAcquire(bool pace);
void RAYM1PresentSetActive(bool active, uint64_t generation);
void RAYM1PresentSetBenchmark(bool active);
void RAYM1PresentSetHitchTrace(bool enabled);
bool RAYM1PresentDrainComplete(void);

// Unscheduled frames are retired by the bridge after their Vulkan work finishes.
void RAYM1PresentDropFrame(uint64_t frameID);
void RAYM1PresentFailed(void);

#ifdef __cplusplus
}
#endif
