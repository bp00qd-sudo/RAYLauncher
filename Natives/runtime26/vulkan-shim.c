#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define VK_USE_PLATFORM_METAL_EXT
#include "jni.h"
#include "vulkan/vulkan.h"
#include "m0b-frame.h"
#include "m0b-lifecycle.h"
#include "m1-frame.h"
#include "m1-present.h"

#define EXPORT __attribute__((visibility("default")))

static struct {
    PFN_vkGetInstanceProcAddr vkGetInstanceProcAddr;
    PFN_vkGetDeviceProcAddr vkGetDeviceProcAddr;
    PFN_vkCreateInstance vkCreateInstance;
    PFN_vkDestroyInstance vkDestroyInstance;
    PFN_vkCreateDevice vkCreateDevice;
    PFN_vkDestroyDevice vkDestroyDevice;
    PFN_vkEnumerateInstanceExtensionProperties vkEnumerateInstanceExtensionProperties;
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

enum { M0B_OFF, M0B_BASELINE, M0B_PIPELINE, M0B_WAIT };
enum { DRIVER_DRAIN_NS = 80000000, M0B_DRAIN_NS = 300000000 };
static _Atomic unsigned m0bMode;
static _Atomic bool m0bVerifyReuse;
static _Atomic unsigned m1Mode;
static _Atomic bool m1OwnsPresentation;
static void (*m1RestartHandler)(void);
static _Atomic(VkInstance) m0bInstance;
static _Atomic(VkDevice) m0bDevice;
static VkPhysicalDevice m0bPhysicalDevice;
// These three fields are owned by UIKit's scene callbacks.
static bool m0bMarkersCommitted;
static uint64_t m0bMarkerGeneration;
static int64_t m0bDrainDeadline;

static bool tracksRendering(void) {
    return atomic_load(&m0bMode) || atomic_load(&m1Mode);
}

EXPORT void RAYVulkanM1SetHost(void *layer, void (*restartHandler)(void)) {
    m1RestartHandler = restartHandler;
    RAYM1FrameSetLayer(layer);
}

EXPORT void RAYVulkanConfigureM1(const char *value) {
    unsigned mode = 0;
    if (strcmp(value, "copy") == 0) mode = 1;
    if (strcmp(value, "bilinear") == 0) mode = 2;
    if (strcmp(value, "spatial") == 0) mode = 3;
    atomic_store(&m1Mode, mode);
}

EXPORT void RAYVulkanM1SetHitchTrace(bool enabled) {
    RAYM1PresentSetHitchTrace(enabled);
}

void RAYVulkanM1RequireRestart(void) {
    const uint64_t previous = atomic_fetch_or(&scene, RESTART_REQUIRED | CLOSED);
    if (previous & RESTART_REQUIRED) return;
    RAYM1FrameSetActive(false, previous >> 32);
    pthread_mutex_lock(&stateMutex);
    pthread_cond_broadcast(&stateChanged);
    pthread_mutex_unlock(&stateMutex);
    if (m1RestartHandler) m1RestartHandler();
}

EXPORT void RAYVulkanConfigureM0b(const char *value, bool verifyReuse) {
    unsigned mode = M0B_OFF;
    if (strcmp(value, "baseline") == 0) mode = M0B_BASELINE;
    if (strcmp(value, "pipeline") == 0) mode = M0B_PIPELINE;
    if (strcmp(value, "wait") == 0) mode = M0B_WAIT;
    atomic_store(&m0bMode, mode);
    atomic_store(&m0bVerifyReuse, mode == M0B_PIPELINE && verifyReuse);
    if (mode != M0B_OFF) fprintf(stderr, "[M0b] Requested mode %s\n", value);
}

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
    LOAD(vkCreateInstance);
    LOAD(vkDestroyInstance);
    LOAD(vkCreateDevice);
    LOAD(vkDestroyDevice);
    LOAD(vkEnumerateInstanceExtensionProperties);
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

static bool containsExtension(uint32_t count, const char *const *names, const char *name) {
    for (uint32_t i = 0; i < count; ++i) {
        if (strcmp(names[i], name) == 0) return true;
    }
    return false;
}

static bool advertisesExtension(uint32_t count, const VkExtensionProperties *properties, const char *name) {
    for (uint32_t i = 0; i < count; ++i) {
        if (strcmp(properties[i].extensionName, name) == 0) return true;
    }
    return false;
}

static const char **appendExtensions(uint32_t *count, const char *const *original,
                                     uint32_t extraCount, const char *const *extras) {
    if (*count > UINT32_MAX - extraCount) return NULL;
    const char **names = calloc((size_t)*count + extraCount, sizeof(*names));
    if (!names) return NULL;
    if (*count) memcpy(names, original, *count * sizeof(*names));
    for (uint32_t i = 0; i < extraCount; ++i) {
        if (!containsExtension(*count, names, extras[i])) names[(*count)++] = extras[i];
    }
    return names;
}

static const VkBaseInStructure *findStructure(const void *chain, VkStructureType type) {
    for (const VkBaseInStructure *node = chain; node; node = node->pNext) {
        if (node->sType == type) return node;
    }
    return NULL;
}

static bool timelineEnabled(const void *chain) {
    const VkPhysicalDeviceVulkan12Features *core =
        (const void *)findStructure(chain, VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES);
    const VkPhysicalDeviceTimelineSemaphoreFeatures *timeline =
        (const void *)findStructure(chain, VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TIMELINE_SEMAPHORE_FEATURES);
    if (core) return !timeline && core->timelineSemaphore == VK_TRUE;
    return timeline && timeline->timelineSemaphore == VK_TRUE;
}

static bool hasMetalExport(const void *chain, VkExportMetalObjectTypeFlagBitsEXT type) {
    for (const VkBaseInStructure *node = chain; node; node = node->pNext) {
        if (node->sType == VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECT_CREATE_INFO_EXT &&
            ((const VkExportMetalObjectCreateInfoEXT *)node)->exportObjectType == type) return true;
    }
    return false;
}

EXPORT VKAPI_ATTR VkResult VKAPI_CALL vkCreateInstance(const VkInstanceCreateInfo *info,
                                                       const VkAllocationCallbacks *allocator, VkInstance *output) {
    if (!tracksRendering() || atomic_load(&m0bInstance) || !info->pApplicationInfo ||
        info->pApplicationInfo->apiVersion < VK_API_VERSION_1_2 ||
        !containsExtension(info->enabledExtensionCount, info->ppEnabledExtensionNames, VK_KHR_SURFACE_EXTENSION_NAME)) {
        return driver.vkCreateInstance(info, allocator, output);
    }

    const char *needed[] = {VK_KHR_GET_SURFACE_CAPABILITIES_2_EXTENSION_NAME, VK_KHR_SURFACE_MAINTENANCE_1_EXTENSION_NAME};
    uint32_t count = 0;
    VkExtensionProperties *properties = NULL;
    if (driver.vkEnumerateInstanceExtensionProperties(NULL, &count, NULL) == VK_SUCCESS && count) {
        properties = calloc(count, sizeof(*properties));
    }
    bool supported = properties && driver.vkEnumerateInstanceExtensionProperties(NULL, &count, properties) == VK_SUCCESS &&
                     advertisesExtension(count, properties, needed[0]) && advertisesExtension(count, properties, needed[1]);
    free(properties);
    VkInstanceCreateInfo extended = *info;
    const char **names = supported ? appendExtensions(&extended.enabledExtensionCount, info->ppEnabledExtensionNames,
                                                       2, needed) : NULL;
    if (!names) {
        fprintf(stderr, "[M0b] Instance surface maintenance unavailable\n");
        return driver.vkCreateInstance(info, allocator, output);
    }
    extended.ppEnabledExtensionNames = names;
    VkExportMetalObjectCreateInfoEXT device = {
        .sType = VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECT_CREATE_INFO_EXT,
        .exportObjectType = VK_EXPORT_METAL_OBJECT_TYPE_METAL_DEVICE_BIT_EXT,
    };
    VkExportMetalObjectCreateInfoEXT queue = device;
    queue.exportObjectType = VK_EXPORT_METAL_OBJECT_TYPE_METAL_COMMAND_QUEUE_BIT_EXT;
    if (!hasMetalExport(info->pNext, device.exportObjectType)) {
        device.pNext = extended.pNext;
        extended.pNext = &device;
    }
    if (!hasMetalExport(info->pNext, queue.exportObjectType)) {
        queue.pNext = extended.pNext;
        extended.pNext = &queue;
    }
    VkResult result = driver.vkCreateInstance(&extended, allocator, output);
    free(names);
    if (result == VK_SUCCESS) atomic_store(&m0bInstance, *output);
    if (result == VK_ERROR_EXTENSION_NOT_PRESENT || result == VK_ERROR_FEATURE_NOT_PRESENT) {
        fprintf(stderr, "[M0b] Instance augmentation failed (%d), using the game request\n", result);
        return driver.vkCreateInstance(info, allocator, output);
    }
    return result;
}

static bool belongsToInstance(VkInstance instance, VkPhysicalDevice physical) {
    PFN_vkEnumeratePhysicalDevices enumerate = (PFN_vkEnumeratePhysicalDevices)
        driver.vkGetInstanceProcAddr(instance, "vkEnumeratePhysicalDevices");
    uint32_t count = 0;
    if (!enumerate || enumerate(instance, &count, NULL) != VK_SUCCESS || !count) return false;
    VkPhysicalDevice *devices = calloc(count, sizeof(*devices));
    if (!devices) return false;
    bool found = false;
    if (enumerate(instance, &count, devices) == VK_SUCCESS) {
        for (uint32_t i = 0; i < count; ++i) found |= devices[i] == physical;
    }
    free(devices);
    return found;
}

static bool supportsCaptureDevice(VkInstance instance, VkPhysicalDevice physical, const char *const *needed) {
    PFN_vkEnumerateDeviceExtensionProperties enumerate = (PFN_vkEnumerateDeviceExtensionProperties)
        driver.vkGetInstanceProcAddr(instance, "vkEnumerateDeviceExtensionProperties");
    PFN_vkGetPhysicalDeviceFeatures2 query = (PFN_vkGetPhysicalDeviceFeatures2)
        driver.vkGetInstanceProcAddr(instance, "vkGetPhysicalDeviceFeatures2");
    uint32_t count = 0;
    if (!enumerate || !query || enumerate(physical, NULL, &count, NULL) != VK_SUCCESS || !count) return false;
    VkExtensionProperties *properties = calloc(count, sizeof(*properties));
    if (!properties) return false;
    bool supported = enumerate(physical, NULL, &count, properties) == VK_SUCCESS &&
                     advertisesExtension(count, properties, needed[0]) && advertisesExtension(count, properties, needed[1]);
    free(properties);
    if (!supported) return false;
    VkPhysicalDeviceTimelineSemaphoreFeatures timeline = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TIMELINE_SEMAPHORE_FEATURES,
    };
    VkPhysicalDeviceSwapchainMaintenance1FeaturesKHR maintenance = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SWAPCHAIN_MAINTENANCE_1_FEATURES_KHR,
        .pNext = &timeline,
    };
    VkPhysicalDeviceFeatures2 features = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = &maintenance };
    query(physical, &features);
    return maintenance.swapchainMaintenance1 == VK_TRUE && timeline.timelineSemaphore == VK_TRUE;
}

EXPORT bool RAYVulkanSetActive(bool active) {
    uint64_t current = atomic_load(&scene);
    uint64_t next;
    do {
        if (current & RESTART_REQUIRED) return false;
        if (active == !(current & CLOSED)) return true;
        next = (current + GENERATION_STEP) ^ CLOSED;
    } while (!atomic_compare_exchange_weak(&scene, &current, next));

    if (active) {
        if (tracksRendering()) RAYM0bLifecycleSetActive(next >> 32);
    } else if (atomic_load(&m0bVerifyReuse)) {
        RAYM0bFrameCancelReuse(next >> 32);
    }
    if (atomic_load(&m1OwnsPresentation)) RAYM1FrameSetActive(active, next >> 32);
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

static uint64_t waitForDriverCalls(int64_t deadline) {
    pthread_mutex_lock(&stateMutex);
    uint64_t current = atomic_load(&scene);
    while ((current & CALL_COUNT_MASK) && !(current & RESTART_REQUIRED)) {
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
        struct timespec timeout = {
            .tv_sec = (time_t)(remaining / 1000000000),
            .tv_nsec = (long)(remaining % 1000000000),
        };
        pthread_cond_timedwait_relative_np(&stateChanged, &stateMutex, &timeout);
        current = atomic_load(&scene);
    }
    pthread_mutex_unlock(&stateMutex);
    return current;
}

EXPORT void RAYVulkanWillResignActive(void) {
    if (!RAYVulkanSetActive(false) || !tracksRendering()) return;
    int64_t now = monotonicNanoseconds();
    m0bDrainDeadline = now + M0B_DRAIN_NS;
    uint64_t current = waitForDriverCalls(now + DRIVER_DRAIN_NS);
    m0bMarkerGeneration = current >> 32;
    m0bMarkersCommitted = !(current & RESTART_REQUIRED) &&
        RAYM0bLifecycleCommitMarkers(m0bMarkerGeneration, (uint64_t)m0bDrainDeadline);
}

EXPORT void RAYVulkanEnterBackground(void) {
    RAYVulkanSetActive(false);
    uint64_t current = waitForDriverCalls(monotonicNanoseconds() + DRIVER_DRAIN_NS);
    if (!(current & RESTART_REQUIRED) && atomic_load(&m0bDevice)) {
        const uint64_t generation = current >> 32;
        const bool metalOwner = atomic_load(&m1OwnsPresentation);
        bool drained = m0bMarkerGeneration == generation && m0bMarkersCommitted &&
            RAYM0bLifecycleWaitForMarkers(generation, (uint64_t)m0bDrainDeadline, metalOwner);
        while (drained && !(metalOwner ? RAYM1FrameDrainComplete() : RAYM0bFrameDrainComplete(false))) {
            if (monotonicNanoseconds() >= m0bDrainDeadline) {
                drained = metalOwner ? RAYM1FrameDrainComplete() : RAYM0bFrameDrainComplete(true);
                break;
            }
            nanosleep(&(const struct timespec){ .tv_nsec = 1000000 }, NULL);
        }
        if (!drained) {
            if (metalOwner && m1RestartHandler) m1RestartHandler();
            current = atomic_fetch_or(&scene, RESTART_REQUIRED) | RESTART_REQUIRED;
            fprintf(stderr, "[M0b] Scene %llu GPU drain incomplete, restart required\n", (unsigned long long)generation);
        } else if (metalOwner) {
            fprintf(stderr, "[M1] Scene %llu Vulkan and Metal presentation GPU work complete\n", (unsigned long long)generation);
        } else {
            fprintf(stderr, "[M0b] Scene %llu Metal queues scheduled, present and capture complete\n", (unsigned long long)generation);
        }
    }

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

static bool registerQueues(VkDevice device, const VkDeviceCreateInfo *info) {
    PFN_vkGetDeviceQueue getQueue = (PFN_vkGetDeviceQueue)driver.vkGetDeviceProcAddr(device, "vkGetDeviceQueue");
    PFN_vkGetDeviceQueue2 getQueue2 = (PFN_vkGetDeviceQueue2)driver.vkGetDeviceProcAddr(device, "vkGetDeviceQueue2");
    for (uint32_t i = 0; i < info->queueCreateInfoCount; ++i) {
        const VkDeviceQueueCreateInfo *requested = &info->pQueueCreateInfos[i];
        for (uint32_t index = 0; index < requested->queueCount; ++index) {
            VkQueue queue = VK_NULL_HANDLE;
            if (requested->flags && getQueue2) {
                const VkDeviceQueueInfo2 queueInfo = {
                    .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_INFO_2,
                    .flags = requested->flags,
                    .queueFamilyIndex = requested->queueFamilyIndex,
                    .queueIndex = index,
                };
                getQueue2(device, &queueInfo, &queue);
            } else if (!requested->flags && getQueue) {
                getQueue(device, requested->queueFamilyIndex, index, &queue);
            }
            if (!queue) return false;
            RAYM0bLifecycleRecordQueue(device, queue);
        }
    }
    return true;
}

EXPORT VKAPI_ATTR VkResult VKAPI_CALL vkCreateDevice(VkPhysicalDevice physical, const VkDeviceCreateInfo *info,
                                                     const VkAllocationCallbacks *allocator, VkDevice *output) {
    VkInstance instance = atomic_load(&m0bInstance);
    if (!tracksRendering() || !instance || atomic_load(&m0bDevice) || !belongsToInstance(instance, physical)) {
        return driver.vkCreateDevice(physical, info, allocator, output);
    }
    const char *needed[] = { VK_EXT_METAL_OBJECTS_EXTENSION_NAME, VK_KHR_SWAPCHAIN_MAINTENANCE_1_EXTENSION_NAME };
    const VkPhysicalDeviceSwapchainMaintenance1FeaturesKHR *existing =
        (const void *)findStructure(info->pNext, VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SWAPCHAIN_MAINTENANCE_1_FEATURES_KHR);
    if (!timelineEnabled(info->pNext) || (existing && existing->swapchainMaintenance1 != VK_TRUE) ||
        !containsExtension(info->enabledExtensionCount, info->ppEnabledExtensionNames, VK_KHR_SWAPCHAIN_EXTENSION_NAME) ||
        !supportsCaptureDevice(instance, physical, needed)) {
        fprintf(stderr, "[M0b] Device timeline or swapchain maintenance unavailable\n");
        return driver.vkCreateDevice(physical, info, allocator, output);
    }
    VkDeviceCreateInfo extended = *info;
    const char **names = appendExtensions(&extended.enabledExtensionCount, info->ppEnabledExtensionNames, 2, needed);
    if (!names) return driver.vkCreateDevice(physical, info, allocator, output);
    extended.ppEnabledExtensionNames = names;
    VkPhysicalDeviceSwapchainMaintenance1FeaturesKHR maintenance = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SWAPCHAIN_MAINTENANCE_1_FEATURES_KHR,
        .pNext = (void *)info->pNext,
        .swapchainMaintenance1 = VK_TRUE,
    };
    if (!existing) extended.pNext = &maintenance;
    if (!enterDriver()) {
        free(names);
        return VK_ERROR_DEVICE_LOST;
    }
    VkResult result = driver.vkCreateDevice(physical, &extended, allocator, output);
    free(names);
    if (result == VK_SUCCESS) {
        m0bPhysicalDevice = physical;
        uint64_t current = atomic_load(&scene);
        RAYM0bLifecycleSetActive(current >> 32);
        RAYM0bLifecycleRegisterDevice(*output, driver.vkGetDeviceProcAddr, true);
        if (!registerQueues(*output, info)) RAYM0bLifecycleRecordQueue(*output, VK_NULL_HANDLE);
        atomic_store(&m0bDevice, *output);
        fprintf(stderr, "[M0b] Device Metal objects, timeline and present fences enabled\n");
    } else if (result == VK_ERROR_EXTENSION_NOT_PRESENT || result == VK_ERROR_FEATURE_NOT_PRESENT) {
        fprintf(stderr, "[M0b] Device augmentation failed (%d), using the game request\n", result);
        result = driver.vkCreateDevice(physical, info, allocator, output);
    }
    leaveDriver();
    return result;
}

EXPORT VKAPI_ATTR void VKAPI_CALL vkDestroyDevice(VkDevice device, const VkAllocationCallbacks *allocator) {
    if (device && device == atomic_load(&m0bDevice)) {
        if (!enterDriver()) return;
        if (!RAYM1FrameRetireDevice(device) || !RAYM0bFrameRetireDevice(device) || !RAYM0bLifecycleForgetDevice(device)) {
            RAYM0bLifecycleDisableCapture("retained Vulkan device while capture resources are in flight");
            leaveDriver();
            return;
        }
        atomic_store(&m1OwnsPresentation, false);
        atomic_store(&m0bDevice, VK_NULL_HANDLE);
        driver.vkDestroyDevice(device, allocator);
        leaveDriver();
        return;
    }
    driver.vkDestroyDevice(device, allocator);
}

EXPORT VKAPI_ATTR void VKAPI_CALL vkDestroyInstance(VkInstance instance, const VkAllocationCallbacks *allocator) {
    if (instance == atomic_load(&m0bInstance)) {
        if (atomic_load(&m0bDevice)) return;
        atomic_store(&m0bInstance, VK_NULL_HANDLE);
    }
    driver.vkDestroyInstance(instance, allocator);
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

EXPORT bool RAYVulkanM0bBegin(int colorFormat, int depthFormat, int width, int height, uint64_t values[9]) {
    unsigned mode = atomic_load(&m0bMode);
    uint64_t current = atomic_load(&scene);
    VkDevice device = atomic_load(&m0bDevice);
    VkInstance instance = atomic_load(&m0bInstance);
    if (mode < M0B_PIPELINE || atomic_load(&m1OwnsPresentation) || !device || !instance || width <= 0 || height <= 0 ||
        !RAYM0bLifecycleCaptureAllowed()) return false;
    for (;;) {
        if (current & CLOSED) return false;
        if (atomic_compare_exchange_weak(&scene, &current, current + 1)) break;
    }
    PFN_vkGetPhysicalDeviceMemoryProperties memoryProperties = (PFN_vkGetPhysicalDeviceMemoryProperties)
        driver.vkGetInstanceProcAddr(instance, "vkGetPhysicalDeviceMemoryProperties");
    RAYM0bFrameTicket ticket = {0};
    bool begun = memoryProperties && RAYM0bFrameBegin(m0bPhysicalDevice, device, driver.vkGetDeviceProcAddr,
        memoryProperties, atomic_load(&m0bVerifyReuse), mode, current >> 32, (VkFormat)colorFormat, (VkFormat)depthFormat,
        (uint32_t)width, (uint32_t)height, &ticket);
    if (begun) {
        const uint64_t encoded[] = { ticket.id, (uint64_t)(uintptr_t)ticket.color, (uint64_t)(uintptr_t)ticket.depth,
            (uint64_t)(uintptr_t)ticket.ready, (uint64_t)(uintptr_t)ticket.released,
            ticket.depthDoneValue, ticket.readyValue, ticket.waitReleaseValue, ticket.initialize };
        memcpy(values, encoded, sizeof(encoded));
    }
    leaveDriver();
    return begun;
}

EXPORT void RAYVulkanM0bAbort(uint64_t id, bool recordingDiscarded) {
    RAYM0bFrameAbort(id, recordingDiscarded);
}

EXPORT void RAYVulkanM0bRecording(uint64_t id, uintptr_t commands, bool color, bool discarded) {
    RAYM0bFrameRecording(id, commands, color, discarded);
}

EXPORT uint64_t RAYVulkanM1Create(uintptr_t window, uintptr_t deviceAddress) {
    const unsigned mode = atomic_load(&m1Mode);
    const VkDevice device = atomic_load(&m0bDevice);
    const VkInstance instance = atomic_load(&m0bInstance);
    if (!window || !mode || !device || device != (VkDevice)deviceAddress || !instance ||
        atomic_load(&m1OwnsPresentation) || !RAYM0bLifecycleMetalOwnerReady()) return 0;
    // Claim performs CPU-side setup only and never waits for UIKit.
    uint64_t current = atomic_load(&scene);
    for (;;) {
        if (current & CLOSED) return 0;
        if (atomic_compare_exchange_weak(&scene, &current, current + 1)) break;
    }
    PFN_vkGetPhysicalDeviceMemoryProperties memory = (PFN_vkGetPhysicalDeviceMemoryProperties)
        driver.vkGetInstanceProcAddr(instance, "vkGetPhysicalDeviceMemoryProperties");
    const bool claimed = RAYM1FrameClaim(device, m0bPhysicalDevice, driver.vkGetDeviceProcAddr,
                                         memory, mode, current >> 32);
    if (claimed) {
        atomic_store(&m1OwnsPresentation, true);
        current = atomic_load(&scene);
        if (current & CLOSED) RAYM1FrameSetActive(false, current >> 32);
        fprintf(stderr, "[M1] Metal owns presentation, requested mode=%u\n", mode);
    }
    leaveDriver();
    return claimed ? 1 : 0;
}

EXPORT bool RAYVulkanM1Configure(uint64_t surface, int width, int height, int mode) {
    return surface == 1 && width > 0 && height > 0 && mode > 0 &&
        RAYM1FrameConfigure((uint32_t)width, (uint32_t)height, (uint32_t)mode);
}

EXPORT bool RAYVulkanM1Acquire(uint64_t surface, bool pace) {
    return surface == 1 && RAYM1FrameAcquire(pace);
}

EXPORT bool RAYVulkanM1CanScale(uint64_t surface, int width, int height, int outWidth, int outHeight) {
    return surface == 1 && width > 0 && height > 0 && outWidth > 0 && outHeight > 0 &&
        !(atomic_load(&scene) & CLOSED) &&
        RAYM1FrameCanScale((uint32_t)width, (uint32_t)height, (uint32_t)outWidth, (uint32_t)outHeight);
}

EXPORT bool RAYVulkanM1Begin(uint64_t surface, int width, int height, int mode, uint64_t values[5]) {
    if (surface != 1 || width <= 0 || height <= 0 || mode < 1 || mode > 3 ||
        !atomic_load(&m1OwnsPresentation)) return false;
    uint64_t current = atomic_load(&scene);
    for (;;) {
        if (current & CLOSED) return false;
        if (atomic_compare_exchange_weak(&scene, &current, current + 1)) break;
    }
    const bool recorded = RAYM1FrameBegin((uint32_t)width, (uint32_t)height, (uint32_t)mode, current >> 32, values);
    leaveDriver();
    return recorded;
}

EXPORT void RAYVulkanM1Abort(uint64_t surface, uint64_t ticket, bool discarded) {
    if (surface == 1) RAYM1FrameAbort(ticket, discarded);
}

EXPORT void RAYVulkanM1SetBenchmark(uint64_t surface, bool active) {
    if (surface == 1) RAYM1FrameSetBenchmark(active);
}

EXPORT void RAYVulkanM1Close(uint64_t surface) {
    if (surface == 1) RAYM1FrameClose();
}

static bool enterM0bDiagnostic(uint64_t *generation) {
    if (atomic_load(&m0bMode) != M0B_PIPELINE || atomic_load(&m0bVerifyReuse)) return false;
    uint64_t current = atomic_load(&scene);
    for (;;) {
        if (current & CLOSED) return false;
        if (atomic_compare_exchange_weak(&scene, &current, current + 1)) break;
    }
    if (generation) *generation = current >> 32;
    return true;
}

EXPORT void RAYVulkanM0bMarkHandoff(uint64_t id, uintptr_t commandBuffer, bool afterCopy) {
    uint64_t generation;
    if (!enterM0bDiagnostic(&generation)) return;
    RAYM0bFrameMarkHandoff(id, (VkCommandBuffer)commandBuffer, afterCopy, generation);
    leaveDriver();
}

EXPORT void RAYVulkanM0bSetEnhancement(uint64_t id, uint32_t mode, uint64_t worldFrame, const float *cameraToClip,
                                      const double *cameraPosition, const float *lightDirection) {
    if (!enterM0bDiagnostic(NULL)) return;
    RAYM0bFrameSetEnhancement(id, mode, worldFrame, cameraToClip, cameraPosition, lightDirection);
    leaveDriver();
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
// MoltenVK's idle waits submit Metal work, including during swapchain resets.
GUARDED_VULKAN_CALL(vkQueueWaitIdle, (VkQueue queue), (queue))
GUARDED_VULKAN_CALL(vkDeviceWaitIdle, (VkDevice device), (device))
#undef GUARDED_VULKAN_CALL

static VkResult submit2(PFN_vkQueueSubmit2 function, VkQueue queue, uint32_t count,
                        const VkSubmitInfo2 *submits, VkFence fence) {
    if (!function) return VK_ERROR_INITIALIZATION_FAILED;
    if (!enterDriver()) return VK_ERROR_DEVICE_LOST;
    VkResult result = function(queue, count, submits, fence);
    if (atomic_load(&m1OwnsPresentation)) {
        RAYM1FrameObserveSubmit(count, submits, result, atomic_load(&scene) >> 32);
    } else if (atomic_load(&m0bMode) >= M0B_PIPELINE && atomic_load(&m0bDevice)) {
        uint64_t current = atomic_load(&scene);
        bool allowMetal = !(current & CLOSED) && RAYM0bLifecycleCaptureAllowed();
        RAYM0bFrameObserveSubmit(count, submits, result, allowMetal, current >> 32);
    }
    leaveDriver();
    return result;
}

EXPORT VKAPI_ATTR VkResult VKAPI_CALL vkQueueSubmit2(VkQueue queue, uint32_t count,
                                                    const VkSubmitInfo2 *submits, VkFence fence) {
    return submit2(driver.vkQueueSubmit2, queue, count, submits, fence);
}

EXPORT VKAPI_ATTR VkResult VKAPI_CALL vkQueueSubmit2KHR(VkQueue queue, uint32_t count,
                                                       const VkSubmitInfo2 *submits, VkFence fence) {
    return submit2(driver.vkQueueSubmit2KHR, queue, count, submits, fence);
}

EXPORT VKAPI_ATTR VkResult VKAPI_CALL vkQueuePresentKHR(VkQueue queue, const VkPresentInfoKHR *info) {
    if (!driver.vkQueuePresentKHR) return VK_ERROR_INITIALIZATION_FAILED;
    if (!enterDriver()) return VK_ERROR_DEVICE_LOST;
    VkResult result = atomic_load(&m0bDevice) ? RAYM0bLifecyclePresent(queue, info, driver.vkQueuePresentKHR)
                                           : driver.vkQueuePresentKHR(queue, info);
    leaveDriver();
    return result;
}

static PFN_vkVoidFunction wrapEntryPoint(const char *name, PFN_vkVoidFunction original) {
    if (!original) return NULL;
#define WRAP(entry) if (strcmp(name, #entry) == 0) return (PFN_vkVoidFunction)entry
    WRAP(vkGetInstanceProcAddr);
    WRAP(vkGetDeviceProcAddr);
    WRAP(vkCreateInstance);
    WRAP(vkDestroyInstance);
    WRAP(vkCreateDevice);
    WRAP(vkDestroyDevice);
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
