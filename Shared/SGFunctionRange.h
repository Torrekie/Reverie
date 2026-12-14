#import <Foundation/Foundation.h>
#include <stddef.h>
#include <stdint.h>

struct mach_header_64;

typedef struct {
    uintptr_t begin;
    uintptr_t end;
} SGFunctionRange;

// The caller supplies nonempty arrays of stripped code addresses and ranges.
// Each start must match a real LC_FUNCTION_STARTS entry in the loaded image
// and have a following boundary. Output is cleared on failure.
__attribute__((visibility("hidden")))
BOOL SGResolveFunctionRanges(const struct mach_header_64 *image, const void *const *starts,
                             SGFunctionRange *ranges, size_t count);

// Resolves a stripped address in __TEXT,__text to its real containing
// LC_FUNCTION_STARTS interval [begin, end). A following boundary is required;
// output is cleared on failure.
__attribute__((visibility("hidden")))
BOOL SGResolveContainingFunctionRange(const struct mach_header_64 *image, const void *address,
                                      SGFunctionRange *range);
