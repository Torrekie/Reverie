#pragma once
#import "../Shared/SGFunctionRange.h"
#import <objc/runtime.h>

// The inspected ARKitCore observer dispatchers enqueue a void block with
// strong session and payload captures, after notifying internal observers.
typedef struct {
    uintptr_t reserved, size;
    const void *copy, *dispose;
    const char *signature;
    uintptr_t layout;
} SGARObserverBlockDescriptor;

typedef struct {
    const void *isa;
    uint32_t flags, reserved;
    const void *invoke;
    const SGARObserverBlockDescriptor *descriptor;
    __unsafe_unretained id session;
    __unsafe_unretained id payload;
} SGARObserverBlock;

_Static_assert(sizeof(SGARObserverBlock) == 48, "ARKit observer block capture ABI");
typedef void (*SGARObserverInvoke)(const SGARObserverBlock *);
typedef struct {
    uintptr_t address;
    const SGARObserverBlockDescriptor *descriptor;
    SGARObserverInvoke original;
} SGARObserverDispatch;

typedef struct {
    uintptr_t *slot;
    uintptr_t call;
} SGARObserverImport;

// Only uses the producing method and the image's own import declarations.
__attribute__((visibility("hidden")))
SGARObserverImport SGARObserverDispatchImport(const struct mach_header_64 *image, intptr_t slide,
                                              SGFunctionRange producer);

__attribute__((visibility("hidden")))
SGARObserverDispatch SGARResolveObserverDispatch(Method method, const struct mach_header_64 *image,
                                                 intptr_t slide, SEL callback);

// The frame delegate asynchronously submits the view and frame to the main queue.
__attribute__((visibility("hidden")))
SGFunctionRange SGARSpriteFrameDelivery(Method method, const struct mach_header_64 *image);
