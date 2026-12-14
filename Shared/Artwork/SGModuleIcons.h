#pragma once

#include <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>

// Uses the configuration's module identifier. In a top-left-origin context the
// tile fits inside size. Unknown identifiers leave the context untouched.
bool SGDrawModuleIcon(CGContextRef context, const char *identifier, CGSize size);
