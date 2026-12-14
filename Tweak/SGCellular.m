#import "SGRuntime.h"
#import <dlfcn.h>
#import <objc/runtime.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static void *SGCellularFramework;
static Class SGCellularNetworkClass;
static char SGCellularDelegateKey;
static NSString *SGCellularServiceNotification;
static NSString *SGCellularLegacyNotification;
static _Thread_local void *SGCellularInitializingReceiver;
static const void *SGCellularProviderImage;

static IMP SGCellularOriginalInit;
static IMP SGCellularOriginalProvider;
static IMP SGCellularOriginalProviders;
static IMP SGCellularOriginalRadio;
static IMP SGCellularOriginalRadios;
static IMP SGCellularOriginalDataService;
static IMP SGCellularOriginalLegacyNotifier;
static IMP SGCellularOriginalServiceNotifier;
static IMP SGCellularOriginalServiceNotifierAlias;
static IMP SGCellularOriginalSetDelegate;
static IMP SGCellularOriginalDelegate;
static IMP SGCellularOriginalCarrierName;
static IMP SGCellularOriginalCountryCode;
static IMP SGCellularOriginalNetworkCode;
static IMP SGCellularOriginalISOCountry;
static IMP SGCellularOriginalAllowsVOIP;
static IMP SGCellularOriginalDescription;
static IMP SGCellularOriginalPost;
static IMP SGCellularOriginalPostName;
static IMP SGCellularOriginalPostNameInfo;

@protocol SGCellularReceiver <NSObject>
@optional
- (void)dataServiceIdentifierDidChange:(NSString *)identifier;
@end

@interface SGCellularDelegateProxy : NSObject <SGCellularReceiver>
@property(nonatomic, weak) id<SGCellularReceiver> target;
@end

@implementation SGCellularDelegateProxy
- (BOOL)respondsToSelector:(SEL)selector {
    if (selector == @selector(dataServiceIdentifierDidChange:)) return [self.target respondsToSelector:selector];
    return [super respondsToSelector:selector] || [self.target respondsToSelector:selector];
}
- (id)forwardingTargetForSelector:(SEL)selector {
    id target = self.target;
    return [target respondsToSelector:selector] ? target : [super forwardingTargetForSelector:selector];
}
- (BOOL)conformsToProtocol:(Protocol *)protocol {
    return [super conformsToProtocol:protocol] || [self.target conformsToProtocol:protocol];
}
- (void)dataServiceIdentifierDidChange:(NSString *)identifier {
    id<SGCellularReceiver> target = self.target;
    if (SGCurrentMode(@"cellular") == SGModeNative && [target respondsToSelector:_cmd])
        [target dataServiceIdentifierDidChange:identifier];
}
@end

static BOOL SGCellularMethodMatches(Class cls, SEL selector, const char *result,
                                    NSUInteger count, const char *const *arguments) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (strcmp(signature.methodReturnType, result) || signature.numberOfArguments != count) return NO;
    for (NSUInteger i = 0; i < count; i++)
        if (strcmp([signature getArgumentTypeAtIndex:i], arguments[i])) return NO;
    return YES;
}

static id SGCellularRead(id object, SEL selector, IMP original) {
    if (SGCurrentMode(@"cellular") != SGModeNative) return nil;
    id value = ((id (*)(id, SEL))original)(object, selector);
    return SGCurrentMode(@"cellular") == SGModeNative ? value : nil;
}

static const void *SGCellularImageBase(const void *address) {
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    return dladdr(address, &image) ? image.dli_fbase : NULL;
}

typedef id (*SGCellularInitFunction)(id __attribute__((ns_consumed)), SEL) __attribute__((ns_returns_retained));
static id SGCellularInit(id self __attribute__((ns_consumed)), SEL selector) __attribute__((ns_returns_retained));
static id SGCellularInit(id self __attribute__((ns_consumed)), SEL selector) {
    // The inspected initializer checks its provider dictionary through the public
    // getter. Masking that internal read would make initialization fail outright.
    void *previous = SGCellularInitializingReceiver;
    SGCellularInitializingReceiver = (__bridge void *)self;
    @try { return ((SGCellularInitFunction)SGCellularOriginalInit)(self, selector); }
    @finally { SGCellularInitializingReceiver = previous; }
}

static id SGCellularProvider(id self, SEL selector) { return SGCellularRead(self, selector, SGCellularOriginalProvider); }
static id SGCellularProviders(id self, SEL selector) {
    // An app override calling super is still an app call. Check the immediate
    // caller's loaded image as well as the receiver; thread-local nesting alone
    // must not expose the dictionary to that override or another object's read.
    if (object_getClass(self) == SGCellularNetworkClass &&
        SGCellularInitializingReceiver == (__bridge void *)self && SGCellularProviderImage &&
        SGCellularImageBase(__builtin_return_address(0)) == SGCellularProviderImage)
        return ((id (*)(id, SEL))SGCellularOriginalProviders)(self, selector);
    return SGCellularRead(self, selector, SGCellularOriginalProviders);
}
static id SGCellularRadio(id self, SEL selector) { return SGCellularRead(self, selector, SGCellularOriginalRadio); }
static id SGCellularRadios(id self, SEL selector) { return SGCellularRead(self, selector, SGCellularOriginalRadios); }
static id SGCellularDataService(id self, SEL selector) { return SGCellularRead(self, selector, SGCellularOriginalDataService); }
static id SGCellularCarrierName(id self, SEL selector) { return SGCellularRead(self, selector, SGCellularOriginalCarrierName); }
static id SGCellularCountryCode(id self, SEL selector) { return SGCellularRead(self, selector, SGCellularOriginalCountryCode); }
static id SGCellularNetworkCode(id self, SEL selector) { return SGCellularRead(self, selector, SGCellularOriginalNetworkCode); }
static id SGCellularISOCountry(id self, SEL selector) { return SGCellularRead(self, selector, SGCellularOriginalISOCountry); }

static BOOL SGCellularAllowsVOIP(id self, SEL selector) {
    // The inspected CTCarrier initializer leaves strings nil and this flag YES.
    // YES is our fixed empty-details profile, not a claim about missing hardware.
    if (SGCurrentMode(@"cellular") != SGModeNative) return YES;
    BOOL value = ((BOOL (*)(id, SEL))SGCellularOriginalAllowsVOIP)(self, selector);
    return SGCurrentMode(@"cellular") == SGModeNative ? value : YES;
}

static id SGCellularCarrierDescription(id self, SEL selector) {
    if (SGCurrentMode(@"cellular") == SGModeNative) {
        id value = ((id (*)(id, SEL))SGCellularOriginalDescription)(self, selector);
        if (SGCurrentMode(@"cellular") == SGModeNative) return value;
    }
    return [NSString stringWithFormat:@"<%@>", NSStringFromClass(object_getClass(self))];
}

static void SGCellularSetNotifier(id self, SEL selector, void (^handler)(id), IMP original) {
    void (^copied)(id) = [handler copy];
    void (^guarded)(id) = nil;
    if (copied) guarded = ^(id value) {
        // The framework retains its own copied block. No manager capture changes
        // its lifetime; queued updates also recheck the current policy here.
        if (SGCurrentMode(@"cellular") == SGModeNative) copied(value);
    };
    ((void (*)(id, SEL, id))original)(self, selector, guarded);
}

static void SGCellularLegacyNotifier(id self, SEL selector, void (^handler)(id)) {
    SGCellularSetNotifier(self, selector, handler, SGCellularOriginalLegacyNotifier);
}

static void SGCellularServiceNotifier(id self, SEL selector, void (^handler)(id)) {
    SGCellularSetNotifier(self, selector, handler, SGCellularOriginalServiceNotifier);
}

static void SGCellularServiceNotifierAlias(id self, SEL selector, void (^handler)(id)) {
    SGCellularSetNotifier(self, selector, handler, SGCellularOriginalServiceNotifierAlias);
}

static void SGCellularSetDelegate(id self, SEL selector, id delegate) {
    // Reading a delegate back and assigning it again must not make a new weak
    // link to an old proxy that this assignment is about to release.
    id target = [delegate isKindOfClass:SGCellularDelegateProxy.class] ? [(SGCellularDelegateProxy *)delegate target] : delegate;
    SGCellularDelegateProxy *proxy = nil;
    if (target) { proxy = [SGCellularDelegateProxy new]; proxy.target = target; }
    @synchronized (self) {
        // Keep the previous proxy alive until the native weak property has been
        // replaced; serialize the property and its associated ownership together.
        ((void (*)(id, SEL, id))SGCellularOriginalSetDelegate)(self, selector, proxy);
        objc_setAssociatedObject(self, &SGCellularDelegateKey, proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static id SGCellularDelegate(id self, SEL selector) {
    id delegate = ((id (*)(id, SEL))SGCellularOriginalDelegate)(self, selector);
    // Keep the public getter transparent: the framework stores our proxy, but
    // the application must observe its own weak target and not the proxy class.
    if ([delegate isKindOfClass:SGCellularDelegateProxy.class]) return [(SGCellularDelegateProxy *)delegate target];
    return delegate;
}

static BOOL SGCellularWithholdNotification(NSString *name) {
    return ((SGCellularServiceNotification && [name isEqual:SGCellularServiceNotification]) ||
            (SGCellularLegacyNotification && [name isEqual:SGCellularLegacyNotification])) &&
        SGCurrentMode(@"cellular") != SGModeNative;
}

static void SGCellularPost(id self, SEL selector, NSNotification *notification) {
    if (!SGCellularWithholdNotification(notification.name))
        ((void (*)(id, SEL, id))SGCellularOriginalPost)(self, selector, notification);
}

static void SGCellularPostName(id self, SEL selector, NSString *name, id object) {
    if (!SGCellularWithholdNotification(name))
        ((void (*)(id, SEL, id, id))SGCellularOriginalPostName)(self, selector, name, object);
}

static void SGCellularPostNameInfo(id self, SEL selector, NSString *name, id object, NSDictionary *info) {
    if (!SGCellularWithholdNotification(name))
        ((void (*)(id, SEL, id, id, id))SGCellularOriginalPostNameInfo)(self, selector, name, object, info);
}

static NSString *SGCellularNotificationName(const char *symbol) {
    NSString *__unsafe_unretained const *address = (NSString *__unsafe_unretained const *)dlsym(RTLD_DEFAULT, symbol);
    return address ? *address : nil;
}

void SGInstallCellularHooks(void) {
    Class network = NSClassFromString(@"CTTelephonyNetworkInfo");
    if (!network) {
        SGCellularFramework = dlopen("/System/Library/Frameworks/CoreTelephony.framework/CoreTelephony", RTLD_NOW | RTLD_LOCAL);
        network = NSClassFromString(@"CTTelephonyNetworkInfo");
    }
    SGCellularNetworkClass = network;
    const char *getterArguments[] = {"@", ":"};
    const char *objectArguments[] = {"@", ":", "@"};
    const char *blockArguments[] = {"@", ":", "@?"};
    NSMutableArray<NSString *> *entries = [NSMutableArray new];
    Method providers = class_getInstanceMethod(network, sel_registerName("serviceSubscriberCellularProviders"));
    if (providers) SGCellularProviderImage = SGCellularImageBase((const void *)method_getImplementation(providers));
    BOOL initializerReady = SGCellularMethodMatches(network, @selector(init), "@", 2, getterArguments) &&
        SGInstallInstanceHook(network, @selector(init), (IMP)SGCellularInit, &SGCellularOriginalInit);
    if (initializerReady) [entries addObject:@"CTTelephonyNetworkInfo init (internal getter boundary)"];
    struct {
        Class cls;
        const char *name;
        const char *result;
        NSUInteger count;
        const char *const *arguments;
        IMP replacement;
        IMP *original;
    } methods[] = {
        {network, "subscriberCellularProvider", "@", 2, getterArguments, (IMP)SGCellularProvider, &SGCellularOriginalProvider},
        {network, "serviceSubscriberCellularProviders", "@", 2, getterArguments, (IMP)SGCellularProviders, &SGCellularOriginalProviders},
        {network, "currentRadioAccessTechnology", "@", 2, getterArguments, (IMP)SGCellularRadio, &SGCellularOriginalRadio},
        {network, "serviceCurrentRadioAccessTechnology", "@", 2, getterArguments, (IMP)SGCellularRadios, &SGCellularOriginalRadios},
        {network, "dataServiceIdentifier", "@", 2, getterArguments, (IMP)SGCellularDataService, &SGCellularOriginalDataService},
        {network, "setSubscriberCellularProviderDidUpdateNotifier:", "v", 3, blockArguments, (IMP)SGCellularLegacyNotifier, &SGCellularOriginalLegacyNotifier},
        {network, "setServiceSubscriberCellularProvidersDidUpdateNotifier:", "v", 3, blockArguments, (IMP)SGCellularServiceNotifier, &SGCellularOriginalServiceNotifier},
        // The inspected library also has this spelling for the same service block.
        {network, "setServiceSubscriberCellularProviderDidUpdateNotifier:", "v", 3, blockArguments, (IMP)SGCellularServiceNotifierAlias, &SGCellularOriginalServiceNotifierAlias},
        {network, "setDelegate:", "v", 3, objectArguments, (IMP)SGCellularSetDelegate, &SGCellularOriginalSetDelegate},
        {network, "delegate", "@", 2, getterArguments, (IMP)SGCellularDelegate, &SGCellularOriginalDelegate},
        {NSClassFromString(@"CTCarrier"), "carrierName", "@", 2, getterArguments, (IMP)SGCellularCarrierName, &SGCellularOriginalCarrierName},
        {NSClassFromString(@"CTCarrier"), "mobileCountryCode", "@", 2, getterArguments, (IMP)SGCellularCountryCode, &SGCellularOriginalCountryCode},
        {NSClassFromString(@"CTCarrier"), "mobileNetworkCode", "@", 2, getterArguments, (IMP)SGCellularNetworkCode, &SGCellularOriginalNetworkCode},
        {NSClassFromString(@"CTCarrier"), "isoCountryCode", "@", 2, getterArguments, (IMP)SGCellularISOCountry, &SGCellularOriginalISOCountry},
        {NSClassFromString(@"CTCarrier"), "allowsVOIP", @encode(BOOL), 2, getterArguments, (IMP)SGCellularAllowsVOIP, &SGCellularOriginalAllowsVOIP},
        {NSClassFromString(@"CTCarrier"), "description", "@", 2, getterArguments, (IMP)SGCellularCarrierDescription, &SGCellularOriginalDescription}
    };
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
        if (methods[i].cls == network && !initializerReady) continue;
        SEL selector = sel_registerName(methods[i].name);
        if (SGCellularMethodMatches(methods[i].cls, selector, methods[i].result, methods[i].count, methods[i].arguments) &&
            SGInstallInstanceHook(methods[i].cls, selector, methods[i].replacement, methods[i].original))
            [entries addObject:[NSString stringWithFormat:@"%s %s", class_getName(methods[i].cls), methods[i].name]];
    }

    SGCellularServiceNotification = SGCellularNotificationName("CTServiceRadioAccessTechnologyDidChangeNotification");
    SGCellularLegacyNotification = SGCellularNotificationName("CTRadioAccessTechnologyDidChangeNotification");
    NSMutableArray<NSString *> *notificationEntries = [NSMutableArray new];
    if (SGCellularServiceNotification || SGCellularLegacyNotification) {
        Class center = object_getClass(NSNotificationCenter.defaultCenter);
        const char *nameArguments[] = {"@", ":", "@", "@"};
        const char *infoArguments[] = {"@", ":", "@", "@", "@"};
        struct { const char *name; NSUInteger count; const char *const *arguments; IMP replacement; IMP *original; } posts[] = {
            {"postNotification:", 3, objectArguments, (IMP)SGCellularPost, &SGCellularOriginalPost},
            {"postNotificationName:object:", 4, nameArguments, (IMP)SGCellularPostName, &SGCellularOriginalPostName},
            {"postNotificationName:object:userInfo:", 5, infoArguments, (IMP)SGCellularPostNameInfo, &SGCellularOriginalPostNameInfo}
        };
        for (NSUInteger i = 0; i < sizeof(posts) / sizeof(posts[0]); i++) {
            SEL selector = sel_registerName(posts[i].name);
            if (SGCellularMethodMatches(center, selector, "v", posts[i].count, posts[i].arguments) &&
                SGInstallInstanceHook(center, selector, posts[i].replacement, posts[i].original))
                [notificationEntries addObject:[NSString stringWithFormat:@"%s %s", class_getName(center), posts[i].name]];
        }
    }
    SGRegisterModule(@"cellular", entries.count ? @"partial" : @"unavailable", entries);
    SGRegisterModule(@"cellularDelegate", SGCellularOriginalSetDelegate ? @"partial" : @"unavailable",
                     SGCellularOriginalSetDelegate ? @[@"dataServiceIdentifierDidChange: (weak-target proxy)"] : @[]);
    SGRegisterModule(@"cellularNotifications", notificationEntries.count ? @"partial" : @"unavailable", notificationEntries);
}
