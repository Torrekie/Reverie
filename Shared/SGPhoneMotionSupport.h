#import <Foundation/Foundation.h>

typedef NS_ENUM(NSUInteger, SGPhoneMotionKind) {
    SGPhoneMotionAcceleration,
    SGPhoneMotionGyro,
    SGPhoneMotionMagnetometer,
    SGPhoneMotionFusion,
};

#define SG_PHONE_MOTION_START_NAMES "startAccelerometerUpdates", "startGyroUpdates", "startMagnetometerUpdates", "startDeviceMotionUpdates"
#define SG_PHONE_MOTION_HANDLER_NAMES "startAccelerometerUpdatesToQueue:withHandler:", "startGyroUpdatesToQueue:withHandler:", "startMagnetometerUpdatesToQueue:withHandler:", "startDeviceMotionUpdatesToQueue:withHandler:"
#define SG_PHONE_MOTION_STOP_NAMES "stopAccelerometerUpdates", "stopGyroUpdates", "stopMagnetometerUpdates", "stopDeviceMotionUpdates"
#define SG_PHONE_MOTION_DATA_NAMES "accelerometerData", "gyroData", "magnetometerData", "deviceMotion"
#define SG_PHONE_MOTION_AVAILABLE_NAMES "isAccelerometerAvailable", "isGyroAvailable", "isMagnetometerAvailable", "isDeviceMotionAvailable"
#define SG_PHONE_MOTION_ACTIVE_NAMES "isAccelerometerActive", "isGyroActive", "isMagnetometerActive", "isDeviceMotionActive"
#define SG_PHONE_MOTION_SET_INTERVAL_NAMES "setAccelerometerUpdateInterval:", "setGyroUpdateInterval:", "setMagnetometerUpdateInterval:", "setDeviceMotionUpdateInterval:"

typedef BOOL (*SGPhoneMotionMethodMatches)(Class, SEL, const char *, NSUInteger, const char *const *);

FOUNDATION_EXPORT BOOL SGPhoneMotionLifecycleMatches(Class manager, SGPhoneMotionKind kind,
                                                    SGPhoneMotionMethodMatches matches);
