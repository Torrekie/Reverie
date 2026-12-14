#import "SGBranchClipboardReader.h"
#import "SGFunctionRange.h"
#import <dlfcn.h>
#import <execinfo.h>
#import <mach-o/loader.h>
#import <objc/runtime.h>
#include <stdint.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static const void *SGBranchFunctionAddress(const void *address) {
#if __has_feature(ptrauth_calls)
    return ptrauth_strip(address, ptrauth_key_function_pointer);
#else
    return address;
#endif
}

static const void *SGBranchMethodStart(Class cls, SEL selector, const char *encoding, const void *image) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method == class_getInstanceMethod(class_getSuperclass(cls), selector) ||
        strcmp(method_getTypeEncoding(method), encoding)) return NULL;
    const void *address = SGBranchFunctionAddress((const void *)method_getImplementation(method));
    Dl_info info;
    return dladdr(address, &info) && info.dli_fbase == image ? address : NULL;
}

static BOOL SGBranchContainsReturnAddress(SGFunctionRange range, const void *address) {
    // Return addresses follow the call, so the upper function boundary is inclusive.
    return (uintptr_t)address > range.begin && (uintptr_t)address <= range.end;
}

static const void *SGBranchReturnAddress(const void *address) {
#if __has_feature(ptrauth_calls)
    return ptrauth_strip(address, ptrauth_key_return_address);
#else
    return address;
#endif
}

@implementation SGBranchClipboardReader {
    SGFunctionRange _checkRange;
    SGFunctionRange _requestRange;
    SGFunctionRange _installDataRange;
    SGFunctionRange _installLocalURLRange;
}

+ (instancetype)readerForLoadedSDK {
    Class pasteboard = objc_lookUpClass("BNCPasteboard");
    Class install = objc_lookUpClass("BranchInstallRequest");
    if (!pasteboard || !install) return nil;
    Dl_info boardImage, installImage;
    if (!dladdr((__bridge const void *)pasteboard, &boardImage) || !dladdr((__bridge const void *)install, &installImage) ||
        boardImage.dli_fbase != installImage.dli_fbase) return nil;
    const void *image = boardImage.dli_fbase;
    const void *check = SGBranchMethodStart(pasteboard, sel_registerName("checkForBranchLink"), "@16@0:8", image);
    const void *request = SGBranchMethodStart(install, sel_registerName("makeRequest:key:callback:"), "v40@0:8@16@24@?32", image);
    if (!check || !request || check == request) return nil;
    SGBranchClipboardReader *reader = [self new];
    const void *starts[] = {check, request};
    SGFunctionRange ranges[2];
    if (!SGResolveFunctionRanges(image, starts, ranges, 2)) return nil;
    reader->_checkRange = ranges[0];
    reader->_requestRange = ranges[1];

    Class factory = objc_lookUpClass("BNCRequestFactory");
    Dl_info factoryImage;
    if (factory && dladdr((__bridge const void *)factory, &factoryImage) && factoryImage.dli_fbase == image) {
        const void *installData = SGBranchMethodStart(factory, sel_registerName("dataForInstallWithURLString:"),
                                                      "@24@0:8@16", image);
        const void *localURL = SGBranchMethodStart(factory, sel_registerName("addLocalURLToInstallJSON:"),
                                                  "v24@0:8@16", image);
        if (installData && localURL && installData != localURL && installData != request &&
            installData != check && localURL != request && localURL != check) {
            const void *factoryStarts[] = {installData, localURL};
            SGFunctionRange factoryRanges[2];
            if (SGResolveFunctionRanges(image, factoryStarts, factoryRanges, 2)) {
                reader->_installDataRange = factoryRanges[0];
                reader->_installLocalURLRange = factoryRanges[1];
            }
        }
    }
    return reader;
}

- (BOOL)isInstallReadFromURLCaller:(const void *)returnAddress {
    const void *caller = SGBranchReturnAddress(returnAddress);
    if (!SGBranchContainsReturnAddress(_checkRange, caller)) return NO;
    void *frames[10];
    int count = backtrace(frames, sizeof(frames) / sizeof(*frames));
    for (int i = 0; i + 1 < count; i++) {
        if (SGBranchReturnAddress(frames[i]) != caller) continue;
        const void *outer = SGBranchReturnAddress(frames[i + 1]);
        if (SGBranchContainsReturnAddress(_requestRange, outer)) return YES;
        // The factory-based SDK adds two consecutive frames between the check and install request.
        return i + 3 < count && SGBranchContainsReturnAddress(_installLocalURLRange, outer) &&
               SGBranchContainsReturnAddress(_installDataRange, SGBranchReturnAddress(frames[i + 2])) &&
               SGBranchContainsReturnAddress(_requestRange, SGBranchReturnAddress(frames[i + 3]));
    }
    return NO;
}

@end

static _Thread_local SGClipboardURLReadOrigin SGThreadURLReadOrigin;
static _Thread_local __unsafe_unretained UIPasteboard *SGThreadURLBoard;

NSURL *SGReadClipboardURLWithOrigin(UIPasteboard *board, BOOL isBranchInstallRead, NSURL *(^readURL)(void)) {
    SGClipboardURLReadOrigin previous = SGThreadURLReadOrigin;
    __unsafe_unretained UIPasteboard *previousBoard = SGThreadURLBoard;
    SGThreadURLBoard = board;
    SGThreadURLReadOrigin = isBranchInstallRead ? SGClipboardBranchInstallURLGetter : SGClipboardUnattributedURLGetter;
    @try {
        return readURL();
    } @finally {
        SGThreadURLBoard = previousBoard;
        SGThreadURLReadOrigin = previous;
    }
}

SGClipboardURLReadOrigin SGCurrentClipboardURLReadOrigin(void) {
    return SGThreadURLReadOrigin;
}

SGClipboardURLReadOrigin SGCurrentClipboardURLReadOriginForBoard(UIPasteboard *board) {
    return SGThreadURLBoard == board ? SGThreadURLReadOrigin : SGClipboardOutsideURLGetter;
}
