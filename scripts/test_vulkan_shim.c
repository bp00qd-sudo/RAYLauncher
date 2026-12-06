#include <assert.h>
#include <unistd.h>

#include "../Natives/runtime26/vulkan-shim.c"

// Isolate CPU admission and Vulkan create-info forwarding from the Metal SDK.
void RAYM0bLifecycleRegisterDevice(VkDevice device, PFN_vkGetDeviceProcAddr lookup, bool enabled) {
    (void)device; (void)lookup; assert(enabled);
}
bool RAYM0bLifecycleForgetDevice(VkDevice device) { (void)device; return true; }
void RAYM0bLifecycleRecordQueue(VkDevice device, VkQueue queue) { (void)device; (void)queue; }
VkResult RAYM0bLifecyclePresent(VkQueue queue, const VkPresentInfoKHR *info, PFN_vkQueuePresentKHR present) {
    return present(queue, info);
}
void RAYM0bLifecycleSetActive(uint64_t generation) { (void)generation; }
bool RAYM0bLifecycleCommitMarkers(uint64_t generation, uint64_t deadline) {
    (void)generation; (void)deadline; return true;
}
bool RAYM0bLifecycleWaitForMarkers(uint64_t generation, uint64_t deadline, bool metalOwner) {
    (void)generation; (void)deadline; (void)metalOwner; return true;
}
bool RAYM0bLifecycleCaptureAllowed(void) { return false; }
bool RAYM0bLifecycleMetalOwnerReady(void) { return false; }
void RAYM0bLifecycleDisableCapture(const char *reason) { (void)reason; }
bool RAYM0bFrameBegin(VkPhysicalDevice physical, VkDevice device, PFN_vkGetDeviceProcAddr lookup,
        PFN_vkGetPhysicalDeviceMemoryProperties memory, bool verifyReuse, uint32_t mode, uint64_t generation, VkFormat color,
        VkFormat depth, uint32_t width, uint32_t height, RAYM0bFrameTicket *ticket) {
    (void)physical; (void)device; (void)lookup; (void)memory; (void)verifyReuse; (void)mode; (void)generation;
    (void)color; (void)depth; (void)width; (void)height; (void)ticket;
    return false;
}
void RAYM0bFrameAbort(uint64_t id, bool discarded) { (void)id; (void)discarded; }
void RAYM0bFrameRecording(uint64_t id, uintptr_t commands, bool color, bool discarded) {
    (void)id; (void)commands; (void)color; (void)discarded;
}
void RAYM0bFrameSetEnhancement(uint64_t id, uint32_t mode, uint64_t worldFrame, const float *worldToClip,
                               const double *cameraPosition, const float *lightDirection) {
    (void)id; (void)mode; (void)worldFrame; (void)worldToClip; (void)cameraPosition; (void)lightDirection;
}
void RAYM0bFrameMarkHandoff(uint64_t id, VkCommandBuffer commands, bool afterCopy, uint64_t generation) {
    (void)id; (void)commands; (void)afterCopy; (void)generation;
}
void RAYM0bFrameObserveSubmit(uint32_t count, const VkSubmitInfo2 *submits, VkResult result, bool metal,
                              uint64_t generation) {
    (void)count; (void)submits; (void)result; (void)metal; (void)generation;
}
bool RAYM0bFrameDrainComplete(bool logPending) { (void)logPending; return true; }
void RAYM0bFrameCancelReuse(uint64_t generation) { (void)generation; }
bool RAYM0bFrameRetireDevice(VkDevice device) { (void)device; return true; }
bool RAYM1FrameClaim(VkDevice device, VkPhysicalDevice physical, PFN_vkGetDeviceProcAddr lookup,
        PFN_vkGetPhysicalDeviceMemoryProperties memory, uint32_t mode, uint64_t generation) {
    (void)device; (void)physical; (void)lookup; (void)memory; (void)mode; (void)generation;
    return false;
}
void RAYM1FrameSetLayer(void *layer) { (void)layer; }
void RAYM1FrameSetActive(bool active, uint64_t generation) { (void)active; (void)generation; }
bool RAYM1FrameConfigure(uint32_t width, uint32_t height, uint32_t mode) {
    (void)width; (void)height; (void)mode; return false;
}
bool RAYM1FrameCanScale(uint32_t width, uint32_t height, uint32_t outputWidth, uint32_t outputHeight) {
    (void)width; (void)height; (void)outputWidth; (void)outputHeight; return false;
}
bool RAYM1FrameAcquire(bool pace) { (void)pace; return false; }
void RAYM1FrameSetBenchmark(bool active) { (void)active; }
void RAYM1PresentSetHitchTrace(bool enabled) { (void)enabled; }
bool RAYM1FrameBegin(uint32_t width, uint32_t height, uint32_t mode, uint64_t generation, uint64_t values[5]) {
    (void)width; (void)height; (void)mode; (void)generation; (void)values; return false;
}
void RAYM1FrameAbort(uint64_t ticket, bool discarded) { (void)ticket; (void)discarded; }
void RAYM1FrameObserveSubmit(uint32_t count, const VkSubmitInfo2 *submits, VkResult result, uint64_t generation) {
    (void)count; (void)submits; (void)result; (void)generation;
}
bool RAYM1FrameDrainComplete(void) { return true; }
bool RAYM1FrameRetireDevice(VkDevice device) { (void)device; return true; }
void RAYM1FrameClose(void) {}

static const VkPhysicalDevice fakePhysical = (VkPhysicalDevice)(uintptr_t)1;
static const VkInstance fakeInstance = (VkInstance)(uintptr_t)2;
static const VkDevice fakeDevice = (VkDevice)(uintptr_t)3;
static const VkDeviceCreateInfo *expectedOriginal;
static bool expectAugmentation;
static bool supportMaintenance = true;

static VkResult VKAPI_CALL fakeInstanceExtensions(const char *layer, uint32_t *count, VkExtensionProperties *properties) {
    assert(!layer);
    if (properties) {
        strcpy(properties[0].extensionName, VK_KHR_GET_SURFACE_CAPABILITIES_2_EXTENSION_NAME);
        strcpy(properties[1].extensionName, VK_KHR_SURFACE_MAINTENANCE_1_EXTENSION_NAME);
    }
    *count = 2;
    return VK_SUCCESS;
}

static VkResult VKAPI_CALL fakeCreateInstance(const VkInstanceCreateInfo *info, const VkAllocationCallbacks *allocator,
                                             VkInstance *instance) {
    assert(!allocator);
    assert(info->enabledExtensionCount == 3);
    assert(hasMetalExport(info->pNext, VK_EXPORT_METAL_OBJECT_TYPE_METAL_DEVICE_BIT_EXT));
    assert(hasMetalExport(info->pNext, VK_EXPORT_METAL_OBJECT_TYPE_METAL_COMMAND_QUEUE_BIT_EXT));
    *instance = fakeInstance;
    return VK_SUCCESS;
}

static VkResult VKAPI_CALL fakeEnumeratePhysical(VkInstance instance, uint32_t *count, VkPhysicalDevice *physical) {
    assert(instance == fakeInstance);
    if (physical) *physical = fakePhysical;
    *count = 1;
    return VK_SUCCESS;
}

static VkResult VKAPI_CALL fakeDeviceExtensions(VkPhysicalDevice physical, const char *layer, uint32_t *count,
                                                 VkExtensionProperties *properties) {
    assert(physical == fakePhysical && !layer);
    if (properties) {
        strcpy(properties[0].extensionName, VK_EXT_METAL_OBJECTS_EXTENSION_NAME);
        strcpy(properties[1].extensionName, VK_KHR_SWAPCHAIN_MAINTENANCE_1_EXTENSION_NAME);
    }
    *count = 2;
    return VK_SUCCESS;
}

static void VKAPI_CALL fakeFeatures(VkPhysicalDevice physical, VkPhysicalDeviceFeatures2 *features) {
    assert(physical == fakePhysical);
    VkPhysicalDeviceSwapchainMaintenance1FeaturesKHR *maintenance = features->pNext;
    assert(maintenance->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SWAPCHAIN_MAINTENANCE_1_FEATURES_KHR);
    maintenance->swapchainMaintenance1 = supportMaintenance;
    VkPhysicalDeviceTimelineSemaphoreFeatures *timeline = maintenance->pNext;
    assert(timeline->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TIMELINE_SEMAPHORE_FEATURES);
    timeline->timelineSemaphore = VK_TRUE;
}

static PFN_vkVoidFunction VKAPI_CALL fakeInstanceLookup(VkInstance instance, const char *name) {
    assert(instance == fakeInstance);
    if (strcmp(name, "vkEnumeratePhysicalDevices") == 0) return (PFN_vkVoidFunction)fakeEnumeratePhysical;
    if (strcmp(name, "vkEnumerateDeviceExtensionProperties") == 0) return (PFN_vkVoidFunction)fakeDeviceExtensions;
    if (strcmp(name, "vkGetPhysicalDeviceFeatures2") == 0) return (PFN_vkVoidFunction)fakeFeatures;
    return NULL;
}

static VkResult VKAPI_CALL fakeCreateDevice(VkPhysicalDevice physical, const VkDeviceCreateInfo *info,
                                           const VkAllocationCallbacks *allocator, VkDevice *device) {
    assert(physical == fakePhysical && !allocator);
    if (expectAugmentation) {
        assert(info != expectedOriginal && info->enabledExtensionCount == 3);
        assert(info->pEnabledFeatures == expectedOriginal->pEnabledFeatures);
        assert(containsExtension(info->enabledExtensionCount, info->ppEnabledExtensionNames,
                                 VK_KHR_SWAPCHAIN_MAINTENANCE_1_EXTENSION_NAME));
        const VkPhysicalDeviceSwapchainMaintenance1FeaturesKHR *maintenance = info->pNext;
        assert(maintenance->swapchainMaintenance1 == VK_TRUE && maintenance->pNext == expectedOriginal->pNext);
        assert(timelineEnabled(info->pNext));
    } else {
        assert(info == expectedOriginal);
    }
    *device = fakeDevice;
    return VK_SUCCESS;
}

static void VKAPI_CALL fakeDestroyDevice(VkDevice device, const VkAllocationCallbacks *allocator) {
    assert(device == fakeDevice && !allocator);
}

static void VKAPI_CALL fakeDestroyInstance(VkInstance instance, const VkAllocationCallbacks *allocator) {
    assert(instance == fakeInstance && !allocator);
}

static void testNegotiation(void) {
    driver.vkCreateInstance = fakeCreateInstance;
    driver.vkEnumerateInstanceExtensionProperties = fakeInstanceExtensions;
    driver.vkGetInstanceProcAddr = fakeInstanceLookup;
    driver.vkCreateDevice = fakeCreateDevice;
    driver.vkDestroyDevice = fakeDestroyDevice;
    driver.vkDestroyInstance = fakeDestroyInstance;
    RAYVulkanConfigureM0b("baseline", false);
    assert(RAYVulkanSetActive(true));
    VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_2 };
    VkExportMetalObjectCreateInfoEXT export = { .sType = VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECT_CREATE_INFO_EXT,
        .exportObjectType = VK_EXPORT_METAL_OBJECT_TYPE_METAL_DEVICE_BIT_EXT };
    const char *instanceExtensions[] = { VK_KHR_SURFACE_EXTENSION_NAME, VK_KHR_GET_SURFACE_CAPABILITIES_2_EXTENSION_NAME };
    VkInstanceCreateInfo instanceInfo = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app,
        .pNext = &export, .enabledExtensionCount = 2, .ppEnabledExtensionNames = instanceExtensions };
    VkInstance instance = VK_NULL_HANDLE;
    assert(vkCreateInstance(&instanceInfo, NULL, &instance) == VK_SUCCESS && instance == fakeInstance);
    assert(instanceInfo.pNext == &export && !export.pNext && instanceInfo.enabledExtensionCount == 2);

    VkPhysicalDeviceVulkan12Features core = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
                                             .timelineSemaphore = VK_TRUE };
    VkBaseInStructure unknown = { .sType = VK_STRUCTURE_TYPE_MAX_ENUM, .pNext = (const VkBaseInStructure *)&core };
    const char *extensions[] = { VK_KHR_SWAPCHAIN_EXTENSION_NAME, VK_EXT_METAL_OBJECTS_EXTENSION_NAME };
    VkPhysicalDeviceFeatures legacy = {0};
    VkDeviceCreateInfo deviceInfo = { .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pNext = &unknown,
        .enabledExtensionCount = 2, .ppEnabledExtensionNames = extensions, .pEnabledFeatures = &legacy };
    expectedOriginal = &deviceInfo;
    VkDevice device = VK_NULL_HANDLE;
    expectAugmentation = true;
    assert(vkCreateDevice(fakePhysical, &deviceInfo, NULL, &device) == VK_SUCCESS);
    assert(atomic_load(&m0bDevice) == device && deviceInfo.pNext == &unknown && unknown.pNext == (void *)&core);
    vkDestroyDevice(device, NULL);

    expectAugmentation = false;
    core.timelineSemaphore = VK_FALSE;
    assert(vkCreateDevice(fakePhysical, &deviceInfo, NULL, &device) == VK_SUCCESS && !atomic_load(&m0bDevice));
    core.timelineSemaphore = VK_TRUE;
    supportMaintenance = false;
    assert(vkCreateDevice(fakePhysical, &deviceInfo, NULL, &device) == VK_SUCCESS && !atomic_load(&m0bDevice));
    vkDestroyInstance(instance, NULL);
    RAYVulkanConfigureM0b("off", false);
    assert(RAYVulkanSetActive(false));
}

static _Atomic bool workerAtEntry;
static _Atomic bool driverEntered;
static _Atomic bool holdDriver;

static void waitForFlag(_Atomic bool *flag) {
    int64_t deadline = monotonicNanoseconds() + 1000000000;
    while (!atomic_load(flag)) {
        assert(monotonicNanoseconds() < deadline);
        usleep(1000);
    }
}

static VkResult VKAPI_CALL fakeSubmit(VkQueue queue, uint32_t count, const VkSubmitInfo *submits, VkFence fence) {
    (void)queue;
    (void)count;
    (void)submits;
    (void)fence;
    atomic_store(&driverEntered, true);
    while (atomic_load(&holdDriver)) usleep(1000);
    return VK_SUCCESS;
}

static PFN_vkVoidFunction VKAPI_CALL fakeDeviceLookup(VkDevice device, const char *name) {
    (void)device;
    return strcmp(name, "vkQueueSubmit") == 0 ? (PFN_vkVoidFunction)fakeSubmit : NULL;
}

static void *runSubmit(void *argument) {
    (void)argument;
    atomic_store(&workerAtEntry, true);
    assert(vkQueueSubmit(VK_NULL_HANDLE, 0, NULL, VK_NULL_HANDLE) == VK_SUCCESS);
    return NULL;
}

static pthread_t startSubmit(bool hold) {
    atomic_store(&workerAtEntry, false);
    atomic_store(&driverEntered, false);
    atomic_store(&holdDriver, hold);
    pthread_t worker;
    assert(pthread_create(&worker, NULL, runSubmit, NULL) == 0);
    waitForFlag(&workerAtEntry);
    return worker;
}

static void *releaseAfterClose(void *argument) {
    (void)argument;
    int64_t deadline = monotonicNanoseconds() + 1000000000;
    while (!(atomic_load(&scene) & CLOSED)) {
        assert(monotonicNanoseconds() < deadline);
        usleep(1000);
    }
    atomic_store(&holdDriver, false);
    return NULL;
}

int main(void) {
    driver.vkGetDeviceProcAddr = fakeDeviceLookup;
    driver.vkQueueSubmit = fakeSubmit;
    assert(vkGetDeviceProcAddr(VK_NULL_HANDLE, "vkQueueSubmit") == (PFN_vkVoidFunction)vkQueueSubmit);
    assert(vkGetDeviceProcAddr(VK_NULL_HANDLE, "vkQueueSubmit2") == NULL);
    testNegotiation();

    pthread_t worker = startSubmit(false);
    RAYVulkanEnterBackground();
    assert(!atomic_load(&driverEntered));
    assert(RAYVulkanSetActive(true));
    assert(pthread_join(worker, NULL) == 0);
    assert(atomic_load(&driverEntered));

    worker = startSubmit(true);
    waitForFlag(&driverEntered);
    pthread_t releaser;
    assert(pthread_create(&releaser, NULL, releaseAfterClose, NULL) == 0);
    RAYVulkanEnterBackground();
    assert(pthread_join(releaser, NULL) == 0);
    assert(pthread_join(worker, NULL) == 0);
    assert(RAYVulkanSetActive(true));

    worker = startSubmit(true);
    waitForFlag(&driverEntered);
    RAYVulkanEnterBackground();
    assert(!RAYVulkanSetActive(true));
    atomic_store(&holdDriver, false);
    assert(pthread_join(worker, NULL) == 0);
    assert(atomic_load(&scene) & CLOSED);
    return 0;
}
