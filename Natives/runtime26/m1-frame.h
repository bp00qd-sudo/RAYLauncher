#pragma once

#include <stdbool.h>
#include <stdint.h>
#include <vulkan/vulkan_core.h>

#ifdef __cplusplus
extern "C" {
#endif

bool RAYM1FrameClaim(VkDevice device, VkPhysicalDevice physical,
                     PFN_vkGetDeviceProcAddr lookup, PFN_vkGetPhysicalDeviceMemoryProperties memory,
                     uint32_t mode, uint64_t generation);
void RAYM1FrameSetLayer(void *layer);
void RAYM1FrameSetActive(bool active, uint64_t generation);
bool RAYM1FrameConfigure(uint32_t width, uint32_t height, uint32_t mode);
bool RAYM1FrameCanScale(uint32_t width, uint32_t height, uint32_t outputWidth, uint32_t outputHeight);
bool RAYM1FrameAcquire(bool pace);
void RAYM1FrameSetBenchmark(bool active);
bool RAYM1FrameBegin(uint32_t width, uint32_t height, uint32_t mode, uint64_t generation, uint64_t values[5]);
void RAYM1FrameAbort(uint64_t ticket, bool discarded);
void RAYM1FrameObserveSubmit(uint32_t count, const VkSubmitInfo2 *submits, VkResult result, uint64_t generation);
bool RAYM1FrameDrainComplete(void);
bool RAYM1FrameRetireDevice(VkDevice device);
void RAYM1FrameClose(void);

#ifdef __cplusplus
}
#endif
