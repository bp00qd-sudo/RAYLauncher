#ifndef RAY_M0B_FRAME_H
#define RAY_M0B_FRAME_H

#include <stdbool.h>
#include <vulkan/vulkan_core.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct RAYM0bFrameTicket {
    uint64_t id;
    VkImage color;
    VkImage depth;
    VkSemaphore ready;
    VkSemaphore released;
    uint64_t depthDoneValue;
    uint64_t readyValue;
    uint64_t waitReleaseValue;
    bool initialize;
} RAYM0bFrameTicket;

bool RAYM0bFrameBegin(VkPhysicalDevice physicalDevice, VkDevice device,
                      PFN_vkGetDeviceProcAddr getDeviceProcAddr,
                      PFN_vkGetPhysicalDeviceMemoryProperties getMemoryProperties,
                      bool verifyReuse, uint32_t mode, uint64_t generation, VkFormat colorFormat, VkFormat depthFormat,
                      uint32_t width, uint32_t height, RAYM0bFrameTicket *out);
void RAYM0bFrameAbort(uint64_t id, bool recordingDiscarded);
void RAYM0bFrameRecording(uint64_t id, uintptr_t commands, bool color, bool discarded);
void RAYM0bFrameSetEnhancement(uint64_t id, uint32_t mode, uint64_t worldFrame, const float *worldToClip,
                               const double *cameraPosition, const float *lightDirection);
void RAYM0bFrameMarkHandoff(uint64_t id, VkCommandBuffer commands, bool afterCopy, uint64_t generation);
void RAYM0bFrameObserveSubmit(uint32_t count, const VkSubmitInfo2 *submits, VkResult result,
                              bool allowMetal, uint64_t activeGeneration);
void RAYM0bFrameCancelReuse(uint64_t inactiveGeneration);
bool RAYM0bFrameDrainComplete(bool logPending);
bool RAYM0bFrameRetireDevice(VkDevice device);

#ifdef __cplusplus
}
#endif

#endif
