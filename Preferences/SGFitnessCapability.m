#import "SGFitnessCapability.h"
#import "SGCapabilityProbe.h"
#import <CoreMotion/CoreMotion.h>
#include <string.h>

static const char SGFitnessCoreMotionPath[] = "/System/Library/Frameworks/CoreMotion.framework/CoreMotion";

static SGCapability SGFitnessMethod(Class cls, const char *name, const char *result, NSUInteger count,
                                    const char *const *arguments) {
    if (cls) {
        const char *owner = class_getImageName(cls);
        if (!owner || strcmp(owner, SGFitnessCoreMotionPath)) return SGCapabilityUnconfirmed;
    }
    return SGSystemMethodCapability(cls, SGFitnessCoreMotionPath, name, result, count, arguments);
}

static SGCapability SGFitnessGetters(Class sample, const char *const *names, NSUInteger count, const char *result) {
    SGCapability capability = SGCapabilityPresent;
    for (NSUInteger i = 0; i < count; i++) {
        SGCapability getter = SGFitnessMethod(sample, names[i], result, 0, NULL);
        capability = MIN(capability, getter);
    }
    return capability;
}

// A usable entry may still require a companion method or sample class.
static SGCapability SGFitnessDependentPath(SGCapability entry, SGCapability dependency) {
    return entry == SGCapabilityPresent ? MAX(dependency, SGCapabilityIncompatible) : entry;
}

static SGCapability SGFitnessLifecycle(Class manager, const char *start, NSUInteger count,
                                       const char *const *arguments, const char *stop) {
    SGCapability startCapability = SGFitnessMethod(manager, start, @encode(void), count, arguments);
    SGCapability stopCapability = SGFitnessMethod(manager, stop, @encode(void), 0, NULL);
    return SGFitnessDependentPath(startCapability, stopCapability);
}

SGFitnessCapabilities SGReadFitnessCapabilities(void) {
    static void *image;
    SGCapability framework = SGSystemFramework(&image, SGFitnessCoreMotionPath);
    if (framework != SGCapabilityPresent)
        return (SGFitnessCapabilities){
            .pedometer = framework, .legacySteps = framework, .pedometerEvents = framework,
            .pedometerHistory = framework, .legacyStepsHistory = framework,
            .activity = framework, .activityHistory = framework,
        };

    Class pedometer = objc_lookUpClass("CMPedometer");
    Class legacy = objc_lookUpClass("CMStepCounter");
    Class activity = objc_lookUpClass("CMMotionActivityManager");
    const char *update[] = {@encode(id), "@?"};
    const char *legacyUpdate[] = {@encode(id), @encode(NSInteger), "@?"};
    const char *events[] = {"@?"};
    const char *pedometerQuery[] = {@encode(id), @encode(id), "@?"};
    const char *queuedQuery[] = {@encode(id), @encode(id), @encode(id), "@?"};

    SGFitnessCapabilities capabilities = {
        .pedometer = SGFitnessLifecycle(pedometer, "startPedometerUpdatesFromDate:withHandler:",
            2, update, "stopPedometerUpdates"),
        .legacySteps = SGFitnessLifecycle(legacy, "startStepCountingUpdatesToQueue:updateOn:withHandler:",
            3, legacyUpdate, "stopStepCountingUpdates"),
        .pedometerEvents = SGFitnessLifecycle(pedometer, "startPedometerEventUpdatesWithHandler:",
            1, events, "stopPedometerEventUpdates"),
        .activity = SGFitnessLifecycle(activity, "startActivityUpdatesToQueue:withHandler:",
            2, update, "stopActivityUpdates"),
    };

    // The derived motion installer requires all public sample getters before
    // hooking live or historical delivery for these two object-based APIs.
    Class stepsSample = objc_lookUpClass("CMPedometerData");
    static const char *const stepsGetters[] = {
        "startDate", "endDate", "numberOfSteps", "distance", "floorsAscended", "floorsDescended",
        "currentPace", "currentCadence", "averageActivePace",
    };
    SGCapability stepsSampleCapability = SGFitnessGetters(stepsSample, stepsGetters,
        sizeof(stepsGetters) / sizeof(*stepsGetters), @encode(id));
    capabilities.pedometer = SGFitnessDependentPath(capabilities.pedometer, stepsSampleCapability);

    Class activitySample = objc_lookUpClass("CMMotionActivity");
    static const char *const activityFlags[] = {"unknown", "stationary", "walking", "running", "automotive", "cycling"};
    SGCapability flags = SGFitnessGetters(activitySample, activityFlags,
        sizeof(activityFlags) / sizeof(*activityFlags), @encode(BOOL));
    SGCapability startDate = SGFitnessMethod(activitySample, "startDate", @encode(id), 0, NULL);
    SGCapability timestamp = SGFitnessMethod(activitySample, "timestamp", @encode(NSTimeInterval), 0, NULL);
    SGCapability confidence = SGFitnessMethod(activitySample, "confidence", @encode(CMMotionActivityConfidence), 0, NULL);
    SGCapability activitySampleCapability = MIN(MIN(flags, startDate), MIN(timestamp, confidence));
    capabilities.activity = SGFitnessDependentPath(capabilities.activity, activitySampleCapability);

    capabilities.pedometerHistory = SGFitnessDependentPath(
        SGFitnessMethod(pedometer, "queryPedometerDataFromDate:toDate:withHandler:", @encode(void), 3, pedometerQuery),
        stepsSampleCapability);
    capabilities.legacyStepsHistory = SGFitnessMethod(legacy, "queryStepCountStartingFrom:to:toQueue:withHandler:",
        @encode(void), 4, queuedQuery);
    capabilities.activityHistory = SGFitnessDependentPath(
        SGFitnessMethod(activity, "queryActivityStartingFromDate:toDate:toQueue:withHandler:", @encode(void), 4, queuedQuery),
        activitySampleCapability);
    return capabilities;
}
