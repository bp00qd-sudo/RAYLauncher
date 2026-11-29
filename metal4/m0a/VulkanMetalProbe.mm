#import "VulkanMetalProbe.h"
#import "ProbeLog.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <dispatch/dispatch.h>

#include <vulkan/vulkan.h>
#include <vulkan/vulkan_metal.h>
#include <MoltenVK/mvk_private_api.h>

#include <array>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <iterator>
#include <memory>
#include <mutex>
#include <vector>

namespace {

constexpr NSUInteger kExtent = 8;
constexpr NSUInteger kBytesPerRow = 256;
constexpr NSUInteger kPlaneBytes = kExtent * kBytesPerRow;
constexpr uint64_t kTimeout = 5 * NSEC_PER_SEC;
constexpr size_t kSlotCount = 2;
constexpr size_t kFrameCount = 6;

struct ImageFormat {
    VkFormat vulkan;
    MTLPixelFormat metal;
    VkImageAspectFlags aspect;
    VkImageUsageFlags usage;
    MTLBlitOption readback;
};

constexpr ImageFormat kFormats[] = {
    {VK_FORMAT_R8G8B8A8_UNORM, MTLPixelFormatRGBA8Unorm, VK_IMAGE_ASPECT_COLOR_BIT,
     VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT, MTLBlitOptionNone},
    {VK_FORMAT_D32_SFLOAT, MTLPixelFormatDepth32Float, VK_IMAGE_ASPECT_DEPTH_BIT,
     VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT, MTLBlitOptionNone},
    {VK_FORMAT_D32_SFLOAT_S8_UINT, MTLPixelFormatDepth32Float_Stencil8,
     VK_IMAGE_ASPECT_DEPTH_BIT | VK_IMAGE_ASPECT_STENCIL_BIT,
     VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT, MTLBlitOptionDepthFromDepthStencil},
};
constexpr size_t kFormatCount = std::size(kFormats);

struct Image {
    VkImage image = VK_NULL_HANDLE;
    VkDeviceMemory memory = VK_NULL_HANDLE;
    id<MTLTexture> texture;
};

struct Slot {
    std::array<Image, kFormatCount> images;
    VkSemaphore ready = VK_NULL_HANDLE;
    VkSemaphore released = VK_NULL_HANDLE;
    id<MTLSharedEvent> readyEvent;
    id<MTLSharedEvent> releasedEvent;
    uint64_t publishedValue = 0;
    uint64_t queuedReleaseValue = 0;
};

struct Frame {
    VkFence producerFence = VK_NULL_HANDLE;
    VkCommandBuffer producerCommands = VK_NULL_HANDLE;
    id<MTL4CommandAllocator> allocator;
    id<MTL4CommandBuffer> commands;
    id<MTLBuffer> readback;
    dispatch_semaphore_t completion;
    NSError *error;
    bool producerSubmitted = false;
    bool consumerSubmitted = false;
};

struct Probe {
    VkInstance instance = VK_NULL_HANDLE;
    VkPhysicalDevice physicalDevice = VK_NULL_HANDLE;
    VkDevice device = VK_NULL_HANDLE;
    VkQueue producer = VK_NULL_HANDLE;
    VkCommandPool pool = VK_NULL_HANDLE;
    PFN_vkExportMetalObjectsEXT exportMetal = nullptr;
    id<MTLDevice> metalDevice;
    id<MTL4CommandQueue> consumer;
    id<MTLResidencySet> residency;
    id<MTLSharedEvent> reuseGate;
    std::array<Slot, kSlotCount> slots;
    std::array<Frame, kFrameCount + 1> frames;
    bool producerStateUnknown = false;

    ~Probe() {
        if (device != VK_NULL_HANDLE) {
            for (const Frame &frame : frames) {
                vkDestroyFence(device, frame.producerFence, nullptr);
            }
            vkDestroyCommandPool(device, pool, nullptr);
            for (const Slot &slot : slots) {
                vkDestroySemaphore(device, slot.ready, nullptr);
                vkDestroySemaphore(device, slot.released, nullptr);
                for (const Image &image : slot.images) {
                    vkDestroyImage(device, image.image, nullptr);
                    vkFreeMemory(device, image.memory, nullptr);
                }
            }
            vkDestroyDevice(device, nullptr);
        }
        if (instance != VK_NULL_HANDLE) {
            vkDestroyInstance(instance, nullptr);
        }
    }
};

bool check(VkResult result, const char *operation) {
    if (result == VK_SUCCESS) {
        return true;
    }
    AmethystM0Log(@"[M0a Vulkan/Metal] %s failed (%d)", operation, result);
    return false;
}

bool hasExtension(const std::vector<VkExtensionProperties> &extensions, const char *name) {
    for (const auto &extension : extensions) {
        if (strcmp(extension.extensionName, name) == 0) {
            return true;
        }
    }
    return false;
}

bool openDevice(Probe &probe) {
    uint32_t instanceExtensionCount = 0;
    if (!check(vkEnumerateInstanceExtensionProperties(nullptr, &instanceExtensionCount, nullptr),
               "vkEnumerateInstanceExtensionProperties count")) {
        return false;
    }
    std::vector<VkExtensionProperties> instanceExtensions(instanceExtensionCount);
    if (!check(vkEnumerateInstanceExtensionProperties(nullptr, &instanceExtensionCount,
                                                      instanceExtensions.data()),
               "vkEnumerateInstanceExtensionProperties")) {
        return false;
    }

    constexpr const char *portabilityEnumeration = "VK_KHR_portability_enumeration";
    const bool enumeratePortability = hasExtension(instanceExtensions, portabilityEnumeration);
    VkApplicationInfo appInfo{VK_STRUCTURE_TYPE_APPLICATION_INFO};
    appInfo.pApplicationName = "Amethyst M0a Vulkan/Metal";
    appInfo.apiVersion = VK_API_VERSION_1_2;
    VkExportMetalObjectCreateInfoEXT exportDevice{VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECT_CREATE_INFO_EXT};
    exportDevice.exportObjectType = VK_EXPORT_METAL_OBJECT_TYPE_METAL_DEVICE_BIT_EXT;
    VkInstanceCreateInfo instanceInfo{VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO};
    instanceInfo.pNext = &exportDevice;
    instanceInfo.pApplicationInfo = &appInfo;
    if (enumeratePortability) {
        instanceInfo.flags = VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR;
        instanceInfo.enabledExtensionCount = 1;
        instanceInfo.ppEnabledExtensionNames = &portabilityEnumeration;
    }
    if (!check(vkCreateInstance(&instanceInfo, nullptr, &probe.instance), "vkCreateInstance")) {
        return false;
    }
    MVKConfiguration configuration{};
    size_t configurationSize = sizeof(configuration);
    if (!check(vkGetMoltenVKConfigurationMVK(probe.instance, &configuration, &configurationSize),
               "vkGetMoltenVKConfigurationMVK") || !configuration.synchronousQueueSubmits) {
        AmethystM0Log(@"[M0a Vulkan/Metal] Synchronous MoltenVK queue submissions unavailable");
        return false;
    }

    uint32_t deviceCount = 0;
    if (!check(vkEnumeratePhysicalDevices(probe.instance, &deviceCount, nullptr),
               "vkEnumeratePhysicalDevices count") || deviceCount == 0) {
        AmethystM0Log(@"[M0a Vulkan/Metal] No Vulkan physical device");
        return false;
    }
    std::vector<VkPhysicalDevice> devices(deviceCount);
    if (!check(vkEnumeratePhysicalDevices(probe.instance, &deviceCount, devices.data()),
               "vkEnumeratePhysicalDevices")) {
        return false;
    }

    constexpr const char *portabilitySubset = "VK_KHR_portability_subset";
    for (VkPhysicalDevice physicalDevice : devices) {
        VkPhysicalDeviceProperties properties{};
        vkGetPhysicalDeviceProperties(physicalDevice, &properties);
        if (properties.apiVersion < VK_API_VERSION_1_2) {
            continue;
        }

        uint32_t extensionCount = 0;
        if (!check(vkEnumerateDeviceExtensionProperties(physicalDevice, nullptr, &extensionCount, nullptr),
                   "vkEnumerateDeviceExtensionProperties count")) {
            return false;
        }
        std::vector<VkExtensionProperties> extensions(extensionCount);
        if (!check(vkEnumerateDeviceExtensionProperties(physicalDevice, nullptr, &extensionCount,
                                                        extensions.data()),
                   "vkEnumerateDeviceExtensionProperties")) {
            return false;
        }
        VkPhysicalDeviceTimelineSemaphoreFeatures timeline{
            VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TIMELINE_SEMAPHORE_FEATURES
        };
        VkPhysicalDeviceFeatures2 features{VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2};
        features.pNext = &timeline;
        vkGetPhysicalDeviceFeatures2(physicalDevice, &features);
        if (!hasExtension(extensions, VK_EXT_METAL_OBJECTS_EXTENSION_NAME) || !timeline.timelineSemaphore) {
            continue;
        }

        uint32_t familyCount = 0;
        vkGetPhysicalDeviceQueueFamilyProperties(physicalDevice, &familyCount, nullptr);
        std::vector<VkQueueFamilyProperties> families(familyCount);
        vkGetPhysicalDeviceQueueFamilyProperties(physicalDevice, &familyCount, families.data());
        for (uint32_t family = 0; family < familyCount; ++family) {
            if ((families[family].queueFlags & VK_QUEUE_GRAPHICS_BIT) == 0) {
                continue;
            }
            const float priority = 1.0f;
            VkDeviceQueueCreateInfo queueInfo{VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO};
            queueInfo.queueFamilyIndex = family;
            queueInfo.queueCount = 1;
            queueInfo.pQueuePriorities = &priority;
            const char *enabled[] = {VK_EXT_METAL_OBJECTS_EXTENSION_NAME, portabilitySubset};
            VkDeviceCreateInfo deviceInfo{VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO};
            deviceInfo.pNext = &timeline;
            deviceInfo.queueCreateInfoCount = 1;
            deviceInfo.pQueueCreateInfos = &queueInfo;
            deviceInfo.enabledExtensionCount = hasExtension(extensions, portabilitySubset) ? 2 : 1;
            deviceInfo.ppEnabledExtensionNames = enabled;
            if (!check(vkCreateDevice(physicalDevice, &deviceInfo, nullptr, &probe.device), "vkCreateDevice")) {
                return false;
            }
            probe.physicalDevice = physicalDevice;
            vkGetDeviceQueue(probe.device, family, 0, &probe.producer);
            AmethystM0Log(@"[M0a Vulkan/Metal] Vulkan device %s (%u.%u.%u), graphics queue %u",
                  properties.deviceName, VK_API_VERSION_MAJOR(properties.apiVersion),
                  VK_API_VERSION_MINOR(properties.apiVersion), VK_API_VERSION_PATCH(properties.apiVersion), family);

            VkCommandPoolCreateInfo poolInfo{VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO};
            poolInfo.queueFamilyIndex = family;
            return check(vkCreateCommandPool(probe.device, &poolInfo, nullptr, &probe.pool), "vkCreateCommandPool");
        }
    }
    AmethystM0Log(@"[M0a Vulkan/Metal] Vulkan 1.2 graphics device with VK_EXT_metal_objects and timeline semaphores unavailable");
    return false;
}

void exportObject(Probe &probe, const void *objectInfo) {
    VkExportMetalObjectsInfoEXT info{VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT};
    info.pNext = objectInfo;
    probe.exportMetal(probe.device, &info);
}

bool openMetal(Probe &probe) {
    probe.exportMetal = reinterpret_cast<PFN_vkExportMetalObjectsEXT>(
        vkGetDeviceProcAddr(probe.device, "vkExportMetalObjectsEXT"));
    if (!probe.exportMetal) {
        AmethystM0Log(@"[M0a Vulkan/Metal] vkExportMetalObjectsEXT unavailable");
        return false;
    }
    VkExportMetalDeviceInfoEXT deviceInfo{VK_STRUCTURE_TYPE_EXPORT_METAL_DEVICE_INFO_EXT};
    exportObject(probe, &deviceInfo);
    probe.metalDevice = deviceInfo.mtlDevice;
    if (![probe.metalDevice supportsFamily:MTLGPUFamilyMetal4]) {
        AmethystM0Log(@"[M0a Vulkan/Metal] Exported Vulkan device does not support Metal 4");
        return false;
    }
    probe.consumer = [probe.metalDevice newMTL4CommandQueue];
    NSError *error = nil;
    probe.residency = [probe.metalDevice newResidencySetWithDescriptor:[MTLResidencySetDescriptor new]
                                                               error:&error];
    if (!probe.consumer || !probe.residency) {
        AmethystM0Log(@"[M0a Vulkan/Metal] Metal queue or residency set creation failed %@", error);
        return false;
    }
    AmethystM0Log(@"[M0a Vulkan/Metal] Exported Metal device %@", probe.metalDevice.name);
    return true;
}

bool createImage(Probe &probe, Image &output, const ImageFormat &format) {
    VkExportMetalObjectCreateInfoEXT exportInfo{VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECT_CREATE_INFO_EXT};
    exportInfo.exportObjectType = VK_EXPORT_METAL_OBJECT_TYPE_METAL_TEXTURE_BIT_EXT;
    VkImageCreateInfo info{VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO};
    info.pNext = &exportInfo;
    info.imageType = VK_IMAGE_TYPE_2D;
    info.format = format.vulkan;
    info.extent = {kExtent, kExtent, 1};
    info.mipLevels = 1;
    info.arrayLayers = 1;
    info.samples = VK_SAMPLE_COUNT_1_BIT;
    info.tiling = VK_IMAGE_TILING_OPTIMAL;
    info.usage = format.usage | VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT |
                 VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
    info.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    info.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;

    VkImageFormatProperties supported{};
    if (!check(vkGetPhysicalDeviceImageFormatProperties(probe.physicalDevice, info.format,
                                                        info.imageType, info.tiling, info.usage, 0,
                                                        &supported),
               "vkGetPhysicalDeviceImageFormatProperties") ||
        !check(vkCreateImage(probe.device, &info, nullptr, &output.image), "vkCreateImage")) {
        AmethystM0Log(@"[M0a Vulkan/Metal] Vulkan image format %d", format.vulkan);
        return false;
    }

    VkMemoryRequirements requirements{};
    vkGetImageMemoryRequirements(probe.device, output.image, &requirements);
    VkPhysicalDeviceMemoryProperties memoryProperties{};
    vkGetPhysicalDeviceMemoryProperties(probe.physicalDevice, &memoryProperties);
    constexpr VkMemoryPropertyFlags allocationMask =
        VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | VK_MEMORY_PROPERTY_LAZILY_ALLOCATED_BIT;
    bool bound = false;
    for (uint32_t index = 0; index < memoryProperties.memoryTypeCount; ++index) {
        if (!(requirements.memoryTypeBits & (1u << index)) ||
            (memoryProperties.memoryTypes[index].propertyFlags & allocationMask) !=
                VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) {
            continue;
        }
        VkMemoryAllocateInfo memoryInfo{VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO};
        memoryInfo.allocationSize = requirements.size;
        memoryInfo.memoryTypeIndex = index;
        bound = check(vkAllocateMemory(probe.device, &memoryInfo, nullptr, &output.memory), "vkAllocateMemory") &&
                check(vkBindImageMemory(probe.device, output.image, output.memory, 0), "vkBindImageMemory");
        break;
    }
    if (!bound) {
        AmethystM0Log(@"[M0a Vulkan/Metal] Persistent device memory unavailable for Vulkan image format %d", format.vulkan);
        return false;
    }

    VkExportMetalTextureInfoEXT textureInfo{VK_STRUCTURE_TYPE_EXPORT_METAL_TEXTURE_INFO_EXT};
    textureInfo.image = output.image;
    textureInfo.plane = VK_IMAGE_ASPECT_PLANE_0_BIT;
    exportObject(probe, &textureInfo);
    output.texture = textureInfo.mtlTexture;
    if (!output.texture || output.texture.device != probe.metalDevice ||
        output.texture.pixelFormat != format.metal || output.texture.storageMode == MTLStorageModeMemoryless ||
        output.texture.width != kExtent || output.texture.height != kExtent || output.texture.sampleCount != 1) {
        AmethystM0Log(@"[M0a Vulkan/Metal] Unexpected Metal texture for Vulkan image format %d: %@",
              format.vulkan, output.texture);
        return false;
    }
    [probe.residency addAllocation:output.texture];
    return true;
}

bool createTimelineSemaphore(Probe &probe, VkSemaphore &output, id<MTLSharedEvent> __strong &event,
                             size_t slotIndex, const char *role) {
    VkExportMetalObjectCreateInfoEXT exportInfo{VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECT_CREATE_INFO_EXT};
    exportInfo.exportObjectType = VK_EXPORT_METAL_OBJECT_TYPE_METAL_SHARED_EVENT_BIT_EXT;
    VkSemaphoreTypeCreateInfo timeline{VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO};
    timeline.pNext = &exportInfo;
    timeline.semaphoreType = VK_SEMAPHORE_TYPE_TIMELINE;
    VkSemaphoreCreateInfo info{VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO};
    info.pNext = &timeline;
    if (!check(vkCreateSemaphore(probe.device, &info, nullptr, &output), "vkCreateSemaphore")) {
        return false;
    }
    VkExportMetalSharedEventInfoEXT eventInfo{VK_STRUCTURE_TYPE_EXPORT_METAL_SHARED_EVENT_INFO_EXT};
    eventInfo.semaphore = output;
    exportObject(probe, &eventInfo);
    event = eventInfo.mtlSharedEvent;
    if (!event) {
        AmethystM0Log(@"[M0a Vulkan/Metal] Slot %zu %s timeline export returned nil MTLSharedEvent", slotIndex, role);
        return false;
    }
    // MTLEvent.device may be nil for an MTLSharedEvent. Synchronization is verified
    // by Vulkan and Metal observing each other's timeline values and the GPU readback.
    uint64_t vulkanValue;
    if (!check(vkGetSemaphoreCounterValue(probe.device, output, &vulkanValue), "vkGetSemaphoreCounterValue")) {
        return false;
    }
    const uint64_t metalValue = event.signaledValue;
    AmethystM0Log(@"[M0a Vulkan/Metal] Slot %zu %s shared event exported, initial Vulkan=%llu Metal=%llu",
                  slotIndex, role, (unsigned long long)vulkanValue, (unsigned long long)metalValue);
    return vulkanValue == 0 && metalValue == 0;
}

bool prepare(Probe &probe) {
    if (!openDevice(probe) || !openMetal(probe)) {
        return false;
    }
    for (size_t slotIndex = 0; slotIndex < probe.slots.size(); ++slotIndex) {
        Slot &slot = probe.slots[slotIndex];
        for (size_t i = 0; i < kFormatCount; ++i) {
            if (!createImage(probe, slot.images[i], kFormats[i])) {
                return false;
            }
        }
        if (!createTimelineSemaphore(probe, slot.ready, slot.readyEvent, slotIndex, "ready") ||
            !createTimelineSemaphore(probe, slot.released, slot.releasedEvent, slotIndex, "release")) {
            return false;
        }
        if (slot.readyEvent == slot.releasedEvent) {
            AmethystM0Log(@"[M0a Vulkan/Metal] Slot %zu exported the same event for ready and release", slotIndex);
            return false;
        }
    }
    for (Frame &frame : probe.frames) {
        VkFenceCreateInfo fenceInfo{VK_STRUCTURE_TYPE_FENCE_CREATE_INFO};
        VkCommandBufferAllocateInfo commandInfo{VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO};
        commandInfo.commandPool = probe.pool;
        commandInfo.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
        commandInfo.commandBufferCount = 1;
        if (!check(vkCreateFence(probe.device, &fenceInfo, nullptr, &frame.producerFence), "vkCreateFence") ||
            !check(vkAllocateCommandBuffers(probe.device, &commandInfo, &frame.producerCommands),
                   "vkAllocateCommandBuffers")) {
            return false;
        }
        frame.allocator = [probe.metalDevice newCommandAllocator];
        frame.commands = [probe.metalDevice newCommandBuffer];
        frame.readback = [probe.metalDevice newBufferWithLength:kFormatCount * kPlaneBytes
                                                      options:MTLResourceStorageModeShared];
        frame.completion = dispatch_semaphore_create(0);
        if (!frame.allocator || !frame.commands || !frame.readback || !frame.completion) {
            AmethystM0Log(@"[M0a Vulkan/Metal] Metal frame resource allocation failed");
            return false;
        }
        memset(frame.readback.contents, 0xcd, frame.readback.length);
        [probe.residency addAllocation:frame.readback];
    }
    [probe.residency commit];
    [probe.consumer addResidencySet:probe.residency];
    return true;
}

std::array<uint8_t, 4> expectedColor(uint8_t frameId) {
    return {frameId, static_cast<uint8_t>(17 * frameId), static_cast<uint8_t>(255 - frameId), 255};
}

bool encodeProducer(Frame &frame, const Slot &slot, uint8_t frameId) {
    VkCommandBuffer commands = frame.producerCommands;
    VkCommandBufferBeginInfo info{VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
    info.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
    if (!check(vkBeginCommandBuffer(commands, &info), "vkBeginCommandBuffer")) {
        return false;
    }
    auto color = expectedColor(frameId);
    for (size_t i = 0; i < kFormatCount; ++i) {
        VkImage image = slot.images[i].image;
        const VkImageAspectFlags aspect = kFormats[i].aspect;
        VkImageSubresourceRange range{aspect, 0, 1, 0, 1};
        if (slot.publishedValue == 0) {
            VkImageMemoryBarrier initialize{VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER};
            initialize.dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
            initialize.oldLayout = VK_IMAGE_LAYOUT_UNDEFINED;
            initialize.newLayout = VK_IMAGE_LAYOUT_GENERAL;
            initialize.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
            initialize.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
            initialize.image = image;
            initialize.subresourceRange = range;
            vkCmdPipelineBarrier(commands, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT,
                                 0, 0, nullptr, 0, nullptr, 1, &initialize);
        }
        if (aspect == VK_IMAGE_ASPECT_COLOR_BIT) {
            VkClearColorValue clear{};
            for (size_t channel = 0; channel < color.size(); ++channel) {
                clear.float32[channel] = color[channel] / 255.0f;
            }
            vkCmdClearColorImage(commands, image, VK_IMAGE_LAYOUT_GENERAL, &clear, 1, &range);
        } else {
            VkClearDepthStencilValue clear{frameId / 8.0f, frameId};
            vkCmdClearDepthStencilImage(commands, image, VK_IMAGE_LAYOUT_GENERAL, &clear, 1, &range);
        }
    }
    return check(vkEndCommandBuffer(commands), "vkEndCommandBuffer");
}

bool encodeConsumer(Frame &frame, const Slot &slot) {
    [frame.commands beginCommandBufferWithAllocator:frame.allocator];
    id<MTL4ComputeCommandEncoder> encoder = [frame.commands computeCommandEncoder];
    if (!encoder) {
        [frame.commands endCommandBuffer];
        AmethystM0Log(@"[M0a Vulkan/Metal] Metal blit encoder creation failed");
        return false;
    }
    for (size_t i = 0; i < kFormatCount; ++i) {
        [encoder copyFromTexture:slot.images[i].texture
                     sourceSlice:0
                     sourceLevel:0
                    sourceOrigin:MTLOriginMake(0, 0, 0)
                      sourceSize:MTLSizeMake(kExtent, kExtent, 1)
                        toBuffer:frame.readback
               destinationOffset:i * kPlaneBytes
          destinationBytesPerRow:kBytesPerRow
        destinationBytesPerImage:0
                         options:kFormats[i].readback];
    }
    [encoder endEncoding];
    [frame.commands endCommandBuffer];
    return true;
}

enum class PublishResult { Submitted, InjectedFailure, Failed };

PublishResult publish(Probe &probe, Frame &frame, Slot &slot, uint8_t frameId,
                      bool waitForProducerCompletion, bool rejectSubmit = false) {
    if (!encodeProducer(frame, slot, frameId) || !encodeConsumer(frame, slot)) {
        return PublishResult::Failed;
    }
    const uint64_t value = slot.publishedValue + 1;
    const bool reusing = slot.queuedReleaseValue != 0;
    VkTimelineSemaphoreSubmitInfo timeline{VK_STRUCTURE_TYPE_TIMELINE_SEMAPHORE_SUBMIT_INFO};
    timeline.waitSemaphoreValueCount = reusing ? 1 : 0;
    timeline.pWaitSemaphoreValues = reusing ? &slot.queuedReleaseValue : nullptr;
    timeline.signalSemaphoreValueCount = 1;
    timeline.pSignalSemaphoreValues = &value;
    const VkPipelineStageFlags waitStage = VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
    VkSubmitInfo submit{VK_STRUCTURE_TYPE_SUBMIT_INFO};
    submit.pNext = &timeline;
    submit.waitSemaphoreCount = timeline.waitSemaphoreValueCount;
    submit.pWaitSemaphores = reusing ? &slot.released : nullptr;
    submit.pWaitDstStageMask = reusing ? &waitStage : nullptr;
    submit.commandBufferCount = 1;
    submit.pCommandBuffers = &frame.producerCommands;
    submit.signalSemaphoreCount = 1;
    submit.pSignalSemaphores = &slot.ready;

    if (!AmethystM0ShouldRun()) {
        AmethystM0Log(@"[M0a Vulkan/Metal] Stopped before Vulkan submission");
        return PublishResult::Failed;
    }
    const VkResult result = rejectSubmit ? VK_ERROR_DEVICE_LOST :
        vkQueueSubmit(probe.producer, 1, &submit, frame.producerFence);
    if (result != VK_SUCCESS) {
        if (rejectSubmit) {
            return PublishResult::InjectedFailure;
        }
        check(result, "vkQueueSubmit");
        probe.producerStateUnknown = true;
        return PublishResult::Failed;
    }
    frame.producerSubmitted = true;
    slot.publishedValue = value;
    if (waitForProducerCompletion &&
        !check(vkWaitForFences(probe.device, 1, &frame.producerFence, VK_TRUE, kTimeout),
               "diagnostic wait for Vulkan producer")) {
        return PublishResult::Failed;
    }
    if (!AmethystM0ShouldRun()) {
        AmethystM0Log(@"[M0a Vulkan/Metal] Stopped before Metal submission");
        return PublishResult::Failed;
    }

    MTL4CommitOptions *options = [MTL4CommitOptions new];
    Frame *completedFrame = &frame;
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
        completedFrame->error = feedback.error;
        dispatch_semaphore_signal(completedFrame->completion);
    }];
    const id<MTL4CommandBuffer> commands[] = {frame.commands};
    [probe.consumer waitForEvent:slot.readyEvent value:value];
    if (frameId == 1 && probe.reuseGate) {
        [probe.consumer waitForEvent:probe.reuseGate value:1];
    }
    [probe.consumer commit:commands count:1 options:options];
    [probe.consumer signalEvent:slot.releasedEvent value:value];
    frame.consumerSubmitted = true;
    slot.queuedReleaseValue = value;
    AmethystM0Log(@"[M0a Vulkan/Metal] Queued frame %u, ready/release %llu", frameId, (unsigned long long)value);
    return PublishResult::Submitted;
}

bool verifyBlockedReuse(const Probe &probe) {
    const Frame &first = probe.frames[1];
    const Frame &reused = probe.frames[kSlotCount + 1];
    if (!check(vkWaitForFences(probe.device, 1, &first.producerFence, VK_TRUE, kTimeout),
               "wait for first Vulkan write while Metal read is gated")) {
        return false;
    }
    constexpr uint64_t kReuseProofWindow = 20 * NSEC_PER_MSEC;
    const VkResult result = vkWaitForFences(probe.device, 1, &reused.producerFence, VK_TRUE, kReuseProofWindow);
    const Slot &slot = probe.slots[0];
    if (result != VK_TIMEOUT || slot.readyEvent.signaledValue != 1 || slot.releasedEvent.signaledValue != 0) {
        AmethystM0Log(@"[M0a Vulkan/Metal] Reuse did not wait for Metal release, fence result %d", result);
        return false;
    }
    AmethystM0Log(@"[M0a Vulkan/Metal] Frame %zu reuse stayed blocked while frame 1 Metal read was held",
                  kSlotCount + 1);
    return true;
}

bool drain(Probe &probe) {
    std::vector<VkFence> fences;
    std::vector<VkSemaphore> releases;
    std::vector<uint64_t> releaseValues;
    for (const Frame &frame : probe.frames) {
        if (frame.producerSubmitted) {
            fences.push_back(frame.producerFence);
        }
    }
    for (const Slot &slot : probe.slots) {
        if (slot.queuedReleaseValue != 0) {
            releases.push_back(slot.released);
            releaseValues.push_back(slot.queuedReleaseValue);
        }
    }

    if (probe.producerStateUnknown) {
        return false;
    }
    if (!fences.empty() &&
        !check(vkWaitForFences(probe.device, static_cast<uint32_t>(fences.size()), fences.data(),
                               VK_TRUE, kTimeout), "drain Vulkan producer")) {
        return false;
    }

    const dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, kTimeout);
    for (const Frame &frame : probe.frames) {
        if (frame.consumerSubmitted && dispatch_semaphore_wait(frame.completion, deadline) != 0) {
            AmethystM0Log(@"[M0a Vulkan/Metal] Metal commit feedback timed out");
            return false;
        }
    }
    if (releases.empty()) {
        return true;
    }
    VkSemaphoreWaitInfo wait{VK_STRUCTURE_TYPE_SEMAPHORE_WAIT_INFO};
    wait.semaphoreCount = static_cast<uint32_t>(releases.size());
    wait.pSemaphores = releases.data();
    wait.pValues = releaseValues.data();
    return check(vkWaitSemaphores(probe.device, &wait, kTimeout), "observe Metal release in Vulkan");
}

bool verifyPixels(const Frame &frame, uint8_t frameId) {
    if (frame.error) {
        AmethystM0Log(@"[M0a Vulkan/Metal] Metal commit failed for frame %u: %@", frameId, frame.error);
        return false;
    }
    const auto color = expectedColor(frameId);
    const float expectedDepth = frameId / 8.0f;
    const auto *bytes = static_cast<const uint8_t *>(frame.readback.contents);
    for (NSUInteger row = 0; row < kExtent; ++row) {
        for (NSUInteger column = 0; column < kExtent; ++column) {
            const NSUInteger offset = row * kBytesPerRow + column * sizeof(float);
            float depth = 0;
            float depthStencil = 0;
            memcpy(&depth, bytes + kPlaneBytes + offset, sizeof(depth));
            memcpy(&depthStencil, bytes + 2 * kPlaneBytes + offset, sizeof(depthStencil));
            if (memcmp(bytes + offset, color.data(), color.size()) != 0 ||
                depth != expectedDepth || depthStencil != expectedDepth) {
                AmethystM0Log(@"[M0a Vulkan/Metal] Frame %u, pixel (%lu,%lu), red %u, D32 %g, D32S8 %g, expected red %u depth %g",
                      frameId, (unsigned long)column, (unsigned long)row, bytes[offset], depth, depthStencil,
                      color[0], expectedDepth);
                return false;
            }
        }
    }
    return true;
}

bool verifyLostSubmit(const Frame &frame, const Slot &slot) {
    if (frame.producerSubmitted || frame.consumerSubmitted || slot.publishedValue != 0 ||
        slot.queuedReleaseValue != 0 || slot.readyEvent.signaledValue != 0 ||
        slot.releasedEvent.signaledValue != 0 ||
        static_cast<const uint8_t *>(frame.readback.contents)[0] != 0xcd) {
        AmethystM0Log(@"[M0a Vulkan/Metal] Injected submit failure advanced frame state");
        return false;
    }
    AmethystM0Log(@"[M0a Vulkan/Metal] Injected submit failure left ready, release and readback untouched");
    return true;
}

std::mutex probeMutex;
Probe *pendingProbe = nullptr;

} // namespace

int AmethystRunVulkanMetalProbe(bool waitForProducerCompletion) {
    @autoreleasepool {
        std::lock_guard lock(probeMutex);
        if (pendingProbe) {
            AmethystM0Log(@"[M0a Vulkan/Metal] A prior probe has unresolved GPU work, reopen the app to retry");
            return 2;
        }
        if (setenv("MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS", "1", 1) != 0) {
            AmethystM0Log(@"[M0a Vulkan/Metal] Could not configure synchronous MoltenVK queue submissions");
            return 1;
        }
        AmethystM0Log(@"[M0a Vulkan/Metal] Producer completion diagnostic %@", waitForProducerCompletion ? @"on" : @"off");
        auto probe = std::make_unique<Probe>();
        if (!prepare(*probe)) {
            return 1;
        }
        if (!waitForProducerCompletion) {
            probe->reuseGate = [probe->metalDevice newSharedEvent];
            if (!probe->reuseGate) {
                AmethystM0Log(@"[M0a Vulkan/Metal] Reuse-test gate creation failed");
                return 1;
            }
        }
        Frame &failed = probe->frames[0];
        Slot &first = probe->slots[0];
        if (publish(*probe, failed, first, 0, waitForProducerCompletion, true) != PublishResult::InjectedFailure ||
            !verifyLostSubmit(failed, first)) {
            return 1;
        }

        bool submitted = true;
        for (uint8_t frameId = 1; frameId <= kFrameCount; ++frameId) {
            Slot &slot = probe->slots[(frameId - 1) % kSlotCount];
            if (publish(*probe, probe->frames[frameId], slot, frameId, waitForProducerCompletion) != PublishResult::Submitted) {
                submitted = false;
                break;
            }
            if (frameId == kSlotCount + 1 && probe->reuseGate) {
                submitted = verifyBlockedReuse(*probe);
                // Only this test gate is host-driven. Both slot timelines are advanced by GPU work.
                probe->reuseGate.signaledValue = 1;
                if (!submitted) {
                    break;
                }
            }
        }
        if (probe->reuseGate && probe->reuseGate.signaledValue == 0) {
            probe->reuseGate.signaledValue = 1;
        }
        if (!drain(*probe)) {
            // Both APIs may still hold work using the exported resources.
            pendingProbe = probe.release();
            AmethystM0Log(@"[M0a Vulkan/Metal] Retaining in-flight resources, reopen the app to retry");
            return 2;
        }
        if (!submitted) {
            return 1;
        }
        for (uint8_t frameId = 1; frameId <= kFrameCount; ++frameId) {
            if (!verifyPixels(probe->frames[frameId], frameId)) {
                return 1;
            }
        }
        for (const Slot &slot : probe->slots) {
            const uint64_t expected = kFrameCount / kSlotCount;
            if (slot.readyEvent.signaledValue != expected || slot.releasedEvent.signaledValue != expected) {
                AmethystM0Log(@"[M0a Vulkan/Metal] Unexpected final shared-event values");
                return 1;
            }
        }
        AmethystM0Log(@"[M0a Vulkan/Metal] PASS, %zu frame IDs and both depth formats across %zu recycled slots",
              kFrameCount, kSlotCount);
        return 0;
    }
}
