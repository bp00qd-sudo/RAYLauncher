#include "m0b-frame.h"
#include "m1-frame.h"
#import "m1-present.h"
#import "m0b-enhancement.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <dispatch/dispatch.h>
#include <vulkan/vulkan_metal.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <memory>
#include <mutex>
#include <new>

namespace {

constexpr uint32_t pipelineMode = 2;
constexpr uint32_t waitMode = 3;
constexpr uint64_t producerTimeoutNs = 50 * NSEC_PER_MSEC;
constexpr uint64_t reuseWarmupFrames = 240;
constexpr int64_t reuseHoldMs = 180;
constexpr int64_t reuseHoldNs = reuseHoldMs * NSEC_PER_MSEC;
constexpr int64_t reuseObserveNs = 8 * NSEC_PER_MSEC;
constexpr unsigned sampleGrid = 8;
constexpr unsigned sampleCount = sampleGrid * sampleGrid;
constexpr uint64_t handoffWarmupFrames = 240;
constexpr size_t handoffSampleCount = 120;
constexpr uint64_t handoffCadence = 4;

struct ClockSample {
    MTLTimestamp hostNs = 0;
    MTLTimestamp gpu = 0;
};

struct HandoffSample {
    ClockSample before;
    ClockSample after;
    double metalStartSeconds = 0;
    double metalEndSeconds = 0;
    bool completed = false;
};

struct HandoffTiming {
    VkQueryPool queryPool = VK_NULL_HANDLE;
    PFN_vkCreateQueryPool create = nullptr;
    PFN_vkDestroyQueryPool destroy = nullptr;
    PFN_vkCmdResetQueryPool reset = nullptr;
    PFN_vkCmdWriteTimestamp write = nullptr;
    PFN_vkGetQueryPoolResults results = nullptr;
    std::array<HandoffSample, handoffSampleCount> samples;
    std::array<double, handoffSampleCount> queueMs;
    std::array<double, handoffSampleCount> readDoneMs;
    size_t recorded = 0;
    size_t resolved = 0;
    size_t valid = 0;
    bool loggedInvalidSample = false;
    bool reported = false;
};

struct Image {
    VkImage handle = VK_NULL_HANDLE;
    VkDeviceMemory memory = VK_NULL_HANDLE;
    id<MTLTexture> texture;
};

struct Frame {
    uint64_t id = 0;
    uint64_t depthDoneValue = 0;
    uint64_t readyValue = 0;
    uint64_t producerValue = 0;
    uint64_t waitedRelease = 0;
    uintptr_t pendingDepth = 0;
    uintptr_t pendingColor = 0;
    size_t handoffSample = 0;
    uint32_t enhancementMode = 0;
    RAYM0bCamera camera{};
    bool handoffEndRecorded = false;
    bool aborted = false;
    bool recordingDiscarded = false;
    bool consumerQueued = false;
    bool consumerComplete = false;
};

struct Slot {
    Image color;
    Image depth;
    VkSemaphore ready = VK_NULL_HANDLE;
    VkSemaphore released = VK_NULL_HANDLE;
    id<MTLSharedEvent> readyEvent;
    id<MTLSharedEvent> releaseEvent;
    Frame current;
    Frame previous;
    uint64_t nextValue = 0;
    uint64_t releaseValue = 0;
    bool initialized = false;
};

struct Driver {
    PFN_vkCreateImage createImage = nullptr;
    PFN_vkDestroyImage destroyImage = nullptr;
    PFN_vkGetImageMemoryRequirements getImageMemoryRequirements = nullptr;
    PFN_vkAllocateMemory allocateMemory = nullptr;
    PFN_vkFreeMemory freeMemory = nullptr;
    PFN_vkBindImageMemory bindImageMemory = nullptr;
    PFN_vkCreateSemaphore createSemaphore = nullptr;
    PFN_vkDestroySemaphore destroySemaphore = nullptr;
    PFN_vkGetSemaphoreCounterValue getSemaphoreCounterValue = nullptr;
    PFN_vkWaitSemaphores waitSemaphores = nullptr;
    PFN_vkExportMetalObjectsEXT exportMetalObjects = nullptr;
};

struct ReuseTest {
    id<MTLSharedEvent> gate;
    id<MTLSharedEvent> ready;
    id<MTLSharedEvent> released;
    VkSemaphore releaseSemaphore = VK_NULL_HANDLE;
    uint64_t generation = 0;
    uint64_t heldValue = 0;
    uint64_t heldTicket = 0;
    std::atomic<bool> gateOpened{false};
    std::atomic<uint64_t> blockedSuccessor{0};
    bool observationQueued = false;
};

struct Pool {
    VkPhysicalDevice physicalDevice = VK_NULL_HANDLE;
    VkDevice device = VK_NULL_HANDLE;
    PFN_vkGetDeviceProcAddr deviceProcAddr = nullptr;
    Driver driver;
    uint64_t generation = 0;
    uint32_t mode = 0;
    uint32_t width = 0;
    uint32_t height = 0;
    VkFormat depthFormat = VK_FORMAT_UNDEFINED;
    id<MTLDevice> metal;
    id<MTL4CommandQueue> queue;
    id<MTLComputePipelineState> pipeline;
    std::array<Slot, 2> slots;
    size_t nextSlot = 0;
    uint64_t reused = 0;
    uint64_t pendingReuse = 0;
    uint64_t saturated = 0;
    uint64_t completed = 0;
    uint64_t abandoned = 0;
    std::array<double, 120> gpuSamples;
    size_t gpuSampleCount = 0;
    bool disabled = false;
    bool uncertain = false;
    bool verifyReuse = false;
    std::shared_ptr<ReuseTest> reuseTest;
    std::unique_ptr<HandoffTiming> handoff;
    RAYM0bEnhancement *enhancement;
    id<MTLSharedEvent> lastEnhancementRelease;
    uint64_t lastEnhancementReleaseValue = 0;
    uint64_t enhancementSkippedBusy = 0;
    uint64_t captureSkippedBusy = 0;
    bool enhancementRequested = false;
    bool enhancementAttempted = false;

    ~Pool() {
        clearResources();
    }

    void clearResources() {
        if (handoff && handoff->queryPool) handoff->destroy(device, handoff->queryPool, nullptr);
        handoff.reset();
        for (Slot &slot : slots) {
            if (slot.ready) driver.destroySemaphore(device, slot.ready, nullptr);
            if (slot.released) driver.destroySemaphore(device, slot.released, nullptr);
            for (const Image *image : {&slot.color, &slot.depth}) {
                if (image->handle) driver.destroyImage(device, image->handle, nullptr);
                if (image->memory) driver.freeMemory(device, image->memory, nullptr);
            }
            slot = {};
        }
        pipeline = nil;
        enhancement = nil;
        lastEnhancementRelease = nil;
        queue = nil;
        metal = nil;
    }
};

struct Sample {
    uint32_t rgba;
    float depth;
};
static_assert(sizeof(Sample) == 8);

std::mutex poolMutex;
// Destroyed through device retirement or a drained scene transition. During
// process exit, iOS reclaims a pool whose GPU state could not be confirmed.
Pool *pool = nullptr;
uint64_t lastTicket = 0;
bool reuseTestStarted = false;
std::mutex reuseCancellationMutex;
uint64_t reuseCancelledThrough = 0;
std::weak_ptr<ReuseTest> cancellableReuseTest;

bool check(VkResult result, const char *operation) {
    if (result == VK_SUCCESS) return true;
    fprintf(stderr, "[M0b] %s failed (%d)\n", operation, result);
    return false;
}

bool loadDriver(Pool &target, PFN_vkGetDeviceProcAddr getProc) {
#define LOAD(field, name) \
    target.driver.field = reinterpret_cast<PFN_##name>(getProc(target.device, #name)); \
    if (!target.driver.field) { \
        fprintf(stderr, "[M0b] Required Vulkan entry point %s missing\n", #name); \
        return false; \
    }
    LOAD(createImage, vkCreateImage)
    LOAD(destroyImage, vkDestroyImage)
    LOAD(getImageMemoryRequirements, vkGetImageMemoryRequirements)
    LOAD(allocateMemory, vkAllocateMemory)
    LOAD(freeMemory, vkFreeMemory)
    LOAD(bindImageMemory, vkBindImageMemory)
    LOAD(createSemaphore, vkCreateSemaphore)
    LOAD(destroySemaphore, vkDestroySemaphore)
    LOAD(getSemaphoreCounterValue, vkGetSemaphoreCounterValue)
    LOAD(waitSemaphores, vkWaitSemaphores)
    LOAD(exportMetalObjects, vkExportMetalObjectsEXT)
#undef LOAD
    return true;
}

bool initializeHandoffTiming(Pool &target) {
    target.handoff = std::make_unique<HandoffTiming>();
    HandoffTiming &timing = *target.handoff;
#define LOAD_TIMING(field, name) \
    timing.field = reinterpret_cast<PFN_##name>(target.deviceProcAddr(target.device, #name)); \
    if (!timing.field) return false;
    LOAD_TIMING(create, vkCreateQueryPool)
    LOAD_TIMING(destroy, vkDestroyQueryPool)
    LOAD_TIMING(reset, vkCmdResetQueryPool)
    LOAD_TIMING(write, vkCmdWriteTimestamp)
    LOAD_TIMING(results, vkGetQueryPoolResults)
#undef LOAD_TIMING
    VkQueryPoolCreateInfo createInfo{};
    createInfo.sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO;
    createInfo.queryType = VK_QUERY_TYPE_TIMESTAMP;
    createInfo.queryCount = 2 * handoffSampleCount;
    VkQueryPool queries = VK_NULL_HANDLE;
    if (timing.create(target.device, &createInfo, nullptr, &queries) != VK_SUCCESS) return false;
    timing.queryPool = queries;
    fprintf(stderr, "[M0b Handoff] Recording %zu frames (every %llu frames) with host-clock calibration\n",
            handoffSampleCount, (unsigned long long)handoffCadence);
    return true;
}

ClockSample sampleClocks(id<MTLDevice> device) {
    ClockSample sample;
    [device sampleTimestamps:&sample.hostNs gpuTimestamp:&sample.gpu];
    return sample;
}

void collectHandoffTiming(Pool &target) {
    if (!target.handoff || target.handoff->reported) return;
    HandoffTiming &timing = *target.handoff;
    while (timing.resolved < timing.recorded) {
        HandoffSample &sample = timing.samples[timing.resolved];
        if (!sample.completed) break;
        uint64_t producer[2]{};
        if (sample.after.gpu) {
            VkResult result = timing.results(target.device, timing.queryPool, (uint32_t)(2 * timing.resolved),
                2, sizeof(producer), producer, sizeof(producer[0]), VK_QUERY_RESULT_64_BIT);
            if (result == VK_NOT_READY) break;
            if (result != VK_SUCCESS) producer[1] = 0;
        }
        ++timing.resolved;
        const ClockSample &before = sample.before;
        const ClockSample &after = sample.after;
        const auto [firstMarker, lastMarker] = std::minmax(producer[0], producer[1]);
        const double metalStartNs = sample.metalStartSeconds * NSEC_PER_SEC;
        const double metalEndNs = sample.metalEndSeconds * NSEC_PER_SEC;
        double copyEndNs = 0;
        // MoltenVK returns legacy Metal counters. Equal timestamps identify its CPU fallback.
        if (before.gpu && before.hostNs && before.hostNs < after.hostNs &&
                before.gpu <= firstMarker && firstMarker < lastMarker && lastMarker <= after.gpu) {
            const double fraction = (double)(firstMarker - before.gpu) / (after.gpu - before.gpu);
            copyEndNs = before.hostNs + fraction * (after.hostNs - before.hostNs);
        }
        // Metal 4 feedback already reports the host time of GPU execution, in seconds.
        if (!copyEndNs || !std::isfinite(metalStartNs) || !std::isfinite(metalEndNs) ||
                copyEndNs > metalStartNs || metalStartNs > metalEndNs || metalEndNs > after.hostNs) {
            if (!timing.loggedInvalidSample) {
                timing.loggedInvalidSample = true;
                fprintf(stderr, "[M0b Handoff] Invalid timestamps: before=(host=%llu gpu=%llu) Vulkan=[%llu,%llu] "
                        "copy-end-host=%.0f Metal-host=[%.0f,%.0f] after=(host=%llu gpu=%llu)\n",
                        (unsigned long long)before.hostNs, (unsigned long long)before.gpu,
                        (unsigned long long)producer[0], (unsigned long long)producer[1],
                        copyEndNs, metalStartNs, metalEndNs, (unsigned long long)after.hostNs, (unsigned long long)after.gpu);
            }
            continue;
        }
        timing.queueMs[timing.valid] = (metalStartNs - copyEndNs) / NSEC_PER_MSEC;
        timing.readDoneMs[timing.valid] = (metalEndNs - copyEndNs) / NSEC_PER_MSEC;
        ++timing.valid;
    }
    if (timing.resolved != handoffSampleCount) return;
    timing.reported = true;
    if (timing.valid != handoffSampleCount) {
        fprintf(stderr, "[M0b Handoff] Incomplete GPU timing: valid=%zu expected=%zu\n", timing.valid, handoffSampleCount);
        return;
    }
    std::sort(timing.queueMs.begin(), timing.queueMs.end());
    std::sort(timing.readDoneMs.begin(), timing.readDoneMs.end());
    constexpr size_t p95 = (handoffSampleCount * 95 + 99) / 100 - 1;
    fprintf(stderr, "[M0b Handoff] Color copy marker to Metal GPU start P95=%.3f ms; to Metal GPU completion P95=%.3f ms n=%zu\n",
            timing.queueMs[p95], timing.readDoneMs[p95], timing.valid);
}

void exportMetal(Pool &target, void *objectInfo) {
    VkExportMetalObjectsInfoEXT info{};
    info.sType = VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT;
    info.pNext = objectInfo;
    target.driver.exportMetalObjects(target.device, &info);
}

bool createImage(Pool &target, Image &output, VkFormat format, VkImageUsageFlags usage,
                 MTLPixelFormat metalFormat, const VkPhysicalDeviceMemoryProperties &properties) {
    VkExportMetalObjectCreateInfoEXT exportInfo{};
    exportInfo.sType = VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECT_CREATE_INFO_EXT;
    exportInfo.exportObjectType = VK_EXPORT_METAL_OBJECT_TYPE_METAL_TEXTURE_BIT_EXT;
    VkImageCreateInfo info{};
    info.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
    info.pNext = &exportInfo;
    info.imageType = VK_IMAGE_TYPE_2D;
    info.format = format;
    info.extent = {target.width, target.height, 1};
    info.mipLevels = 1;
    info.arrayLayers = 1;
    info.samples = VK_SAMPLE_COUNT_1_BIT;
    info.tiling = VK_IMAGE_TILING_OPTIMAL;
    info.usage = usage | VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT;
    info.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    info.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    if (!check(target.driver.createImage(target.device, &info, nullptr, &output.handle), "create slot image")) {
        return false;
    }

    VkMemoryRequirements required{};
    target.driver.getImageMemoryRequirements(target.device, output.handle, &required);
    constexpr auto memoryMask = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | VK_MEMORY_PROPERTY_LAZILY_ALLOCATED_BIT;
    uint32_t memoryType = 0;
    for (; memoryType < properties.memoryTypeCount; ++memoryType) {
        if ((required.memoryTypeBits & (1u << memoryType)) &&
            (properties.memoryTypes[memoryType].propertyFlags & memoryMask) == VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) {
            break;
        }
    }
    if (memoryType == properties.memoryTypeCount) {
        fprintf(stderr, "[M0b] No persistent device memory for image format %d\n", format);
        return false;
    }
    VkMemoryAllocateInfo allocation{};
    allocation.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    allocation.allocationSize = required.size;
    allocation.memoryTypeIndex = memoryType;
    if (!check(target.driver.allocateMemory(target.device, &allocation, nullptr, &output.memory), "allocate slot image") ||
        !check(target.driver.bindImageMemory(target.device, output.handle, output.memory, 0), "bind slot image")) {
        return false;
    }
    VkExportMetalTextureInfoEXT textureInfo{};
    textureInfo.sType = VK_STRUCTURE_TYPE_EXPORT_METAL_TEXTURE_INFO_EXT;
    textureInfo.image = output.handle;
    textureInfo.plane = VK_IMAGE_ASPECT_PLANE_0_BIT;
    exportMetal(target, &textureInfo);
    output.texture = textureInfo.mtlTexture;
    if (!output.texture || output.texture.device != target.metal || output.texture.pixelFormat != metalFormat ||
        output.texture.width != target.width || output.texture.height != target.height ||
        output.texture.sampleCount != 1 || output.texture.storageMode == MTLStorageModeMemoryless ||
        !(output.texture.usage & MTLTextureUsageShaderRead)) {
        fprintf(stderr, "[M0b] Exported image %d cannot be sampled directly by Metal\n", format);
        return false;
    }
    return true;
}

bool createTimeline(Pool &target, VkSemaphore &semaphore, id<MTLSharedEvent> __strong &event) {
    VkExportMetalObjectCreateInfoEXT exportInfo{};
    exportInfo.sType = VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECT_CREATE_INFO_EXT;
    exportInfo.exportObjectType = VK_EXPORT_METAL_OBJECT_TYPE_METAL_SHARED_EVENT_BIT_EXT;
    VkSemaphoreTypeCreateInfo timeline{};
    timeline.sType = VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO;
    timeline.pNext = &exportInfo;
    timeline.semaphoreType = VK_SEMAPHORE_TYPE_TIMELINE;
    VkSemaphoreCreateInfo info{};
    info.sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO;
    info.pNext = &timeline;
    if (!check(target.driver.createSemaphore(target.device, &info, nullptr, &semaphore), "create slot timeline")) {
        return false;
    }
    VkExportMetalSharedEventInfoEXT eventInfo{};
    eventInfo.sType = VK_STRUCTURE_TYPE_EXPORT_METAL_SHARED_EVENT_INFO_EXT;
    eventInfo.semaphore = semaphore;
    exportMetal(target, &eventInfo);
    event = eventInfo.mtlSharedEvent;
    uint64_t value = 0;
    return event && event.signaledValue == 0 &&
        check(target.driver.getSemaphoreCounterValue(target.device, semaphore, &value), "read initial slot timeline") &&
        value == 0;
}

id<MTLComputePipelineState> buildPipeline(id<MTLDevice> device) {
    NSString *source = @"#include <metal_stdlib>\n"
        "using namespace metal;\n"
        "struct Sample { uint rgba; float depth; };\n"
        "kernel void raySampleFrame(texture2d<float, access::read> color [[texture(0)]],\n"
        "                           depth2d<float, access::read> solidDepth [[texture(1)]],\n"
        "                           device Sample *samples [[buffer(0)]],\n"
        "                           uint2 index [[thread_position_in_grid]],\n"
        "                           uint2 grid [[threads_per_grid]]) {\n"
        "    uint2 size = uint2(color.get_width(), color.get_height());\n"
        "    uint2 point = (2 * index + 1) * size / (2 * grid);\n"
        "    uint4 rgba = uint4(round(clamp(color.read(point), 0.0f, 1.0f) * 255.0f));\n"
        "    samples[index.y * grid.x + index.x] = {rgba.x | (rgba.y << 8) | (rgba.z << 16) | (rgba.w << 24),\n"
        "                                        solidDepth.read(point)};\n"
        "}\n";
    NSError *error = nil;
    id<MTL4Compiler> compiler = [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.languageVersion = MTLLanguageVersion4_1;
    MTL4LibraryDescriptor *libraryDescriptor = [MTL4LibraryDescriptor new];
    libraryDescriptor.source = source;
    libraryDescriptor.options = options;
    id<MTLLibrary> library = [compiler newLibraryWithDescriptor:libraryDescriptor error:&error];
    if (!library) {
        fprintf(stderr, "[M0b] Metal library creation failed: %s\n", error.localizedDescription.UTF8String ?: "unknown");
        return nil;
    }
    MTL4LibraryFunctionDescriptor *function = [MTL4LibraryFunctionDescriptor new];
    function.library = library;
    function.name = @"raySampleFrame";
    MTL4ComputePipelineDescriptor *settings = [MTL4ComputePipelineDescriptor new];
    settings.computeFunctionDescriptor = function;
    id<MTLComputePipelineState> pipeline = [compiler newComputePipelineStateWithDescriptor:settings
        compilerTaskOptions:nil error:&error];
    if (!pipeline) {
        fprintf(stderr, "[M0b] Metal pipeline creation failed: %s\n", error.localizedDescription.UTF8String ?: "unknown");
    }
    return pipeline;
}

bool initializePool(Pool &target, VkPhysicalDevice physicalDevice,
                    PFN_vkGetPhysicalDeviceMemoryProperties getMemoryProperties) {
    VkExportMetalDeviceInfoEXT deviceInfo{};
    deviceInfo.sType = VK_STRUCTURE_TYPE_EXPORT_METAL_DEVICE_INFO_EXT;
    exportMetal(target, &deviceInfo);
    target.metal = deviceInfo.mtlDevice;
    if (![target.metal supportsFamily:MTLGPUFamilyMetal4]) {
        fprintf(stderr, "[M0b] Exported Vulkan device does not support Metal 4\n");
        return false;
    }
    target.queue = [target.metal newMTL4CommandQueue];
    target.pipeline = buildPipeline(target.metal);
    if (!target.queue || !target.pipeline) return false;

    VkPhysicalDeviceMemoryProperties properties{};
    getMemoryProperties(physicalDevice, &properties);
    const MTLPixelFormat metalDepth = target.depthFormat == VK_FORMAT_D32_SFLOAT ?
        MTLPixelFormatDepth32Float : MTLPixelFormatDepth32Float_Stencil8;
    NSMutableSet *events = [NSMutableSet setWithCapacity:2 * target.slots.size()];
    for (Slot &slot : target.slots) {
        if (!createImage(target, slot.color, VK_FORMAT_R8G8B8A8_UNORM, VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT,
                         MTLPixelFormatRGBA8Unorm, properties) ||
            !createImage(target, slot.depth, target.depthFormat, VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT,
                         metalDepth, properties) ||
            !createTimeline(target, slot.ready, slot.readyEvent) ||
            !createTimeline(target, slot.released, slot.releaseEvent)) {
            return false;
        }
        [events addObject:slot.readyEvent];
        [events addObject:slot.releaseEvent];
    }
    if (events.count != 2 * target.slots.size()) {
        fprintf(stderr, "[M0b] Slot timelines aliased unexpectedly\n");
        return false;
    }
    fprintf(stderr, "[M0b] Created %zu Metal 4 slots for %ux%u RGBA8Unorm + %s, generation=%llu mode=%u\n",
            target.slots.size(), target.width, target.height,
            metalDepth == MTLPixelFormatDepth32Float ? "Depth32Float" : "Depth32Float_Stencil8",
            (unsigned long long)target.generation, target.mode);
    return true;
}

Frame *findFrame(Slot &slot, uint64_t ticket) {
    if (slot.current.id == ticket) return &slot.current;
    if (slot.previous.id == ticket) return &slot.previous;
    return nullptr;
}

bool hasProducerCompleted(const Slot &slot, const Frame &frame) {
    return frame.producerValue == 0 || slot.readyEvent.signaledValue >= frame.producerValue;
}

bool hasConsumerCompleted(const Slot &slot, const Frame &frame, bool waitForFeedback) {
    return !frame.consumerQueued ||
        ((!waitForFeedback || frame.consumerComplete) && slot.releaseEvent.signaledValue >= frame.readyValue);
}

void reap(Pool &target, bool waitForFeedback = true) {
    for (Slot &slot : target.slots) {
        for (Frame *frame : {&slot.previous, &slot.current}) {
            if (!frame->id || frame->pendingDepth || frame->pendingColor || !hasProducerCompleted(slot, *frame) ||
                !hasConsumerCompleted(slot, *frame, waitForFeedback)) continue;
            if (frame->consumerQueued || (frame->aborted && (frame->producerValue || frame->recordingDiscarded))) {
                *frame = {};
            }
        }
    }
}

bool hasTrackedWork(Pool &target) {
    if (target.uncertain) return true;
    for (const Slot &slot : target.slots) {
        for (const Frame *frame : {&slot.current, &slot.previous}) {
            if (frame->id) return true;
        }
    }
    return false;
}

bool openReuseGate(ReuseTest &test) {
    if (test.gateOpened.exchange(true)) return false;
    test.gate.signaledValue = 1;
    return true;
}

id<MTLSharedEvent> startReuseTest(Pool &target, const Slot &slot, const Frame &frame) {
    if (!target.verifyReuse || reuseTestStarted || target.completed < reuseWarmupFrames) return nil;
    auto test = std::make_shared<ReuseTest>();
    test->gate = [target.metal newSharedEvent];
    if (!test->gate) {
        reuseTestStarted = true;
        fprintf(stderr, "[M0b] Reuse verification unavailable: Metal test event creation failed\n");
        return nil;
    }
    test->ready = slot.readyEvent;
    test->released = slot.releaseEvent;
    test->releaseSemaphore = slot.released;
    test->generation = target.generation;
    test->heldValue = frame.readyValue;
    test->heldTicket = frame.id;
    {
        std::lock_guard lock(reuseCancellationMutex);
        if (target.generation <= reuseCancelledThrough) return nil;
        cancellableReuseTest = test;
    }
    reuseTestStarted = true;
    target.reuseTest = test;

    fprintf(stderr, "[M0b] Reuse verification holding Metal read of frame %llu for up to %lld ms after %llu completed frames\n",
            (unsigned long long)test->heldTicket, (long long)reuseHoldMs, (unsigned long long)target.completed);
    // The timeout can release the independent test event while Vulkan or the
    // render thread is stalled. Neither slot timeline is signaled by the host.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, reuseHoldNs), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (openReuseGate(*test)) {
            fprintf(stderr, "[M0b] Reuse verification inconclusive: timed out before observing a pending successor\n");
        }
    });
    return test->gate;
}

void observeReuseTest(Pool &target, const Slot &slot, const Frame &frame, const VkSubmitInfo2 &submit) {
    auto test = target.reuseTest;
    if (!test || test->observationQueued || test->gateOpened.load() || test->releaseSemaphore != slot.released ||
        frame.depthDoneValue != test->heldValue + 1) return;
    test->observationQueued = true;

    const bool hasReleaseWait = submit.waitSemaphoreInfoCount && std::any_of(submit.pWaitSemaphoreInfos,
        submit.pWaitSemaphoreInfos + submit.waitSemaphoreInfoCount, [&](const VkSemaphoreSubmitInfo &wait) {
            return wait.semaphore == test->releaseSemaphore && wait.value == test->heldValue &&
                (wait.stageMask & VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT) != 0;
        });
    if (frame.waitedRelease != test->heldValue || !hasReleaseWait) {
        if (openReuseGate(*test)) {
            fprintf(stderr, "[M0b] Reuse verification FAIL: successor frame %llu omitted its Metal release wait\n",
                    (unsigned long long)frame.id);
        }
        return;
    }

    const uint64_t ticket = frame.id;
    const uint64_t depthDone = frame.depthDoneValue;
    // The other slot's intervening producer is ahead of the contested submit.
    // Require it to finish so an earlier frame's backlog cannot look like a reuse wait.
    const Slot &otherSlot = &slot == &target.slots[0] ? target.slots[1] : target.slots[0];
    const Frame &intervening = otherSlot.current;
    id<MTLSharedEvent> interveningReady = otherSlot.readyEvent;
    const uint64_t interveningValue = intervening.id > test->heldTicket && intervening.id < ticket
        ? intervening.readyValue : 0;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, reuseObserveNs), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (test->gateOpened.exchange(true)) return;
        const uint64_t ready = test->ready.signaledValue;
        const uint64_t released = test->released.signaledValue;
        if (ready >= depthDone || released >= test->heldValue) {
            fprintf(stderr, "[M0b] Reuse verification FAIL: frame %llu progressed with the Metal read held (ready=%llu released=%llu)\n",
                    (unsigned long long)ticket, (unsigned long long)ready, (unsigned long long)released);
        } else if (ready < test->heldValue || !interveningValue || interveningReady.signaledValue < interveningValue) {
            fprintf(stderr, "[M0b] Reuse verification inconclusive: earlier Vulkan frame work is still unconfirmed\n");
        } else {
            test->blockedSuccessor.store(ticket);
            fprintf(stderr, "[M0b] Reuse verification observed frame %llu depth copy blocked before value %llu while frame %llu Metal read was held\n",
                    (unsigned long long)ticket, (unsigned long long)depthDone, (unsigned long long)test->heldTicket);
        }
        test->gate.signaledValue = 1;
    });
}

void recordFeedback(uint64_t ticket, id<MTLBuffer> readback, NSError *error,
                    double metalStartSeconds, double metalEndSeconds, ClockSample clockAfter,
                    RAYM0bEnhancement *enhancement, id<MTLBuffer> enhancedReadback) {
    std::lock_guard lock(poolMutex);
    if (!pool) return;
    for (Slot &slot : pool->slots) {
        Frame *frame = findFrame(slot, ticket);
        if (!frame) continue;
        frame->consumerComplete = true;
        if (frame->handoffSample) {
            HandoffSample &sample = pool->handoff->samples[frame->handoffSample - 1];
            sample.metalStartSeconds = metalStartSeconds;
            sample.metalEndSeconds = metalEndSeconds;
            sample.after = clockAfter;
            sample.completed = true;
        }
        collectHandoffTiming(*pool);
        if (error) {
            pool->disabled = true;
            fprintf(stderr, "[M0b] Metal frame %llu failed: %s\n", (unsigned long long)ticket,
                    error.localizedDescription.UTF8String ?: "unknown");
            return;
        }
        const double gpuMs = (metalEndSeconds - metalStartSeconds) * 1000;
        if (enhancedReadback) [enhancement recordReadback:enhancedReadback ticket:ticket gpuMs:gpuMs];

        const Sample *samples = static_cast<const Sample *>(readback.contents);
        float minimum = 1.0f;
        float maximum = 0.0f;
        unsigned clear = 0;
        uint32_t colorHash = 2166136261u;
        for (unsigned i = 0; i < sampleCount; ++i) {
            const float depth = samples[i].depth;
            if (!std::isfinite(depth) || depth < 0.0f || depth > 1.0f) {
                pool->disabled = true;
                fprintf(stderr, "[M0b] Frame %llu invalid depth at sample %u (%g), stopping capture\n",
                        (unsigned long long)ticket, i, depth);
                return;
            }
            if (depth == 0.0f) ++clear;
            minimum = std::min(minimum, depth);
            maximum = std::max(maximum, depth);
            colorHash = (colorHash ^ samples[i].rgba) * 16777619u;
        }
        const uint64_t completed = ++pool->completed;
        if (pool->reuseTest && pool->reuseTest->blockedSuccessor.load() == ticket) {
            fprintf(stderr, "[M0b] Reuse verification PASS: frame %llu Metal readback completed after frame %llu released its slot\n",
                    (unsigned long long)ticket, (unsigned long long)pool->reuseTest->heldTicket);
        }
        if (completed <= 6 || completed % 120 == 0) {
            fprintf(stderr, "[M0b] Frame %llu Metal samples=%u color=%08x D32=[%.7g,%.7g] clear=%u near-center=%.7g GPU=%.3f ms release-wait=%llu\n",
                    (unsigned long long)ticket, sampleCount, colorHash, minimum, maximum, clear,
                    samples[(sampleGrid / 2) * sampleGrid + sampleGrid / 2].depth, gpuMs,
                    (unsigned long long)frame->waitedRelease);
        }
        if (!enhancedReadback && std::isfinite(gpuMs) && gpuMs > 0.0) {
            pool->gpuSamples[pool->gpuSampleCount++] = gpuMs;
            if (pool->gpuSampleCount == pool->gpuSamples.size()) {
                auto &times = pool->gpuSamples;
                std::sort(times.begin(), times.end());
                fprintf(stderr, "[M0b] Metal-only GPU sample P95=%.3f ms n=%zu completed=%llu reused=%llu pending-wait=%llu skipped=%llu abandoned=%llu\n",
                        times[times.size() * 95 / 100 - 1], times.size(), (unsigned long long)completed,
                        (unsigned long long)pool->reused, (unsigned long long)pool->pendingReuse,
                        (unsigned long long)pool->saturated, (unsigned long long)pool->abandoned);
                pool->gpuSampleCount = 0;
            }
        }
        return;
    }
}

bool submitConsumer(Pool &target, Slot &slot, Frame &frame) {
    if (target.mode == waitMode) {
        VkSemaphoreWaitInfo wait{};
        wait.sType = VK_STRUCTURE_TYPE_SEMAPHORE_WAIT_INFO;
        wait.semaphoreCount = 1;
        wait.pSemaphores = &slot.ready;
        wait.pValues = &frame.readyValue;
        if (!check(target.driver.waitSemaphores(target.device, &wait, producerTimeoutNs), "wait for producer diagnostic")) {
            return false;
        }
    }
    id<MTLBuffer> readback = [target.metal newBufferWithLength:sampleCount * sizeof(Sample)
        options:MTLResourceStorageModeShared];
    id<MTL4CommandAllocator> allocator = [target.metal newCommandAllocator];
    id<MTL4CommandBuffer> commands = [target.metal newCommandBuffer];
    MTL4ArgumentTableDescriptor *argumentDescriptor = [MTL4ArgumentTableDescriptor new];
    argumentDescriptor.maxBufferBindCount = 1;
    argumentDescriptor.maxTextureBindCount = 2;
    NSError *error = nil;
    id<MTL4ArgumentTable> arguments = [target.metal newArgumentTableWithDescriptor:argumentDescriptor error:&error];
    MTLResidencySetDescriptor *residencyDescriptor = [MTLResidencySetDescriptor new];
    residencyDescriptor.initialCapacity = 3;
    id<MTLResidencySet> residency = [target.metal newResidencySetWithDescriptor:residencyDescriptor error:&error];
    if (!readback || !allocator || !commands || !arguments || !residency) {
        fprintf(stderr, "[M0b] Metal frame allocation failed: %s\n", error.localizedDescription.UTF8String ?: "unknown");
        return false;
    }
    // A missing shader write leaves a NaN in the depth word.
    std::memset(readback.contents, 0xff, readback.length);
    [residency addAllocation:readback];
    [residency addAllocation:slot.color.texture];
    [residency addAllocation:slot.depth.texture];
    [residency commit];
    [arguments setAddress:readback.gpuAddress atIndex:0];
    [arguments setTexture:slot.color.texture.gpuResourceID atIndex:0];
    [arguments setTexture:slot.depth.texture.gpuResourceID atIndex:1];
    [commands beginCommandBufferWithAllocator:allocator];
    [commands useResidencySet:residency];
    if (frame.handoffSample && !frame.handoffEndRecorded) {
        target.handoff->samples[frame.handoffSample - 1].completed = true;
        frame.handoffSample = 0;
    }
    id<MTL4ComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    if (!encoder) {
        [commands endCommandBuffer];
        return false;
    }
    [encoder setComputePipelineState:target.pipeline];
    [encoder setArgumentTable:arguments];
    [encoder dispatchThreads:MTLSizeMake(sampleGrid, sampleGrid, 1) threadsPerThreadgroup:MTLSizeMake(sampleGrid, sampleGrid, 1)];
    [encoder endEncoding];
    [commands endCommandBuffer];

    id<MTL4CommandBuffer> enhancedCommands = nil;
    id<MTLBuffer> enhancedReadback = nil;
    NSMutableArray *enhancedResources = nil;
    const bool enhancementBusy = target.lastEnhancementRelease &&
        target.lastEnhancementRelease.signaledValue < target.lastEnhancementReleaseValue;
    if (frame.enhancementMode && enhancementBusy) {
        const uint64_t skipped = ++target.enhancementSkippedBusy;
        if (skipped == 1 || skipped % 120 == 0) {
            fprintf(stderr, "[M0b Enhance] Skipped offscreen effect, previous effect in flight (total=%llu)\n",
                    (unsigned long long)skipped);
        }
    } else if (frame.enhancementMode) {
        if (!target.enhancementAttempted) {
            target.enhancementAttempted = true;
            target.enhancement = [[RAYM0bEnhancement alloc] initWithDevice:target.metal width:target.width
                height:target.height mode:frame.enhancementMode];
        }
        if (target.enhancement) {
            id<MTL4CommandAllocator> enhancedAllocator = [target.metal newCommandAllocator];
            enhancedCommands = [target.metal newCommandBuffer];
            if (enhancedAllocator && enhancedCommands) {
                enhancedResources = [NSMutableArray arrayWithObjects:enhancedAllocator, enhancedCommands, nil];
                [enhancedCommands beginCommandBufferWithAllocator:enhancedAllocator];
                enhancedReadback = [target.enhancement encodeColor:slot.color.texture depth:slot.depth.texture
                    camera:frame.camera ticket:frame.id into:enhancedCommands retainedBy:enhancedResources];
                [enhancedCommands endCommandBuffer];
            }
            if (!enhancedReadback) {
                fprintf(stderr, "[M0b Enhance] Could not encode offscreen effects, continuing frame readback\n");
                target.enhancement = nil;
                enhancedCommands = nil;
            }
        }
    }
    RAYM0bEnhancement *enhancement = enhancedReadback ? target.enhancement : nil;
    const uint64_t ticket = frame.id;
    NSArray *inFlight = @[target.queue, target.pipeline, commands, allocator, arguments, residency,
                          slot.color.texture, slot.depth.texture, slot.readyEvent, slot.releaseEvent, readback];
    MTL4CommitOptions *options = [MTL4CommitOptions new];
    id<MTLDevice> clockDevice = frame.handoffSample ? target.metal : nil;
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
        NSError *completionError = feedback.error;
        const double metalStartSeconds = feedback.GPUStartTime;
        const double metalEndSeconds = feedback.GPUEndTime;
        // Dispatch avoids taking poolMutex from inside the Metal commit call.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            (void)inFlight.count;
            (void)enhancedResources.count;
            const ClockSample clockAfter = clockDevice && !completionError ? sampleClocks(clockDevice) : ClockSample{};
            recordFeedback(ticket, readback, completionError, metalStartSeconds, metalEndSeconds, clockAfter,
                           enhancement, enhancedReadback);
        });
    }];
    const id<MTL4CommandBuffer> batch[] = {commands, enhancedCommands};
    [target.queue waitForEvent:slot.readyEvent value:frame.readyValue];
    if (id<MTLSharedEvent> testGate = startReuseTest(target, slot, frame)) {
        [target.queue waitForEvent:testGate value:1];
    }
    [target.queue commit:batch count:enhancedCommands ? 2 : 1 options:options];
    [target.queue signalEvent:slot.releaseEvent value:frame.readyValue];
    if (enhancedCommands) {
        target.lastEnhancementRelease = slot.releaseEvent;
        target.lastEnhancementReleaseValue = frame.readyValue;
    }
    frame.consumerQueued = true;
    slot.releaseValue = frame.readyValue;
    return true;
}

void observeSignal(Pool &target, const VkSubmitInfo2 &submit, const VkSemaphoreSubmitInfo &signal,
                   VkResult result, bool allowMetal) {
    for (Slot &slot : target.slots) {
        Frame &frame = slot.current;
        if (!frame.id || signal.semaphore != slot.ready ||
            (signal.value != frame.depthDoneValue && signal.value != frame.readyValue)) continue;

        if (result != VK_SUCCESS) {
            target.disabled = true;
            target.uncertain = true;
            fprintf(stderr, "[M0b] Vulkan submit uncertain for frame %llu value %llu (%d)\n",
                    (unsigned long long)frame.id, (unsigned long long)signal.value, result);
            return;
        }
        frame.producerValue = std::max(frame.producerValue, signal.value);
        if (signal.value == frame.depthDoneValue) frame.pendingDepth = 0;
        if (signal.value == frame.readyValue) frame.pendingColor = 0;
        slot.initialized = true;
        if (signal.value == frame.depthDoneValue && target.verifyReuse && allowMetal) {
            observeReuseTest(target, slot, frame, submit);
        }
        if (signal.value == frame.readyValue && !frame.aborted && !frame.consumerQueued) {
            if (!allowMetal || target.disabled || !submitConsumer(target, slot, frame)) {
                frame.aborted = true;
                if (frame.handoffSample) {
                    target.handoff->samples[frame.handoffSample - 1].completed = true;
                }
                ++target.abandoned;
                if (allowMetal) target.disabled = true;
                fprintf(stderr, "[M0b] Frame %llu kept as Vulkan-only work\n", (unsigned long long)frame.id);
            }
        }
        return;
    }
}

} // namespace

bool RAYM0bFrameBegin(VkPhysicalDevice physicalDevice, VkDevice device, PFN_vkGetDeviceProcAddr getDeviceProcAddr,
    PFN_vkGetPhysicalDeviceMemoryProperties getMemoryProperties, bool verifyReuse, uint32_t mode, uint64_t generation,
    VkFormat colorFormat, VkFormat depthFormat, uint32_t width, uint32_t height, RAYM0bFrameTicket *out) {
    if (!out || !device || !physicalDevice || !getDeviceProcAddr || !getMemoryProperties ||
        (mode != pipelineMode && mode != waitMode) || !width || !height ||
        colorFormat != VK_FORMAT_R8G8B8A8_UNORM ||
        (depthFormat != VK_FORMAT_D32_SFLOAT && depthFormat != VK_FORMAT_D32_SFLOAT_S8_UINT)) return false;

    @autoreleasepool {
        std::lock_guard lock(poolMutex);
        if (pool) {
            const bool newGeneration = pool->generation != generation;
            reap(*pool, !newGeneration);
            if (pool->device != device || newGeneration || pool->mode != mode ||
                pool->width != width || pool->height != height || pool->depthFormat != depthFormat) {
                if (hasTrackedWork(*pool)) return false;
                delete pool;
                pool = nullptr;
            }
        }
        if (!pool) {
            pool = new (std::nothrow) Pool{};
            if (!pool) return false;
            pool->physicalDevice = physicalDevice;
            pool->device = device;
            pool->deviceProcAddr = getDeviceProcAddr;
            pool->generation = generation;
            pool->mode = mode;
            pool->width = width;
            pool->height = height;
            pool->depthFormat = depthFormat;
            pool->verifyReuse = verifyReuse && mode == pipelineMode;
            pool->disabled = !loadDriver(*pool, getDeviceProcAddr) || !initializePool(*pool, physicalDevice, getMemoryProperties);
            if (pool->disabled) {
                pool->clearResources();
                fprintf(stderr, "[M0b] Shared frame initialization failed, using Vulkan presentation\n");
            }
        }
        if (pool->disabled) return false;

        for (size_t i = 0; i < pool->slots.size(); ++i) {
            const size_t index = (pool->nextSlot + i) % pool->slots.size();
            Slot &slot = pool->slots[index];
            if (slot.previous.id || (slot.current.id && !slot.current.consumerQueued)) continue;
            const bool releasePending = slot.releaseValue && slot.releaseEvent.signaledValue < slot.releaseValue;
            // Skip optional capture instead of delaying the producer on an enhanced frame.
            if (pool->enhancementRequested && releasePending) continue;
            if (slot.current.id) {
                // The previous producer was accepted, and the independent Metal queue owns the release.
                // A single successor can wait for that release without holding a CPU thread.
                slot.previous = slot.current;
            }
            if (slot.releaseValue) {
                ++pool->reused;
                if (releasePending) {
                    ++pool->pendingReuse;
                    if (pool->pendingReuse <= 6) {
                        fprintf(stderr, "[M0b] Slot %zu reuse waits for pending Metal release %llu\n", index,
                                (unsigned long long)slot.releaseValue);
                    }
                }
            }
            const uint64_t depthDone = ++slot.nextValue;
            const uint64_t ready = ++slot.nextValue;
            slot.current = {};
            slot.current.id = ++lastTicket;
            slot.current.depthDoneValue = depthDone;
            slot.current.readyValue = ready;
            slot.current.waitedRelease = slot.releaseValue;
            pool->nextSlot = (index + 1) % pool->slots.size();
            *out = {slot.current.id, slot.color.handle, slot.depth.handle, slot.ready, slot.released,
                    depthDone, ready, slot.releaseValue, !slot.initialized};
            return true;
        }
        ++pool->saturated;
        if (pool->enhancementRequested) {
            const uint64_t skipped = ++pool->captureSkippedBusy;
            if (skipped == 1 || skipped % 120 == 0) {
                fprintf(stderr, "[M0b Enhance] Skipped capture, shared slots busy (total=%llu)\n",
                        (unsigned long long)skipped);
            }
        }
        return false;
    }
}

void RAYM0bFrameAbort(uint64_t ticket, bool recordingDiscarded) {
    std::lock_guard lock(poolMutex);
    if (!pool || !ticket) return;
    for (Slot &slot : pool->slots) {
        Frame *frame = findFrame(slot, ticket);
        if (!frame || frame->consumerQueued) continue;
        if (!frame->aborted) ++pool->abandoned;
        frame->aborted = true;
        frame->recordingDiscarded |= recordingDiscarded;
        if (frame->handoffSample) pool->handoff->samples[frame->handoffSample - 1].completed = true;
        return;
    }
}

void RAYM0bFrameRecording(uint64_t ticket, uintptr_t commands, bool color, bool discarded) {
    std::lock_guard lock(poolMutex);
    if (!pool || !ticket || !commands) return;
    for (Slot &slot : pool->slots) {
        Frame *frame = findFrame(slot, ticket);
        if (!frame) continue;
        uintptr_t &pending = color ? frame->pendingColor : frame->pendingDepth;
        if (!discarded) {
            pending = commands;
        } else if (pending == commands) {
            pending = 0;
            frame->recordingDiscarded |= !frame->pendingDepth && !frame->pendingColor;
        }
        return;
    }
}

void RAYM0bFrameSetEnhancement(uint64_t ticket, uint32_t mode, uint64_t worldFrame, const float *worldToClip,
                               const double *cameraPosition, const float *lightDirection) {
    if (mode < 1 || mode > 3 || !worldToClip || !cameraPosition || !lightDirection) return;
    RAYM0bCamera camera{};
    camera.worldFrame = worldFrame;
    for (size_t column = 0; column < 4; ++column) {
        for (size_t row = 0; row < 4; ++row) {
            const float value = worldToClip[4 * column + row];
            if (!std::isfinite(value)) return;
            camera.worldToClip.columns[column][row] = value;
        }
    }
    for (size_t axis = 0; axis < 3; ++axis) {
        if (!std::isfinite(cameraPosition[axis]) || !std::isfinite(lightDirection[axis])) return;
        camera.position[axis] = cameraPosition[axis];
        camera.sun[axis] = lightDirection[axis];
    }
    std::lock_guard lock(poolMutex);
    if (!pool || pool->disabled || pool->mode != pipelineMode || pool->verifyReuse) return;
    for (Slot &slot : pool->slots) {
        Frame &frame = slot.current;
        if (frame.id == ticket && !frame.aborted && !frame.consumerQueued) {
            pool->enhancementRequested = true;
            frame.camera = camera;
            frame.enhancementMode = mode;
            return;
        }
    }
}

void RAYM0bFrameMarkHandoff(uint64_t ticket, VkCommandBuffer commands, bool afterCopy, uint64_t generation) {
    @autoreleasepool {
        std::lock_guard lock(poolMutex);
        if (!pool || pool->generation != generation || pool->disabled || pool->completed < handoffWarmupFrames ||
                pool->verifyReuse || ticket % handoffCadence != 0 || !commands) return;
        if (!pool->handoff && !initializeHandoffTiming(*pool)) {
            fprintf(stderr, "[M0b Handoff] GPU timestamps unavailable\n");
            return;
        }
        HandoffTiming &timing = *pool->handoff;
        if (!timing.queryPool) return;
        for (Slot &slot : pool->slots) {
            Frame &frame = slot.current;
            if (frame.id != ticket || frame.aborted) continue;
            if (afterCopy && frame.handoffSample && !frame.handoffEndRecorded) {
                const uint32_t query = (uint32_t)(2 * (frame.handoffSample - 1));
                // MoltenVK's stage-counter blits wait on a Metal fence updated by the color copy.
                timing.write(commands, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, timing.queryPool, query);
                timing.write(commands, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, timing.queryPool, query + 1);
                frame.handoffEndRecorded = true;
            } else if (!afterCopy && !frame.handoffSample && timing.recorded < handoffSampleCount) {
                const uint32_t query = (uint32_t)(2 * timing.recorded);
                timing.samples[timing.recorded].before = sampleClocks(pool->metal);
                timing.reset(commands, timing.queryPool, query, 2);
                frame.handoffSample = ++timing.recorded;
            }
            return;
        }
    }
}

void RAYM0bFrameObserveSubmit(uint32_t count, const VkSubmitInfo2 *submits, VkResult result,
                              bool allowMetal, uint64_t activeGeneration) {
    @autoreleasepool {
        std::lock_guard lock(poolMutex);
        if (!pool) return;
        allowMetal = allowMetal && pool->generation == activeGeneration;
        for (uint32_t index = 0; index < count; ++index) {
            const VkSubmitInfo2 &submit = submits[index];
            for (uint32_t signal = 0; signal < submit.signalSemaphoreInfoCount; ++signal) {
                observeSignal(*pool, submit, submit.pSignalSemaphoreInfos[signal], result, allowMetal);
            }
        }
    }
}

void RAYM0bFrameCancelReuse(uint64_t inactiveGeneration) {
    std::shared_ptr<ReuseTest> test;
    {
        std::lock_guard lock(reuseCancellationMutex);
        reuseCancelledThrough = std::max(reuseCancelledThrough, inactiveGeneration);
        test = cancellableReuseTest.lock();
    }
    if (test && test->generation <= inactiveGeneration && openReuseGate(*test)) {
        fprintf(stderr, "[M0b] Reuse verification stopped during scene drain\n");
    }
}

bool RAYM0bFrameDrainComplete(bool logPending) {
    std::unique_lock lock(poolMutex, std::try_to_lock);
    if (!lock.owns_lock()) {
        if (logPending) fprintf(stderr, "[M0b] Drain could not inspect capture state\n");
        return false;
    }
    if (!pool) return true;
    bool pending = pool->uncertain;
    if (pending && logPending) fprintf(stderr, "[M0b] Drain has an uncertain Vulkan submission\n");
    // GPU release follows the last read. The feedback handler retains its resources while logging asynchronously.
    for (const Slot &slot : pool->slots) {
        for (const Frame *frame : {&slot.current, &slot.previous}) {
            if (!frame->id || (hasProducerCompleted(slot, *frame) && hasConsumerCompleted(slot, *frame, false))) continue;
            pending = true;
            if (logPending) {
                fprintf(stderr, "[M0b] Drain pending frame %llu ready=%llu/%llu release=%llu/%llu queued=%d feedback=%d\n",
                        (unsigned long long)frame->id, (unsigned long long)slot.readyEvent.signaledValue,
                        (unsigned long long)frame->producerValue, (unsigned long long)slot.releaseEvent.signaledValue,
                        (unsigned long long)frame->readyValue, frame->consumerQueued, frame->consumerComplete);
            }
        }
    }
    return !pending;
}

bool RAYM0bFrameRetireDevice(VkDevice device) {
    std::lock_guard lock(poolMutex);
    if (!pool || pool->device != device) return true;
    reap(*pool);
    if (hasTrackedWork(*pool)) {
        pool->disabled = true;
        fprintf(stderr, "[M0b] Retaining device with unresolved frame work, restart required\n");
        return false;
    }
    delete pool;
    pool = nullptr;
    return true;
}

namespace {

enum class PresentState { Free, Recording, Published, Dropped, Uncertain };

struct PresentSlot {
    Image lowColor;
    PresentState state = PresentState::Free;
    uint64_t ticket = 0;
    uint64_t value = 0;
    uint64_t generation = 0;
    uint32_t mode = 0;
    bool aborted = false;
    bool fullInitialized = false;
    bool lowInitialized = false;
};

struct PresentPool {
    Pool resources;
    id<MTLResidencySet> colorResidency = nil;
    VkPhysicalDeviceMemoryProperties memory{};
    std::array<PresentSlot, 2> slots;
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t mode = 0;
    bool allocated = false;
    uint64_t busy = 0;

    void clearImages() {
        colorResidency = nil;
        for (PresentSlot &slot : slots) {
            if (slot.lowColor.handle) resources.driver.destroyImage(resources.device, slot.lowColor.handle, nullptr);
            if (slot.lowColor.memory) resources.driver.freeMemory(resources.device, slot.lowColor.memory, nullptr);
            slot = {};
        }
        id<MTLDevice> metal = resources.metal;
        resources.clearResources();
        resources.metal = metal;
        allocated = false;
    }

    ~PresentPool() { clearImages(); }
};

std::mutex presentMutex;
PresentPool *presentPool;
uint64_t presentTicket;

bool loadPresentDriver(Pool &target, PFN_vkGetDeviceProcAddr lookup) {
    const VkDevice device = target.device;
#define LOAD_PRESENT(member, name) \
    target.driver.member = reinterpret_cast<PFN_##name>(lookup(device, #name)); \
    if (!target.driver.member) return false
    LOAD_PRESENT(createImage, vkCreateImage);
    LOAD_PRESENT(destroyImage, vkDestroyImage);
    LOAD_PRESENT(getImageMemoryRequirements, vkGetImageMemoryRequirements);
    LOAD_PRESENT(allocateMemory, vkAllocateMemory);
    LOAD_PRESENT(freeMemory, vkFreeMemory);
    LOAD_PRESENT(bindImageMemory, vkBindImageMemory);
    LOAD_PRESENT(createSemaphore, vkCreateSemaphore);
    LOAD_PRESENT(destroySemaphore, vkDestroySemaphore);
    LOAD_PRESENT(getSemaphoreCounterValue, vkGetSemaphoreCounterValue);
    LOAD_PRESENT(exportMetalObjects, vkExportMetalObjectsEXT);
#undef LOAD_PRESENT
    return true;
}

bool reapPresent(PresentPool &target) {
    bool allFree = true;
    for (size_t i = 0; i < target.slots.size(); ++i) {
        PresentSlot &frame = target.slots[i];
        const Slot &slot = target.resources.slots[i];
        if ((frame.state == PresentState::Published && slot.releaseEvent.signaledValue >= frame.value) ||
            (frame.state == PresentState::Dropped && slot.readyEvent.signaledValue >= frame.value)) {
            frame.state = PresentState::Free;
        }
        allFree &= frame.state == PresentState::Free;
    }
    return allFree;
}

bool allocatePresent(PresentPool &target, uint32_t width, uint32_t height, bool low) {
    Pool &resources = target.resources;
    resources.width = width;
    resources.height = height;
    MTLResidencySetDescriptor *descriptor = [MTLResidencySetDescriptor new];
    descriptor.initialCapacity = target.slots.size() * (low ? 2 : 1);
    target.colorResidency = [resources.metal newResidencySetWithDescriptor:descriptor error:nullptr];
    if (!target.colorResidency) return false;
    NSMutableSet *events = [NSMutableSet setWithCapacity:4];
    for (Slot &slot : resources.slots) {
        if (!createImage(resources, slot.color, VK_FORMAT_R8G8B8A8_UNORM, VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT,
                         MTLPixelFormatRGBA8Unorm, target.memory) ||
            !createTimeline(resources, slot.ready, slot.readyEvent)) return false;
        slot.releaseEvent = [resources.metal newSharedEvent];
        if (!slot.releaseEvent) return false;
        [target.colorResidency addAllocation:slot.color.texture];
        [events addObject:slot.readyEvent];
        [events addObject:slot.releaseEvent];
    }
    if (low) {
        resources.width = width / 2;
        resources.height = height / 2;
        for (PresentSlot &slot : target.slots) {
            if (!createImage(resources, slot.lowColor, VK_FORMAT_R8G8B8A8_UNORM, VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT,
                             MTLPixelFormatRGBA8Unorm, target.memory)) return false;
            [target.colorResidency addAllocation:slot.lowColor.texture];
        }
        resources.width = width;
        resources.height = height;
    }
    [target.colorResidency commit];
    return events.count == 4;
}

void dropPresent(uint64_t ticket) {
    std::lock_guard lock(presentMutex);
    if (!presentPool) return;
    for (PresentSlot &frame : presentPool->slots) {
        if (frame.ticket == ticket && frame.state == PresentState::Published) {
            frame.state = PresentState::Dropped;
            return;
        }
    }
}

} // namespace

extern "C" void RAYVulkanM1RequireRestart(void);

void RAYM1PresentDropFrame(uint64_t ticket) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ dropPresent(ticket); });
}

void RAYM1PresentFailed(void) { RAYVulkanM1RequireRestart(); }

bool RAYM1FrameClaim(VkDevice device, VkPhysicalDevice physical, PFN_vkGetDeviceProcAddr lookup,
                     PFN_vkGetPhysicalDeviceMemoryProperties memory, uint32_t mode, uint64_t generation) {
    @autoreleasepool {
        std::lock_guard lock(presentMutex);
        if (presentPool || !memory) return false;
        auto target = std::make_unique<PresentPool>();
        target->resources.device = device;
        if (!loadPresentDriver(target->resources, lookup)) return false;
        VkExportMetalDeviceInfoEXT info{};
        info.sType = VK_STRUCTURE_TYPE_EXPORT_METAL_DEVICE_INFO_EXT;
        exportMetal(target->resources, &info);
        target->resources.metal = info.mtlDevice;
        if (![target->resources.metal supportsFamily:MTLGPUFamilyMetal4]) return false;
        memory(physical, &target->memory);
        if (!allocatePresent(*target, 16, 16, mode > 1)) return false;
        target->clearImages();
        if (!RAYM1PresentClaim(target->resources.metal)) return false;
        target->mode = mode;
        presentPool = target.release();
        RAYM1PresentSetActive(true, generation);
        return true;
    }
}

void RAYM1FrameSetLayer(void *layer) { RAYM1PresentSetLayer((__bridge CAMetalLayer *)layer); }
void RAYM1FrameSetActive(bool active, uint64_t generation) { RAYM1PresentSetActive(active, generation); }
bool RAYM1FrameAcquire(bool pace) { return RAYM1PresentAcquire(pace); }
void RAYM1FrameSetBenchmark(bool active) { RAYM1PresentSetBenchmark(active); }

bool RAYM1FrameConfigure(uint32_t width, uint32_t height, uint32_t mode) {
    std::lock_guard lock(presentMutex);
    if (!presentPool || !width || !height || mode != presentPool->mode) return false;
    presentPool->width = width;
    presentPool->height = height;
    return true;
}

bool RAYM1FrameCanScale(uint32_t width, uint32_t height, uint32_t outputWidth, uint32_t outputHeight) {
    uint32_t mode;
    {
        std::lock_guard lock(presentMutex);
        if (!presentPool || presentPool->width != outputWidth || presentPool->height != outputHeight ||
            width != outputWidth / 2 || height != outputHeight / 2) return false;
        mode = presentPool->mode;
    }
    return mode > 1 && RAYM1PresentCanScale(width, height, outputWidth, outputHeight, mode);
}

bool RAYM1FrameBegin(uint32_t width, uint32_t height, uint32_t mode, uint64_t generation, uint64_t values[5]) {
    @autoreleasepool {
        std::unique_lock lock(presentMutex);
        if (!presentPool) return false;
        PresentPool &target = *presentPool;
        const bool low = mode > 1;
        if (!mode || (low && mode != target.mode) || !target.width || !target.height ||
            width != (low ? target.width / 2 : target.width) ||
            height != (low ? target.height / 2 : target.height)) return false;
        const bool allFree = reapPresent(target);
        if (!target.allocated || target.resources.width != target.width || target.resources.height != target.height) {
            if (!allFree) return false;
            target.clearImages();
            target.allocated = allocatePresent(target, target.width, target.height,
                                              target.mode > 1 && target.width > 1 && target.height > 1);
            if (!target.allocated) {
                fprintf(stderr, "[M1] Could not create color slots for %ux%u\n", target.width, target.height);
                lock.unlock();
                RAYM1PresentFailed();
                return false;
            }
        }
        for (size_t i = 0; i < target.slots.size(); ++i) {
            PresentSlot &frame = target.slots[i];
            if (frame.state != PresentState::Free) continue;
            Slot &slot = target.resources.slots[i];
            frame.ticket = ++presentTicket;
            frame.value = ++slot.nextValue;
            frame.generation = generation;
            frame.mode = mode;
            frame.aborted = false;
            frame.state = PresentState::Recording;
            const Image &image = low ? frame.lowColor : slot.color;
            const bool initialize = !(low ? frame.lowInitialized : frame.fullInitialized);
            const uint64_t encoded[] = { frame.ticket, (uint64_t)(uintptr_t)image.handle,
                (uint64_t)(uintptr_t)slot.ready, frame.value, initialize };
            std::memcpy(values, encoded, sizeof(encoded));
            return true;
        }
        if (++target.busy == 1 || target.busy % 120 == 0) {
            fprintf(stderr, "[M1] Skipped capture, color slots busy (total=%llu)\n", (unsigned long long)target.busy);
        }
        return false;
    }
}

void RAYM1FrameAbort(uint64_t ticket, bool discarded) {
    std::lock_guard lock(presentMutex);
    if (!presentPool) return;
    for (PresentSlot &frame : presentPool->slots) {
        if (frame.ticket != ticket || frame.state != PresentState::Recording) continue;
        if (discarded) frame.state = PresentState::Free;
        else frame.aborted = true;
        return;
    }
}

static void observePresentSignal(const VkSemaphoreSubmitInfo &signal, VkResult result, uint64_t generation) {
    std::unique_lock lock(presentMutex);
    if (!presentPool) return;
    PresentPool &target = *presentPool;
    for (size_t i = 0; i < target.slots.size(); ++i) {
        PresentSlot &frame = target.slots[i];
        Slot &slot = target.resources.slots[i];
        if (frame.state != PresentState::Recording || signal.semaphore != slot.ready || signal.value != frame.value) continue;
        if (result != VK_SUCCESS) {
            frame.state = PresentState::Uncertain;
            lock.unlock();
            RAYM1PresentFailed();
            return;
        }
        const bool low = frame.mode > 1;
        (low ? frame.lowInitialized : frame.fullInitialized) = true;
        if (frame.aborted || frame.generation != generation) {
            frame.state = PresentState::Dropped;
            return;
        }
        frame.state = PresentState::Published;
        const uint64_t ticket = frame.ticket;
        const uint64_t value = frame.value;
        const uint32_t mode = frame.mode;
        const uint32_t width = target.resources.width;
        const uint32_t height = target.resources.height;
        id<MTLTexture> color = low ? frame.lowColor.texture : slot.color.texture;
        id<MTLResidencySet> residency = target.colorResidency;
        id<MTLSharedEvent> ready = slot.readyEvent;
        id<MTLSharedEvent> released = slot.releaseEvent;
        lock.unlock();
        if (!RAYM1PresentPublish(color, residency, ready, value, released, value, ticket, generation, width, height, mode)) {
            dropPresent(ticket);
        }
        return;
    }
}

void RAYM1FrameObserveSubmit(uint32_t count, const VkSubmitInfo2 *submits, VkResult result, uint64_t generation) {
    @autoreleasepool {
        for (uint32_t i = 0; i < count; ++i) {
            const VkSubmitInfo2 &submit = submits[i];
            for (uint32_t j = 0; j < submit.signalSemaphoreInfoCount; ++j) {
                observePresentSignal(submit.pSignalSemaphoreInfos[j], result, generation);
            }
        }
    }
}

bool RAYM1FrameDrainComplete(void) {
    {
        std::unique_lock lock(presentMutex, std::try_to_lock);
        if (!lock.owns_lock()) return false;
        if (presentPool) {
            reapPresent(*presentPool);
            for (const PresentSlot &frame : presentPool->slots) {
                // An unsubmitted CPU recording still owns its slot. It carries no GPU work.
                if (frame.state != PresentState::Free && frame.state != PresentState::Recording) return false;
            }
        }
    }
    return RAYM1PresentDrainComplete();
}

bool RAYM1FrameRetireDevice(VkDevice device) {
    std::lock_guard lock(presentMutex);
    if (!presentPool || presentPool->resources.device != device) return true;
    if (!reapPresent(*presentPool) || !RAYM1PresentDrainComplete()) return false;
    delete presentPool;
    presentPool = nullptr;
    return true;
}

void RAYM1FrameClose(void) { RAYM1PresentSetActive(false, 0); }
