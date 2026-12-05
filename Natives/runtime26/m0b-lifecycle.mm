#import <Metal/Metal.h>

#include "m0b-lifecycle.h"
#include <vulkan/vulkan_metal.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <dispatch/dispatch.h>
#include <memory>
#include <mutex>
#include <thread>
#include <utility>
#include <vector>
#include <pthread.h>
#include <stdio.h>
#include <time.h>

namespace {

constexpr size_t presentFenceCount = 16;
constexpr uint64_t markerPreparationNs = 30000000;

enum class FenceState { Free, Reserved, Pending };

struct PresentFence {
    VkFence handle = VK_NULL_HANDLE;
    FenceState state = FenceState::Free;
};

struct MarkerStatus {
    std::atomic<bool> scheduled{false};
    std::atomic<bool> completed{false};
    std::atomic<bool> failed{false};
};

struct QueueMarker {
    id<MTLCommandBuffer> buffer = nil;
    std::shared_ptr<MarkerStatus> status;
    uint64_t preparedAtNs = 0;
};

struct Queue {
    id<MTLCommandQueue> metal = nil;
    std::vector<VkQueue> aliases;
    QueueMarker prepared;
    bool preparing = false;
};

struct Device {
    VkDevice handle = VK_NULL_HANDLE;
    PFN_vkExportMetalObjectsEXT exportMetal = nullptr;
    PFN_vkDestroyFence destroyFence = nullptr;
    PFN_vkGetFenceStatus fenceStatus = nullptr;
    PFN_vkResetFences resetFences = nullptr;
    std::array<PresentFence, presentFenceCount> fences;
    std::vector<std::shared_ptr<Queue>> queues;
    std::vector<QueueMarker> submittedMarkers;
    uint64_t markerGeneration = 0;
    bool presentFences = false;
    bool presentGap = false;
    bool queueGap = false;
    std::atomic<bool> captureAllowed{true};
};

std::mutex lifecycleMutex;
std::condition_variable markerPrepared;
std::shared_ptr<Device> currentDevice;
bool foreground = false;
uint64_t activeGeneration = 0;

std::shared_ptr<Device> deviceSnapshot() {
    std::lock_guard lock(lifecycleMutex);
    return currentDevice;
}

void disableCapture(const std::shared_ptr<Device> &device, const char *reason) {
    if (device && device->captureAllowed.exchange(false)) {
        fprintf(stderr, "[Vulkan Lifecycle] M0b capture disabled: %s\n", reason);
    }
}

void markPresentGap(const std::shared_ptr<Device> &device, const char *reason) {
    {
        std::lock_guard lock(lifecycleMutex);
        device->presentGap = true;
    }
    disableCapture(device, reason);
}

uint64_t monotonicNs() {
    timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return uint64_t(now.tv_sec) * 1000000000 + now.tv_nsec;
}

// Called with the state lock held. The worker may block allocating a command
// buffer from a busy queue. It never enqueues or commits that buffer.
void prepareMarker(const std::shared_ptr<Device> &device, const std::shared_ptr<Queue> &queue) {
    if (queue->prepared.buffer || queue->preparing) return;
    queue->preparing = true;
    auto trackedDevice = device;
    auto trackedQueue = queue;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            QueueMarker marker;
            id<MTLCommandQueue> metal = trackedQueue->metal;
            id<MTLBuffer> scratch = [metal.device newBufferWithLength:4 options:MTLResourceStorageModePrivate];
            if (scratch) {
                marker.buffer = [metal commandBuffer];
                id<MTLBlitCommandEncoder> blit = [marker.buffer blitCommandEncoder];
                if (blit) {
                    [blit fillBuffer:scratch range:NSMakeRange(0, 4) value:0xA5];
                    [blit endEncoding];
                    marker.buffer.label = @"RAYLauncher foreground queue tail";
                    auto status = std::make_shared<MarkerStatus>();
                    marker.status = status;
                    [marker.buffer addScheduledHandler:^(id<MTLCommandBuffer> buffer) {
                        (void)buffer;
                        status->scheduled.store(true);
                    }];
                    [marker.buffer addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
                        (void)scratch.length;
                        if (buffer.status == MTLCommandBufferStatusCompleted) {
                            status->scheduled.store(true);
                            status->completed.store(true);
                        } else {
                            status->failed.store(true);
                        }
                    }];
                } else {
                    marker.buffer = nil;
                }
            }
            {
                std::lock_guard lock(lifecycleMutex);
                trackedQueue->preparing = false;
                if (currentDevice == trackedDevice) {
                    marker.preparedAtNs = monotonicNs();
                    trackedQueue->prepared = std::move(marker);
                }
            }
            markerPrepared.notify_all();
        }
    });
}

// Reserve an unsignaled fence. Poll and reset pending fences without holding the
// state lock. A failed or unconfirmed present can leave a fence pending forever.
PresentFence *reserveFence(const std::shared_ptr<Device> &device) {
    {
        std::lock_guard lock(lifecycleMutex);
        for (PresentFence &fence : device->fences) {
            if (fence.state == FenceState::Free) {
                fence.state = FenceState::Reserved;
                return &fence;
            }
        }
    }
    for (PresentFence &fence : device->fences) {
        {
            std::lock_guard lock(lifecycleMutex);
            if (fence.state != FenceState::Pending) continue;
            fence.state = FenceState::Reserved;
        }
        if (device->fenceStatus(device->handle, fence.handle) == VK_SUCCESS &&
            device->resetFences(device->handle, 1, &fence.handle) == VK_SUCCESS) {
            return &fence;
        }
        std::lock_guard lock(lifecycleMutex);
        fence.state = FenceState::Pending;
    }
    return nullptr;
}

bool hasPresentFence(const VkPresentInfoKHR *info) {
    for (auto *next = static_cast<const VkBaseInStructure *>(info->pNext); next; next = next->pNext) {
        if (next->sType == VK_STRUCTURE_TYPE_SWAPCHAIN_PRESENT_FENCE_INFO_KHR) return true;
    }
    return false;
}

} // namespace

void RAYM0bLifecycleRegisterDevice(VkDevice handle, PFN_vkGetDeviceProcAddr lookup, bool presentFencesEnabled) {
    auto device = std::make_shared<Device>();
    device->handle = handle;
    device->exportMetal = reinterpret_cast<PFN_vkExportMetalObjectsEXT>(lookup(handle, "vkExportMetalObjectsEXT"));
    if (presentFencesEnabled) {
        auto createFence = reinterpret_cast<PFN_vkCreateFence>(lookup(handle, "vkCreateFence"));
        device->destroyFence = reinterpret_cast<PFN_vkDestroyFence>(lookup(handle, "vkDestroyFence"));
        device->fenceStatus = reinterpret_cast<PFN_vkGetFenceStatus>(lookup(handle, "vkGetFenceStatus"));
        device->resetFences = reinterpret_cast<PFN_vkResetFences>(lookup(handle, "vkResetFences"));
        device->presentFences = createFence && device->destroyFence && device->fenceStatus && device->resetFences;
        if (device->presentFences) {
            const VkFenceCreateInfo info{VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, nullptr, 0};
            for (PresentFence &fence : device->fences) {
                if (createFence(handle, &info, nullptr, &fence.handle) != VK_SUCCESS) {
                    fence.handle = VK_NULL_HANDLE;
                    device->presentFences = false;
                    break;
                }
            }
        }
    }
    bool installed;
    {
        std::lock_guard lock(lifecycleMutex);
        installed = !currentDevice;
        if (installed) currentDevice = device;
    }
    if (!installed || !device->presentFences) {
        for (PresentFence &fence : device->fences) {
            if (fence.handle) device->destroyFence(handle, fence.handle, nullptr);
            fence.handle = VK_NULL_HANDLE;
        }
    }
    if (!installed) {
        auto existing = deviceSnapshot();
        if (existing) markPresentGap(existing, "more than one Vulkan device");
    } else if (!device->exportMetal || !device->presentFences) {
        disableCapture(device, "Metal queue export or present fences unavailable");
    }
    fprintf(stderr, "[Vulkan Lifecycle] Registered Vulkan device: queue export=%s present fences=%zu\n",
            device->exportMetal ? "yes" : "no", device->presentFences && installed ? presentFenceCount : 0);
}

bool RAYM0bLifecycleForgetDevice(VkDevice handle) {
    auto device = deviceSnapshot();
    if (!device || device->handle != handle) return true;
    // The caller owns Vulkan device teardown. A failed present may never
    // signal its fence, so retain the device if any owned fence is unresolved.
    for (const PresentFence &fence : device->fences) {
        if (fence.state == FenceState::Reserved ||
            (fence.state == FenceState::Pending && device->fenceStatus(handle, fence.handle) != VK_SUCCESS)) {
            disableCapture(device, "retained Vulkan device with unresolved present fences");
            return false;
        }
    }
    {
        std::lock_guard lock(lifecycleMutex);
        if (currentDevice != device) return false;
        currentDevice.reset();
    }
    for (PresentFence &fence : device->fences) {
        if (fence.handle) device->destroyFence(handle, fence.handle, nullptr);
    }
    return true;
}

void RAYM0bLifecycleRecordQueue(VkDevice handle, VkQueue vkQueue) {
    auto device = deviceSnapshot();
    if (!device || device->handle != handle || !device->exportMetal) return;
    if (!vkQueue) {
        {
            std::lock_guard lock(lifecycleMutex);
            device->queueGap = true;
        }
        disableCapture(device, "Vulkan queue enumeration failed");
        return;
    }
    VkExportMetalCommandQueueInfoEXT metal{VK_STRUCTURE_TYPE_EXPORT_METAL_COMMAND_QUEUE_INFO_EXT, nullptr, vkQueue, nil};
    VkExportMetalObjectsInfoEXT info{VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT, &metal};
    device->exportMetal(handle, &info);
    if (!metal.mtlCommandQueue) {
        {
            std::lock_guard lock(lifecycleMutex);
            device->queueGap = true;
        }
        disableCapture(device, "MoltenVK did not export a live queue");
        return;
    }
    std::lock_guard lock(lifecycleMutex);
    if (device != currentDevice) return;
    for (const auto &queue : device->queues) {
        if (queue->metal == metal.mtlCommandQueue) {
            queue->aliases.push_back(vkQueue);
            return;
        }
    }
    auto queue = std::make_shared<Queue>();
    queue->metal = metal.mtlCommandQueue;
    queue->aliases.push_back(vkQueue);
    device->queues.push_back(queue);
    if (foreground) prepareMarker(device, queue);
}

VkResult RAYM0bLifecyclePresent(VkQueue queue, const VkPresentInfoKHR *info, PFN_vkQueuePresentKHR present) {
    auto device = deviceSnapshot();
    if (!device || !device->presentFences || !info || !info->swapchainCount) return present(queue, info);
    bool knownQueue = false;
    {
        std::lock_guard lock(lifecycleMutex);
        for (const auto &registered : device->queues) {
            for (VkQueue alias : registered->aliases) knownQueue |= alias == queue;
        }
    }
    if (!knownQueue || hasPresentFence(info) || info->swapchainCount > presentFenceCount) {
        markPresentGap(device, "present uses an untracked queue, caller fence chain, or exceeds the fence pool");
        return present(queue, info);
    }
    std::array<PresentFence *, presentFenceCount> reserved;
    std::array<VkFence, presentFenceCount> handles;
    uint32_t count = 0;
    for (; count < info->swapchainCount; ++count) {
        reserved[count] = reserveFence(device);
        if (!reserved[count]) break;
        handles[count] = reserved[count]->handle;
    }
    if (count != info->swapchainCount) {
        {
            std::lock_guard lock(lifecycleMutex);
            for (uint32_t i = 0; i < count; ++i) reserved[i]->state = FenceState::Free;
        }
        markPresentGap(device, "present fence pool exhausted");
        return present(queue, info);
    }
    VkSwapchainPresentFenceInfoKHR fences{VK_STRUCTURE_TYPE_SWAPCHAIN_PRESENT_FENCE_INFO_KHR,
                                        info->pNext, count, handles.data()};
    VkPresentInfoKHR augmented = *info;
    augmented.pNext = &fences;
    VkResult result = present(queue, &augmented);
    bool accepted = result == VK_SUCCESS || result == VK_SUBOPTIMAL_KHR;
    if (accepted && info->pResults) {
        for (uint32_t i = 0; i < count; ++i) {
            accepted &= info->pResults[i] == VK_SUCCESS || info->pResults[i] == VK_SUBOPTIMAL_KHR;
        }
    }
    {
        std::lock_guard lock(lifecycleMutex);
        for (uint32_t i = 0; i < count; ++i) reserved[i]->state = FenceState::Pending;
    }
    if (!accepted) {
        markPresentGap(device, "Vulkan present returned an error with fence ownership uncertain");
    }
    return result;
}

void RAYM0bLifecycleSetActive(uint64_t generation) {
    std::vector<QueueMarker> retired;
    std::lock_guard lock(lifecycleMutex);
    if (generation < activeGeneration) return;
    activeGeneration = generation;
    foreground = true;
    if (!currentDevice) return;
    currentDevice->presentGap = false;
    retired.swap(currentDevice->submittedMarkers);
    for (const auto &queue : currentDevice->queues) prepareMarker(currentDevice, queue);
}

bool RAYM0bLifecycleCommitMarkers(uint64_t generation, uint64_t deadlineNs) {
    if (!pthread_main_np()) return false;
    const uint64_t preparationDeadline = std::min(deadlineNs, monotonicNs() + markerPreparationNs);
    std::vector<QueueMarker> markers;
    {
        std::unique_lock lock(lifecycleMutex);
        if (generation < activeGeneration) return false;
        const auto device = currentDevice;
        if (!foreground) return !device || (device->markerGeneration == generation && !device->submittedMarkers.empty());
        foreground = false;
        if (!device) return true;
        const auto queues = device->queues;
        if (queues.empty() || device->queueGap) {
            fprintf(stderr, "[Vulkan Lifecycle] Scene %llu has incomplete queue marker coverage\n",
                    static_cast<unsigned long long>(generation));
            return false;
        }
        std::vector<bool> retried(queues.size());
        // Command buffer allocation may block if the Metal queue is full. The
        // waiting thread uses a single deadline and never allocates on UIKit.
        for (;;) {
            if (currentDevice != device || device->queueGap || generation < activeGeneration || foreground ||
                device->queues.size() != queues.size()) {
                fprintf(stderr, "[Vulkan Lifecycle] Scene %llu queue coverage changed during marker preparation\n",
                        static_cast<unsigned long long>(generation));
                return false;
            }
            size_t ready = 0;
            const uint64_t now = monotonicNs();
            for (size_t i = 0; i < queues.size(); ++i) {
                const auto &queue = queues[i];
                if (queue->prepared.buffer && queue->prepared.preparedAtNs <= preparationDeadline) {
                    ++ready;
                } else if (!queue->preparing && now < preparationDeadline) {
                    if (retried[i]) {
                        fprintf(stderr, "[Vulkan Lifecycle] Scene %llu queue marker preparation failed (%zu/%zu ready)\n",
                                static_cast<unsigned long long>(generation), ready, queues.size());
                        return false;
                    }
                    retried[i] = true;
                    prepareMarker(device, queue);
                }
            }
            if (ready == queues.size()) break;
            if (now >= preparationDeadline) {
                fprintf(stderr, "[Vulkan Lifecycle] Scene %llu queue marker preparation timed out (%zu/%zu ready)\n",
                        static_cast<unsigned long long>(generation), ready, queues.size());
                return false;
            }
            markerPrepared.wait_for(lock, std::chrono::nanoseconds(preparationDeadline - now));
        }
        markers.reserve(queues.size());
        for (const auto &queue : queues) {
            markers.push_back(std::move(queue->prepared));
            queue->prepared = {};
        }
        device->submittedMarkers = markers;
        device->markerGeneration = generation;
    }
    // UIKit serializes these commits with sceneDidEnterBackground. Workers
    // never commit so a late preparation cannot submit to a background queue.
    for (const QueueMarker &marker : markers) [marker.buffer commit];
    return true;
}

bool RAYM0bLifecycleWaitForMarkers(uint64_t generation, uint64_t deadlineNs, bool metalOwner) {
    std::shared_ptr<Device> device;
    std::vector<QueueMarker> markers;
    std::array<VkFence, presentFenceCount> pending;
    size_t pendingCount = 0;
    bool covered;
    {
        std::lock_guard lock(lifecycleMutex);
        if (generation < activeGeneration) return false;
        foreground = false;
        device = currentDevice;
        if (!device) return true;
        if (device->markerGeneration == generation) markers = device->submittedMarkers;
        covered = !markers.empty() && !device->queueGap && device->presentFences && !device->presentGap;
        for (const PresentFence &fence : device->fences) {
            if (fence.state == FenceState::Pending) pending[pendingCount++] = fence.handle;
            if (fence.state == FenceState::Reserved) covered = false;
        }
    }
    const size_t ownPresents = pendingCount;
    bool scheduled = false;
    bool completed = false;
    bool failed = false;
    // Take one nonblocking status snapshot even if UIKit consumed the waiting
    // budget between callbacks. Only further polling waits on the deadline.
    for (;;) {
        scheduled = !markers.empty();
        completed = !markers.empty();
        for (const QueueMarker &marker : markers) {
            scheduled &= marker.status->scheduled.load();
            completed &= marker.status->completed.load();
            failed |= marker.status->failed.load();
        }
        for (size_t i = 0; i < pendingCount;) {
            VkResult status = device->fenceStatus(device->handle, pending[i]);
            if (status == VK_SUCCESS) {
                pending[i] = pending[--pendingCount];
            } else {
                failed |= status != VK_NOT_READY;
                ++i;
            }
        }
        if (((metalOwner ? completed : scheduled) && !pendingCount) || failed) break;
        uint64_t now = monotonicNs();
        if (now >= deadlineNs || (markers.empty() && !pendingCount)) break;
        const uint64_t left = deadlineNs - now;
        std::this_thread::sleep_for(std::chrono::nanoseconds(left < 1000000 ? left : 1000000));
    }
    const bool drained = covered && (metalOwner ? completed : scheduled) && !pendingCount && !failed;
    fprintf(stderr, "[Vulkan Lifecycle] Scene %llu markers scheduled=%s (%zu queues), present fences=%zu/%zu, "
            "complete=%s, owner=%s markers completed=%s\n",
            static_cast<unsigned long long>(generation), scheduled && !failed ? "yes" : "no", markers.size(),
            ownPresents - pendingCount, ownPresents, drained ? "yes" : "no", metalOwner ? "metal" : "vulkan",
            completed && !failed ? "yes" : "no");
    if (!drained) disableCapture(device, "background marker or present fence coverage incomplete");
    return drained;
}

bool RAYM0bLifecycleCaptureAllowed(void) {
    std::lock_guard lock(lifecycleMutex);
    return currentDevice && !currentDevice->queues.empty() && currentDevice->captureAllowed.load();
}

bool RAYM0bLifecycleMetalOwnerReady(void) {
    std::lock_guard lock(lifecycleMutex);
    return foreground && currentDevice && currentDevice->exportMetal && !currentDevice->queues.empty() &&
        !currentDevice->queueGap && currentDevice->presentFences && !currentDevice->presentGap &&
        currentDevice->captureAllowed.load();
}

void RAYM0bLifecycleDisableCapture(const char *reason) {
    disableCapture(deviceSnapshot(), reason);
}
