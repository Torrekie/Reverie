#import "../Shared/SGCapability.h"

typedef struct {
    SGCapability pedometer;
    SGCapability legacySteps;
    SGCapability pedometerEvents;
    SGCapability pedometerHistory;
    SGCapability legacyStepsHistory;
    SGCapability activity;
    SGCapability activityHistory;
} SGFitnessCapabilities;

SGFitnessCapabilities SGReadFitnessCapabilities(void);
