#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#if REVERIE_CAPTURE_METADATA_ONLY || REVERIE_CAPTURE_START_CHECK
#import "SGScreenCaptureSupport.h"
#endif
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

typedef const char *(*SGExtendedTypes)(Protocol *, SEL, BOOL, BOOL);

static NSString *L(NSString *key) { return NSLocalizedStringFromTable(key, @"Handoff", nil); }

static const char *SGFunctionImage(const void *address) {
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    return address && dladdr(address, &image) ? image.dli_fname : NULL;
}

static NSString *SGField(const char *value) {
    return value && *value ? @(value) : L(@"Not available");
}

static SGExtendedTypes SGExtendedLookup(void) {
    SGExtendedTypes getExtended = (SGExtendedTypes)dlsym(RTLD_DEFAULT, "_protocol_getMethodTypeEncoding");
    const char *runtime = SGFunctionImage((const void *)getExtended);
    return runtime && !strcmp(runtime, "/usr/lib/libobjc.A.dylib") ? getExtended : NULL;
}

static void SGAddCopiedProtocols(NSMutableOrderedSet<NSValue *> *protocols,
                                 Protocol * __unsafe_unretained *list, unsigned count) {
    // Runtime protocol objects outlive this query. Keep their identities without messaging them.
    for (unsigned i = 0; i < count; i++)
        [protocols addObject:[NSValue valueWithPointer:(__bridge const void *)list[i]]];
    free(list);
}

static NSDictionary<NSString *, NSString *> *SGRPCMetadataForClass(Class proxy, SEL selector, Protocol *seed,
                                                                 NSArray<NSString *> *diagnostics) {
    NSMutableArray<NSString *> *native = [diagnostics mutableCopy];
    NSMutableArray<NSString *> *basic = [NSMutableArray array];
    NSMutableArray<NSString *> *extended = [NSMutableArray array];
    NSMutableSet<NSString *> *basicEncodings = [NSMutableSet set];
    NSMutableSet<NSString *> *extendedEncodings = [NSMutableSet set];
    NSMutableOrderedSet<NSValue *> *protocols = [NSMutableOrderedSet orderedSet];
    if (seed) [protocols addObject:[NSValue valueWithPointer:(__bridge const void *)seed]];
    unsigned declarations = 0;
    for (__unsafe_unretained Class cls = proxy; cls; cls = class_getSuperclass(cls)) {
        unsigned count = 0;
        Protocol * __unsafe_unretained *list = class_copyProtocolList(cls, &count);
        SGAddCopiedProtocols(protocols, list, count);
        if (declarations) continue;
        Method *methods = class_copyMethodList(cls, &count);
        for (unsigned i = 0; i < count; i++) {
            if (method_getName(methods[i]) != selector) continue;
            Method method = methods[i];
            if (!declarations) [native addObject:[NSString stringWithFormat:@"-[%s %s]\n%@",
                class_getName(cls), sel_getName(selector), SGField(class_getImageName(cls))]];
            declarations++;
            [native addObject:[NSString stringWithFormat:@"IMP  %@",
                SGField(SGFunctionImage((const void *)method_getImplementation(method)))]];
            const char *types = method_getTypeEncoding(method);
            [native addObject:SGField(types)];
            if (types) [basicEncodings addObject:@(types)];
        }
        free(methods);
    }
    if (proxy && !declarations) [native addObject:L(@"Instance method was not found")];
    if (declarations > 1) [native addObject:L(@"Multiple method entries on the declaring class")];

    SGExtendedTypes getExtended = SGExtendedLookup();
    for (NSUInteger index = 0; index < protocols.count; index++) {
        __unsafe_unretained Protocol *protocol = (__bridge Protocol *)protocols[index].pointerValue;
        unsigned count = 0;
        Protocol * __unsafe_unretained *parents = protocol_copyProtocolList(protocol, &count);
        SGAddCopiedProtocols(protocols, parents, count);
        for (unsigned kind = 0; kind < 2; kind++) {
            BOOL required = kind == 0;
            struct objc_method_description *methods = protocol_copyMethodDescriptionList(protocol, required, YES, &count);
            for (unsigned i = 0; i < count; i++) {
                if (methods[i].name != selector) continue;
                NSString *label = [NSString stringWithFormat:@"%s (%@)", protocol_getName(protocol),
                    required ? L(@"Required") : L(@"Optional")];
                const char *types = methods[i].types;
                [basic addObject:[NSString stringWithFormat:@"%@\n%@", label, SGField(types)]];
                if (types) [basicEncodings addObject:@(types)];
                const char *full = getExtended ? getExtended(protocol, selector, required, YES) : NULL;
                [extended addObject:[NSString stringWithFormat:@"%@\n%@", label, SGField(full)]];
                if (full) {
                    [extendedEncodings addObject:@(full)];
                    if (!strstr(full, "@?<")) [extended addObject:L(@"Nested block signature not recorded")];
                }
            }
            free(methods);
        }
    }
    if (seed && !basic.count) return nil;
    if (!basic.count) {
        NSString *missing = proxy ? L(@"No matching protocol declaration") : L(@"Not available");
        [basic addObject:missing];
        [extended addObject:missing];
    }
    if (!getExtended) [extended addObject:L(@"Runtime extended encoding lookup unavailable")];
    if (basicEncodings.count > 1) [basic addObject:L(@"Different type encodings")];
    if (extendedEncodings.count > 1) [extended addObject:L(@"Different type encodings")];
    return @{@"Native method": [native componentsJoinedByString:@"\n"],
             @"Adopted protocol declarations": [basic componentsJoinedByString:@"\n"],
             @"Extended callback declaration": [extended componentsJoinedByString:@"\n"]};
}

static const char *const SGReplayPath = "/System/Library/Frameworks/ReplayKit.framework/ReplayKit";
static const char *const SGStartRequest =
    "startCapture:withContentFilter:preservedFilter:transactionID:properties:extensionToken:completionHandler:";

#if REVERIE_CAPTURE_START_CHECK
Method SGSubmissionMethod(Class cls, const char *path, const char *name, const char *encoding) {
    const char *owner = cls ? class_getImageName(cls) : NULL;
    if (!owner || strcmp(owner, path)) return NULL;
    SEL selector = sel_registerName(name);
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method == class_getInstanceMethod(class_getSuperclass(cls), selector)) return NULL;
    const char *image = SGFunctionImage((const void *)method_getImplementation(method));
    if (!image || strcmp(image, path)) return NULL;
    const char *actual = method_getTypeEncoding(method);
    return actual && !strcmp(actual, encoding) ? method : NULL;
}
#endif

NSDictionary<NSString *, NSString *> *SGClipHandoffRPCMetadata(void) {
    // Populate the same framework declarations as the capture check, without
    // constructing a stream or installing the check's replacement methods.
    void *capture = dlopen("/System/Library/Frameworks/ScreenCaptureKit.framework/ScreenCaptureKit", RTLD_LAZY | RTLD_LOCAL);
    void *framework = dlopen(SGReplayPath, RTLD_LAZY | RTLD_LOCAL);
    __unsafe_unretained Class proxy = framework ? objc_lookUpClass("RPDaemonProxy") : Nil;
    SEL selector = sel_registerName(SGStartRequest);
    NSMutableArray<NSString *> *diagnostics = [NSMutableArray array];
    if (!capture) [diagnostics addObject:L(@"ScreenCaptureKit could not be loaded")];
#if REVERIE_CAPTURE_METADATA_ONLY || REVERIE_CAPTURE_START_CHECK
    else {
        SGScreenCaptureSupport support;
        SGReadScreenCaptureSupport(&support);
        [diagnostics addObject:support.updateOnlyCompletes ?
            L(@"Configuration updates only acknowledge the request.") :
            L(@"Could not confirm that updates only acknowledge the request.")];
    }
#endif
    if (!framework) [diagnostics addObject:L(@"ReplayKit could not be loaded")];
    else if (!proxy) [diagnostics addObject:L(@"RPDaemonProxy was not found")];
    else [diagnostics addObject:[NSString stringWithFormat:@"RPDaemonProxy  %@", SGField(class_getImageName(proxy))]];
    NSDictionary<NSString *, NSString *> *result = SGRPCMetadataForClass(proxy, selector, nil, diagnostics);
    if (framework) dlclose(framework);
    if (capture) dlclose(capture);
    return result;
}

NSDictionary<NSString *, NSString *> *SGViewServiceDeputyRPCMetadata(void) {
    const char *provider = "/System/Library/PrivateFrameworks/UIKitCore.framework/UIKitCore";
    SEL selector = sel_registerName("establishViewControllerDeputyWithProxy:completionHandler:");
    NSMutableArray<NSValue *> *owners = [NSMutableArray array];
    unsigned classCount = 0;
    Class __unsafe_unretained *classes = objc_copyClassList(&classCount);
    for (unsigned index = 0; index < classCount; index++) {
        __unsafe_unretained Class cls = classes[index];
        const char *image = class_getImageName(cls);
        if (!image || strcmp(image, provider)) continue;
        // A copied list contains only this class's own methods; inherited
        // deputy methods must not turn every UIKit subclass into an owner.
        unsigned methodCount = 0;
        Method *methods = class_copyMethodList(cls, &methodCount);
        for (unsigned i = 0; i < methodCount; i++) {
            if (method_getName(methods[i]) != selector) continue;
            [owners addObject:[NSValue valueWithPointer:(__bridge const void *)cls]];
            break;
        }
        free(methods);
    }
    free(classes);
    if (!owners.count) return SGRPCMetadataForClass(Nil, selector, nil,
        @[L(@"No declaring class was found among currently loaded UIKitCore classes; this does not establish system-wide absence.")]);

    NSArray<NSString *> *keys = @[@"Native method", @"Adopted protocol declarations", @"Extended callback declaration"];
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *groups = [NSMutableDictionary dictionary];
    for (NSString *key in keys) groups[key] = [NSMutableArray array];
    if (owners.count > 1) [groups[@"Native method"] addObject:
        [NSString stringWithFormat:L(@"Multiple declaring classes in currently loaded UIKitCore: %lu"), (unsigned long)owners.count]];
    for (NSValue *owner in owners) {
        __unsafe_unretained Class cls = (__bridge Class)owner.pointerValue;
        NSString *label = [NSString stringWithFormat:@"%s  %@", class_getName(cls), SGField(class_getImageName(cls))];
        NSDictionary<NSString *, NSString *> *result = SGRPCMetadataForClass(cls, selector, nil, @[]);
        for (NSString *key in keys) [groups[key] addObject:[NSString stringWithFormat:@"%@\n%@", label, result[key]]];
    }
    return @{@"Native method": [groups[@"Native method"] componentsJoinedByString:@"\n\n"],
             @"Adopted protocol declarations": [groups[@"Adopted protocol declarations"] componentsJoinedByString:@"\n\n"],
             @"Extended callback declaration": [groups[@"Extended callback declaration"] componentsJoinedByString:@"\n\n"]};
}

NSDictionary<NSString *, NSString *> *SGViewServiceDeputyInterfaceMetadata(NSXPCInterface *interface) {
    Protocol *root = interface.protocol;
    if (!root) return nil;
    Dl_info image = {0};
    const char *provider = dladdr((__bridge const void *)root, &image) ? image.dli_fname : NULL;
    NSString *diagnostic = [NSString stringWithFormat:@"NSXPCInterface.protocol  %s\n%@\n%@",
        protocol_getName(root), SGField(provider),
        L(@"Protocol declarations only; remote owner execution is not established.")];
    SEL selector = sel_registerName("establishViewControllerDeputyWithProxy:completionHandler:");
    return SGRPCMetadataForClass(Nil, selector, root, @[diagnostic]);
}
