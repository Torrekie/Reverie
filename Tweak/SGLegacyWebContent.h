#import <Foundation/Foundation.h>
#import "SGWebMedia.h"

#define SGWebContentServicePath "/System/Library/Frameworks/WebKit.framework/XPCServices/com.apple.WebKit.WebContent.xpc"
#define SGWebContentExecutablePath SGWebContentServicePath "/com.apple.WebKit.WebContent"

typedef NS_ENUM(NSUInteger, SGWebContentSensors) {
    SGWebContentSensorsNone,
    SGWebContentSensorsMotion,
    SGWebContentSensorsMedia,
};

FOUNDATION_EXPORT SGWebContentSensors SGWebContentServiceScope(NSBundle *bundle);
FOUNDATION_EXPORT BOOL SGInstallWebContentBootstrap(SGWebContentSensors scope,
    void (^ownerReady)(NSString *, SGWebContentSensors, const SGWebMediaPage *));
