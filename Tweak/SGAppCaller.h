#import <Foundation/Foundation.h>

struct mach_header;
// The caller establishes the executable identity and any required image contract.
FOUNDATION_EXPORT const struct mach_header *SGLoadedExecutableImageForPath(const char *executablePath);
FOUNDATION_EXPORT BOOL SGIsDirectAppCaller(const void *returnAddress);
// The caller keeps its non-null block alive while reading this borrowed encoding.
FOUNDATION_EXPORT const char *SGAppBlockTypeEncoding(id block);
