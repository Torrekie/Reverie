#pragma once
#import <Foundation/Foundation.h>
struct mach_header_64;

// Call only after checking AVDepthData's native methods and their full ABI.
__attribute__((visibility("hidden")))
BOOL SGDepthConsumersTransferOwnership(Class depth, const struct mach_header_64 *image);
