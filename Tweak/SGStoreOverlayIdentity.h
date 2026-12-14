#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface SGStoreOverlayIdentity : NSObject
@property (nonatomic, readonly, copy) NSString *applicationIdentifier;
@property (nonatomic, readonly, copy) NSString *processPath;
@property (nonatomic, readonly, weak) UIViewController *controller;
@property (nonatomic, readonly, weak) UIWindow *window;
- (BOOL)isCurrent;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

BOOL SGStoreOverlayResolveBindingHook(Class _Nullable * _Nonnull provider, SEL _Nullable * _Nonnull configure);
BOOL SGStoreOverlayResolveTapHooks(Class _Nullable * _Nonnull view, SEL _Nullable * _Nonnull tap,
                                  Class _Nullable * _Nonnull workspace, SEL _Nullable * _Nonnull open,
                                  const void * _Nullable * _Nonnull serviceImage);
Class _Nullable SGStoreOverlayResolveLifecycle(SEL _Nullable * _Nonnull background, SEL _Nullable * _Nonnull hide);

typedef struct {
    __unsafe_unretained Class offerPresenter;
    __unsafe_unretained Class stateCenter;
    __unsafe_unretained Class offer;
    __unsafe_unretained Class workspace;
    __unsafe_unretained Class launchWorkspace;
    SEL performOfferAction;
    SEL performAction;
    SEL performFallback;
    SEL openURL;
    SEL launchURL;
    const void *componentsImage;
    id _Nullable (* _Nonnull centerWorkspace)(id, SEL);
} SGStoreOverlayFallbackHooks;

BOOL SGStoreOverlayResolveFallbackHooks(SGStoreOverlayFallbackHooks *hooks);
// The provider's configuration callback supplies both objects on the main thread.
void SGStoreOverlayBindView(id _Nullable view, id _Nullable context);
void SGStoreOverlayInvalidateRequests(id controller);
BOOL SGStoreOverlayURLIsProductURL(NSURL * _Nullable URL);
SGStoreOverlayIdentity * _Nullable SGStoreOverlayCaptureTapIdentity(id view);
SGStoreOverlayIdentity * _Nullable SGStoreOverlayIdentityForTap(id view, NSURL *URL, NSDictionary * _Nullable options,
                                                                SGStoreOverlayIdentity * _Nullable tapIdentity);
SGStoreOverlayIdentity * _Nullable SGStoreOverlayIdentityForOfferPresenter(id offerPresenter);

NS_ASSUME_NONNULL_END
