#import "SGCapability.h"

typedef NS_ENUM(NSUInteger, SGDeviceReading) {
    SGDeviceReadingBattery,
    SGDeviceReadingProximity,
    SGDeviceReadingOrientation,
    SGDeviceReadingThermal,
    SGDeviceReadingLowPower,
    SGDeviceReadingBrightness,
};

typedef SGCapability (*SGDeviceMethodCapability)(Class cls, SEL selector, const char *result,
                                                NSUInteger count, const char *const *arguments);

FOUNDATION_EXPORT SGCapability SGDeviceReadingCapability(Class cls, SGDeviceReading reading,
                                                       SGDeviceMethodCapability methodCapability);
