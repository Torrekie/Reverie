#import <UIKit/UIKit.h>
#import "SGCheckController.h"
#import "SGScreenCaptureCheck.h"
#import "SGProbe.h"

#ifndef SG_CHECK_BUNDLE_IDENTIFIER
#import "SGCheckIdentity.h"
#endif

__attribute__((used, section("__TEXT,__reverie_appid")))
static const char SGCheckLinkedBundleIdentifier[] = SG_CHECK_BUNDLE_IDENTIFIER;

@interface SGCheckAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation SGCheckAppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    [SGScreenCaptureCheck discardInterruptedMovie];
    [SGProbe discardInterruptedDocumentScanExport];
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [[UINavigationController alloc] initWithRootViewController:[SGCheckController new]];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(SGCheckAppDelegate.class));
    }
}
