#import "SGAppCaller.h"
#import <dlfcn.h>
#import <limits.h>
#import <mach-o/dyld.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

const char *SGAppBlockTypeEncoding(id block) {
    static const char *(*blockSignature)(void *);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        static const char path[] = "/usr/lib/system/libsystem_blocks.dylib";
        void *library = dlopen(path, RTLD_LAZY | RTLD_LOCAL);
        void *symbol = library ? dlsym(library, "_Block_signature") : NULL;
        const void *address = symbol;
#if __has_feature(ptrauth_calls)
        address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
        Dl_info image = {0};
        if (address && dladdr(address, &image) && image.dli_fname && !strcmp(image.dli_fname, path))
            blockSignature = symbol;
    });
    // libclosure decodes its own descriptors, including arm64e. A valid block
    // can omit this optional encoding; its lifetime remains with the caller.
    return blockSignature ? blockSignature((__bridge void *)block) : NULL;
}

const struct mach_header *SGLoadedExecutableImageForPath(const char *executablePath) {
    char executable[PATH_MAX];
    if (!executablePath || !realpath(executablePath, executable)) return NULL;
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *path = _dyld_get_image_name(i);
        char canonical[PATH_MAX];
        if (path && realpath(path, canonical) && !strcmp(canonical, executable))
            return _dyld_get_image_header(i);
    }
    return NULL;
}

BOOL SGIsDirectAppCaller(const void *returnAddress) {
#if __has_feature(ptrauth_calls)
    returnAddress = ptrauth_strip(returnAddress, ptrauth_key_return_address);
#endif
    Dl_info image = {0};
    if (!returnAddress || !dladdr(returnAddress, &image)) return NO;
    const struct mach_header *first = _dyld_get_image_header(0);
    BOOL executableFirst = first && first->filetype == MH_EXECUTE;
    if (executableFirst && image.dli_fbase == first) return YES;

    static const struct mach_header *appExecutable;
    static char *appDirectory;
    static size_t length;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Some runtimes put the dynamic loader before the application's executable.
        NSBundle *bundle = NSBundle.mainBundle;
        if (!executableFirst)
            appExecutable = SGLoadedExecutableImageForPath(bundle.executablePath.fileSystemRepresentation);
        const char *executable = executableFirst ? _dyld_get_image_name(0) : NULL;
        NSString *directory = executable ? [@(executable) stringByDeletingLastPathComponent] :
                                           bundle.bundlePath;
        if ([directory.pathExtension isEqualToString:@"app"]) {
            appDirectory = strdup([[directory stringByAppendingString:@"/"] fileSystemRepresentation]);
            if (appDirectory) length = strlen(appDirectory);
        }
    });
    if (appExecutable && image.dli_fbase == appExecutable) return YES;
    return image.dli_fname && appDirectory && !strncmp(image.dli_fname, appDirectory, length);
}
