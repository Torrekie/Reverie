#import "SGCapability.h"
#import <objc/runtime.h>

#define SG_DIRECT_PRESSURE_START_NAMES "startAmbientPressureUpdates", "startCompensatedAmbientPressureUpdates"
#define SG_DIRECT_PRESSURE_HANDLER_NAMES "startAmbientPressureUpdatesToQueue:withHandler:", "startCompensatedAmbientPressureUpdatesToQueue:withHandler:"
#define SG_DIRECT_PRESSURE_REGISTRATION_NAMES "startAmbientPressureUpdatesPrivateToQueue:withHandler:", "startCompensatedAmbientPressureUpdatesPrivateToQueue:withHandler:"
#define SG_DIRECT_PRESSURE_STOP_NAMES "stopAmbientPressureUpdates", "stopCompensatedAmbientPressureUpdates"
#define SG_DIRECT_PRESSURE_DATA_NAMES "ambientPressureData", "compensatedAmbientPressureData"
#define SG_DIRECT_PRESSURE_ACTIVE_NAMES "isAmbientPressureActive", "isCompensatedAmbientPressureActive"
#define SG_DIRECT_PRESSURE_SET_INTERVAL_NAMES "setAmbientPressureUpdateInterval:", "setCompensatedAmbientPressureUpdateInterval:"

typedef struct { float pressure, temperature; } SGMotionPressureStorage;
typedef struct { double pressure, temperature; } SGMotionPressureReading;
typedef Method (*SGPressureMethodLookup)(Class, SEL);

typedef struct {
    __unsafe_unretained Class sampleClass;
    SEL initializer;
    IMP constructor;
    const void *image;
    SEL aggregate;
    SEL pressure;
    SEL temperature;
} SGDirectPressureSample;

// A resolved stream handles polling. Nonnull callbacks require their own delivery contract.
FOUNDATION_EXPORT BOOL SGResolveDirectPressureStream(Class manager, BOOL compensated, IMP *interval,
                                                     SEL *intervalSelector, Method *registration);
// The producer can use a verified constructor even when readers are unknown.
// YES requires timestamp and either the aggregate or both measurement getters.
FOUNDATION_EXPORT BOOL SGResolveDirectPressureSample(SGDirectPressureSample *sample);

// Independent polling needs both a native getter and readers for retained samples.
FOUNDATION_EXPORT BOOL SGDirectPressureGetterMatches(Class manager, SEL getter, const void *image,
                                                      SGPressureMethodLookup lookup);
FOUNDATION_EXPORT BOOL SGDirectPressureRetainedReadsMatch(const SGDirectPressureSample *sample,
                                                         SGPressureMethodLookup lookup);

// Call after loading Core Motion, with a metadata-only method lookup.
FOUNDATION_EXPORT SGCapability SGDirectPressureCapability(SGPressureMethodLookup lookup);
