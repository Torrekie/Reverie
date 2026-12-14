#import <CoreLocation/CoreLocation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT BOOL SGPrepareHeadingSampleFactory(void);
FOUNDATION_EXPORT CLHeading * _Nullable SGCreateHeadingSample(NSDictionary *rule, NSDate *timestamp);

NS_ASSUME_NONNULL_END
