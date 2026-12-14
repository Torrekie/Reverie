#import "SGRuntime.h"
#import "SGFrameworkHooks.h"
#import <objc/runtime.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

// Values from NEVPNConnection.h.
static const NSInteger SGVPNDisconnected = 1;
static const NSInteger SGVPNConnected = 3;

static NSInteger (*SGVPNOriginalStatus)(id, SEL);
static NSDate *(*SGVPNOriginalConnectedDate)(id, SEL);
static atomic_bool SGVPNReady;
static NSObject *SGVPNPolicyLock;
static NSDate *SGVPNVirtualConnectedDate;

static BOOL SGVPNMethodMatches(Class cls, SEL selector, const char *encoding) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || strcmp(method_getTypeEncoding(method), encoding)) return NO;
    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info info = {0};
    return dladdr(address, &info) && info.dli_fname && !strcmp(info.dli_fname, SGVPNImage);
}

static NSDate *SGVPNPolicyDate(SGMode *mode) {
    @synchronized (SGVPNPolicyLock) {
        NSDictionary *rule = SGRule(@"vpn");
        SGMode current = SGModeForRule(rule);
        if (current == SGModeSpoof && [rule[@"connected"] boolValue]) {
            if (!SGVPNVirtualConnectedDate) SGVPNVirtualConnectedDate = [NSDate date];
        } else {
            SGVPNVirtualConnectedDate = nil;
        }
        if (mode) *mode = current;
        return SGVPNVirtualConnectedDate;
    }
}

static NSInteger SGVPNStatus(id self, SEL selector) {
    if (!atomic_load_explicit(&SGVPNReady, memory_order_acquire))
        return SGVPNOriginalStatus(self, selector);
    SGMode mode;
    NSDate *date = SGVPNPolicyDate(&mode);
    if (mode == SGModeNative) return SGVPNOriginalStatus(self, selector);
    return date ? SGVPNConnected : SGVPNDisconnected;
}

static NSDate *SGVPNConnectedDate(id self, SEL selector) {
    if (!atomic_load_explicit(&SGVPNReady, memory_order_acquire))
        return SGVPNOriginalConnectedDate(self, selector);
    SGMode mode;
    NSDate *date = SGVPNPolicyDate(&mode);
    return mode == SGModeNative ? SGVPNOriginalConnectedDate(self, selector) : date;
}

void SGInstallVPNHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class connection = objc_lookUpClass("NEVPNConnection");
        SEL status = sel_registerName("status");
        SEL date = sel_registerName("connectedDate");
        const char *classImage = connection ? class_getImageName(connection) : NULL;
        if (classImage && !strcmp(classImage, SGVPNImage) &&
            SGVPNMethodMatches(connection, status, "q16@0:8") &&
            SGVPNMethodMatches(connection, date, "@16@0:8") &&
            SGInstallInstanceHook(connection, status, (IMP)SGVPNStatus, (IMP *)&SGVPNOriginalStatus) &&
            SGInstallInstanceHook(connection, date, (IMP)SGVPNConnectedDate, (IMP *)&SGVPNOriginalConnectedDate)) {
            SGVPNPolicyLock = [NSObject new];
            // Record changes even while no getter is being used.
            [NSNotificationCenter.defaultCenter addObserverForName:@"SGConfigurationDidChange" object:nil queue:nil
                                                        usingBlock:^(__unused NSNotification *notification) {
                SGVPNPolicyDate(NULL);
            }];
            SGVPNPolicyDate(NULL);
            atomic_store_explicit(&SGVPNReady, true, memory_order_release);
            SGRegisterModule(@"vpn", @"partial", @[@"NEVPNConnection status", @"NEVPNConnection connectedDate"]);
        } else {
            SGRegisterModule(@"vpn", @"unavailable", @[]);
        }
    });
}
