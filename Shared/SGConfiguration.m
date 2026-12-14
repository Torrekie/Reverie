#import "SGConfiguration.h"
#import <CoreFoundation/CoreFoundation.h>
#import <Cephei/HBPreferences.h>
#include <dlfcn.h>
#include <math.h>

// Keep this distinct from app identifiers: Cephei treats an app's own prefix as container preferences.
NSString * const SGPreferencesIdentifier = @"dev.torrekie.reverie.settings";
NSString * const SGConfigurationKey = @"configuration";
NSString * const SGPreferencesNotification = @"dev.torrekie.reverie.changed";
NSString * const SGConfigurationErrorDomain = @"dev.torrekie.reverie.configuration";

NSString *SGContainingApplicationIdentifier(NSBundle *bundle) {
    NSURL *extensionURL = bundle.bundleURL.URLByResolvingSymlinksInPath;
    if (![extensionURL.pathExtension isEqual:@"appex"]) return nil;
    NSURL *extensionsURL = extensionURL.URLByDeletingLastPathComponent;
    NSString *directoryName = extensionsURL.lastPathComponent;
    if (![directoryName isEqual:@"PlugIns"] && ![directoryName isEqual:@"Extensions"]) return nil;
    NSURL *applicationURL = extensionsURL.URLByDeletingLastPathComponent;
    if (![applicationURL.pathExtension isEqual:@"app"]) return nil;
    NSBundle *application = [NSBundle bundleWithURL:applicationURL];
    if (!SGIsApplicationBundle(application)) return nil;
    NSString *identifier = application.bundleIdentifier;
    return identifier.length && ![identifier isEqual:bundle.bundleIdentifier] ? identifier : nil;
}

NSArray<NSString *> *SGModuleIdentifiers(void) {
    return @[@"battery", @"brightness", @"thermal", @"lowPower", @"proximity", @"orientation", @"motion", @"motionHistory", @"location",
             @"microphone", @"camera", @"pedometer", @"altimeter", @"activity", @"wifi", @"cellular", @"networkPath", @"research",
             @"photos", @"url", @"appList", @"deviceInfo", @"region", @"vpn", @"clipboardAutomatic"];
}

NSDictionary *SGDefaultConfiguration(void) {
    return @{@"enabled": @NO, @"allApplications": @YES, @"injectionScope": @"userApplications",
             @"applications": @{}, @"processes": @{},
             @"defaults": @{@"modules": @{
                 @"battery": @{@"mode": @"spoof", @"level": @0.5, @"state": @1},
                 @"brightness": @{@"mode": @"native", @"level": @0.5},
                 @"thermal": @{@"mode": @"native", @"state": @0},
                 @"lowPower": @{@"mode": @"native", @"enabled": @NO},
                 @"proximity": @{@"mode": @"spoof", @"near": @NO},
                 @"orientation": @{@"mode": @"spoof", @"value": @1},
                 @"motion": @{@"mode": @"spoof", @"yaw": @0, @"pitch": @0, @"roll": @0},
                 @"motionHistory": @{@"mode": @"unavailable", @"x": @0, @"y": @0, @"z": @0},
                 @"location": @{@"mode": @"spoof", @"latitude": @38.8977,
                                  @"longitude": @(-77.0365), @"altitude": @0, @"accuracy": @10, @"heading": @0},
                 @"microphone": @{@"mode": @"spoof"},
                 @"camera": @{@"mode": @"native"},
                 @"pedometer": @{@"mode": @"native", @"steps": @0, @"distance": @0,
                                  @"floorsAscended": @0, @"floorsDescended": @0},
                 @"altimeter": @{@"mode": @"native", @"relativeAltitude": @0, @"pressure": @101.325, @"temperature": @20,
                                   @"absoluteAltitude": @0, @"absoluteAccuracy": @1, @"absolutePrecision": @1},
                 @"activity": @{@"mode": @"native", @"unknown": @NO, @"stationary": @YES,
                                 @"walking": @NO, @"running": @NO, @"automotive": @NO,
                                 @"cycling": @NO, @"confidence": @2},
                 @"wifi": @{@"mode": @"native", @"ssid": @"Reverie", @"bssid": @"02:00:00:00:00:01"},
                 @"cellular": @{@"mode": @"native"},
                 @"networkPath": @{@"mode": @"native"},
                 @"research": @{@"mode": @"unavailable"},
                 @"photos": @{@"mode": @"native"},
                 @"clipboard": @{@"mode": @"askOnFirstUse"},
                 @"clipboardAutomatic": @{@"mode": @"native"},
                 @"url": @{@"mode": @"native", @"defaultAction": @"block", @"prompt": @YES, @"askEveryTime": @NO,
                              @"allowedSchemes": @[], @"blockedSchemes": @[],
                              @"probeDefaultAction": @"block", @"probeAllowedSchemes": @[], @"probeBlockedSchemes": @[]},
                 @"appList": @{@"mode": @"native", @"hiddenBundleIdentifiers": @[]},
                 @"deviceInfo": @{@"mode": @"native", @"name": @"iPhone", @"model": @"iPhone",
                                    @"systemName": @"iOS", @"systemVersion": @"16.0", @"localizedModel": @"iPhone",
                                    @"vendorID": @"00000000-0000-0000-0000-000000000000"},
                 @"region": @{@"mode": @"native", @"locale": @"en_US_POSIX", @"timeZone": @"UTC", @"calendar": @"gregorian"},
                 @"vpn": @{@"mode": @"native", @"connected": @NO}
             }}};
}

BOOL SGValidWiFiSSID(NSString *value) {
    if (![value isKindOfClass:NSString.class]) return NO;
    NSData *bytes = [value dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    // Fixed network profiles use a nonempty name; this does not describe every native result.
    return bytes && bytes.length >= 1 && bytes.length <= 32;
}

BOOL SGValidWiFiBSSID(NSString *value) {
    if (![value isKindOfClass:NSString.class] || value.length != 17) return NO;
    for (NSUInteger i = 0; i < value.length; i++) {
        unichar character = [value characterAtIndex:i];
        if (i % 3 == 2) {
            if (character != ':') return NO;
        } else if (!((character >= '0' && character <= '9') ||
                     (character >= 'a' && character <= 'f') ||
                     (character >= 'A' && character <= 'F'))) {
            return NO;
        }
    }
    return YES;
}

BOOL SGValidURLScheme(NSString *value) {
    if (![value isKindOfClass:NSString.class] || value.length == 0 || value.length > 64) return NO;
    for (NSUInteger i = 0; i < value.length; i++) {
        unichar character = [value characterAtIndex:i];
        BOOL letter = (character >= 'a' && character <= 'z') || (character >= 'A' && character <= 'Z');
        BOOL digit = character >= '0' && character <= '9';
        if ((i == 0 && !letter) || (i > 0 && !letter && !digit && character != '+' && character != '-' && character != '.'))
            return NO;
    }
    return YES;
}

static BOOL SGConfigurationError(NSError **error) {
    if (error) *error = [NSError errorWithDomain:SGConfigurationErrorDomain code:1
                                      userInfo:@{NSLocalizedDescriptionKey: @"The saved settings could not be read."}];
    return NO;
}

static BOOL SGValidScope(id scope) {
    if (![scope isKindOfClass:NSDictionary.class]) return NO;
    if (scope[@"enabled"] && ![scope[@"enabled"] isKindOfClass:NSNumber.class]) return NO;
    id modules = scope[@"modules"];
    if (!modules) return YES;
    if (![modules isKindOfClass:NSDictionary.class]) return NO;
    for (id module in modules) {
        id rule = modules[module];
        if (![module isKindOfClass:NSString.class] || ![rule isKindOfClass:NSDictionary.class]) return NO;
        id mode = rule[@"mode"];
        if ([module isEqual:@"clipboard"]) {
            if (mode && ![mode isEqual:@"inherit"] && SGClipboardPolicyForRule(rule) == SGClipboardPolicyUnspecified)
                return NO;
        } else if (mode && ![@[@"inherit", @"native", @"spoof"] containsObject:mode] &&
            !([@[@"battery", @"proximity", @"orientation", @"location", @"wifi", @"cellular", @"networkPath", @"motionHistory", @"research",
                 @"photos", @"url", @"appList", @"deviceInfo", @"region", @"vpn", @"clipboardAutomatic"] containsObject:module] && [mode isEqual:@"unavailable"])) return NO;
        if ([@[@"cellular", @"networkPath", @"research", @"clipboardAutomatic"] containsObject:module] && [mode isEqual:@"spoof"]) return NO;
        if ([module isEqual:@"url"]) {
            id defaultAction = rule[@"defaultAction"];
            if (defaultAction && (![defaultAction isKindOfClass:NSString.class] ||
                                  ![@[@"block", @"allow", @"ask"] containsObject:defaultAction])) return NO;
            id probeDefaultAction = rule[@"probeDefaultAction"];
            if (probeDefaultAction && (![probeDefaultAction isKindOfClass:NSString.class] ||
                                        ![@[@"block", @"allow"] containsObject:probeDefaultAction])) return NO;
            id prompt = rule[@"prompt"];
            if (prompt && ![prompt isKindOfClass:NSNumber.class]) return NO;
            id askEveryTime = rule[@"askEveryTime"];
            if (askEveryTime && ![askEveryTime isKindOfClass:NSNumber.class]) return NO;
            for (NSString *key in @[@"allowedSchemes", @"blockedSchemes",
                                    @"probeAllowedSchemes", @"probeBlockedSchemes"]) {
                id schemes = rule[key];
                if (schemes && ![schemes isKindOfClass:NSArray.class]) return NO;
                for (id scheme in schemes)
                    if (!SGValidURLScheme(scheme)) return NO;
            }
        }
        if ([module isEqual:@"appList"]) {
            id identifiers = rule[@"hiddenBundleIdentifiers"];
            if (identifiers && ![identifiers isKindOfClass:NSArray.class]) return NO;
            for (id identifier in identifiers)
                if (![identifier isKindOfClass:NSString.class] || ![identifier length]) return NO;
        }
        if ([module isEqual:@"vpn"] && rule[@"connected"] && ![rule[@"connected"] isKindOfClass:NSNumber.class]) return NO;
        for (NSString *key in @[@"name", @"model", @"systemName", @"systemVersion", @"localizedModel",
                                @"vendorID", @"locale", @"timeZone", @"calendar"]) {
            if (rule[key] && ![rule[key] isKindOfClass:NSString.class]) return NO;
        }
        for (NSString *key in @[@"level", @"state", @"near", @"value", @"yaw", @"pitch", @"roll",
                                @"x", @"y", @"z",
                                @"latitude", @"longitude", @"altitude", @"accuracy", @"heading",
                                @"steps", @"distance", @"floorsAscended", @"floorsDescended",
                                @"relativeAltitude", @"pressure", @"temperature", @"absoluteAltitude", @"absoluteAccuracy",
                                @"absolutePrecision", @"unknown", @"stationary",
                                @"walking", @"running", @"automotive", @"cycling", @"confidence"]) {
            id number = rule[key];
            if (number && (![number isKindOfClass:NSNumber.class] || !isfinite([number doubleValue]))) return NO;
        }
        if (rule[@"level"] && ([rule[@"level"] doubleValue] < 0 || [rule[@"level"] doubleValue] > 1)) return NO;
        if (rule[@"latitude"] && fabs([rule[@"latitude"] doubleValue]) > 90) return NO;
        if (rule[@"longitude"] && fabs([rule[@"longitude"] doubleValue]) > 180) return NO;
        if (rule[@"accuracy"] && [rule[@"accuracy"] doubleValue] < 0) return NO;
        if (rule[@"heading"] && ([rule[@"heading"] doubleValue] < 0 || [rule[@"heading"] doubleValue] >= 360)) return NO;
        if ([module isEqual:@"pedometer"]) {
            for (NSString *key in @[@"steps", @"floorsAscended", @"floorsDescended"]) {
                double count = [rule[key] doubleValue];
                // Integer counts remain exact in the settings editor's double representation.
                if (count < 0 || count > 9007199254740991.0 || floor(count) != count) return NO;
            }
            if (rule[@"distance"] && [rule[@"distance"] doubleValue] < 0) return NO;
        }
        if ([module isEqual:@"altimeter"]) {
            if (rule[@"pressure"] && [rule[@"pressure"] doubleValue] <= 0) return NO;
            for (NSString *key in @[@"absoluteAccuracy", @"absolutePrecision"])
                if (rule[key] && [rule[key] doubleValue] < 0) return NO;
        }
        if ([module isEqual:@"thermal"] && rule[@"state"] && ![@[@0, @1, @2, @3] containsObject:rule[@"state"]]) return NO;
        if ([module isEqual:@"lowPower"] && rule[@"enabled"] && ![@[@NO, @YES] containsObject:rule[@"enabled"]]) return NO;
        if ([module isEqual:@"activity"] && rule[@"confidence"] && ![@[@0, @1, @2] containsObject:rule[@"confidence"]]) return NO;
        if ([module isEqual:@"activity"]) for (NSString *key in @[@"unknown", @"stationary", @"walking", @"running", @"automotive", @"cycling"])
            if (rule[key] && ![@[@NO, @YES] containsObject:rule[key]]) return NO;
        if ([module isEqual:@"wifi"]) {
            if (rule[@"ssid"] && !SGValidWiFiSSID(rule[@"ssid"])) return NO;
            if (rule[@"bssid"] && !SGValidWiFiBSSID(rule[@"bssid"])) return NO;
        }
    }
    return YES;
}

BOOL SGAllProcessesInjectionScope(NSDictionary *configuration) {
    return [configuration[@"injectionScope"] isEqual:@"allProcesses"];
}

static BOOL SGValidConfiguration(id configuration) {
    if (![configuration isKindOfClass:NSDictionary.class]) return NO;
    id scope = configuration[@"injectionScope"];
    if (scope && ![scope isEqual:@"userApplications"] && ![scope isEqual:@"allProcesses"]) return NO;
    for (NSString *key in @[@"enabled", @"allApplications"]) {
        if (configuration[key] && ![configuration[key] isKindOfClass:NSNumber.class]) return NO;
    }
    if (configuration[@"defaults"] && !SGValidScope(configuration[@"defaults"])) return NO;
    for (NSString *key in @[@"applications", @"processes"]) {
        id scopes = configuration[key];
        if (!scopes) continue;
        if (![scopes isKindOfClass:NSDictionary.class]) return NO;
        for (id identifier in scopes) {
            if (![identifier isKindOfClass:NSString.class] || !SGValidScope(scopes[identifier])) return NO;
        }
    }
    return YES;
}

static HBPreferences *SGCreatePreferencesBackend(NSError **error) {
    static Class preferencesClass;
    static NSError *loadError;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        preferencesClass = NSClassFromString(@"HBPreferences");
#ifdef SG_CEPHEI_FRAMEWORK_PATH
        if (!preferencesClass) {
            // Retain the loaded framework for the lifetime of its preferences objects.
            if (!dlopen(SG_CEPHEI_FRAMEWORK_PATH, RTLD_LAZY | RTLD_LOCAL)) {
                const char *reason = dlerror();
                loadError = [NSError errorWithDomain:SGConfigurationErrorDomain code:2
                    userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:
                        @"Could not load the Cephei preferences backend: %s", reason ?: "unknown loader error"]}];
                return;
            }
            preferencesClass = NSClassFromString(@"HBPreferences");
        }
#endif
        if (!preferencesClass)
            loadError = [NSError errorWithDomain:SGConfigurationErrorDomain code:2
                userInfo:@{NSLocalizedDescriptionKey: @"The Cephei preferences backend is unavailable."}];
    });
    if (!preferencesClass) {
        if (error) *error = loadError;
        return nil;
    }
    HBPreferences *preferences = [(HBPreferences *)[preferencesClass alloc] initWithIdentifier:SGPreferencesIdentifier];
    if (!preferences && error)
        *error = [NSError errorWithDomain:SGConfigurationErrorDomain code:2
            userInfo:@{NSLocalizedDescriptionKey: @"The Cephei preferences backend could not open the settings domain."}];
    return preferences;
}

static NSString * const SGSettingsDomainVersionKey = @"settingsDomainVersion";

static id SGConfigurationInDomain(NSDictionary *values) {
    id configuration = values[SGConfigurationKey];
    // Only a response containing the installer marker can confirm a missing key.
    if (!configuration && [values[SGSettingsDomainVersionKey] isEqual:@"1"]) return @{};
    return configuration;
}

static id SGReadConfigurationWithDomainMarker(void) {
    typedef CFDictionaryRef (*CopyMultipleWithContainer)(CFArrayRef, CFStringRef, CFStringRef, CFStringRef, CFStringRef);
    static CopyMultipleWithContainer copyMultiple;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ copyMultiple = dlsym(RTLD_DEFAULT, "_CFPreferencesCopyMultipleWithContainer"); });
    if (!copyMultiple) return nil;
    NSArray *keys = @[SGConfigurationKey, SGSettingsDomainVersionKey];
    NSDictionary *values = CFBridgingRelease(copyMultiple((__bridge CFArrayRef)keys,
        (__bridge CFStringRef)SGPreferencesIdentifier, CFSTR("mobile"), kCFPreferencesAnyHost,
        CFSTR("kCFPreferencesNoContainer")));
    return SGConfigurationInDomain(values);
}

typedef NS_ENUM(NSUInteger, SGConfigurationReadMode) {
    SGConfigurationReadRegular,
    SGConfigurationReadSnapshot,
    SGConfigurationReadSettings,
};

static NSDictionary *SGReadSavedConfiguration(SGConfigurationReadMode mode, NSError **error) {
    id object = mode == SGConfigurationReadSettings ? SGReadConfigurationWithDomainMarker() : nil;
    if (object) {
        if (!SGValidConfiguration(object)) { SGConfigurationError(error); return nil; }
        return object;
    }
    static HBPreferences *preferences;
    static NSError *backendError;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSError *error = nil;
        preferences = SGCreatePreferencesBackend(&error);
        backendError = error;
    });
    // Both supported Cephei versions record objectForKey: in an NSMapTable used
    // by their main-queue change observer. The domain snapshot bypasses that table.
    NSDictionary *cepheiDomain = mode == SGConfigurationReadSnapshot ? preferences.dictionaryRepresentation : nil;
    object = mode == SGConfigurationReadSnapshot ? cepheiDomain[SGConfigurationKey] :
        [preferences objectForKey:SGConfigurationKey];
    if (!object) {
        // Cephei can select IPC even when cfprefsd serves this domain directly.
        typedef CFPropertyListRef (*CopyValueWithContainer)(CFStringRef, CFStringRef, CFStringRef, CFStringRef, CFStringRef);
        static CopyValueWithContainer copyValue;
        static dispatch_once_t resolve;
        dispatch_once(&resolve, ^{ copyValue = dlsym(RTLD_DEFAULT, "_CFPreferencesCopyValueWithContainer"); });
        if (copyValue)
            object = CFBridgingRelease(copyValue((__bridge CFStringRef)SGConfigurationKey,
                (__bridge CFStringRef)SGPreferencesIdentifier, CFSTR("mobile"), kCFPreferencesAnyHost,
                CFSTR("kCFPreferencesNoContainer")));
    }
    if (!object && mode != SGConfigurationReadSettings) object = SGReadConfigurationWithDomainMarker();
    if (!object) {
        if (mode != SGConfigurationReadSnapshot) cepheiDomain = preferences.dictionaryRepresentation;
        object = SGConfigurationInDomain(cepheiDomain);
    }
    if (!object) {
        if (error) *error = backendError ?: [NSError errorWithDomain:SGConfigurationErrorDomain code:2
                                           userInfo:@{NSLocalizedDescriptionKey: @"No saved settings were received."}];
        return nil;
    }
    if (!SGValidConfiguration(object)) { SGConfigurationError(error); return nil; }
    return object;
}

NSDictionary *SGReadConfigurationWithError(NSError **error) { return SGReadSavedConfiguration(SGConfigurationReadRegular, error); }
NSDictionary *SGReadConfigurationSnapshotWithError(NSError **error) {
    return SGReadSavedConfiguration(SGConfigurationReadSnapshot, error);
}
NSDictionary *SGReadConfiguration(void) { return SGReadConfigurationWithError(NULL); }
NSDictionary *SGReadConfigurationFile(void) {
#ifdef SG_CONFIGURATION_FILE_PATH
    NSData *data = [NSData dataWithContentsOfFile:@SG_CONFIGURATION_FILE_PATH];
    if (!data) return nil;
    id domain = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL];
    NSDictionary *configuration = [domain isKindOfClass:NSDictionary.class] ? domain[SGConfigurationKey] : nil;
    return SGValidConfiguration(configuration) ? configuration : nil;
#else
    return nil;
#endif
}

NSDictionary *SGReadConfigurationForSettings(void) {
    return SGReadSavedConfiguration(SGConfigurationReadSettings, NULL);
}

BOOL SGWriteConfiguration(NSDictionary *configuration, NSError **error) {
    if (!SGValidConfiguration(configuration)) return SGConfigurationError(error);
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:configuration
                         format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
    if (!data) return NO;
    NSDictionary *snapshot = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:error];
    if (!snapshot) return NO;
    HBPreferences *preferences = SGCreatePreferencesBackend(error);
    if (!preferences) return NO;
    [preferences setObject:snapshot forKey:SGConfigurationKey];
    NSString *reload = [SGPreferencesIdentifier stringByAppendingString:@"/ReloadPrefs"];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)reload, NULL, NULL, true);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)SGPreferencesNotification,
                                         NULL, NULL, true);
    return YES;
}

static NSDictionary *SGApplyModule(NSDictionary *rule, NSDictionary *scope, NSString *module) {
    NSDictionary *override = scope[@"modules"][module];
    if (!override || [override[@"mode"] isEqual:@"inherit"]) return rule;
    NSMutableDictionary *result = [rule mutableCopy];
    [result addEntriesFromDictionary:override];
    return result;
}

static BOOL SGProcessProtectionEnabled(NSDictionary *configuration, NSDictionary *containingApp, NSDictionary *app,
                                       NSDictionary *process, BOOL application) {
    BOOL applies = application && (configuration[@"allApplications"] ? [configuration[@"allApplications"] boolValue] : YES);
    if (containingApp[@"enabled"]) applies = [containingApp[@"enabled"] boolValue];
    if (app[@"enabled"]) applies = [app[@"enabled"] boolValue];
    if (process[@"enabled"]) applies = [process[@"enabled"] boolValue];
    return applies;
}

BOOL SGConfigurationAppliesToProcess(NSDictionary *configuration, NSString *bundleID, NSString *containingApplicationID,
                                    NSString *executablePath, BOOL application) {
    if (![configuration[@"enabled"] boolValue]) return NO;
    NSDictionary *applications = configuration[@"applications"];
    NSDictionary *containingApp = containingApplicationID ? applications[containingApplicationID] : nil;
    NSDictionary *app = bundleID ? applications[bundleID] : nil;
    NSDictionary *process = executablePath ? configuration[@"processes"][executablePath] : nil;
    return SGProcessProtectionEnabled(configuration, containingApp, app, process, application);
}

NSDictionary *SGEffectiveRule(NSDictionary *configuration, NSString *bundleID, NSString *containingApplicationID,
                             NSString *executablePath, BOOL application, NSString *module) {
    if (![configuration[@"enabled"] boolValue]) return @{@"mode": @"native"};
    NSDictionary *applications = configuration[@"applications"];
    NSDictionary *containingApp = containingApplicationID ? applications[containingApplicationID] : nil;
    NSDictionary *app = bundleID ? applications[bundleID] : nil;
    NSDictionary *process = executablePath ? configuration[@"processes"][executablePath] : nil;
    if (!SGProcessProtectionEnabled(configuration, containingApp, app, process, application)) return @{@"mode": @"native"};
    NSDictionary *rule = SGDefaultConfiguration()[@"defaults"][@"modules"][module];
    rule = SGApplyModule(rule, configuration[@"defaults"], module);
    rule = SGApplyModule(rule, containingApp, module);
    rule = SGApplyModule(rule, app, module);
    rule = SGApplyModule(rule, process, module);
    if ([module isEqualToString:@"location"] && [rule[@"mode"] isEqual:@"native"]) {
        NSMutableDictionary *locationRule = [rule mutableCopy];
        locationRule[@"checkNativeLocationAuthorization"] = @YES;
        return locationRule;
    }
    return rule ?: @{@"mode": @"native"};
}

SGMode SGModeForRule(NSDictionary *rule) {
    if ([rule[@"mode"] isEqual:@"spoof"]) return SGModeSpoof;
    if ([rule[@"mode"] isEqual:@"unavailable"]) return SGModeUnavailable;
    return SGModeNative;
}

SGClipboardPolicy SGClipboardPolicyForRule(NSDictionary *rule) {
    id mode = rule[@"mode"];
    if ([mode isEqual:@"allow"]) return SGClipboardPolicyAllow;
    if ([mode isEqual:@"askOnFirstUse"]) return SGClipboardPolicyAskOnFirstUse;
    if ([mode isEqual:@"askEveryTime"]) return SGClipboardPolicyAskEveryTime;
    if ([mode isEqual:@"deny"]) return SGClipboardPolicyDeny;
    return SGClipboardPolicyUnspecified;
}
