#import <Foundation/Foundation.h>
#import <CoreMotion/CMDeviceMotion.h>

// Shared by the device and headphone motion sources; the caller supplies its rule.
FOUNDATION_EXPORT CMDeviceMotion *SGMotionCreateMotion(NSDictionary *rule, CMAttitudeReferenceFrame frame);
FOUNDATION_EXPORT BOOL SGMotionHasSyntheticFusionBacking(id object);

// UIKit's older accelerometer starts a separate stream through private methods.
// Its public Core Motion calls must retain native lifecycle behavior.
FOUNDATION_EXPORT void SGMotionPerformNativeOperation(void (^operation)(void));
