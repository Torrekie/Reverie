#import "SGDeviceReadingSupport.h"
#import <objc/runtime.h>
#import <CoreGraphics/CoreGraphics.h>

typedef struct {
    const char *name;
    const char *result;
    BOOL takesBoolean;
} SGDeviceMethodRequirement;

SGCapability SGDeviceReadingCapability(Class cls, SGDeviceReading reading,
                                       SGDeviceMethodCapability methodCapability) {
    static const SGDeviceMethodRequirement requirements[][4] = {
        [SGDeviceReadingBattery] = {
            {"batteryLevel", @encode(float), NO},
            {"batteryState", @encode(NSInteger), NO},
            {"isBatteryMonitoringEnabled", @encode(BOOL), NO},
            {"setBatteryMonitoringEnabled:", @encode(void), YES},
        },
        [SGDeviceReadingProximity] = {
            {"proximityState", @encode(BOOL), NO},
            {"isProximityMonitoringEnabled", @encode(BOOL), NO},
            {"setProximityMonitoringEnabled:", @encode(void), YES},
        },
        [SGDeviceReadingOrientation] = {
            {"orientation", @encode(NSInteger), NO},
            {"isGeneratingDeviceOrientationNotifications", @encode(BOOL), NO},
            {"beginGeneratingDeviceOrientationNotifications", @encode(void), NO},
            {"endGeneratingDeviceOrientationNotifications", @encode(void), NO},
        },
        [SGDeviceReadingThermal] = {{"thermalState", @encode(NSInteger), NO}},
        [SGDeviceReadingLowPower] = {{"isLowPowerModeEnabled", @encode(BOOL), NO}},
        [SGDeviceReadingBrightness] = {{"brightness", @encode(CGFloat), NO}},
    };
    if (reading >= sizeof(requirements) / sizeof(*requirements)) return SGCapabilityUnconfirmed;
    SGCapability weakest = SGCapabilityPresent, strongest = SGCapabilityAbsent;
    if (reading == SGDeviceReadingBrightness) {
        SGCapability mainScreen = methodCapability(object_getClass(cls), sel_registerName("mainScreen"), @encode(id), 0, NULL);
        weakest = strongest = mainScreen;
    }
    const char *const booleanArgument[] = {@encode(BOOL)};
    for (NSUInteger i = 0; i < sizeof(requirements[reading]) / sizeof(**requirements); i++) {
        SGDeviceMethodRequirement method = requirements[reading][i];
        if (!method.name) break;
        SGCapability state = methodCapability(cls, sel_registerName(method.name), method.result,
            method.takesBoolean ? 1 : 0, method.takesBoolean ? booleanArgument : NULL);
        weakest = MIN(weakest, state);
        strongest = MAX(strongest, state);
    }
    if (strongest == SGCapabilityAbsent) return SGCapabilityAbsent;
    // Every member is required. A known missing dependency rules out the
    // group even when some other members cannot be confirmed.
    return weakest == SGCapabilityAbsent ? SGCapabilityIncompatible : weakest;
}
