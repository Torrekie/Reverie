#import <Foundation/Foundation.h>
#import <CoreMotion/CMDeviceMotion.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT BOOL SGPrepareFusionSampleFactory(void);
FOUNDATION_EXPORT CMDeviceMotion * _Nullable SGCreateFusionSample(NSDictionary *rule,
    CMAttitudeReferenceFrame frame, NSTimeInterval timestamp);
FOUNDATION_EXPORT CMAttitude * _Nullable SGCreateNativeAttitude(CMQuaternion quaternion);

NS_ASSUME_NONNULL_END
