#import "SGRuntime.h"
#import "../Shared/SGNetworkReadingImage.h"
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#include <string.h>

@class NEHotspotNetwork;
typedef void (^SGWiFiFetchCompletion)(NEHotspotNetwork * _Nullable network);
typedef void (*SGWiFiFetchImplementation)(id, SEL, SGWiFiFetchCompletion);
typedef struct __CNNetwork *SGWiFiNetworkRef;
typedef id (*SGWiFiNetworkInitializer)(id __attribute__((ns_consumed)), SEL, SGWiFiNetworkRef)
    __attribute__((ns_returns_retained));
typedef id (*SGWiFiNetworkSecurityInitializer)(id __attribute__((ns_consumed)), SEL, SGWiFiNetworkRef, id)
    __attribute__((ns_returns_retained));

static CFDictionaryRef (*SGWiFiCurrentOriginal)(CFStringRef interfaceName);
static SGCaptiveNetworkAPI SGWiFiCaptive;
static _Atomic(SGWiFiFetchImplementation) SGWiFiFetchPredecessor;
static void *SGWiFiNetworkExtensionHandle;
static Class SGWiFiNetworkClass;
static ptrdiff_t SGWiFiNetworkOffset;
static char SGWiFiNetworkRuleKey, SGWiFiNativeLifetimeKey;
static void (*SGWiFiNetworkDeallocOriginal)(__unsafe_unretained id, SEL);
static SGWiFiNetworkRef (*SGWiFiNetworkGetOriginal)(__unsafe_unretained id, SEL);
static void (*SGWiFiNetworkSetOriginal)(__unsafe_unretained id, SEL, SGWiFiNetworkRef);
static void (*SGWiFiNetworkSetSecurityTypeOriginal)(__unsafe_unretained id, SEL, NSInteger);
static SGWiFiNetworkInitializer SGWiFiNetworkInitOriginal;
static SGWiFiNetworkSecurityInitializer SGWiFiNetworkInitSecurityOriginal;

static id SGWiFiNetworkString(id self, SEL selector) {
    NSDictionary *rule = objc_getAssociatedObject(self, &SGWiFiNetworkRuleKey);
    return rule[!strcmp(sel_getName(selector), "SSID") ? @"ssid" : @"bssid"];
}

static double SGWiFiNetworkSignal(id self, SEL selector) { return 0; }
static BOOL SGWiFiNetworkFlag(id self, SEL selector) { return NO; }
static NSInteger SGWiFiNetworkSecurity(id self, SEL selector) { return 4; }
static NSString *SGWiFiNetworkInterfaceName(id self, SEL selector) { return nil; }
static void SGWiFiNetworkSetConfidence(id self, SEL selector, NSInteger confidence) {}
static void SGWiFiNetworkSetPassword(id self, SEL selector, NSString *password) {}

static id SGWiFiNetworkDescription(id self, SEL selector) {
    NSDictionary *rule = objc_getAssociatedObject(self, &SGWiFiNetworkRuleKey);
    return [NSString stringWithFormat:@"<%@: SSID=%@; BSSID=%@>", NSStringFromClass(object_getClass(self)), rule[@"ssid"], rule[@"bssid"]];
}

static BOOL SGWiFiNetworkUsesNativeLifetime(__unsafe_unretained id network) {
    if (objc_getAssociatedObject(network, &SGWiFiNativeLifetimeKey)) return YES;
    // A caller can also reach the validated backing field through inherited access.
    const unsigned char *bytes = (__bridge const void *)network;
    SGWiFiNetworkRef backing;
    memcpy(&backing, bytes + SGWiFiNetworkOffset, sizeof(backing));
    return backing != NULL;
}

static void SGWiFiMarkNativeLifetime(__unsafe_unretained id network) {
    if (!objc_getAssociatedObject(network, &SGWiFiNativeLifetimeKey))
        objc_setAssociatedObject(network, &SGWiFiNativeLifetimeKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void SGWiFiNetworkDealloc(__unsafe_unretained id network, SEL selector) {
    if (SGWiFiNetworkUsesNativeLifetime(network)) {
        SGWiFiNetworkDeallocOriginal(network, selector);
        return;
    }
    // The fixed object has only associated state. NSObject also clears weak references.
    struct objc_super context = { network, NSObject.class };
    ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&context, selector);
}

static SGWiFiNetworkRef SGWiFiNetworkGet(__unsafe_unretained id network, SEL selector) {
    return SGWiFiNetworkUsesNativeLifetime(network) ? SGWiFiNetworkGetOriginal(network, selector) : NULL;
}

static void SGWiFiNetworkSet(__unsafe_unretained id network, SEL selector, SGWiFiNetworkRef backing) {
    // Native initialization and mutation can require teardown even after clearing the pointer.
    SGWiFiMarkNativeLifetime(network);
    SGWiFiNetworkSetOriginal(network, selector, backing);
}

static __attribute__((ns_returns_retained)) id SGWiFiNetworkInit(id __attribute__((ns_consumed)) network,
                                                                 SEL selector, SGWiFiNetworkRef backing) {
    SGWiFiMarkNativeLifetime(network);
    id result = SGWiFiNetworkInitOriginal(network, selector, backing);
    if (object_getClass(result) == SGWiFiNetworkClass) SGWiFiMarkNativeLifetime(result);
    return result;
}

static __attribute__((ns_returns_retained)) id SGWiFiNetworkInitSecurity(id __attribute__((ns_consumed)) network,
    SEL selector, SGWiFiNetworkRef backing, id security) {
    SGWiFiMarkNativeLifetime(network);
    id result = SGWiFiNetworkInitSecurityOriginal(network, selector, backing, security);
    if (object_getClass(result) == SGWiFiNetworkClass) SGWiFiMarkNativeLifetime(result);
    return result;
}

static void SGWiFiNetworkSetSecurityType(__unsafe_unretained id network, SEL selector, NSInteger securityType) {
    if (SGWiFiNetworkUsesNativeLifetime(network))
        SGWiFiNetworkSetSecurityTypeOriginal(network, selector, securityType);
}

static BOOL SGWiFiPrepareNetworkClass(Class network) {
    SGHotspotNetworkMethods resolved;
    if (SGResolveHotspotNetworkMethods(network, &resolved) != SGCapabilityPresent) return NO;

    const IMP overrides[SGHotspotMethodCount] = {
        [SGHotspotSSID] = (IMP)SGWiFiNetworkString,
        [SGHotspotBSSID] = (IMP)SGWiFiNetworkString,
        [SGHotspotSignalStrength] = (IMP)SGWiFiNetworkSignal,
        [SGHotspotSecure] = (IMP)SGWiFiNetworkFlag,
        [SGHotspotDidAutoJoin] = (IMP)SGWiFiNetworkFlag,
        [SGHotspotDidJustJoin] = (IMP)SGWiFiNetworkFlag,
        [SGHotspotChosenHelper] = (IMP)SGWiFiNetworkFlag,
        [SGHotspotDescription] = (IMP)SGWiFiNetworkDescription,
        [SGHotspotSecurityType] = (IMP)SGWiFiNetworkSecurity,
        [SGHotspotInterfaceName] = (IMP)SGWiFiNetworkInterfaceName,
        [SGHotspotSetConfidence] = (IMP)SGWiFiNetworkSetConfidence,
        [SGHotspotSetPassword] = (IMP)SGWiFiNetworkSetPassword,
        [SGHotspotDealloc] = (IMP)SGWiFiNetworkDealloc,
        [SGHotspotGetNetwork] = (IMP)SGWiFiNetworkGet,
        [SGHotspotSetNetwork] = (IMP)SGWiFiNetworkSet,
        [SGHotspotInitNetwork] = (IMP)SGWiFiNetworkInit,
        [SGHotspotInitNetworkSecurity] = (IMP)SGWiFiNetworkInitSecurity,
        [SGHotspotSetSecurityType] = (IMP)SGWiFiNetworkSetSecurityType,
    };
    Class subclass = objc_allocateClassPair(network, "SGReverieHotspotNetwork", 0);
    if (!subclass) return NO;
    for (NSUInteger i = 0; i < SGHotspotMethodCount; i++) {
        Method method = resolved.methods[i];
        if (method && !class_addMethod(subclass, method_getName(method), overrides[i], method_getTypeEncoding(method))) {
            objc_disposeClassPair(subclass);
            return NO;
        }
    }
    SGWiFiNetworkOffset = resolved.networkOffset;
    SGWiFiNetworkDeallocOriginal = (void (*)(__unsafe_unretained id, SEL))
        method_getImplementation(resolved.methods[SGHotspotDealloc]);
    SGWiFiNetworkGetOriginal = (SGWiFiNetworkRef (*)(__unsafe_unretained id, SEL))
        method_getImplementation(resolved.methods[SGHotspotGetNetwork]);
    SGWiFiNetworkSetOriginal = (void (*)(__unsafe_unretained id, SEL, SGWiFiNetworkRef))
        method_getImplementation(resolved.methods[SGHotspotSetNetwork]);
    SGWiFiNetworkInitOriginal = (SGWiFiNetworkInitializer)method_getImplementation(resolved.methods[SGHotspotInitNetwork]);
    if (resolved.methods[SGHotspotInitNetworkSecurity])
        SGWiFiNetworkInitSecurityOriginal = (SGWiFiNetworkSecurityInitializer)
            method_getImplementation(resolved.methods[SGHotspotInitNetworkSecurity]);
    if (resolved.methods[SGHotspotSetSecurityType])
        SGWiFiNetworkSetSecurityTypeOriginal = (void (*)(__unsafe_unretained id, SEL, NSInteger))
            method_getImplementation(resolved.methods[SGHotspotSetSecurityType]);
    objc_registerClassPair(subclass);
    SGWiFiNetworkClass = subclass;
    return YES;
}

static NEHotspotNetwork *SGWiFiFixedNetwork(NSDictionary *rule) {
    if (!SGWiFiNetworkClass) return nil;
    id network = [[SGWiFiNetworkClass alloc] init];
    NSDictionary *snapshot = @{@"mode": @"spoof", @"ssid": [rule[@"ssid"] copy], @"bssid": [rule[@"bssid"] copy]};
    objc_setAssociatedObject(network, &SGWiFiNetworkRuleKey, snapshot, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return network;
}

static void SGWiFiDeliverNetwork(SGWiFiFetchCompletion completion, NEHotspotNetwork *nativeNetwork) {
    NSDictionary *rule = SGRule(@"wifi");
    SGMode mode = SGModeForRule(rule);
    NEHotspotNetwork *network = nil;
    if (mode == SGModeSpoof) network = SGWiFiFixedNetwork(rule);
    else if (mode == SGModeNative) network = nativeNetwork;
    completion(network);
}

static void SGWiFiFetch(id self, SEL selector, SGWiFiFetchCompletion completion) {
    if (SGCurrentMode(@"wifi") == SGModeNative) {
        SGWiFiFetchImplementation original = atomic_load_explicit(&SGWiFiFetchPredecessor, memory_order_acquire);
        original(self, selector, ^(NEHotspotNetwork *network) {
            // The native completion already runs on the main queue.
            SGWiFiDeliverNetwork(completion, network);
        });
    } else {
        // This request has no native result even if the rule changes before delivery.
        dispatch_async(dispatch_get_main_queue(), ^{
            SGWiFiDeliverNetwork(completion, nil);
        });
    }
}

static CFDictionaryRef SGWiFiCurrent(CFStringRef interfaceName) {
    @autoreleasepool {
        NSDictionary *rule = SGRule(@"wifi");
        SGMode mode = SGModeForRule(rule);
        CFDictionaryRef nativeNetwork = NULL;
        if (mode == SGModeNative) {
            nativeNetwork = SGWiFiCurrentOriginal(interfaceName);
            rule = SGRule(@"wifi");
            mode = SGModeForRule(rule);
        }

        // Interface enumeration has no SSID/BSSID data or authorization request. Keep the
        // per-interface contract without assuming a device-specific name such as en0.
        BOOL supported = NO;
        if (mode == SGModeSpoof && interfaceName && SGWiFiCaptive.copySupportedInterfaces) {
            CFArrayRef interfaces = SGWiFiCaptive.copySupportedInterfaces();
            if (interfaces) {
                supported = CFArrayContainsValue(interfaces, CFRangeMake(0, CFArrayGetCount(interfaces)), interfaceName);
                CFRelease(interfaces);
            }
            rule = SGRule(@"wifi");
            mode = SGModeForRule(rule);
        }

        // Keep any original +1 result across enumeration in case the rule returns to
        // native. A request that started protected has no original result to deliver.
        if (mode == SGModeNative) return nativeNetwork;
        if (nativeNetwork) CFRelease(nativeNetwork);
        // NULL withholds details without changing the native authorization state.
        if (mode != SGModeSpoof || !supported) return NULL;

        // SGRule contains a validated, merged profile. SSIDData is the exact UTF-8 byte
        // sequence of the configured name, without a terminating NUL or lossy conversion.
        NSString *ssid = rule[@"ssid"];
        NSData *ssidData = [ssid dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
        NSDictionary *network = @{(__bridge NSString *)SGWiFiCaptive.ssidKey: ssid,
                                  (__bridge NSString *)SGWiFiCaptive.ssidDataKey: ssidData,
                                  (__bridge NSString *)SGWiFiCaptive.bssidKey: rule[@"bssid"]};
        // CNCopyCurrentNetworkInfo follows the CF Create Rule even under ARC.
        return (__bridge_retained CFDictionaryRef)network;
    }
}

void SGInstallWiFiHooks(SGResolvedFunctionHook installResolvedHook) {
    const char *symbol = "CNCopyCurrentNetworkInfo";
    SGCaptiveNetworkCapabilities captive = SGResolveCaptiveNetwork(RTLD_DEFAULT, &SGWiFiCaptive);
    BOOL currentInstalled = NO;
    if (captive.currentInfo == SGCapabilityPresent) {
        currentInstalled = installResolvedHook ?
            installResolvedHook(symbol, SGWiFiCaptive.copyCurrentNetworkInfo, (void *)SGWiFiCurrent, (void **)&SGWiFiCurrentOriginal) :
            SGInstallFunctionHook(symbol, (void *)SGWiFiCurrent, (void **)&SGWiFiCurrentOriginal);
    }
    NSString *currentStatus = @"unavailable";
    if (currentInstalled) currentStatus = captive.fixedInfo == SGCapabilityPresent ? @"partial" : @"fixedDataUnavailable";
    SGRegisterModule(@"wifi", currentStatus, currentInstalled ? @[@"CNCopyCurrentNetworkInfo"] : @[]);

    Class network = NSClassFromString(@"NEHotspotNetwork");
    if (!network) {
        // This public framework can reside only in the dyld cache. Keep its handle
        // for the process lifetime; a filesystem existence check would reject it.
        SGWiFiNetworkExtensionHandle = dlopen(SGNetworkExtensionPath, RTLD_NOW | RTLD_LOCAL);
        network = NSClassFromString(@"NEHotspotNetwork");
    }
    SEL fetch = NSSelectorFromString(@"fetchCurrentWithCompletionHandler:");
    IMP fetchImplementation;
    BOOL fetchMatches = SGNetworkHotspotFetchCapability(network, &fetchImplementation) == SGCapabilityPresent;
    BOOL fixedDataReady = fetchMatches && SGWiFiPrepareNetworkClass(network);
    // Withholding a nullable result needs only the public fetch ABI. An unknown
    // object lifetime must not turn a protected fetch into a native fetch.
    BOOL fetchInstalled = NO;
    if (fetchMatches) {
        // The replacement can run before the hook backend returns its predecessor.
        atomic_store_explicit(&SGWiFiFetchPredecessor, (SGWiFiFetchImplementation)fetchImplementation, memory_order_release);
        IMP predecessor = NULL;
        fetchInstalled = SGInstallClassHook(network, fetch, (IMP)SGWiFiFetch, &predecessor);
        if (fetchInstalled)
            atomic_store_explicit(&SGWiFiFetchPredecessor, (SGWiFiFetchImplementation)predecessor, memory_order_release);
    }
    SGRegisterModule(@"wifiFetch", fetchInstalled ? (fixedDataReady ? @"partial" : @"fixedDataUnavailable") : @"notImplemented",
                     fetchInstalled ? @[@"NEHotspotNetwork fetchCurrentWithCompletionHandler:",
                                        fixedDataReady ? @"Fixed SSID/BSSID; optional securityType unknown; other public readings zero" : @"Protected fetch returns nil; fixed object unavailable",
                                        @"Fixed object requires a compatible NetworkExtension class"] : @[]);
}
