#import "SGCapability.h"
#import <objc/runtime.h>

typedef struct {
    SGCapability record;
    SGCapability query;
    SGCapability list;
    SGCapability factory;
} SGRecorderHistoryCapabilities;

typedef struct {
    __unsafe_unretained Class list;
    __unsafe_unretained Class sample;
    Method sampleInitializer;
} SGRecorderHistoryClasses;

// Call after loading CoreMotion. Settings supplies a metadata-only lookup.
FOUNDATION_EXPORT SGRecorderHistoryCapabilities SGInspectRecorderHistory(Class recorder,
    Method (*lookup)(Class, SEL), SGRecorderHistoryClasses *classes);
FOUNDATION_EXPORT NSArray<NSString *> *SGRecorderHistorySampleMethodNames(void);
