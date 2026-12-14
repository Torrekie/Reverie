#import <Foundation/Foundation.h>
#import "SGFunctionRange.h"

NS_ASSUME_NONNULL_BEGIN

@interface SGSafariURLIdentity : NSObject
@property (nonatomic, readonly, copy) NSString *applicationIdentifier;
@property (nonatomic, readonly, copy) NSString *processPath;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

typedef struct {
    Class _Nullable browser;
    SEL _Nullable redirect;
    SEL _Nullable decide;
    SGFunctionRange decisionRange;
    BOOL fullRedirect;
} SGSafariURLNavigationHooks;

BOOL SGSafariURLPrepareIdentity(SGSafariURLNavigationHooks *hooks);
IMP _Nullable SGSafariURLRedirectCompletion(Class browser, SEL selector);
IMP _Nullable SGSafariURLExternalResultFactory(Class result, SEL selector);
IMP _Nullable SGSafariURLNavigationResultResolver(Class result, SEL selector);
IMP _Nullable SGSafariURLResultPropertyGetter(Class result, SEL selector, const char *type, const char *encoding);
IMP _Nullable SGSafariURLRedirectDialogFactory(SEL selector, Class _Nullable * _Nullable dialogClass);
IMP _Nullable SGSafariURLWorkspaceOpen(Class workspace, SEL selector);
IMP _Nullable SGSafariURLAppLinkStrategy(Class appLink, SEL selector);
IMP _Nullable SGSafariURLAppLinkMethod(Class appLink, SEL selector, const char *encoding);
IMP _Nullable SGSafariURLAppLinkURLGetter(Class appLink);
BOOL SGSafariURLCanObserveHostBackground(Class controller, SEL selector);
BOOL SGSafariURLCanObserveDisappearance(Class controller);
BOOL SGSafariURLCanObserveNavigationRequest(Class action, SEL selector);
BOOL SGSafariURLPrepareWebDecision(Class browser, SEL selector);
BOOL SGSafariURLIsWebDecision(id receiver, id webController, const void *caller);
// Read the service controller on its UI thread after preparation succeeds.
NSURL * _Nullable SGSafariURLResolvedURL(id _Nullable result);
BOOL SGSafariURLIsAuthenticationCallback(id receiver, NSURL *URL);
SGSafariURLIdentity * _Nullable SGSafariURLCaptureIdentity(id receiver);
BOOL SGSafariURLIdentityIsCurrent(SGSafariURLIdentity *identity, id receiver);

NS_ASSUME_NONNULL_END
