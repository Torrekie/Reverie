// Offline ARSession delegate delivery in the ordinary Check App. No tracking configuration runs.
#import <ARKit/ARKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <notify.h>
#include <string.h>
#include <unistd.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static const char *const Events[] = {"_sessionDidAddAnchors:", "_sessionDidUpdateAnchors:", "_sessionDidRemoveAnchors:"};
static const char *const Callbacks[] = {"session:didAddAnchors:", "session:didUpdateAnchors:", "session:didRemoveAnchors:"};
static char queueKey;
static NSMutableDictionary *phases;
static BOOL running;
typedef CFDictionaryRef (*CopyStatus)(void);

@interface SGAnchorReadoutDelegate : NSObject <ARSessionDelegate>
@property(nonatomic, weak) ARSession *expectedSession;
@property(nonatomic, copy) NSArray<ARAnchor *> *markers;
@property(nonatomic, strong) NSMutableArray *events;
@end
@implementation SGAnchorReadoutDelegate
- (void)record:(SEL)selector session:(ARSession *)session anchors:(NSArray<ARAnchor *> *)anchors {
    NSMutableArray *order = [NSMutableArray array];
    for (ARAnchor *anchor in anchors)
        [order addObject:anchor == self.markers[0] ? @"A" : anchor == self.markers[1] ? @"B" : @"other"];
    @synchronized (self.events) {
        [self.events addObject:@{@"selector": NSStringFromSelector(selector), @"markers": order, @"hasArray": @(anchors != nil),
            @"sameSession": @(session == self.expectedSession), @"onDelegateQueue": @(dispatch_get_specific(&queueKey) == &queueKey)}];
    }
}
- (void)session:(ARSession *)s didAddAnchors:(NSArray<ARAnchor *> *)a { [self record:_cmd session:s anchors:a]; }
- (void)session:(ARSession *)s didUpdateAnchors:(NSArray<ARAnchor *> *)a { [self record:_cmd session:s anchors:a]; }
- (void)session:(ARSession *)s didRemoveAnchors:(NSArray<ARAnchor *> *)a { [self record:_cmd session:s anchors:a]; }
@end

static const char *FunctionImage(const void *address) {
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info info = {0};
    return address && dladdr(address, &info) ? info.dli_fname : NULL;
}

static CopyStatus FindStatus(BOOL *core, BOOL *sensors) {
    CopyStatus copy = NULL;
    for (uint32_t index = 0; index < _dyld_image_count(); index++) {
        const char *path = _dyld_get_image_name(index);
        const char *base = path ? strrchr(path, '/') : NULL;
        if (!base) continue;
        if (!strcmp(base + 1, "ReverieSensors.dylib")) *sensors = YES;
        if (strcmp(base + 1, "Reverie.dylib")) continue;
        *core = YES;
        void *handle = dlopen(path, RTLD_FIRST | RTLD_NOLOAD | RTLD_LAZY | RTLD_LOCAL);
        if (!handle) continue;
        void *symbol = dlsym(handle, "SGCopyStatus");
        const char *owner = FunctionImage(symbol);
        if (owner && !strcmp(owner, path)) copy = (CopyStatus)symbol;
        dlclose(handle);
    }
    return copy;
}

// Compare the hook receipt's pre-installation image UUID to the currently loaded class image.
static NSString *ProviderUUID(Class cls) {
    Dl_info info = {0};
    if (!dladdr((__bridge const void *)cls, &info)) return nil;
    const struct mach_header_64 *header = info.dli_fbase;
    if (!header || header->magic != MH_MAGIC_64 || strcmp(info.dli_fname, class_getImageName(cls))) return nil;
    const uint8_t *cursor = (const uint8_t *)(header + 1);
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *command = (const void *)cursor;
        if (command->cmd == LC_UUID) return [[NSUUID alloc] initWithUUIDBytes:((const struct uuid_command *)command)->uuid].UUIDString;
        cursor += command->cmdsize;
    }
    return nil;
}

static NSString *CheckMethods(ARSession *session, NSDictionary *status) {
    Class cls = ARSession.class;
    const char *provider = class_getImageName(cls);
    if (!provider || (strcmp(provider, "/System/Library/Frameworks/ARKit.framework/ARKit") &&
        strcmp(provider, "/System/Library/PrivateFrameworks/ARKitCore.framework/ARKitCore"))) return @"Unexpected ARSession provider";
    NSString *uuid = status ? ProviderUUID(cls) : nil;
    for (NSUInteger i = 0; i < 4; i++) {
        SEL selector = i == 3 ? @selector(delegate) : sel_registerName(Events[i]);
        const char *encoding = i == 3 ? "@16@0:8" : "v24@0:8@16";
        Method method = class_getInstanceMethod(cls, selector);
        NSString *entry = [@"ARSession " stringByAppendingString:NSStringFromSelector(selector)];
        if (!method || method == class_getInstanceMethod(class_getSuperclass(cls), selector) ||
            method != class_getInstanceMethod(object_getClass(session), selector) ||
            strcmp(method_getTypeEncoding(method), encoding)) return [@"Unexpected method or ABI: " stringByAppendingString:entry];
        if (status) {
            BOOL found = NO;
            for (NSDictionary *hook in status[@"hooks"]) {
                if ([hook[@"entry"] isEqual:entry] && [hook[@"encoding"] isEqual:@(encoding)] &&
                    [hook[@"library"][@"image"] isEqual:@(provider).lastPathComponent] && [hook[@"library"][@"uuid"] isEqual:uuid]) found = YES;
            }
            if (!found) return [@"Missing original hook receipt: " stringByAppendingString:entry];
        } else {
            const char *owner = FunctionImage((const void *)method_getImplementation(method));
            if (!owner || strcmp(owner, provider)) return [@"Unexpected original IMP: " stringByAppendingString:entry];
        }
    }
    return nil;
}

static NSDictionary *SourceReceipts(NSDictionary *status) {
    NSArray *entries = status[@"modules"][@"arVisual"][@"entries"];
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < 3; i++) {
        NSString *callback = @(Callbacks[i]);
        NSString *entry = [NSString stringWithFormat:@"Native delegate callback source observed: %@ %@",
                           NSStringFromClass(SGAnchorReadoutDelegate.class), callback];
        result[callback] = @([entries containsObject:entry]);
    }
    return result;
}

static void WriteReceipt(NSString *state) {
    NSDictionary *receipt = @{@"pid": @(getpid()), @"state": state, @"phases": phases};
    [receipt writeToFile:[NSTemporaryDirectory() stringByAppendingPathComponent:@"ReverieAnchorDelegateReadout.plist"] atomically:YES];
}

static void RunPhase(NSString *phase) {
    if (running) return;
    BOOL baseline = [phase isEqual:@"baseline"], core = NO, sensors = NO;
    CopyStatus copy = FindStatus(&core, &sensors);
    NSDictionary *status = copy ? CFBridgingRelease(copy()) : nil;
    ARSession *session = [ARSession new];
    NSString *issue = nil;
    if (baseline && (core || sensors)) issue = @"Baseline requires an uninjected Check";
    else if (!baseline && (!sensors || !status)) issue = @"Reverie status or sensors module unavailable";
    else issue = CheckMethods(session, status);
    if (issue) { phases[phase] = @{@"error": issue}; WriteReceipt(phase); return; }

    ARAnchor *a = [[ARAnchor alloc] initWithName:@"A" transform:matrix_identity_float4x4];
    ARAnchor *b = [[ARAnchor alloc] initWithName:@"B" transform:matrix_identity_float4x4];
    NSArray *pair = @[a, b];
    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_autorelease_frequency(DISPATCH_QUEUE_SERIAL, DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM);
    dispatch_queue_t queue = dispatch_queue_create("dev.torrekie.reverie.fixture.anchor-delegate", attr);
    dispatch_queue_set_specific(queue, &queueKey, &queueKey, NULL);
    __block SGAnchorReadoutDelegate *target = [SGAnchorReadoutDelegate new];
    target.expectedSession = session;
    target.markers = pair;
    target.events = [NSMutableArray array];
    session.delegateQueue = queue;
    session.delegate = target;
    NSMutableDictionary *result = [@{@"delegateAtStart": @(session.delegate == target),
        @"cameraMode": baseline ? @"uninjected" : (status[@"effectiveModes"][@"camera"] ?: @"unknown")} mutableCopy];
    if (status) result[@"sourceBefore"] = SourceReceipts(status);
    running = YES;
    WriteReceipt(@"Running");
    for (NSUInteger i = 0; i < 3; i++) {
        SEL selector = sel_registerName(Events[i]);
        ((void (*)(id, SEL, NSArray *))objc_msgSend)(session, selector, pair);
        ((void (*)(id, SEL, NSArray *))objc_msgSend)(session, selector, @[]);
    }
    // Bound observation even on a system which does not enqueue a callback for an empty input.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), queue, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            NSArray *events;
            @synchronized (target.events) { events = [target.events copy]; }
            result[@"events"] = events;
            NSCountedSet *counts = [[NSCountedSet alloc] initWithArray:[events valueForKey:@"selector"]];
            NSMutableDictionary *totals = [NSMutableDictionary dictionary];
            for (NSUInteger i = 0; i < 3; i++) totals[@(Callbacks[i])] = @([counts countForObject:@(Callbacks[i])]);
            result[@"callbackCounts"] = totals;
            if (copy) result[@"sourceAfter"] = SourceReceipts(CFBridgingRelease(copy()));
            __weak SGAnchorReadoutDelegate *retired = target;
            __weak SGAnchorReadoutDelegate *weakCurrent = nil;
            @autoreleasepool {
                result[@"delegateAfterDelivery"] = @(session.delegate == target);
                SGAnchorReadoutDelegate *replacement = [SGAnchorReadoutDelegate new];
                weakCurrent = replacement;
                session.delegate = replacement;
                result[@"delegateReplaced"] = @(session.delegate == replacement);
                target = nil;
            }
            result[@"oldDelegateReleased"] = @(retired == nil);
            result[@"currentDelegateReleased"] = @(weakCurrent == nil);
            result[@"delegateCleared"] = @(session.delegate == nil);
            phases[phase] = result;
            running = NO;
            WriteReceipt(phase);
        });
    });
}

__attribute__((constructor)) static void InstallAnchorReadout(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSBundle *app = NSBundle.mainBundle;
        if (getuid() != 501 || geteuid() != 501 || ![app.executablePath.lastPathComponent isEqual:@"ReverieCheck"] ||
            ![@[@"dev.torrekie.reverie.check", @"dev.torrekie.reverie.check.development"] containsObject:app.bundleIdentifier]) return;
        phases = [NSMutableDictionary dictionary];
        for (NSString *phase in @[@"baseline", @"candidate"]) {
            int token;
            NSString *name = [@"dev.torrekie.reverie.fixture.anchor-delegate." stringByAppendingString:phase];
            if (notify_register_dispatch(name.UTF8String, &token, dispatch_get_main_queue(), ^(int unused) {
                @autoreleasepool {
                    @try { RunPhase(phase); }
                    @catch (NSException *exception) {
                        phases[phase] = @{@"error": exception.reason ?: exception.name};
                        running = NO;
                        WriteReceipt(phase);
                    }
                }
            }) != NOTIFY_STATUS_OK) { WriteReceipt([@"Registration failed: " stringByAppendingString:phase]); return; }
        }
        WriteReceipt(@"Ready");
    });
}
