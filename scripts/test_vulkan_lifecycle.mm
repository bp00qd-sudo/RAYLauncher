#import <Foundation/Foundation.h>
#include <cassert>

#include "../Natives/runtime26/m0b-lifecycle.mm"

@interface TestVulkanMarker : NSObject
@property(nonatomic, copy) NSString *label;
@property(nonatomic) MTLCommandBufferStatus status;
@property(nonatomic, readonly) NSUInteger commits;
- (void)complete;
@end

@implementation TestVulkanMarker {
    MTLCommandBufferHandler _scheduled;
    MTLCommandBufferHandler _completed;
}

- (id<MTLBlitCommandEncoder>)blitCommandEncoder {
    return (id<MTLBlitCommandEncoder>)self;
}

- (void)fillBuffer:(id<MTLBuffer>)buffer range:(NSRange)range value:(uint8_t)value {
    assert(buffer.length == 4 && range.location == 0 && range.length == 4 && value == 0xA5);
}

- (void)endEncoding {}

- (void)addScheduledHandler:(MTLCommandBufferHandler)handler {
    _scheduled = [handler copy];
}

- (void)addCompletedHandler:(MTLCommandBufferHandler)handler {
    _completed = [handler copy];
}

- (void)commit {
    ++_commits;
    assert(_commits == 1);
    self.status = MTLCommandBufferStatusScheduled;
    _scheduled((id<MTLCommandBuffer>)self);
}

- (void)complete {
    assert(self.status == MTLCommandBufferStatusScheduled);
    self.status = MTLCommandBufferStatusCompleted;
    _completed((id<MTLCommandBuffer>)self);
}

@end

@interface TestVulkanQueue : NSObject
@property(nonatomic, strong) TestVulkanMarker *marker;
@property(nonatomic, strong) dispatch_semaphore_t allocatorEntered;
@property(nonatomic, strong) dispatch_semaphore_t allocatorRelease;
@end

@implementation TestVulkanQueue

- (id<MTLDevice>)device {
    return (id<MTLDevice>)self;
}

- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options {
    assert(options == MTLResourceStorageModePrivate);
    return (id<MTLBuffer>)[NSMutableData dataWithLength:length];
}

- (id<MTLCommandBuffer>)commandBuffer {
    if (_allocatorEntered) {
        dispatch_semaphore_signal(_allocatorEntered);
        dispatch_semaphore_wait(_allocatorRelease, DISPATCH_TIME_FOREVER);
    }
    assert(!_marker);
    self.marker = [TestVulkanMarker new];
    return (id<MTLCommandBuffer>)self.marker;
}

@end

namespace {

constexpr uint64_t oneMs = 1000000;

std::shared_ptr<Queue> installQueue(TestVulkanQueue *metal) {
    auto device = std::make_shared<Device>();
    auto queue = std::make_shared<Queue>();
    queue->metal = (id<MTLCommandQueue>)metal;
    device->presentFences = true;
    device->queues.push_back(queue);
    std::lock_guard lock(lifecycleMutex);
    currentDevice = device;
    return queue;
}

TestVulkanQueue *makeBlockedQueue() {
    TestVulkanQueue *queue = [TestVulkanQueue new];
    queue.allocatorEntered = dispatch_semaphore_create(0);
    queue.allocatorRelease = dispatch_semaphore_create(0);
    return queue;
}

void waitForAllocation(TestVulkanQueue *queue) {
    assert(dispatch_semaphore_wait(queue.allocatorEntered, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
}

void testConcurrentPreparation() {
    TestVulkanQueue *metal = makeBlockedQueue();
    installQueue(metal);
    RAYM0bLifecycleSetActive(1);
    waitForAllocation(metal);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (;;) {
            {
                std::lock_guard lock(lifecycleMutex);
                if (!foreground) break;
            }
            std::this_thread::sleep_for(std::chrono::microseconds(100));
        }
        dispatch_semaphore_signal(metal.allocatorRelease);
    });
    assert(RAYM0bLifecycleCommitMarkers(2, monotonicNs() + 300 * oneMs));
    assert(RAYM0bLifecycleCommitMarkers(2, monotonicNs() + 300 * oneMs));
    assert(metal.marker.commits == 1);

    assert(RAYM0bLifecycleWaitForMarkers(2, monotonicNs(), false));
    assert(!RAYM0bLifecycleWaitForMarkers(2, monotonicNs(), true));
    [metal.marker complete];
    assert(RAYM0bLifecycleWaitForMarkers(2, monotonicNs(), true));
}

void testLatePreparation() {
    TestVulkanQueue *metal = makeBlockedQueue();
    const auto queue = installQueue(metal);
    RAYM0bLifecycleSetActive(3);
    waitForAllocation(metal);
    assert(!RAYM0bLifecycleCommitMarkers(4, monotonicNs() + oneMs));
    dispatch_semaphore_signal(metal.allocatorRelease);
    {
        std::unique_lock lock(lifecycleMutex);
        assert(markerPrepared.wait_for(lock, std::chrono::seconds(1), [&] { return !queue->preparing; }));
    }
    assert(metal.marker.commits == 0);
    assert(!RAYM0bLifecycleCommitMarkers(4, monotonicNs() + 300 * oneMs));
    assert(metal.marker.commits == 0);
    RAYM0bLifecycleSetActive(5);
    assert(RAYM0bLifecycleCommitMarkers(6, monotonicNs() + 300 * oneMs));
    assert(metal.marker.commits == 1);
    [metal.marker complete];
}

void testPrepareAtClose() {
    {
        std::lock_guard lock(lifecycleMutex);
        currentDevice.reset();
    }
    RAYM0bLifecycleSetActive(7);
    TestVulkanQueue *metal = [TestVulkanQueue new];
    // Install an otherwise valid queue whose foreground preparation is absent.
    installQueue(metal);
    assert(RAYM0bLifecycleCommitMarkers(8, monotonicNs() + 300 * oneMs));
    assert(metal.marker.commits == 1);
    [metal.marker complete];
}

} // namespace

int main() {
    @autoreleasepool {
        testConcurrentPreparation();
        testLatePreparation();
        testPrepareAtClose();
        puts("Vulkan lifecycle marker regressions passed");
    }
}
