#import <CoreLocation/CoreLocation.h>
#import "../Shared/SGLocationSampleSupport.h"

@interface SGLocationAuthorization : NSObject
@property(atomic) BOOL nativeLocationDenied;
- (void)observeNativeLocationDenied:(BOOL)denied onlyIfUnobserved:(BOOL)onlyIfUnobserved;
@end

FOUNDATION_EXPORT void SGInstallLocationReadHooks(const void *visitImage);
FOUNDATION_EXPORT void SGLocationMarkNativeObject(id object);
FOUNDATION_EXPORT void SGLocationMarkNativeObjectWithAuthorization(id object, SGLocationAuthorization *authorization);
FOUNDATION_EXPORT BOOL SGLocationAuthorizationBlocksNativeLocation(SGLocationAuthorization *authorization, NSDictionary *rule);
FOUNDATION_EXPORT CLLocation *SGLocationCreateFixedLocation(NSDictionary *rule, NSDate *timestamp);
FOUNDATION_EXPORT CLHeading *SGLocationCreateFixedHeading(NSDictionary *rule, NSDate *timestamp);
FOUNDATION_EXPORT CLVisit *SGLocationCreateFixedVisit(NSDictionary *rule, NSDate *arrival);
FOUNDATION_EXPORT CLVisit *SGLocationCreateUnavailableVisit(void);
