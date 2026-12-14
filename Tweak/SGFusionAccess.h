#import <Foundation/Foundation.h>
#import <CoreMotion/CMAttitude.h>

FOUNDATION_EXPORT void SGInstallFusionReadHooks(void);
FOUNDATION_EXPORT void SGFusionMarkNativeObject(id object, CMAttitudeReferenceFrame frame);
