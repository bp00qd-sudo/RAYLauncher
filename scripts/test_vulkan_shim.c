#include <assert.h>
#include <unistd.h>

#include "../Natives/runtime26/vulkan-shim.c"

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
