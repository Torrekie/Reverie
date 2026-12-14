#pragma once
#import <Foundation/Foundation.h>
#import <TargetConditionals.h>
#include <string.h>

static inline BOOL SGSystemImagePathMatches(const char *path, const char *installName) {
    if (!strcmp(path, installName)) return YES;
#if TARGET_OS_SIMULATOR
    // Both class owners and bound imports can carry the resolved simulator root.
    NSString *root = NSProcessInfo.processInfo.environment[@"SIMULATOR_ROOT"];
    if (!root.isAbsolutePath) return NO;
    NSString *expected = [root stringByAppendingPathComponent:@(installName)];
    return [expected.stringByResolvingSymlinksInPath isEqualToString:@(path).stringByResolvingSymlinksInPath];
#else
    return NO;
#endif
}
