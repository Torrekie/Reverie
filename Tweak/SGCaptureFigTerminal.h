#pragma once
#import "../Shared/SGFunctionRange.h"
#import <objc/runtime.h>

// With a setter, prove the payload-to-BOOL handoff. Without one, prove the
// default-center subject-area notification. Neither path may do other work.
__attribute__((visibility("hidden")))
BOOL SGCaptureFigTerminal(const struct mach_header_64 *image, SGFunctionRange handler,
                         CFStringRef event, CFStringRef propertyKey, SEL setter);
