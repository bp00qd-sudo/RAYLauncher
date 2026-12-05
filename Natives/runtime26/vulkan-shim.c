#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

#include "jni.h"
#include "vulkan/vulkan_core.h"

#define EXPORT __attribute__((visibility("default")))

// The bundled headers predate Vulkan 1.3. This shim only forwards the pointer.
typedef struct VkSubmitInfo2 VkSubmitInfo2;
typedef VkResult (VKAPI_PTR *PFN_vkQueueSubmit2)(VkQueue, uint32_t, const VkSubmitInfo2 *, VkFence);

static struct {
    PFN_vkGetInstanceProcAddr vkGetInstanceProcAddr;
    PFN_vkGetDeviceProcAddr vkGetDeviceProcAddr;
    PFN_vkAcquireNextImageKHR vkAcquireNextImageKHR;
    PFN_vkAcquireNextImage2KHR vkAcquireNextImage2KHR;
    PFN_vkQueueSubmit vkQueueSubmit;
    PFN_vkQueueSubmit2 vkQueueSubmit2;
    PFN_vkQueueSubmit2 vkQueueSubmit2KHR;
    PFN_vkQueuePresentKHR vkQueuePresentKHR;
    PFN_vkQueueWaitIdle vkQueueWaitIdle;
    PFN_vkDeviceWaitIdle vkDeviceWaitIdle;
} driver;

// UIKit owns scene changes. Admission and the in-flight count share a single
// CAS so a caller cannot slip in after the scene has closed the gate.
#define CLOSED (UINT64_C(1) << 31)
#define RESTART_REQUIRED (UINT64_C(1) << 30)
#define CALL_COUNT_MASK (RESTART_REQUIRED - 1)
#define GENERATION_STEP (UINT64_C(1) << 32)

static _Atomic uint64_t scene = CLOSED;
static pthread_mutex_t stateMutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t stateChanged = PTHREAD_COND_INITIALIZER;

EXPORT bool RAYVulkanInitialize(const char *driverPath) {
    // Initialize once on UIKit before the JVM or SDL resolves Vulkan symbols.
    static void *library;
    if (library) return true;

    void *candidate = dlopen(driverPath, RTLD_NOW | RTLD_LOCAL | RTLD_FIRST);
    if (!candidate) {
        fprintf(stderr, "[Vulkan Shim] Could not load %s: %s\n", driverPath, dlerror());
        return false;
    }

#define LOAD(name) do { \
        driver.name = (__typeof__(driver.name))dlsym(candidate, #name); \
        if (!driver.name) { \
            fprintf(stderr, "[Vulkan Shim] Missing %s in %s\n", #name, driverPath); \
            dlclose(candidate); \
            memset(&driver, 0, sizeof(driver)); \
            return false; \
        } \
    } while (0)
    LOAD(vkGetInstanceProcAddr);
    LOAD(vkGetDeviceProcAddr);
    LOAD(vkAcquireNextImageKHR);
    LOAD(vkAcquireNextImage2KHR);
    LOAD(vkQueueSubmit);
    LOAD(vkQueueSubmit2);
    LOAD(vkQueueSubmit2KHR);
    LOAD(vkQueuePresentKHR);
    LOAD(vkQueueWaitIdle);
    LOAD(vkDeviceWaitIdle);
#undef LOAD

    library = candidate;
    fprintf(stderr, "[Vulkan Shim] Loaded official MoltenVK at %s\n", driverPath);
    return true;
}

static void notifyWaiters(void) {
    pthread_mutex_lock(&stateMutex);
    pthread_cond_broadcast(&stateChanged);
    pthread_mutex_unlock(&stateMutex);
}

EXPORT bool RAYVulkanSetActive(bool active) {
    uint64_t current = atomic_load(&scene);
    uint64_t next;
    do {
        if (current & RESTART_REQUIRED) return false;
        if (active == !(current & CLOSED)) return true;
        next = (current + GENERATION_STEP) ^ CLOSED;
    } while (!atomic_compare_exchange_weak(&scene, &current, next));

    if (active) notifyWaiters();
    fprintf(stderr, "[Vulkan Shim] Scene %llu %s, %llu Vulkan calls in flight\n",
            (unsigned long long)(next >> 32), active ? "active" : "inactive",
            (unsigned long long)(next & CALL_COUNT_MASK));
    return true;
}

static int64_t monotonicNanoseconds(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)now.tv_sec * 1000000000 + now.tv_nsec;
}

EXPORT void RAYVulkanEnterBackground(void) {
    RAYVulkanSetActive(false);
    // The packaged driver submits synchronously. This drains Vulkan callers
    // without issuing another Metal command or waiting for Java/SDL to pause.
    const int64_t deadline = monotonicNanoseconds() + 80000000;
    pthread_mutex_lock(&stateMutex);
    uint64_t current = atomic_load(&scene);
    while (current & CALL_COUNT_MASK) {
        int64_t remaining = deadline - monotonicNanoseconds();
        if (remaining <= 0) {
            // If the last caller races the deadline, let its CAS win the drain.
            uint64_t next = current | RESTART_REQUIRED;
            if (atomic_compare_exchange_weak(&scene, &current, next)) {
                current = next;
                break;
            }
            continue;
        }
        struct timespec timeout = { .tv_nsec = (long)remaining };
        pthread_cond_timedwait_relative_np(&stateChanged, &stateMutex, &timeout);
        current = atomic_load(&scene);
    }
    pthread_mutex_unlock(&stateMutex);

    if (current & RESTART_REQUIRED) {
        fprintf(stderr, "[Vulkan Shim] Scene %llu drain timed out with %llu Vulkan calls in flight, restart required\n",
                (unsigned long long)(current >> 32), (unsigned long long)(current & CALL_COUNT_MASK));
    } else {
        fprintf(stderr, "[Vulkan Shim] Scene %llu background Vulkan calls drained\n",
                (unsigned long long)(current >> 32));
    }
}

static void awaitForeground(void) {
    if (!(atomic_load(&scene) & CLOSED)) return;

    pthread_mutex_lock(&stateMutex);
    while (atomic_load(&scene) & CLOSED) {
        pthread_cond_wait(&stateChanged, &stateMutex);
    }
    pthread_mutex_unlock(&stateMutex);
}

static bool enterDriver(void) {
    uint64_t current = atomic_load(&scene);
    for (;;) {
        if (current & CLOSED) {
            // JVM rendering uses workers. Never park UIKit if a caller on the
            // main thread attempts a new Vulkan submission while inactive.
            if (pthread_main_np()) {
                fprintf(stderr, "[Vulkan Shim] Rejected an inactive Vulkan call on the UIKit thread\n");
                return false;
            }
            awaitForeground();
            current = atomic_load(&scene);
        } else if (atomic_compare_exchange_weak(&scene, &current, current + 1)) {
            return true;
        }
    }
}

static void leaveDriver(void) {
    uint64_t previous = atomic_fetch_sub(&scene, 1);
    if ((previous & CLOSED) && (previous & CALL_COUNT_MASK) == 1) notifyWaiters();
}

JNIEXPORT jboolean JNICALL Java_net_kdt_pojavlaunch_SceneGate_isSceneInactive(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    return (atomic_load(&scene) & CLOSED) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT void JNICALL Java_net_kdt_pojavlaunch_SceneGate_awaitForeground(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    awaitForeground();
}

#define GUARDED_VULKAN_CALL(name, parameters, arguments) \
    EXPORT VKAPI_ATTR VkResult VKAPI_CALL name parameters { \
        if (!driver.name) return VK_ERROR_INITIALIZATION_FAILED; \
        if (!enterDriver()) return VK_ERROR_DEVICE_LOST; \
        VkResult result = driver.name arguments; \
        leaveDriver(); \
        return result; \
    }

GUARDED_VULKAN_CALL(vkAcquireNextImageKHR,
    (VkDevice device, VkSwapchainKHR swapchain, uint64_t timeout, VkSemaphore semaphore, VkFence fence, uint32_t *image),
    (device, swapchain, timeout, semaphore, fence, image))
GUARDED_VULKAN_CALL(vkAcquireNextImage2KHR,
    (VkDevice device, const VkAcquireNextImageInfoKHR *info, uint32_t *image), (device, info, image))
GUARDED_VULKAN_CALL(vkQueueSubmit,
    (VkQueue queue, uint32_t count, const VkSubmitInfo *submits, VkFence fence), (queue, count, submits, fence))
GUARDED_VULKAN_CALL(vkQueueSubmit2,
    (VkQueue queue, uint32_t count, const VkSubmitInfo2 *submits, VkFence fence), (queue, count, submits, fence))
GUARDED_VULKAN_CALL(vkQueueSubmit2KHR,
    (VkQueue queue, uint32_t count, const VkSubmitInfo2 *submits, VkFence fence), (queue, count, submits, fence))
GUARDED_VULKAN_CALL(vkQueuePresentKHR, (VkQueue queue, const VkPresentInfoKHR *info), (queue, info))
// MoltenVK's idle waits submit Metal work, including during swapchain resets.
GUARDED_VULKAN_CALL(vkQueueWaitIdle, (VkQueue queue), (queue))
GUARDED_VULKAN_CALL(vkDeviceWaitIdle, (VkDevice device), (device))
#undef GUARDED_VULKAN_CALL

static PFN_vkVoidFunction wrapEntryPoint(const char *name, PFN_vkVoidFunction original) {
    if (!original) return NULL;
#define WRAP(entry) if (strcmp(name, #entry) == 0) return (PFN_vkVoidFunction)entry
    WRAP(vkGetInstanceProcAddr);
    WRAP(vkGetDeviceProcAddr);
    WRAP(vkAcquireNextImageKHR);
    WRAP(vkAcquireNextImage2KHR);
    WRAP(vkQueueSubmit);
    WRAP(vkQueueSubmit2);
    WRAP(vkQueueSubmit2KHR);
    WRAP(vkQueuePresentKHR);
    WRAP(vkQueueWaitIdle);
    WRAP(vkDeviceWaitIdle);
#undef WRAP
    return original;
}

EXPORT VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL vkGetInstanceProcAddr(VkInstance instance, const char *name) {
    return driver.vkGetInstanceProcAddr ? wrapEntryPoint(name, driver.vkGetInstanceProcAddr(instance, name)) : NULL;
}

EXPORT VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL vkGetDeviceProcAddr(VkDevice device, const char *name) {
    return driver.vkGetDeviceProcAddr ? wrapEntryPoint(name, driver.vkGetDeviceProcAddr(device, name)) : NULL;
}
