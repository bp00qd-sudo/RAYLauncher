#pragma once

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// Returns 0 on success, 1 on failure, or 2 when unresolved GPU work requires an app restart.
int AmethystRunVulkanMetalProbe(bool waitForProducerCompletion);

#ifdef __cplusplus
}
#endif
