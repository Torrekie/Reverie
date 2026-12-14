#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct {
    Class _Nonnull resultClass;
    Class _Nullable browserClass;
    Class _Nullable workspaceClass;
    Class _Nonnull tabClass;
    SEL _Nonnull resolve;
    BOOL canEditURL;
    SEL _Nullable gate;
    SEL _Nullable open;
    Class _Nullable dialogClass;
    SEL _Nullable dialog;
    SEL _Nullable tabSetActive;
    SEL _Nullable tabNavigation;
} SGStandaloneSafariHooks;

typedef struct {
    Class _Nonnull appLinkClass;
    SEL _Nonnull strategy;
    SEL _Nullable open;
    BOOL canEditURL;
} SGStandaloneSafariAppLinkHooks;

@interface SGStandaloneSafariIdentity : NSObject
@property (nonatomic, readonly, weak) UIViewController * _Nullable controller;
@property (nonatomic, readonly, weak) UIWindow * _Nullable window;
@property (nonatomic, readonly, weak) id _Nullable scene;
@property (nonatomic, readonly, weak) id _Nullable tab;
- (BOOL)isCurrent;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

BOOL SGStandaloneSafariResolveHooks(SGStandaloneSafariHooks *hooks);
BOOL SGStandaloneSafariResolveAppLinkHooks(SGStandaloneSafariAppLinkHooks *hooks);
// The remaining entry points use the method bindings from successful preparation.
BOOL SGStandaloneSafariFromNavigationImage(const void * _Nullable returnAddress);
NSInteger SGStandaloneSafariResultType(id _Nullable result);
// The matched direct opener receives external routes without an LSAppLink.
NSURL * _Nullable SGStandaloneSafariExternalURL(id _Nullable result);
id _Nullable SGStandaloneSafariExternalApplication(id _Nullable result);
id _Nullable SGStandaloneSafariResolveEditedURL(NSURL *url);
SGStandaloneSafariIdentity * _Nullable SGStandaloneSafariCaptureIdentity(id browser, id tab);

id _Nullable SGStandaloneSafariAppLinkForResult(id _Nullable result);
NSURL * _Nullable SGStandaloneSafariAppLinkURL(id _Nullable appLink);
id _Nullable SGStandaloneSafariCreateAppLink(NSURL *url);
SGStandaloneSafariIdentity * _Nullable SGStandaloneSafariCaptureNavigationIdentity(id tab, UIView *webView);

NS_ASSUME_NONNULL_END
