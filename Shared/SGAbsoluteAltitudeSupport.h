#import "SGCapability.h"
#import <objc/runtime.h>

typedef struct {
    const char *name;
    const char *result;
    const char *argument;
} SGAbsoluteAltitudeMethodRequirement;

typedef struct {
    IMP initializer;
    Ivar timeField;
    __unsafe_unretained Class timeClass;
} SGAbsoluteAltitudeConstruction;

FOUNDATION_EXPORT BOOL SGDerivedDirectKeyMatches(Class sample, NSString *key, Ivar expected, Method (*lookup)(Class, SEL));

// The runtime installs replacements for the same instance methods inspected here.
FOUNDATION_EXPORT const SGAbsoluteAltitudeMethodRequirement SGAbsoluteAltitudeSampleMethods[];
FOUNDATION_EXPORT const char *const SGAbsoluteAltitudeTimeAccessors[];
FOUNDATION_EXPORT SGCapability SGAbsoluteAltitudeSampleCapability(Class sample, Class logItem,
    Method (*lookup)(Class, SEL), SGAbsoluteAltitudeConstruction *construction);
