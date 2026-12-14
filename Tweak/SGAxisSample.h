#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// The three kinds match the device motion source: acceleration, gyro, magnetic field.
FOUNDATION_EXPORT BOOL SGPrepareAxisSampleFactory(NSUInteger kind);
FOUNDATION_EXPORT id _Nullable SGCreateAxisSample(NSUInteger kind, NSDictionary *rule, NSTimeInterval timestamp);

NS_ASSUME_NONNULL_END
