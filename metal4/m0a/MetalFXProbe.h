#pragma once

#ifdef __cplusplus
extern "C" {
#endif

// Run on a diagnostic worker while the app is active. Returns the number of
// required 2x paths that did not pass, or -1 when a GPU timeout requires restart.
// Each format and 3x candidate is logged.
int AmethystRunMetalFXProbe(void);

#ifdef __cplusplus
}
#endif
