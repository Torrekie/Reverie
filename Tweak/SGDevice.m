#import "SGRuntime.h"
#import "../Shared/SGDeviceReadingSupport.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach-o/loader.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static float (*SGBatteryLevelOriginal)(id, SEL);
static NSInteger (*SGBatteryStateOriginal)(id, SEL);
static CGFloat (*SGBrightnessOriginal)(id, SEL);
static void (*SGBrightnessPostOriginal)(id, SEL);
static BOOL (*SGProximityOriginal)(id, SEL);
static NSInteger (*SGOrientationOriginal)(id, SEL);
static NSInteger (*SGThermalStateOriginal)(id, SEL);
static BOOL (*SGLowPowerModeOriginal)(id, SEL);
static BOOL (*SGBatteryMonitoringOriginal)(id, SEL);
static void (*SGSetBatteryMonitoringOriginal)(id, SEL, BOOL);
static BOOL (*SGProximityMonitoringOriginal)(id, SEL);
static void (*SGSetProximityMonitoringOriginal)(id, SEL, BOOL);
static BOOL (*SGOrientationGeneratingOriginal)(id, SEL);
static void (*SGBeginOrientationOriginal)(id, SEL);
static void (*SGEndOrientationOriginal)(id, SEL);
static BOOL SGBatteryRequested;
static BOOL SGProximityRequested;
static NSUInteger SGOrientationRequests;
static NSUInteger SGOrientationRealRequests;
static BOOL SGThermalAccessed;
static NSObject *SGDeviceLock;
static UIDevice *SGDeviceNotificationSource;
static NSNotificationCenter *SGDeviceNotificationCenter;
static BOOL SGDevicePostAvailable;
static void (*SGDevicePostOriginal)(id, SEL, NSNotification *);
static void (*SGDevicePostNameOriginal)(id, SEL, NSString *, id);
static void (*SGDevicePostNameInfoOriginal)(id, SEL, NSString *, id, NSDictionary *);
static void (*SGProximityEventsOriginal)(id, SEL, BOOL);
static void (*SGLegacyProximityCallbackOriginal)(id, SEL, BOOL);
static __weak UIApplication *SGLegacyProximityApplication;
static BOOL SGLegacyProximityLaunched;
static NSUInteger SGLegacyProximityGeneration;

static void SGOrientationNotifyState(UIDevice *device, NSDictionary *rule);

typedef struct {
    const void *screen;
    BOOL pending;
} SGBrightnessNotice;

static _Thread_local SGBrightnessNotice *SGBrightnessPosting;

static const struct mach_header_64 *SGDeviceUIKitImageAtAddress(const void *address) {
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    if (!address || !dladdr(address, &image) || !image.dli_fname) return NULL;
    return !strcmp(image.dli_fname, "/System/Library/Frameworks/UIKit.framework/UIKit") ||
        !strcmp(image.dli_fname, "/System/Library/PrivateFrameworks/UIKitCore.framework/UIKitCore") ? image.dli_fbase : NULL;
}

static CGFloat SGBrightness(id self, SEL cmd) {
    if (self != UIScreen.mainScreen) return SGBrightnessOriginal(self, cmd);
    NSDictionary *rule = SGRule(@"brightness");
    if (SGModeForRule(rule) == SGModeNative) {
        CGFloat level = SGBrightnessOriginal(self, cmd);
        rule = SGRule(@"brightness");
        if (SGModeForRule(rule) == SGModeNative) return level;
    }
    // UIKit's own display work reads the native value.
    if (SGDeviceUIKitImageAtAddress(__builtin_return_address(0))) return SGBrightnessOriginal(self, cmd);
    return [rule[@"level"] doubleValue];
}

static void SGBrightnessPost(id screen, SEL cmd) {
    SGBrightnessNotice notice = {(__bridge const void *)screen, YES};
    SGBrightnessNotice *previous = SGBrightnessPosting;
    SGBrightnessPosting = &notice;
    @try { SGBrightnessPostOriginal(screen, cmd); }
    @finally { SGBrightnessPosting = previous; }
}

static float SGBatteryLevel(id self, SEL cmd) {
    NSDictionary *rule = SGRule(@"battery");
    if (SGModeForRule(rule) == SGModeNative) {
        float level = SGBatteryLevelOriginal(self, cmd);
        rule = SGRule(@"battery");
        if (SGModeForRule(rule) == SGModeNative) return level;
    }
    return SGModeForRule(rule) == SGModeSpoof ? [rule[@"level"] floatValue] : -1.0f;
}
static NSInteger SGBatteryState(id self, SEL cmd) {
    NSDictionary *rule = SGRule(@"battery");
    if (SGModeForRule(rule) == SGModeNative) {
        NSInteger state = SGBatteryStateOriginal(self, cmd);
        rule = SGRule(@"battery");
        if (SGModeForRule(rule) == SGModeNative) return state;
    }
    return SGModeForRule(rule) == SGModeSpoof ? [rule[@"state"] integerValue] : UIDeviceBatteryStateUnknown;
}
static BOOL SGProximity(id self, SEL cmd) {
    NSDictionary *rule = SGRule(@"proximity");
    if (SGModeForRule(rule) == SGModeNative) {
        BOOL near = SGProximityOriginal(self, cmd);
        rule = SGRule(@"proximity");
        if (SGModeForRule(rule) == SGModeNative) return near;
    }
    return SGModeForRule(rule) == SGModeSpoof && [rule[@"near"] boolValue];
}
static NSInteger SGOrientation(id self, SEL cmd) {
    NSDictionary *rule = SGRule(@"orientation");
    if (SGModeForRule(rule) == SGModeNative) {
        NSInteger value = SGOrientationOriginal(self, cmd);
        rule = SGRule(@"orientation");
        if (SGModeForRule(rule) == SGModeNative) return value;
    }
    return SGModeForRule(rule) == SGModeSpoof ? [rule[@"value"] integerValue] : UIDeviceOrientationUnknown;
}
static NSInteger SGThermalState(id self, SEL cmd) {
    @synchronized (SGDeviceLock) { SGThermalAccessed = YES; }
    NSDictionary *rule = SGRule(@"thermal");
    return SGModeForRule(rule) == SGModeSpoof ? [rule[@"state"] integerValue] : SGThermalStateOriginal(self, cmd);
}
static BOOL SGLowPowerMode(id self, SEL cmd) {
    NSDictionary *rule = SGRule(@"lowPower");
    return SGModeForRule(rule) == SGModeSpoof ? [rule[@"enabled"] boolValue] : SGLowPowerModeOriginal(self, cmd);
}
static BOOL SGBatteryMonitoring(id self, SEL cmd) {
    @synchronized (SGDeviceLock) {
        SGMode mode = SGCurrentMode(@"battery");
        if (mode == SGModeNative) {
            BOOL enabled = SGBatteryMonitoringOriginal(self, cmd);
            mode = SGCurrentMode(@"battery");
            if (mode == SGModeNative) return enabled;
        }
        return mode == SGModeSpoof && SGBatteryRequested;
    }
}
static void SGSetBatteryMonitoring(id self, SEL cmd, BOOL enabled) {
    @synchronized (SGDeviceLock) {
        SGBatteryRequested = enabled;
        SGSetBatteryMonitoringOriginal(self, cmd, SGCurrentMode(@"battery") == SGModeNative ? enabled : NO);
    }
}
static BOOL SGProximityMonitoring(id self, SEL cmd) {
    @synchronized (SGDeviceLock) {
        SGMode mode = SGCurrentMode(@"proximity");
        if (mode == SGModeNative) {
            BOOL enabled = SGProximityMonitoringOriginal(self, cmd);
            mode = SGCurrentMode(@"proximity");
            if (mode == SGModeNative) return enabled;
        }
        return mode == SGModeSpoof && SGProximityRequested;
    }
}
static void SGSetProximityMonitoring(id self, SEL cmd, BOOL enabled) {
    @synchronized (SGDeviceLock) {
        SGProximityRequested = enabled;
        SGSetProximityMonitoringOriginal(self, cmd, SGCurrentMode(@"proximity") == SGModeNative ? enabled : NO);
    }
}
static BOOL SGOrientationGenerating(id self, SEL cmd) {
    @synchronized (SGDeviceLock) {
        SGMode mode = SGCurrentMode(@"orientation");
        if (mode == SGModeNative) {
            BOOL generating = SGOrientationGeneratingOriginal(self, cmd);
            mode = SGCurrentMode(@"orientation");
            if (mode == SGModeNative) return generating;
        }
        return mode == SGModeSpoof && SGOrientationRequests > 0;
    }
}
static void SGBeginOrientation(id self, SEL cmd) {
    NSDictionary *rule;
    @synchronized (SGDeviceLock) {
        SGOrientationRequests++;
        rule = SGRule(@"orientation");
        if (SGModeForRule(rule) == SGModeNative) {
            SGOrientationRealRequests++;
            SGBeginOrientationOriginal(self, cmd);
        }
    }
    if (SGModeForRule(rule) == SGModeSpoof)
        dispatch_async(dispatch_get_main_queue(), ^{ SGOrientationNotifyState(self, rule); });
}
static void SGEndOrientation(id self, SEL cmd) {
    @synchronized (SGDeviceLock) {
        if (SGOrientationRequests) SGOrientationRequests--;
        if (SGCurrentMode(@"orientation") == SGModeNative) {
            if (SGOrientationRealRequests) SGOrientationRealRequests--;
            SGEndOrientationOriginal(self, cmd);
        }
    }
}

static BOOL SGProcessRuleChanged(NSDictionary *previous, NSDictionary *current, NSString *key) {
    SGMode before = SGModeForRule(previous), after = SGModeForRule(current);
    return before != after || (after == SGModeSpoof && ![previous[key] isEqual:current[key]]);
}

static BOOL SGDeviceWithholdNotification(id center, NSString *name, id source) {
    if (center != SGDeviceNotificationCenter) return NO;
    if (SGDeviceNotificationSource && source == SGDeviceNotificationSource) {
        if (SGBatteryLevelOriginal &&
            ([name isEqual:UIDeviceBatteryLevelDidChangeNotification] || [name isEqual:UIDeviceBatteryStateDidChangeNotification]))
            return SGCurrentMode(@"battery") != SGModeNative;
        if (SGProximityOriginal && [name isEqual:UIDeviceProximityStateDidChangeNotification])
            return SGCurrentMode(@"proximity") != SGModeNative;
        if (SGOrientationOriginal && [name isEqual:UIDeviceOrientationDidChangeNotification])
            return SGCurrentMode(@"orientation") != SGModeNative;
    }
    return (SGThermalStateOriginal && [name isEqual:NSProcessInfoThermalStateDidChangeNotification] && SGCurrentMode(@"thermal") != SGModeNative) ||
        (SGLowPowerModeOriginal && [name isEqual:NSProcessInfoPowerStateDidChangeNotification] && SGCurrentMode(@"lowPower") != SGModeNative);
}

static void SGDevicePost(id self, SEL selector, NSNotification *notification) {
    if (!SGDeviceWithholdNotification(self, notification.name, notification.object)) SGDevicePostOriginal(self, selector, notification);
}

static void SGDevicePostName(id self, SEL selector, NSString *name, id object) {
    SGBrightnessNotice *notice = SGBrightnessPosting;
    if (notice && notice->pending && self == SGDeviceNotificationCenter &&
        notice->screen == (__bridge const void *)object && [name isEqual:UIScreenBrightnessDidChangeNotification]) {
        // Consume the producer's post before forwarding to any reentrant observers.
        notice->pending = NO;
        if (object == UIScreen.mainScreen && SGCurrentMode(@"brightness") == SGModeSpoof) return;
    }
    if (!SGDeviceWithholdNotification(self, name, object)) SGDevicePostNameOriginal(self, selector, name, object);
}

static void SGDevicePostNameInfo(id self, SEL selector, NSString *name, id object, NSDictionary *info) {
    if (!SGDeviceWithholdNotification(self, name, object)) {
        if (self == SGDeviceNotificationCenter)
            info = SGCapturePressureInterruptionInfo(name, object, info, __builtin_return_address(0));
        SGDevicePostNameInfoOriginal(self, selector, name, object, info);
    }
}

static BOOL SGDeviceMethodHasABI(Class cls, SEL selector, const char *result, NSUInteger count, const char *const *arguments) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (strcmp(signature.methodReturnType, result) || signature.numberOfArguments != count + 2 ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    for (NSUInteger i = 0; i < count; i++)
        if (strcmp([signature getArgumentTypeAtIndex:i + 2], arguments[i])) return NO;
    return YES;
}

static SGCapability SGDeviceRuntimeMethodCapability(Class cls, SEL selector, const char *result,
                                                    NSUInteger count, const char *const *arguments) {
    return SGDeviceMethodHasABI(cls, selector, result, count, arguments) ? SGCapabilityPresent : SGCapabilityIncompatible;
}

static const struct mach_header_64 *SGKnownDeviceUIKitImage(Method method) {
    static const uint8_t uiKit4003[] = {0x7A, 0x19, 0x4B, 0x7E, 0x30, 0x94, 0x31, 0x51,
        0xAE, 0x69, 0x76, 0x97, 0x27, 0x32, 0x4C, 0xAB};
    static const uint8_t uiKit4218[] = {0x18, 0x6C, 0x18, 0xFD, 0x10, 0x82, 0x38, 0x11,
        0xA7, 0x61, 0x88, 0xE8, 0x37, 0x6C, 0x7E, 0x69};
    if (!method) return NULL;
    const struct mach_header_64 *header = SGDeviceUIKitImageAtAddress((const void *)method_getImplementation(method));
    if (!header || header->magic != MH_MAGIC_64 || header->cputype != CPU_TYPE_ARM64 ||
        (header->cpusubtype & ~CPU_SUBTYPE_MASK) != CPU_SUBTYPE_ARM64E) return NULL;
    const uint8_t *cursor = (const uint8_t *)(header + 1), *end = cursor + header->sizeofcmds;
    const uint8_t *uuid = NULL;
    uint32_t version = 0, platform = 0;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        if ((size_t)(end - cursor) < sizeof(struct load_command)) return NULL;
        const struct load_command *command = (const struct load_command *)cursor;
        if (command->cmdsize < sizeof(*command) || command->cmdsize > (size_t)(end - cursor)) return NULL;
        if (command->cmd == LC_UUID && command->cmdsize >= sizeof(struct uuid_command))
            uuid = ((const struct uuid_command *)command)->uuid;
        if (command->cmd == LC_ID_DYLIB && command->cmdsize >= sizeof(struct dylib_command))
            version = ((const struct dylib_command *)command)->dylib.current_version;
        if (command->cmd == LC_BUILD_VERSION && command->cmdsize >= sizeof(struct build_version_command))
            platform = ((const struct build_version_command *)command)->platform;
        cursor += command->cmdsize;
    }
    if (!uuid || platform != PLATFORM_IOS) return NULL;
    if (version == ((4003u << 16) | (1u << 8) | 100u) && !memcmp(uuid, uiKit4003, sizeof(uiKit4003))) return header;
    if (version == ((4218u << 16) | (1u << 8) | 101u) && !memcmp(uuid, uiKit4218, sizeof(uiKit4218))) return header;
    return NULL;
}

static void SGLegacyProximityCallback(id application, SEL selector, BOOL near) {
    BOOL installedForApplication;
    void (*original)(id, SEL, BOOL);
    @synchronized (SGDeviceLock) {
        installedForApplication = application == SGLegacyProximityApplication;
        original = SGLegacyProximityCallbackOriginal;
    }
    if (!installedForApplication || SGCurrentMode(@"proximity") == SGModeNative) original(application, selector, near);
}

static void SGConnectLegacyProximityCallback(UIApplication *application) {
    Class cls = object_getClass(application);
    SEL callback = sel_registerName("proximityStateChanged:");
    const char *arguments[] = {@encode(BOOL)};
    if (!cls || class_getInstanceMethod(cls, callback) == class_getInstanceMethod(UIApplication.class, callback) ||
        !SGDeviceMethodHasABI(cls, callback, @encode(void), 1, arguments)) return;
    @synchronized (SGDeviceLock) {
        if (SGLegacyProximityCallbackOriginal) return;
        if (!SGInstallInstanceHook(cls, callback, (IMP)SGLegacyProximityCallback, (IMP *)&SGLegacyProximityCallbackOriginal))
            return;
        SGLegacyProximityApplication = application;
    }
    SGRegisterModule(@"proximityLegacyCallback", @"partial", @[@"The application's legacy proximity callback follows its proximity setting"]);
}

static void SGProximityEvents(id application, SEL selector, BOOL enabled) {
    if (enabled && application == UIApplication.sharedApplication) SGConnectLegacyProximityCallback(application);
    SGProximityEventsOriginal(application, selector, enabled);
}

static void SGQueueLegacyProximityReading(NSDictionary *rule) {
    NSUInteger generation;
    @synchronized (SGDeviceLock) {
        if (!SGLegacyProximityLaunched || !SGLegacyProximityApplication || SGModeForRule(rule) != SGModeSpoof) return;
        generation = ++SGLegacyProximityGeneration;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        UIApplication *application;
        @synchronized (SGDeviceLock) {
            if (generation != SGLegacyProximityGeneration) return;
            application = SGLegacyProximityApplication;
        }
        if (application && [SGRule(@"proximity") isEqualToDictionary:rule])
            SGLegacyProximityCallbackOriginal(application, sel_registerName("proximityStateChanged:"), [rule[@"near"] boolValue]);
    });
}

static void SGInstallLegacyProximityEvents(void) {
    Class cls = UIApplication.class;
    SEL enable = sel_registerName("setProximityEventsEnabled:");
    SEL callback = sel_registerName("proximityStateChanged:");
    const char *arguments[] = {@encode(BOOL)};
    const struct mach_header_64 *image = SGKnownDeviceUIKitImage(class_getInstanceMethod(cls, enable));
    if (!image || SGKnownDeviceUIKitImage(class_getInstanceMethod(cls, callback)) != image ||
        !SGDeviceMethodHasABI(cls, enable, @encode(void), 1, arguments) ||
        !SGDeviceMethodHasABI(cls, callback, @encode(void), 1, arguments) ||
        !SGInstallInstanceHook(cls, enable, (IMP)SGProximityEvents, (IMP *)&SGProximityEventsOriginal)) {
        SGRegisterModule(@"proximityLegacyCallback", @"unavailable", @[@"Legacy proximity events require a matching UIKitCore implementation"]);
        return;
    }
    SGRegisterModule(@"proximityLegacyCallback", @"partial", @[@"The UIKit event request was connected; an application override is needed"]);
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidFinishLaunchingNotification
        object:nil queue:nil usingBlock:^(NSNotification *notification) {
        UIApplication *application = UIApplication.sharedApplication;
        if (!application || notification.object != application) return;
        // UIKit can finish launch without enabling hardware events. The app can
        // still receive its configured fixed reading through its own callback.
        SGConnectLegacyProximityCallback(application);
        @synchronized (SGDeviceLock) {
            if (SGLegacyProximityLaunched) return;
            SGLegacyProximityLaunched = YES;
        }
        SGQueueLegacyProximityReading(SGRule(@"proximity"));
    }];
}

static void SGDeviceNotifyState(NSString *name, id source) {
    if (!SGDevicePostAvailable) return;
    NSNotification *notification = [NSNotification notificationWithName:name object:source userInfo:nil];
    // The inspected Foundation delivers this method directly, without forwarding
    // through the named post methods. Observer reentry still uses the hook chain.
    if (SGDevicePostOriginal) SGDevicePostOriginal(SGDeviceNotificationCenter, @selector(postNotification:), notification);
    else [SGDeviceNotificationCenter postNotification:notification];
}

static void SGBatteryNotifyState(NSString *name, UIDevice *device, NSDictionary *rule) {
    @synchronized (SGDeviceLock) {
        if (!SGBatteryRequested || ![SGRule(@"battery") isEqualToDictionary:rule]) return;
    }
    SGDeviceNotifyState(name, device);
}

static void SGProximityNotifyState(UIDevice *device, NSDictionary *rule) {
    @synchronized (SGDeviceLock) {
        if (!SGProximityRequested || ![SGRule(@"proximity") isEqualToDictionary:rule]) return;
        if (SGModeForRule(rule) == SGModeNative &&
            !SGProximityMonitoringOriginal(device, @selector(isProximityMonitoringEnabled))) return;
    }
    SGDeviceNotifyState(UIDeviceProximityStateDidChangeNotification, device);
}

static void SGOrientationNotifyState(UIDevice *device, NSDictionary *rule) {
    @synchronized (SGDeviceLock) {
        if (!SGOrientationRequests || ![SGRule(@"orientation") isEqualToDictionary:rule]) return;
    }
    SGDeviceNotifyState(UIDeviceOrientationDidChangeNotification, device);
}

void SGInstallDeviceHooks(void) {
    SGDeviceLock = [NSObject new];
    Class device = NSClassFromString(@"UIDevice");
    UIDevice *value = UIDevice.currentDevice;
    BOOL battery = SGDeviceReadingCapability(device, SGDeviceReadingBattery, SGDeviceRuntimeMethodCapability) == SGCapabilityPresent;
    if (battery) {
        SGBatteryRequested = value.batteryMonitoringEnabled;
        SGInstallInstanceHook(device, @selector(batteryLevel), (IMP)SGBatteryLevel, (IMP *)&SGBatteryLevelOriginal);
        SGInstallInstanceHook(device, @selector(batteryState), (IMP)SGBatteryState, (IMP *)&SGBatteryStateOriginal);
        SGInstallInstanceHook(device, @selector(isBatteryMonitoringEnabled), (IMP)SGBatteryMonitoring, (IMP *)&SGBatteryMonitoringOriginal);
        SGInstallInstanceHook(device, @selector(setBatteryMonitoringEnabled:), (IMP)SGSetBatteryMonitoring, (IMP *)&SGSetBatteryMonitoringOriginal);
        battery = SGBatteryLevelOriginal && SGBatteryStateOriginal && SGBatteryMonitoringOriginal && SGSetBatteryMonitoringOriginal;
    }
    BOOL proximity = SGDeviceReadingCapability(device, SGDeviceReadingProximity, SGDeviceRuntimeMethodCapability) == SGCapabilityPresent;
    if (proximity) {
        SGProximityRequested = value.proximityMonitoringEnabled;
        SGInstallInstanceHook(device, @selector(proximityState), (IMP)SGProximity, (IMP *)&SGProximityOriginal);
        SGInstallInstanceHook(device, @selector(isProximityMonitoringEnabled), (IMP)SGProximityMonitoring, (IMP *)&SGProximityMonitoringOriginal);
        SGInstallInstanceHook(device, @selector(setProximityMonitoringEnabled:), (IMP)SGSetProximityMonitoring, (IMP *)&SGSetProximityMonitoringOriginal);
        proximity = SGProximityOriginal && SGProximityMonitoringOriginal && SGSetProximityMonitoringOriginal;
    }
    if (proximity) SGInstallLegacyProximityEvents();
    BOOL orientation = SGDeviceReadingCapability(device, SGDeviceReadingOrientation, SGDeviceRuntimeMethodCapability) == SGCapabilityPresent;
    if (orientation) {
        // A pre-existing native subscription is represented once because the public getter does not expose its depth.
        SGOrientationRequests = SGOrientationRealRequests = value.generatesDeviceOrientationNotifications ? 1 : 0;
        SGInstallInstanceHook(device, @selector(orientation), (IMP)SGOrientation, (IMP *)&SGOrientationOriginal);
        SGInstallInstanceHook(device, @selector(isGeneratingDeviceOrientationNotifications), (IMP)SGOrientationGenerating, (IMP *)&SGOrientationGeneratingOriginal);
        SGInstallInstanceHook(device, @selector(beginGeneratingDeviceOrientationNotifications), (IMP)SGBeginOrientation, (IMP *)&SGBeginOrientationOriginal);
        SGInstallInstanceHook(device, @selector(endGeneratingDeviceOrientationNotifications), (IMP)SGEndOrientation, (IMP *)&SGEndOrientationOriginal);
        orientation = SGOrientationOriginal && SGOrientationGeneratingOriginal && SGBeginOrientationOriginal && SGEndOrientationOriginal;
    }
    if (battery || proximity || orientation) SGDeviceNotificationSource = value;
    // UIScreen initialization can load application context on another thread
    // while this installer is running under dyld's initialization lock.
    Class screen = objc_lookUpClass("UIScreen");
    Method brightnessMethod = class_getInstanceMethod(screen, @selector(brightness));
    Method mainScreenMethod = class_getClassMethod(screen, @selector(mainScreen));
    BOOL brightness = SGDeviceReadingCapability(screen, SGDeviceReadingBrightness, SGDeviceRuntimeMethodCapability) == SGCapabilityPresent &&
        SGDeviceUIKitImageAtAddress((const void *)method_getImplementation(brightnessMethod)) &&
        SGDeviceUIKitImageAtAddress((const void *)method_getImplementation(mainScreenMethod));
    const struct mach_header_64 *brightnessImage = brightness ? SGKnownDeviceUIKitImage(brightnessMethod) : NULL;
    if (brightness)
        brightness = SGInstallInstanceHook(screen, @selector(brightness), (IMP)SGBrightness, (IMP *)&SGBrightnessOriginal);
    NSProcessInfo *processInfo = NSProcessInfo.processInfo;
    Class processClass = object_getClass(processInfo);
    BOOL thermal = SGDeviceReadingCapability(processClass, SGDeviceReadingThermal, SGDeviceRuntimeMethodCapability) == SGCapabilityPresent &&
        SGInstallInstanceHook(processClass, @selector(thermalState), (IMP)SGThermalState, (IMP *)&SGThermalStateOriginal);
    BOOL lowPower = SGDeviceReadingCapability(processClass, SGDeviceReadingLowPower, SGDeviceRuntimeMethodCapability) == SGCapabilityPresent &&
        SGInstallInstanceHook(processClass, @selector(isLowPowerModeEnabled), (IMP)SGLowPowerMode, (IMP *)&SGLowPowerModeOriginal);
    SGDeviceNotificationCenter = NSNotificationCenter.defaultCenter;
    Class center = object_getClass(SGDeviceNotificationCenter);
    const char *objectArguments[] = {@encode(id), @encode(id), @encode(id)};
    SGDevicePostAvailable = SGDeviceMethodHasABI(center, @selector(postNotification:), @encode(void), 1, objectArguments);
    NSMutableArray<NSString *> *notificationEntries = [NSMutableArray new];
    if ((battery || brightness || proximity || orientation || thermal || lowPower) && SGDevicePostAvailable &&
        SGInstallInstanceHook(center, @selector(postNotification:), (IMP)SGDevicePost, (IMP *)&SGDevicePostOriginal)) {
        [notificationEntries addObject:@"Default-center postNotification: gate"];
        if (SGDeviceMethodHasABI(center, @selector(postNotificationName:object:), @encode(void), 2, objectArguments) &&
            SGInstallInstanceHook(center, @selector(postNotificationName:object:), (IMP)SGDevicePostName, (IMP *)&SGDevicePostNameOriginal))
            [notificationEntries addObject:@"Default-center postNotificationName:object: gate"];
        if (SGDeviceMethodHasABI(center, @selector(postNotificationName:object:userInfo:), @encode(void), 3, objectArguments) &&
            SGInstallInstanceHook(center, @selector(postNotificationName:object:userInfo:), (IMP)SGDevicePostNameInfo, (IMP *)&SGDevicePostNameInfoOriginal))
            [notificationEntries addObject:@"Default-center postNotificationName:object:userInfo: gate"];
    }
    // Tag the synchronous producer through the other default-center hooks.
    // Running its original implementation keeps UIKit's last-notified state current.
    SEL postBrightness = sel_registerName("_postBrightnessDidChangeNotificationIfAppropriate");
    BOOL brightnessPosts = brightness && brightnessImage && SGDevicePostNameOriginal &&
        SGDeviceMethodHasABI(screen, postBrightness, @encode(void), 0, NULL) &&
        SGKnownDeviceUIKitImage(class_getInstanceMethod(screen, postBrightness)) == brightnessImage &&
        SGInstallInstanceHook(screen, postBrightness, (IMP)SGBrightnessPost, (IMP *)&SGBrightnessPostOriginal);
    SGRegisterModule(@"battery", battery ? @"partial" : @"unavailable", battery ?
        [@[@"UIDevice batteryLevel/batteryState/monitoring", @"Native monitoring-off values"] arrayByAddingObjectsFromArray:notificationEntries] : @[]);
    SGRegisterModule(@"brightness", brightness ? @"partial" : @"unavailable", brightness ?
        @[@"Main screen brightness", brightnessPosts ?
            @"Native brightness change notices are filtered" : @"Native brightness change notices may still arrive"] : @[]);
    SGRegisterModule(@"proximity", proximity ? @"partial" : @"unavailable", proximity ?
        [@[@"UIDevice proximityState/monitoring", @"Native monitor-unavailable readings"] arrayByAddingObjectsFromArray:notificationEntries] : @[]);
    SGRegisterModule(@"orientation", orientation ? @"partial" : @"unavailable", orientation ?
        [@[@"UIDevice orientation/notification lifecycle", @"Native monitoring-off values"] arrayByAddingObjectsFromArray:notificationEntries] : @[]);
    NSString *notificationSupport = SGDevicePostAvailable ? @"Configuration-change notification" : @"Configuration-change notification unavailable";
    SGRegisterModule(@"thermal", thermal ? @"partial" : @"unavailable", thermal ? [@[@"NSProcessInfo thermalState", notificationSupport] arrayByAddingObjectsFromArray:notificationEntries] : @[]);
    SGRegisterModule(@"lowPower", lowPower ? @"partial" : @"unavailable", lowPower ? [@[@"NSProcessInfo isLowPowerModeEnabled", notificationSupport] arrayByAddingObjectsFromArray:notificationEntries] : @[]);
    __block NSDictionary *appliedBattery = SGRule(@"battery");
    __block NSDictionary *appliedBrightness = SGRule(@"brightness");
    __block NSDictionary *reportedBrightness = appliedBrightness;
    __block NSDictionary *appliedProximity = SGRule(@"proximity");
    __block NSDictionary *appliedOrientation = SGRule(@"orientation");
    __block NSDictionary *appliedThermal = SGRule(@"thermal");
    __block NSDictionary *appliedLowPower = SGRule(@"lowPower");
    __block NSUInteger brightnessGeneration = 0, thermalGeneration = 0, lowPowerGeneration = 0;
    void (^apply)(BOOL) = ^(BOOL notify) {
        NSDictionary *batteryNotificationRule = nil, *proximityNotificationRule = nil, *legacyProximityRule = nil;
        NSDictionary *orientationNotificationRule = nil;
        BOOL notifyBatteryLevel = NO, notifyBatteryState = NO;
        @synchronized (SGDeviceLock) {
            NSDictionary *batteryRule = SGRule(@"battery");
            NSDictionary *brightnessRule = SGRule(@"brightness");
            NSDictionary *proximityRule = SGRule(@"proximity");
            NSDictionary *orientationRule = SGRule(@"orientation");
            NSDictionary *thermalRule = SGRule(@"thermal"), *lowPowerRule = SGRule(@"lowPower");
            SGMode batteryMode = SGModeForRule(batteryRule);
            SGMode proximityMode = SGModeForRule(proximityRule);
            SGMode orientationMode = SGModeForRule(orientationRule);
            BOOL batteryModeChanged = SGModeForRule(appliedBattery) != batteryMode;
            BOOL batteryLevelChanged = batteryModeChanged || (batteryMode == SGModeSpoof &&
                [appliedBattery[@"level"] floatValue] != [batteryRule[@"level"] floatValue]);
            BOOL batteryStateChanged = batteryModeChanged || (batteryMode == SGModeSpoof &&
                [appliedBattery[@"state"] integerValue] != [batteryRule[@"state"] integerValue]);
            BOOL proximityChanged = SGModeForRule(appliedProximity) != proximityMode || (proximityMode == SGModeSpoof &&
                [appliedProximity[@"near"] boolValue] != [proximityRule[@"near"] boolValue]);
            BOOL orientationChanged = SGModeForRule(appliedOrientation) != orientationMode || (orientationMode == SGModeSpoof &&
                [appliedOrientation[@"value"] integerValue] != [orientationRule[@"value"] integerValue]);
            BOOL thermalChanged = SGProcessRuleChanged(appliedThermal, thermalRule, @"state");
            BOOL lowPowerChanged = SGProcessRuleChanged(appliedLowPower, lowPowerRule, @"enabled");
            if (brightness && SGProcessRuleChanged(appliedBrightness, brightnessRule, @"level")) {
                NSUInteger generation = ++brightnessGeneration;
                if (!notify) reportedBrightness = brightnessRule;
                if (notify && SGDevicePostAvailable) dispatch_async(dispatch_get_main_queue(), ^{
                    UIScreen *mainScreen = UIScreen.mainScreen;
                    if (!mainScreen) return;
                    NSDictionary *previous;
                    @synchronized (SGDeviceLock) {
                        if (generation != brightnessGeneration) return;
                        // Compare against the last rule evaluated on the main queue. Pending changes can be superseded.
                        previous = reportedBrightness;
                        reportedBrightness = brightnessRule;
                    }
                    if (!SGProcessRuleChanged(previous, brightnessRule, @"level")) return;
                    BOOL wasFixed = SGModeForRule(previous) == SGModeSpoof;
                    BOOL isFixed = SGModeForRule(brightnessRule) == SGModeSpoof;
                    CGFloat real = wasFixed && isFixed ? 0 : SGBrightnessOriginal(mainScreen, @selector(brightness));
                    CGFloat before = wasFixed ? [previous[@"level"] doubleValue] : real;
                    CGFloat after = isFixed ? [brightnessRule[@"level"] doubleValue] : real;
                    if (before != after) SGDeviceNotifyState(UIScreenBrightnessDidChangeNotification, mainScreen);
                });
            }
            appliedBattery = batteryRule;
            appliedBrightness = brightnessRule;
            appliedProximity = proximityRule;
            appliedOrientation = orientationRule;
            appliedThermal = thermalRule;
            appliedLowPower = lowPowerRule;
            if (thermalChanged) thermalGeneration++;
            if (lowPowerChanged) lowPowerGeneration++;
            if (battery) SGSetBatteryMonitoringOriginal(value, @selector(setBatteryMonitoringEnabled:), batteryMode == SGModeNative ? SGBatteryRequested : NO);
            if (proximity) SGSetProximityMonitoringOriginal(value, @selector(setProximityMonitoringEnabled:), proximityMode == SGModeNative ? SGProximityRequested : NO);
            if (orientation) {
                NSUInteger target = orientationMode == SGModeNative ? SGOrientationRequests : 0;
                while (SGOrientationRealRequests > target) {
                    SGEndOrientationOriginal(value, @selector(endGeneratingDeviceOrientationNotifications));
                    SGOrientationRealRequests--;
                }
                while (SGOrientationRealRequests < target) {
                    SGBeginOrientationOriginal(value, @selector(beginGeneratingDeviceOrientationNotifications));
                    SGOrientationRealRequests++;
                }
            }
            if (!notify) return;
            // Native notifications carry no reading. Observers query the getter,
            // including after fixed readings are switched back to the real state.
            if (thermal && thermalChanged && SGThermalAccessed) {
                NSUInteger generation = thermalGeneration;
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                    @synchronized (SGDeviceLock) { if (generation != thermalGeneration) return; }
                    SGDeviceNotifyState(NSProcessInfoThermalStateDidChangeNotification, processInfo);
                });
            }
            if (lowPower && lowPowerChanged) {
                NSUInteger generation = lowPowerGeneration;
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                    @synchronized (SGDeviceLock) { if (generation != lowPowerGeneration) return; }
                    SGDeviceNotifyState(NSProcessInfoPowerStateDidChangeNotification, processInfo);
                });
            }
            if (battery && SGBatteryRequested && batteryMode != SGModeUnavailable) {
                batteryNotificationRule = batteryRule;
                notifyBatteryLevel = batteryLevelChanged;
                notifyBatteryState = batteryStateChanged;
            }
            if (proximity && SGProximityRequested && proximityChanged && proximityMode != SGModeUnavailable)
                proximityNotificationRule = proximityRule;
            if (proximityChanged && proximityMode == SGModeSpoof) legacyProximityRule = proximityRule;
            if (orientation && SGOrientationRequests && orientationChanged && orientationMode != SGModeUnavailable)
                orientationNotificationRule = orientationRule;
        }
        // Observers run synchronously and can read or disable monitoring.
        if (notifyBatteryLevel) SGBatteryNotifyState(UIDeviceBatteryLevelDidChangeNotification, value, batteryNotificationRule);
        if (notifyBatteryState) SGBatteryNotifyState(UIDeviceBatteryStateDidChangeNotification, value, batteryNotificationRule);
        if (proximityNotificationRule) SGProximityNotifyState(value, proximityNotificationRule);
        if (legacyProximityRule) SGQueueLegacyProximityReading(legacyProximityRule);
        if (orientationNotificationRule) SGOrientationNotifyState(value, orientationNotificationRule);
    };
    apply(NO);
    [NSNotificationCenter.defaultCenter addObserverForName:@"SGConfigurationDidChange" object:nil queue:nil usingBlock:^(NSNotification *note) { apply(YES); }];
}
