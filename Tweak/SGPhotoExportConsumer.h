#pragma once
#import "../Shared/SGFunctionRange.h"
#import <objc/runtime.h>

// The public consumer must use the private error slot synchronously and
// borrow the resulting string. A pointer-to-object encoding cannot say so.
__attribute__((visibility("hidden")))
BOOL SGPhotoExportBorrowsReason(const struct mach_header_64 *image, Method consumer, SEL exporter);
