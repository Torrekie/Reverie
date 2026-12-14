// Temporary UI-readout observation, not a native baseline or a sample factory.
// Only an explicit readSavedSample call writes the strings already shown by Check.
// Network and compass receipts also identify their installed hooks and effective mode.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <substrate.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import "../../Tweak/SGRuntime.h"
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static Class SGReadoutProbeClass;
static const void *SGReadoutMainImage;
static void (*SGReadoutOriginal)(id, SEL);
static id (*SGReadoutIdentifier)(id, SEL), (*SGReadoutValues)(id, SEL);
static uint64_t SGReadoutSequence;

static Method SGReadoutMethod(Class cls, SEL selector, const char *types) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method == class_getInstanceMethod(class_getSuperclass(cls), selector) ||
        strcmp(method_getTypeEncoding(method), types)) return NULL;
    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    return dladdr(address, &image) && image.dli_fbase == SGReadoutMainImage ? method : NULL;
}

static void SGReadoutWrite(NSData *data) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"ReverieSavedSampleReadout.plist"];
    char *temporary = strdup([[path stringByAppendingString:@".XXXXXX"] fileSystemRepresentation]);
    if (!temporary) return;
    int fd = mkstemp(temporary); // Creates this App's temporary file with mode 0600.
    if (fd >= 0) {
        const uint8_t *bytes = data.bytes;
        size_t remaining = data.length;
        BOOL complete = YES;
        while (remaining) {
            ssize_t written = write(fd, bytes, remaining);
            if (written < 0 && errno == EINTR) continue;
            if (written <= 0) { complete = NO; break; }
            bytes += written;
            remaining -= (size_t)written;
        }
        if (close(fd)) complete = NO;
        if (complete) rename(temporary, path.fileSystemRepresentation);
        unlink(temporary);
    }
    free(temporary);
}

static NSDictionary *SGReadoutNetworkHooks(id receiver) {
    CFDictionaryRef (*copyStatus)(void) = dlsym(RTLD_DEFAULT, "SGCopyStatus");
    if (!copyStatus) return @{@"loaded": @NO};
    NSDictionary *status = CFBridgingRelease(copyStatus());
    NSString *arrayPrefix = [NSString stringWithFormat:@"%s ", class_getName(object_getClass(@[NSNull.null]))];
    NSString *formatter = [NSString stringWithFormat:@"%s initWithFormat:locale:arguments:",
        class_getName(object_getClass([NSString alloc]))];
    NSMutableArray *hooks = [NSMutableArray new];
    for (NSDictionary *hook in status[@"hooks"]) {
        NSString *entry = hook[@"entry"];
        BOOL array = [entry hasPrefix:arrayPrefix] &&
            [@[@"description", @"descriptionWithLocale:", @"descriptionWithLocale:indent:"]
                containsObject:[entry substringFromIndex:arrayPrefix.length]];
        if (array || [entry isEqual:formatter] || [entry isEqual:@"NWConcrete_nw_path description"]) [hooks addObject:hook];
    }
    NSMutableDictionary *result = [@{@"loaded": @YES, @"configurationAvailable": status[@"configurationAvailable"],
        @"mode": status[@"effectiveModes"][@"networkPath"], @"hooks": hooks} mutableCopy];
    const char *firstImage = _dyld_get_image_name(0);
    result[@"firstImage"] = firstImage ? @(firstImage) : @"";
    result[@"firstImageIsMain"] = @(_dyld_get_image_header(0) == SGReadoutMainImage);
    SGHostInterface *host = dlsym(RTLD_DEFAULT, "SGHost");
    if (host && host->mode) result[@"hostMode"] = @(host->mode(@"networkPath"));
    SEL saved = sel_registerName("savedNetworkPath");
    Method getter = SGReadoutMethod(SGReadoutProbeClass, saved, "@16@0:8");
    id path = getter ? ((id (*)(id, SEL))method_getImplementation(getter))(receiver, saved) : nil;
    if (path) {
        Class cls = object_getClass(path);
        result[@"pathClass"] = @(class_getName(cls));
        const void *implementation = (const void *)class_getMethodImplementation(cls, @selector(description));
#if __has_feature(ptrauth_calls)
        implementation = ptrauth_strip(implementation, ptrauth_key_function_pointer);
#endif
        Dl_info image = {0};
        if (dladdr(implementation, &image) && image.dli_fname) result[@"pathDescriptionImage"] = @(image.dli_fname);
    }
    return result;
}

static NSDictionary *SGReadoutHeadingHooks(id receiver) {
    CFDictionaryRef (*copyStatus)(void) = dlsym(RTLD_DEFAULT, "SGCopyStatus");
    NSMutableDictionary *result = [@{@"loaded": @(copyStatus != NULL)} mutableCopy];
    if (copyStatus) {
        NSDictionary *status = CFBridgingRelease(copyStatus());
        if (status[@"effectiveModes"][@"location"]) result[@"mode"] = status[@"effectiveModes"][@"location"];
        if (status[@"modules"][@"headingRead"]) result[@"headingRead"] = status[@"modules"][@"headingRead"];
        NSMutableArray *hooks = [NSMutableArray new];
        for (NSDictionary *hook in status[@"hooks"])
            if ([hook[@"entry"] hasPrefix:@"CLHeading "]) [hooks addObject:hook];
        result[@"hooks"] = hooks;
    }
    SEL saved = sel_registerName("savedHeadingSample");
    Method getter = SGReadoutMethod(SGReadoutProbeClass, saved, "@16@0:8");
    result[@"savedHeadingGetterAvailable"] = @(getter != NULL);
    id heading = getter ? ((id (*)(id, SEL))method_getImplementation(getter))(receiver, saved) : nil;
    result[@"savedHeadingPresent"] = @(heading != nil);
    if (heading) result[@"savedHeadingClass"] = @(class_getName(object_getClass(heading)));
    return result;
}

static void SGReadoutSavedSample(id receiver, SEL selector) {
    SGReadoutOriginal(receiver, selector);
    if (object_getClass(receiver) != SGReadoutProbeClass) return;
    @synchronized (SGReadoutProbeClass) {
        id identifier = SGReadoutIdentifier(receiver, sel_registerName("identifier"));
        if (![identifier isKindOfClass:NSString.class] ||
            (![@[@"accel", @"gyro", @"magnetic", @"motion", @"network", @"heading", @"location-visits", @"camera-metadata-sync"] containsObject:identifier] &&
             ![identifier hasPrefix:@"ambient-pressure-"])) return;
        id values = SGReadoutValues(receiver, sel_registerName("values"));
        if (![values isKindOfClass:NSDictionary.class]) return;
        NSDictionary *snapshot = [values copy];
        for (id key in snapshot)
            if (![key isKindOfClass:NSString.class] || ![snapshot[key] isKindOfClass:NSString.class]) return;
        NSMutableDictionary *receipt = [@{@"pid": @(getpid()), @"identifier": [identifier copy],
            @"sequence": @(++SGReadoutSequence), @"values": snapshot} mutableCopy];
        if ([identifier isEqual:@"network"]) receipt[@"networkHooks"] = SGReadoutNetworkHooks(receiver);
        if ([identifier isEqual:@"heading"]) receipt[@"headingHooks"] = SGReadoutHeadingHooks(receiver);
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:receipt
            format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
        if (data) SGReadoutWrite(data);
    }
}

static void SGReadoutStatus(NSString *status) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:@{@"pid": @(getpid()), @"status": status}
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    if (data) SGReadoutWrite(data);
}

static void SGReadoutInstall(void) {
    @autoreleasepool {
        if (getuid() != 501 || geteuid() != 501) return;
        NSString *identifier = NSBundle.mainBundle.bundleIdentifier;
        if (![identifier isEqualToString:@"dev.torrekie.reverie.check"] &&
            ![identifier isEqualToString:@"dev.torrekie.reverie.check.development"]) return;
        const char *mainPath = NSBundle.mainBundle.executablePath.fileSystemRepresentation;
        const char *name = mainPath ? strrchr(mainPath, '/') : NULL;
        if (!name || strcmp(name + 1, "ReverieCheck")) return;
        Class cls = objc_lookUpClass("SGProbe");
        const char *owner = cls ? class_getImageName(cls) : NULL;
        if (!owner || strcmp(owner, mainPath)) { SGReadoutStatus(@"The Check probe owner did not match"); return; }
        SEL read = sel_registerName("readSavedSample");
        Method original = class_getInstanceMethod(cls, read);
        Dl_info mainImage = {0};
        if (!original || !dladdr((const void *)method_getImplementation(original), &mainImage) ||
            !mainImage.dli_fname || strcmp(mainImage.dli_fname, mainPath)) {
            SGReadoutStatus(@"The Check operation owner did not match"); return;
        }
        SGReadoutMainImage = mainImage.dli_fbase;
        Method operation = SGReadoutMethod(cls, read, "v16@0:8");
        Method getter = SGReadoutMethod(cls, sel_registerName("identifier"), "@16@0:8");
        Method values = SGReadoutMethod(cls, sel_registerName("values"), "@16@0:8");
        if (!operation || !getter || !values) { SGReadoutStatus(@"The Check method contract did not match"); return; }
        SGReadoutProbeClass = cls;
        SGReadoutIdentifier = (id (*)(id, SEL))method_getImplementation(getter);
        SGReadoutValues = (id (*)(id, SEL))method_getImplementation(values);
        MSHookMessageEx(cls, read, (IMP)SGReadoutSavedSample, (IMP *)&SGReadoutOriginal);
        SGReadoutStatus(SGReadoutOriginal ? @"Observation ready" : @"The Check operation hook was not installed");
    }
}

__attribute__((constructor)) static void SGReadoutInitialize(void) {
    // Match the existing reply observer: inspect Check after its main image is ready.
    dispatch_async(dispatch_get_main_queue(), ^{ SGReadoutInstall(); });
}
