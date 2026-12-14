#import "SGRuntime.h"
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <string.h>

static IMP SGIdentityOriginalName;
static IMP SGIdentityOriginalModel;
static IMP SGIdentityOriginalSystemName;
static IMP SGIdentityOriginalSystemVersion;
static IMP SGIdentityOriginalLocalizedModel;
static IMP SGIdentityOriginalVendorID;
static IMP SGIdentityOriginalUserInterfaceIdiom;
static IMP SGIdentityOriginalMultitaskingSupported;
static IMP SGRegionOriginalLocaleCurrent;
static IMP SGRegionOriginalLocaleAuto;
static IMP SGRegionOriginalLocaleSystem;
static IMP SGRegionOriginalPreferredLanguages;
static IMP SGRegionOriginalTimeZoneSystem;
static IMP SGRegionOriginalTimeZoneDefault;
static IMP SGRegionOriginalTimeZoneLocal;
static IMP SGRegionOriginalCalendarCurrent;
static IMP SGRegionOriginalCalendarAuto;

static NSDictionary *SGIdentityRule(void) {
    return SGRule(@"deviceInfo");
}

static NSString *SGIdentityString(NSString *key, id originalValue) {
    NSDictionary *rule = SGIdentityRule();
    SGMode mode = SGModeForRule(rule);
    if (mode == SGModeNative) return originalValue;
    if (mode == SGModeUnavailable) return @"";
    NSString *value = rule[key];
    return [value isKindOfClass:NSString.class] ? value : originalValue;
}

static NSString *SGIdentityName(UIDevice *device, SEL selector) {
    return SGIdentityString(@"name", ((id (*)(id, SEL))SGIdentityOriginalName)(device, selector));
}

static NSString *SGIdentityModel(UIDevice *device, SEL selector) {
    return SGIdentityString(@"model", ((id (*)(id, SEL))SGIdentityOriginalModel)(device, selector));
}

static NSString *SGIdentitySystemName(UIDevice *device, SEL selector) {
    return SGIdentityString(@"systemName", ((id (*)(id, SEL))SGIdentityOriginalSystemName)(device, selector));
}

static NSString *SGIdentitySystemVersion(UIDevice *device, SEL selector) {
    return SGIdentityString(@"systemVersion", ((id (*)(id, SEL))SGIdentityOriginalSystemVersion)(device, selector));
}

static NSString *SGIdentityLocalizedModel(UIDevice *device, SEL selector) {
    return SGIdentityString(@"localizedModel", ((id (*)(id, SEL))SGIdentityOriginalLocalizedModel)(device, selector));
}

static NSUUID *SGIdentityVendorID(UIDevice *device, SEL selector) {
    NSDictionary *rule = SGIdentityRule();
    SGMode mode = SGModeForRule(rule);
    if (mode == SGModeNative)
        return ((id (*)(id, SEL))SGIdentityOriginalVendorID)(device, selector);
    if (mode == SGModeUnavailable) return nil;
    // Older settings could save an invalid UUID. Keep the value hidden while
    // the app is protected, including when the saved string cannot be parsed.
    return [[NSUUID alloc] initWithUUIDString:rule[@"vendorID"]];
}

static UIUserInterfaceIdiom SGIdentityUserInterfaceIdiom(UIDevice *device, SEL selector) {
    SGMode mode = SGModeForRule(SGIdentityRule());
    if (mode == SGModeUnavailable) return UIUserInterfaceIdiomUnspecified;
    return ((UIUserInterfaceIdiom (*)(id, SEL))SGIdentityOriginalUserInterfaceIdiom)(device, selector);
}

static BOOL SGIdentityMultitaskingSupported(UIDevice *device, SEL selector) {
    SGMode mode = SGModeForRule(SGIdentityRule());
    if (mode == SGModeUnavailable) return NO;
    return ((BOOL (*)(id, SEL))SGIdentityOriginalMultitaskingSupported)(device, selector);
}

static NSDictionary *SGProtectedRegionRule(void) {
    NSDictionary *rule = SGRule(@"region");
    switch (SGModeForRule(rule)) {
        case SGModeNative: return nil;
        case SGModeUnavailable: return @{};
        case SGModeSpoof: return rule;
    }
}

static NSLocale *SGRegionLocaleValue(NSDictionary *rule) {
    NSString *identifier = rule[@"locale"];
    return [NSLocale localeWithLocaleIdentifier:identifier.length ? identifier : @"en_US_POSIX"];
}

static NSTimeZone *SGRegionTimeZoneValue(NSDictionary *rule) {
    NSString *name = rule[@"timeZone"];
    return [NSTimeZone timeZoneWithName:name.length ? name : @"UTC"] ?: [NSTimeZone timeZoneForSecondsFromGMT:0];
}

static NSCalendar *SGRegionCalendarValue(NSDictionary *rule) {
    NSString *identifier = rule[@"calendar"];
    NSCalendar *calendar = [NSCalendar calendarWithIdentifier:identifier.length ? identifier : NSCalendarIdentifierGregorian];
    if (!calendar) calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    calendar.locale = SGRegionLocaleValue(rule);
    calendar.timeZone = SGRegionTimeZoneValue(rule);
    return calendar;
}

static NSLocale *SGRegionCurrentLocale(id self, SEL selector) {
    NSDictionary *rule = SGProtectedRegionRule();
    if (!rule)
        return ((id (*)(id, SEL))SGRegionOriginalLocaleCurrent)(self, selector);
    return SGRegionLocaleValue(rule);
}
static NSLocale *SGRegionAutoupdatingLocale(id self, SEL selector) {
    NSDictionary *rule = SGProtectedRegionRule();
    if (!rule)
        return ((id (*)(id, SEL))SGRegionOriginalLocaleAuto)(self, selector);
    return SGRegionLocaleValue(rule);
}
static NSLocale *SGRegionSystemLocale(id self, SEL selector) {
    NSDictionary *rule = SGProtectedRegionRule();
    if (!rule)
        return ((id (*)(id, SEL))SGRegionOriginalLocaleSystem)(self, selector);
    return SGRegionLocaleValue(rule);
}
static NSArray<NSString *> *SGRegionPreferredLanguages(id self, SEL selector) {
    NSDictionary *rule = SGProtectedRegionRule();
    if (!rule)
        return ((id (*)(id, SEL))SGRegionOriginalPreferredLanguages)(self, selector);
    NSLocale *locale = SGRegionLocaleValue(rule);
    NSString *language = locale.languageCode;
    if (!language.length) return @[@"en-US"];
    NSMutableArray<NSString *> *components = [NSMutableArray arrayWithObject:language];
    if (locale.scriptCode.length) [components addObject:locale.scriptCode];
    if (locale.countryCode.length) [components addObject:locale.countryCode];
    return @[[components componentsJoinedByString:@"-"]];
}
static NSTimeZone *SGRegionSystemTimeZone(id self, SEL selector) {
    NSDictionary *rule = SGProtectedRegionRule();
    if (!rule)
        return ((id (*)(id, SEL))SGRegionOriginalTimeZoneSystem)(self, selector);
    return SGRegionTimeZoneValue(rule);
}
static NSTimeZone *SGRegionDefaultTimeZone(id self, SEL selector) {
    NSDictionary *rule = SGProtectedRegionRule();
    if (!rule)
        return ((id (*)(id, SEL))SGRegionOriginalTimeZoneDefault)(self, selector);
    return SGRegionTimeZoneValue(rule);
}
static NSTimeZone *SGRegionLocalTimeZone(id self, SEL selector) {
    NSDictionary *rule = SGProtectedRegionRule();
    if (!rule)
        return ((id (*)(id, SEL))SGRegionOriginalTimeZoneLocal)(self, selector);
    return SGRegionTimeZoneValue(rule);
}
static NSCalendar *SGRegionCurrentCalendar(id self, SEL selector) {
    NSDictionary *rule = SGProtectedRegionRule();
    if (!rule)
        return ((id (*)(id, SEL))SGRegionOriginalCalendarCurrent)(self, selector);
    return SGRegionCalendarValue(rule);
}
static NSCalendar *SGRegionAutoupdatingCalendar(id self, SEL selector) {
    NSDictionary *rule = SGProtectedRegionRule();
    if (!rule)
        return ((id (*)(id, SEL))SGRegionOriginalCalendarAuto)(self, selector);
    return SGRegionCalendarValue(rule);
}

void SGInstallIdentityHooks(void) {
    Class device = NSClassFromString(@"UIDevice");
    if (!device) {
        SGRegisterModule(@"deviceInfo", @"unavailable", @[]);
        SGRegisterModule(@"region", @"unavailable", @[]);
        return;
    }
    NSMutableArray<NSString *> *entries = [NSMutableArray new];
    struct {
        SEL selector;
        IMP replacement;
        IMP *original;
        const char *encoding;
        NSString *name;
    } methods[] = {
        {@selector(name), (IMP)SGIdentityName, &SGIdentityOriginalName, "@16@0:8", @"UIDevice name"},
        {@selector(model), (IMP)SGIdentityModel, &SGIdentityOriginalModel, "@16@0:8", @"UIDevice model"},
        {@selector(systemName), (IMP)SGIdentitySystemName, &SGIdentityOriginalSystemName, "@16@0:8", @"UIDevice systemName"},
        {@selector(systemVersion), (IMP)SGIdentitySystemVersion, &SGIdentityOriginalSystemVersion, "@16@0:8", @"UIDevice systemVersion"},
        {@selector(localizedModel), (IMP)SGIdentityLocalizedModel, &SGIdentityOriginalLocalizedModel, "@16@0:8", @"UIDevice localizedModel"},
        {@selector(identifierForVendor), (IMP)SGIdentityVendorID, &SGIdentityOriginalVendorID, "@16@0:8", @"UIDevice identifierForVendor"},
        {@selector(userInterfaceIdiom), (IMP)SGIdentityUserInterfaceIdiom, &SGIdentityOriginalUserInterfaceIdiom, "q16@0:8", @"UIDevice userInterfaceIdiom"},
        {@selector(isMultitaskingSupported), (IMP)SGIdentityMultitaskingSupported, &SGIdentityOriginalMultitaskingSupported, "B16@0:8", @"UIDevice multitaskingSupported"},
    };
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(*methods); i++) {
        Method method = class_getInstanceMethod(device, methods[i].selector);
        if (!method || strcmp(method_getTypeEncoding(method), methods[i].encoding)) continue;
        if (SGInstallInstanceHook(device, methods[i].selector, methods[i].replacement, methods[i].original))
            [entries addObject:methods[i].name];
    }
    SGRegisterModule(@"deviceInfo", entries.count ? @"partial" : @"unavailable", entries);

    NSMutableArray<NSString *> *regionEntries = [NSMutableArray new];
    Class locale = NSClassFromString(@"NSLocale");
    if (locale) {
        struct { SEL selector; IMP replacement; IMP *original; NSString *name; } methods[] = {
            {@selector(currentLocale), (IMP)SGRegionCurrentLocale, &SGRegionOriginalLocaleCurrent, @"NSLocale currentLocale"},
            {@selector(autoupdatingCurrentLocale), (IMP)SGRegionAutoupdatingLocale, &SGRegionOriginalLocaleAuto, @"NSLocale autoupdatingCurrentLocale"},
            {@selector(systemLocale), (IMP)SGRegionSystemLocale, &SGRegionOriginalLocaleSystem, @"NSLocale systemLocale"},
            {@selector(preferredLanguages), (IMP)SGRegionPreferredLanguages, &SGRegionOriginalPreferredLanguages, @"NSLocale preferredLanguages"},
        };
        for (NSUInteger i = 0; i < sizeof(methods) / sizeof(*methods); i++) {
            Method method = class_getClassMethod(locale, methods[i].selector);
            if (method && !strcmp(method_getTypeEncoding(method), "@16@0:8") &&
                SGInstallClassHook(locale, methods[i].selector, methods[i].replacement, methods[i].original))
                [regionEntries addObject:methods[i].name];
        }
    }
    Class timeZone = NSClassFromString(@"NSTimeZone");
    if (timeZone) {
        struct { SEL selector; IMP replacement; IMP *original; NSString *name; } methods[] = {
            {@selector(systemTimeZone), (IMP)SGRegionSystemTimeZone, &SGRegionOriginalTimeZoneSystem, @"NSTimeZone systemTimeZone"},
            {@selector(defaultTimeZone), (IMP)SGRegionDefaultTimeZone, &SGRegionOriginalTimeZoneDefault, @"NSTimeZone defaultTimeZone"},
            {@selector(localTimeZone), (IMP)SGRegionLocalTimeZone, &SGRegionOriginalTimeZoneLocal, @"NSTimeZone localTimeZone"},
        };
        for (NSUInteger i = 0; i < sizeof(methods) / sizeof(*methods); i++) {
            Method method = class_getClassMethod(timeZone, methods[i].selector);
            if (method && !strcmp(method_getTypeEncoding(method), "@16@0:8") &&
                SGInstallClassHook(timeZone, methods[i].selector, methods[i].replacement, methods[i].original))
                [regionEntries addObject:methods[i].name];
        }
    }
    Class calendar = NSClassFromString(@"NSCalendar");
    if (calendar) {
        struct { SEL selector; IMP replacement; IMP *original; NSString *name; } methods[] = {
            {@selector(currentCalendar), (IMP)SGRegionCurrentCalendar, &SGRegionOriginalCalendarCurrent, @"NSCalendar currentCalendar"},
            {@selector(autoupdatingCurrentCalendar), (IMP)SGRegionAutoupdatingCalendar, &SGRegionOriginalCalendarAuto, @"NSCalendar autoupdatingCurrentCalendar"},
        };
        for (NSUInteger i = 0; i < sizeof(methods) / sizeof(*methods); i++) {
            Method method = class_getClassMethod(calendar, methods[i].selector);
            if (method && !strcmp(method_getTypeEncoding(method), "@16@0:8") &&
                SGInstallClassHook(calendar, methods[i].selector, methods[i].replacement, methods[i].original))
                [regionEntries addObject:methods[i].name];
        }
    }
    SGRegisterModule(@"region", regionEntries.count ? @"partial" : @"unavailable", regionEntries);
}
