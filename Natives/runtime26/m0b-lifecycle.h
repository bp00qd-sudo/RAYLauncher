#pragma once

#include <stdbool.h>
#include <stdint.h>
#include <vulkan/vulkan_core.h>

#ifdef __cplusplus
extern "C" {
#endif

void RAYM0bLifecycleRegisterDevice(VkDevice device, PFN_vkGetDeviceProcAddr lookup, bool presentFencesEnabled);
// Before destroying the device, release owned fences once their work is terminal.
bool RAYM0bLifecycleForgetDevice(VkDevice device);
void RAYM0bLifecycleRecordQueue(VkDevice device, VkQueue queue);
VkResult RAYM0bLifecyclePresent(VkQueue queue, const VkPresentInfoKHR *info, PFN_vkQueuePresentKHR present);

void RAYM0bLifecycleSetActive(uint64_t generation);
// UIKit can commit prepared markers while foreground-inactive. The caller has
// closed admission and confirmed that previously admitted Vulkan calls returned.
// Both deadlines are absolute CLOCK_MONOTONIC times.
bool RAYM0bLifecycleCommitMarkers(uint64_t generation, uint64_t deadlineNs);
// Called after CPU admission drains. deadlineNs is an absolute CLOCK_MONOTONIC time.
bool RAYM0bLifecycleWaitForMarkers(uint64_t generation, uint64_t deadlineNs, bool metalOwner);
bool RAYM0bLifecycleCaptureAllowed(void);
bool RAYM0bLifecycleMetalOwnerReady(void);
void RAYM0bLifecycleDisableCapture(const char *reason);

#ifdef __cplusplus
}
#endif
