#pragma once
#import "../Shared/SGFunctionRange.h"

// Inspect the resolved export before either dispatch changes. If the
// native path method is unavailable, the listener has its own consumer.
__attribute__((visibility("hidden")))
BOOL SGNetworkPathDescriptionContract(const struct mach_header_64 *image, const void *description,
                                      const void *copyDescription);
