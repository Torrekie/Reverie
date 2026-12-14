#import "SGStoreOverlayIdentity.h"
#import "SGAppCaller.h"
#import "SGRuntime.h"
#import "../Shared/SGAppListSupport.h"
#import <dlfcn.h>
#import <limits.h>
#import <mach/message.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <objc/runtime.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static const char SGStoreOverlayServicePath[] =
    "/System/Library/PrivateFrameworks/AppStoreOverlays.framework/PlugIns/AppStoreOverlaysService.appex/AppStoreOverlaysService";
static const char SGStoreOverlayComponentsPath[] = "/System/Library/PrivateFrameworks/AppStoreComponents.framework/AppStoreComponents";
static const char SGStoreOverlayCoreServicesPath[] = "/System/Library/Frameworks/CoreServices.framework/CoreServices";

// Apple's Security/SecTask.h declares this opaque CF type and the two
// Create/Copy functions below. Both results are owned by the caller.
typedef struct __SecTask *SGStoreOverlayTaskRef;

static Class SGStoreOverlayProvider, SGStoreOverlayView, SGStoreOverlayWorkspace;
static Class SGStoreOverlayContext, SGStoreOverlayController, SGStoreOverlayPresenter, SGStoreOverlayContent;
static Class SGStoreOverlayApplicationProxy;
static SEL SGStoreOverlayConfigure;
static const struct mach_header_64 *SGStoreOverlayExecutable;
static NSString *SGStoreOverlayPayloadKey;
static char SGStoreOverlayBindingKey, SGStoreOverlayRequestGenerationKey;
static BOOL SGStoreOverlayIdentityReady;
static SGStoreOverlayFallbackHooks SGStoreOverlayFallback;
static Class SGStoreOverlayInnerView;

static SGStoreOverlayTaskRef (*SGStoreOverlayCreateTask)(CFAllocatorRef, audit_token_t);
static CFStringRef (*SGStoreOverlayCopySigningIdentifier)(SGStoreOverlayTaskRef, CFErrorRef *);
static NSXPCConnection *(*SGStoreOverlayGetConnection)(id, SEL);
static pid_t (*SGStoreOverlayGetPID)(id, SEL);
static audit_token_t (*SGStoreOverlayGetToken)(id, SEL);
static id (*SGStoreOverlayGetContextDelegate)(id, SEL);
static id (*SGStoreOverlayGetControllerContext)(id, SEL);
static id (*SGStoreOverlayGetCurrentPresenter)(id, SEL);
static id (*SGStoreOverlayGetPresenterContext)(id, SEL);
static id (*SGStoreOverlayGetLoadedOverlay)(id, SEL);
static id (*SGStoreOverlayGetContentView)(id, SEL);
static id (*SGStoreOverlayGetOfferObserver)(id, SEL);
static id (*SGStoreOverlayGetInnerOfferPresenter)(id, SEL);
static id (*SGStoreOverlayGetInnerDelegate)(id, SEL);
static id (*SGStoreOverlayGetContextHost)(id, SEL);
static id (*SGStoreOverlayGetProxy)(id, SEL, NSString *);
static BOOL (*SGStoreOverlayProxyIsInstalled)(id, SEL);
static NSString *(*SGStoreOverlayProxyIdentifier)(id, SEL);
static NSURL *(*SGStoreOverlayProxyBundleURL)(id, SEL);
static NSString *(*SGStoreOverlayProxyExecutablePath)(id, SEL);

@interface SGStoreOverlayBinding : NSObject
@property (nonatomic, weak) id context;
@end

@implementation SGStoreOverlayBinding
@end

@interface SGStoreOverlayIdentity ()
@property (nonatomic, readonly, weak) UIView *view;
@property (nonatomic, readonly, weak) id context;
@property (nonatomic, readonly, weak) id presenter;
@property (nonatomic, readonly, weak) id offerPresenter;
@property (nonatomic, readonly) BOOL tracksOfferPresenter;
@property (nonatomic, readonly, weak) NSXPCConnection *connection;
@property (nonatomic, readonly) audit_token_t token;
@property (nonatomic, readonly, strong, nullable) id requestGeneration;
- (instancetype)initWithView:(UIView *)view context:(id)context presenter:(id)presenter
                   controller:(UIViewController *)controller window:(UIWindow *)window
                   connection:(NSXPCConnection *)connection token:(audit_token_t)token
                   identifier:(NSString *)identifier path:(NSString *)path offerPresenter:(id)offerPresenter
            requestGeneration:(id _Nullable)requestGeneration;
@end

static const void *SGStoreOverlayCodeAddress(const void *address) {
#if __has_feature(ptrauth_calls)
    return ptrauth_strip(address, ptrauth_key_function_pointer);
#else
    return address;
#endif
}

static void *SGStoreOverlaySecurityFunction(const char *name) {
    void *symbol = dlsym(RTLD_DEFAULT, name);
    Dl_info image = {0};
    if (!symbol || !dladdr(SGStoreOverlayCodeAddress(symbol), &image) || !image.dli_fname ||
        strcmp(image.dli_fname, "/System/Library/Frameworks/Security.framework/Security")) return NULL;
    const struct mach_header_64 *header = image.dli_fbase;
    return header && header->magic == MH_MAGIC_64 && header->filetype == MH_DYLIB ? symbol : NULL;
}

static BOOL SGStoreOverlayDylibContainsAddress(const void *address, const char *path) {
    Dl_info image = {0};
    if (!address || !dladdr(address, &image) || !image.dli_fname || strcmp(image.dli_fname, path)) return NO;
    const struct mach_header_64 *header = image.dli_fbase;
    return header && header->magic == MH_MAGIC_64 && header->filetype == MH_DYLIB;
}

static IMP SGStoreOverlayDeclaredMethod(Class cls, Class owner, BOOL classMethod, SEL selector,
                                        const char *encoding, const char *path) {
    const char *ownerImage = class_getImageName(owner);
    Class lookup = classMethod ? object_getClass(cls) : cls;
    Class declaring = classMethod ? object_getClass(owner) : owner;
    Method method = class_getInstanceMethod(lookup, selector);
    if (!method || !ownerImage || strcmp(ownerImage, path) ||
        method != class_getInstanceMethod(declaring, selector) ||
        method == class_getInstanceMethod(class_getSuperclass(declaring), selector) ||
        strcmp(method_getTypeEncoding(method), encoding)) return NULL;
    return method_getImplementation(method);
}

static IMP SGStoreOverlayOwnedMethod(Class cls, Class owner, BOOL classMethod, SEL selector,
                                     const char *encoding, const char *path) {
    IMP implementation = SGStoreOverlayDeclaredMethod(cls, owner, classMethod, selector, encoding, path);
    return SGStoreOverlayDylibContainsAddress(SGStoreOverlayCodeAddress((const void *)implementation), path) ? implementation : NULL;
}

static const struct mach_header_64 *SGStoreOverlayExecutableImage(void) {
    NSBundle *bundle = NSBundle.mainBundle;
    if (![bundle.bundleIdentifier isEqualToString:@"com.apple.AppStoreOverlays.ViewService"] ||
        ![bundle.executablePath isEqualToString:@(SGStoreOverlayServicePath)]) return NULL;
    char canonical[PATH_MAX];
    if (!realpath(bundle.executablePath.fileSystemRepresentation, canonical) ||
        strcmp(canonical, SGStoreOverlayServicePath)) return NULL;
    const struct mach_header_64 *image = (const struct mach_header_64 *)SGLoadedExecutableImageForPath(canonical);
    return image && image->magic == MH_MAGIC_64 && image->filetype == MH_EXECUTE ? image : NULL;
}

static IMP SGStoreOverlayServiceMethod(Class cls, BOOL classMethod, SEL selector, const char *encoding) {
    IMP implementation = SGStoreOverlayDeclaredMethod(cls, cls, classMethod, selector, encoding, SGStoreOverlayServicePath);
    Dl_info image = {0};
    if (!implementation || !dladdr(SGStoreOverlayCodeAddress((const void *)implementation), &image) ||
        image.dli_fbase != SGStoreOverlayExecutable) return NULL;
    return implementation;
}

static BOOL SGStoreOverlayPropertyMatches(Class cls, SEL selector, const char *type) {
    const char *name = sel_getName(selector);
    objc_property_t property = class_getProperty(cls, name);
    if (!property) return NO;
    char *declaredType = property_copyAttributeValue(property, "T");
    char *getter = property_copyAttributeValue(property, "G");
    BOOL matches = declaredType && !strcmp(declaredType, type) && !strcmp(getter ?: name, name);
    free(declaredType);
    free(getter);
    return matches;
}

static IMP SGStoreOverlayServiceGetter(Class cls, SEL selector, const char *type) {
    return SGStoreOverlayPropertyMatches(cls, selector, type) ? SGStoreOverlayServiceMethod(cls, NO, selector, "@16@0:8") : NULL;
}

static IMP SGStoreOverlayComponentsGetter(Class cls, const char *name, const char *type) {
    SEL selector = sel_registerName(name);
    return SGStoreOverlayPropertyMatches(cls, selector, type) ?
        SGStoreOverlayOwnedMethod(cls, cls, NO, selector, "@16@0:8", SGStoreOverlayComponentsPath) : NULL;
}

BOOL SGStoreOverlayResolveBindingHook(Class *provider, SEL *configure) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SGStoreOverlayExecutable = SGStoreOverlayExecutableImage();
        if (!SGStoreOverlayExecutable) return;

        SGStoreOverlayProvider = objc_lookUpClass("ASOServiceOverlayAppLockupProvider");
        SGStoreOverlayView = objc_lookUpClass("_TtC23AppStoreOverlaysService24ServiceOverlayLockupView");
        SGStoreOverlayWorkspace = objc_lookUpClass("LSApplicationWorkspace");
        SGStoreOverlayContext = objc_lookUpClass("ASOServiceContext");
        SGStoreOverlayController = objc_lookUpClass("ASOServiceOverlayViewController");
        SGStoreOverlayPresenter = objc_lookUpClass("ASOServiceOverlayPresenter");
        SGStoreOverlayContent = objc_lookUpClass("ASOServiceOverlay");
        SGStoreOverlayConfigure = sel_registerName("configureLockupView:forAppWithConfiguration:serviceContext:metricsReporter:");
        const char *coreServices = SGStoreOverlayCoreServicesPath;
        if (![SGStoreOverlayView isSubclassOfClass:UIView.class] || ![SGStoreOverlayController isSubclassOfClass:UIViewController.class] ||
            !SGStoreOverlayServiceMethod(SGStoreOverlayProvider, YES, SGStoreOverlayConfigure, "@48@0:8@16@24@32@40")) return;

        const char *foundation = "/System/Library/Frameworks/Foundation.framework/Foundation";
        Class context = NSExtensionContext.class;
        Class connection = NSXPCConnection.class;
        if (![SGStoreOverlayContext isSubclassOfClass:context]) return;
        SGStoreOverlayGetConnection = (void *)SGStoreOverlayOwnedMethod(SGStoreOverlayContext, context, NO,
            sel_registerName("_auxiliaryConnection"), "@16@0:8", foundation);
        SGStoreOverlayGetPID = (void *)SGStoreOverlayOwnedMethod(connection, connection, NO,
            @selector(processIdentifier), "i16@0:8", foundation);
        SGStoreOverlayGetToken = (void *)SGStoreOverlayOwnedMethod(connection, connection, NO,
            sel_registerName("auditToken"), "{?=[8I]}16@0:8", foundation);
        if (!SGStoreOverlayGetConnection || !SGStoreOverlayGetPID || !SGStoreOverlayGetToken) return;

        SEL serviceContext = sel_registerName("serviceContext");
        SGStoreOverlayGetContextDelegate = (void *)SGStoreOverlayServiceGetter(SGStoreOverlayContext,
            @selector(delegate), "@\"<ASOServiceContextDelegate>\"");
        SGStoreOverlayGetControllerContext = (void *)SGStoreOverlayServiceGetter(SGStoreOverlayController,
            serviceContext, "@\"ASOServiceContext\"");
        SGStoreOverlayGetCurrentPresenter = (void *)SGStoreOverlayServiceGetter(SGStoreOverlayController,
            sel_registerName("currentOverlayPresenter"), "@\"ASOServiceOverlayPresenter\"");
        SGStoreOverlayGetPresenterContext = (void *)SGStoreOverlayServiceGetter(SGStoreOverlayPresenter,
            serviceContext, "@\"ASOServiceContext\"");
        SGStoreOverlayGetLoadedOverlay = (void *)SGStoreOverlayServiceGetter(SGStoreOverlayPresenter,
            sel_registerName("loadedOverlay"), "@\"ASOServiceOverlay\"");
        SGStoreOverlayGetContentView = (void *)SGStoreOverlayServiceGetter(SGStoreOverlayContent,
            sel_registerName("contentView"), "@\"UIView<ASOServiceOverlayContentView>\"");
        if (!SGStoreOverlayGetContextDelegate || !SGStoreOverlayGetControllerContext || !SGStoreOverlayGetCurrentPresenter ||
            !SGStoreOverlayGetPresenterContext || !SGStoreOverlayGetLoadedOverlay || !SGStoreOverlayGetContentView) return;
        SGStoreOverlayGetContextHost = (void *)SGStoreOverlayServiceGetter(SGStoreOverlayContext,
            sel_registerName("hostBundleIdentifier"), "@\"NSString\"");

        SGAppListProxyIdentity identity = SGResolveAppListProxyIdentity();
        Class proxy = identity.proxy;
        Class bundleProxy = objc_lookUpClass("LSBundleProxy");
        if (!bundleProxy || ![proxy isSubclassOfClass:bundleProxy] || !identity.isInstalled || !identity.bundleIdentifier ||
            !SGAppListReadOnlyProperty(bundleProxy, "bundleURL", "@\"NSURL\"", "bundleURL") ||
            !SGAppListReadOnlyProperty(bundleProxy, "canonicalExecutablePath", "@\"NSString\"", "canonicalExecutablePath")) return;
        SGStoreOverlayApplicationProxy = proxy;
        SGStoreOverlayGetProxy = (void *)SGStoreOverlayOwnedMethod(proxy, proxy, YES,
            sel_registerName("applicationProxyForIdentifier:"), "@24@0:8@16", coreServices);
        SGStoreOverlayProxyIsInstalled = (void *)identity.isInstalled;
        SGStoreOverlayProxyIdentifier = (void *)identity.bundleIdentifier;
        SGStoreOverlayProxyBundleURL = (void *)SGStoreOverlayOwnedMethod(proxy, bundleProxy, NO,
            @selector(bundleURL), "@16@0:8", coreServices);
        SGStoreOverlayProxyExecutablePath = (void *)SGStoreOverlayOwnedMethod(proxy, bundleProxy, NO,
            sel_registerName("canonicalExecutablePath"), "@16@0:8", coreServices);
        if (!SGStoreOverlayGetProxy || !SGStoreOverlayProxyBundleURL || !SGStoreOverlayProxyExecutablePath) return;

        SGStoreOverlayCreateTask = SGStoreOverlaySecurityFunction("SecTaskCreateWithAuditToken");
        SGStoreOverlayCopySigningIdentifier = SGStoreOverlaySecurityFunction("SecTaskCopySigningIdentifier");
        SGStoreOverlayIdentityReady = SGStoreOverlayCreateTask && SGStoreOverlayCopySigningIdentifier;
    });
    if (!SGStoreOverlayIdentityReady) return NO;
    *provider = SGStoreOverlayProvider;
    *configure = SGStoreOverlayConfigure;
    return YES;
}

BOOL SGStoreOverlayResolveTapHooks(Class *view, SEL *tap, Class *workspace, SEL *open, const void **serviceImage) {
    if (!SGStoreOverlayIdentityReady) return NO;

    SEL tapSelector = sel_registerName("didTapOnOverlay");
    SEL openSelector = sel_registerName("openURL:withOptions:");
    if (!SGStoreOverlayServiceMethod(SGStoreOverlayView, NO, tapSelector, "v16@0:8") ||
        !SGStoreOverlayOwnedMethod(SGStoreOverlayWorkspace, SGStoreOverlayWorkspace, NO, openSelector,
            "B32@0:8@16@24", SGStoreOverlayCoreServicesPath)) return NO;

    const CFStringRef *payloadKey = dlsym(RTLD_DEFAULT, "LSOpenApplicationPayloadOptionsKey");
    if (!SGStoreOverlayDylibContainsAddress(payloadKey, SGStoreOverlayCoreServicesPath)) return NO;
    NSString *key = (__bridge NSString *)*payloadKey;
    if (![key isKindOfClass:NSString.class] || !key.length) return NO;

    SGStoreOverlayPayloadKey = key;
    *view = SGStoreOverlayView;
    *tap = tapSelector;
    *workspace = SGStoreOverlayWorkspace;
    *open = openSelector;
    *serviceImage = SGStoreOverlayExecutable;
    return YES;
}

Class SGStoreOverlayResolveLifecycle(SEL *background, SEL *hide) {
    if (!SGStoreOverlayIdentityReady) return Nil;
    SEL backgroundSelector = sel_registerName("hostDidEnterBackground"), hideSelector = sel_registerName("hideOverlayAnimated:");
    *background = SGStoreOverlayServiceMethod(SGStoreOverlayController, NO, backgroundSelector, "v16@0:8") ?
        backgroundSelector : NULL;
    *hide = SGStoreOverlayServiceMethod(SGStoreOverlayController, NO, hideSelector, "@20@0:8B16") ?
        hideSelector : NULL;
    return SGStoreOverlayController;
}

BOOL SGStoreOverlayResolveFallbackHooks(SGStoreOverlayFallbackHooks *hooks) {
    if (!SGStoreOverlayIdentityReady) return NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SGStoreOverlayFallbackHooks candidate = {
            .offerPresenter = objc_lookUpClass("ASCOfferPresenter"),
            .stateCenter = objc_lookUpClass("ASCAppOfferStateCenter"),
            .offer = objc_lookUpClass("ASCAppOffer"),
            .workspace = objc_lookUpClass("ASCWorkspace"),
            .launchWorkspace = SGStoreOverlayWorkspace,
            .performOfferAction = sel_registerName("performOfferAction"),
            .performAction = sel_registerName("performActionOfOffer:withActivity:"),
            .performFallback = sel_registerName("performFallbackActionForOffer:"),
            .openURL = sel_registerName("openURL:"),
            .launchURL = sel_registerName("openURL:configuration:completionHandler:")
        };
        SGStoreOverlayInnerView = objc_lookUpClass("ASCLockupView");
        const char *components = SGStoreOverlayComponentsPath;
        const char *offerImage = candidate.offer ? class_getImageName(candidate.offer) : NULL;
        IMP openURL = SGStoreOverlayOwnedMethod(candidate.workspace, candidate.workspace, NO, candidate.openURL,
            "@24@0:8@16", components);
        Dl_info image = {0};
        if (!offerImage || strcmp(offerImage, components) ||
            !SGStoreOverlayOwnedMethod(candidate.offerPresenter, candidate.offerPresenter, NO, candidate.performOfferAction,
                "v16@0:8", components) ||
            !SGStoreOverlayOwnedMethod(candidate.stateCenter, candidate.stateCenter, NO, candidate.performAction,
                "@32@0:8@16@24", components) ||
            !SGStoreOverlayOwnedMethod(candidate.stateCenter, candidate.stateCenter, NO, candidate.performFallback,
                "@24@0:8@16", components) ||
            !openURL || !dladdr(SGStoreOverlayCodeAddress((const void *)openURL), &image) ||
            !SGStoreOverlayOwnedMethod(candidate.launchWorkspace, candidate.launchWorkspace, NO, candidate.launchURL,
                "v40@0:8@16@24@?32", SGStoreOverlayCoreServicesPath)) return;
        candidate.componentsImage = image.dli_fbase;

        candidate.centerWorkspace = (void *)SGStoreOverlayComponentsGetter(candidate.stateCenter, "workspace", "@\"ASCWorkspace\"");
        SGStoreOverlayGetOfferObserver = (void *)SGStoreOverlayComponentsGetter(candidate.offerPresenter,
            "observer", "@\"<ASCOfferPresenterObserver>\"");
        SGStoreOverlayGetInnerOfferPresenter = (void *)SGStoreOverlayComponentsGetter(SGStoreOverlayInnerView,
            "offerPresenter", "@\"ASCOfferPresenter\"");
        SGStoreOverlayGetInnerDelegate = (void *)SGStoreOverlayComponentsGetter(SGStoreOverlayInnerView,
            "delegate", "@\"<ASCLockupViewDelegate>\"");
        if (!candidate.centerWorkspace || !SGStoreOverlayGetOfferObserver ||
            !SGStoreOverlayGetInnerOfferPresenter || !SGStoreOverlayGetInnerDelegate || !SGStoreOverlayGetContextHost) return;
        SGStoreOverlayFallback = candidate;
    });
    if (!SGStoreOverlayFallback.offerPresenter) return NO;
    *hooks = SGStoreOverlayFallback;
    return YES;
}

void SGStoreOverlayBindView(id view, id context) {
    if (!SGStoreOverlayIdentityReady || !NSThread.isMainThread || object_getClass(view) != SGStoreOverlayView) return;
    SGStoreOverlayBinding *binding = nil;
    if (object_getClass(context) == SGStoreOverlayContext) {
        binding = [SGStoreOverlayBinding new];
        binding.context = context;
    }
    objc_setAssociatedObject(view, &SGStoreOverlayBindingKey, binding, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void SGStoreOverlayInvalidateRequests(id controller) {
    // Native dismissal can start off the main queue before it changes the card or window.
    objc_setAssociatedObject(controller, &SGStoreOverlayRequestGenerationKey, [NSObject new], OBJC_ASSOCIATION_RETAIN);
}

static BOOL SGStoreOverlayIsProductID(NSString *string) {
    const char *digits = string.UTF8String;
    return digits && digits[0] >= '1' && digits[0] <= '9' &&
        strspn(digits, "0123456789") == string.length;
}

BOOL SGStoreOverlayURLIsProductURL(NSURL *URL) {
    if (![URL isKindOfClass:NSURL.class]) return NO;
    NSURLComponents *parts = [NSURLComponents componentsWithURL:URL resolvingAgainstBaseURL:NO];
    NSString *scheme = parts.scheme.lowercaseString, *host = parts.host.lowercaseString;
    if ((!([scheme isEqualToString:@"itms-apps"] || [scheme isEqualToString:@"itms-appss"])) ||
        (!([host isEqualToString:@"apps.apple.com"] || [host isEqualToString:@"itunes.apple.com"])) ||
        parts.user || parts.password || parts.port) return NO;

    NSString *lastComponent = parts.path.lastPathComponent;
    if ([lastComponent hasPrefix:@"id"] && SGStoreOverlayIsProductID([lastComponent substringFromIndex:2])) return YES;
    if (([parts.path isEqualToString:@"/app/viewSoftware"] ||
         [parts.path isEqualToString:@"/WebObjects/MZStore.woa/wa/viewSoftware"]) && [host isEqualToString:@"itunes.apple.com"]) {
        for (NSURLQueryItem *item in parts.queryItems) {
            if ([item.name isEqualToString:@"id"] && SGStoreOverlayIsProductID(item.value)) return YES;
        }
    }
    return NO;
}

static id SGStoreOverlayActivePresenter(UIView *view, id context, UIViewController **owningController,
    UIWindow **sourceWindow, id *requestGeneration) {
    SGStoreOverlayBinding *binding = objc_getAssociatedObject(view, &SGStoreOverlayBindingKey);
    if (!NSThread.isMainThread || !context || binding.context != context) return nil;
    UIViewController *controller = SGStoreOverlayGetContextDelegate(context, @selector(delegate));
    if (object_getClass(controller) != SGStoreOverlayController) return nil;
    if (requestGeneration) *requestGeneration = objc_getAssociatedObject(controller, &SGStoreOverlayRequestGenerationKey);
    if (SGStoreOverlayGetControllerContext(controller, sel_registerName("serviceContext")) != context) return nil;

    UIWindow *window = view.window;
    if (!window || window.hidden || window.alpha <= 0 || controller.viewIfLoaded.window != window || controller.isBeingDismissed) return nil;
    id presenter = SGStoreOverlayGetCurrentPresenter(controller, sel_registerName("currentOverlayPresenter"));
    if (object_getClass(presenter) != SGStoreOverlayPresenter ||
        SGStoreOverlayGetPresenterContext(presenter, sel_registerName("serviceContext")) != context) return nil;
    id overlay = SGStoreOverlayGetLoadedOverlay(presenter, sel_registerName("loadedOverlay"));
    if (object_getClass(overlay) != SGStoreOverlayContent || SGStoreOverlayGetContentView(overlay, sel_registerName("contentView")) != view) return nil;
    *owningController = controller;
    *sourceWindow = window;
    return presenter;
}

static BOOL SGStoreOverlayReadPeer(id context, NSXPCConnection **peer, audit_token_t *token) {
    NSXPCConnection *connection = SGStoreOverlayGetConnection(context, sel_registerName("_auxiliaryConnection"));
    if (![connection isKindOfClass:NSXPCConnection.class]) return NO;
    pid_t pid = SGStoreOverlayGetPID(connection, @selector(processIdentifier));
    audit_token_t current = SGStoreOverlayGetToken(connection, sel_registerName("auditToken"));
    if (pid <= 0 || current.val[5] != (uint32_t)pid) return NO;
    *peer = connection;
    *token = current;
    return YES;
}

static NSString *SGStoreOverlayRegisteredExecutable(NSString *identifier) {
    id proxy = SGStoreOverlayGetProxy(SGStoreOverlayApplicationProxy, sel_registerName("applicationProxyForIdentifier:"), identifier);
    if (![proxy isKindOfClass:SGStoreOverlayApplicationProxy] || !SGStoreOverlayProxyIsInstalled(proxy, sel_registerName("isInstalled")) ||
        ![SGStoreOverlayProxyIdentifier(proxy, @selector(bundleIdentifier)) isEqualToString:identifier]) return nil;

    NSURL *registeredBundle = SGStoreOverlayProxyBundleURL(proxy, @selector(bundleURL));
    NSString *registeredPath = SGStoreOverlayProxyExecutablePath(proxy, sel_registerName("canonicalExecutablePath"));
    if (![registeredBundle isKindOfClass:NSURL.class] || !registeredBundle.fileURL ||
        ![registeredPath isKindOfClass:NSString.class] || !registeredPath.isAbsolutePath) return nil;
    NSURL *bundleURL = registeredBundle.URLByResolvingSymlinksInPath;
    NSURL *executableURL = [NSURL fileURLWithPath:registeredPath isDirectory:NO].URLByResolvingSymlinksInPath;
    if (![bundleURL.pathExtension isEqualToString:@"app"] ||
        ![executableURL.URLByDeletingLastPathComponent.path isEqualToString:bundleURL.path]) return nil;
    // The service can verify LaunchServices registration for a signed peer
    // even when its sandbox cannot open the peer's app bundle.
    NSBundle *bundle = [NSBundle bundleWithURL:bundleURL];
    if (bundle && (!SGIsApplicationBundle(bundle) || ![bundle.bundleIdentifier isEqualToString:identifier] ||
        ![bundle.executableURL.URLByResolvingSymlinksInPath.path isEqualToString:executableURL.path])) return nil;
    return executableURL.path;
}

static NSString *SGStoreOverlayVerifiedPath(id context, NSXPCConnection *connection, audit_token_t token, NSString *identifier) {
    // Security checks the current process generation from the actual connection token.
    SGStoreOverlayTaskRef task = SGStoreOverlayCreateTask(NULL, token);
    if (!task) return nil;
    NSString *signingIdentifier = CFBridgingRelease(SGStoreOverlayCopySigningIdentifier(task, NULL));
    CFRelease(task);
    if (![signingIdentifier isEqualToString:identifier]) return nil;

    // The registered path identifies the app's program rule. It does not locate the live PID.
    NSString *path = SGStoreOverlayRegisteredExecutable(identifier);
    NSXPCConnection *currentConnection;
    audit_token_t currentToken;
    if (!path || !SGStoreOverlayReadPeer(context, &currentConnection, &currentToken) ||
        currentConnection != connection || memcmp(&token, &currentToken, sizeof(token))) return nil;
    return path;
}

static SGStoreOverlayIdentity *SGStoreOverlayIdentityForBoundView(UIView *view, id context, id identifier, id offerPresenter) {
    if (![identifier isKindOfClass:NSString.class] || ![identifier length]) return nil;

    UIViewController *controller;
    UIWindow *window;
    id generation;
    id presenter = SGStoreOverlayActivePresenter(view, context, &controller, &window, &generation);
    if (!presenter) return nil;
    NSXPCConnection *connection;
    audit_token_t token;
    if (!SGStoreOverlayReadPeer(context, &connection, &token)) return nil;
    NSString *path = SGStoreOverlayVerifiedPath(context, connection, token, identifier);
    if (!path) return nil;
    return [[SGStoreOverlayIdentity alloc] initWithView:view context:context presenter:presenter controller:controller
                                               window:window connection:connection token:token identifier:identifier path:path
                                       offerPresenter:offerPresenter requestGeneration:generation];
}

SGStoreOverlayIdentity *SGStoreOverlayCaptureTapIdentity(id view) {
    if (!SGStoreOverlayIdentityReady || !NSThread.isMainThread || object_getClass(view) != SGStoreOverlayView ||
        !SGStoreOverlayGetContextHost) return nil;
    SGStoreOverlayBinding *binding = objc_getAssociatedObject(view, &SGStoreOverlayBindingKey);
    id context = binding.context;
    if (object_getClass(context) != SGStoreOverlayContext) return nil;
    return SGStoreOverlayIdentityForBoundView(view, context,
        SGStoreOverlayGetContextHost(context, sel_registerName("hostBundleIdentifier")), nil);
}

SGStoreOverlayIdentity *SGStoreOverlayIdentityForTap(id view, NSURL *URL, NSDictionary *options,
                                                     SGStoreOverlayIdentity *tapIdentity) {
    if (!SGStoreOverlayIdentityReady || !NSThread.isMainThread || object_getClass(view) != SGStoreOverlayView ||
        !SGStoreOverlayURLIsProductURL(URL) || ![options isKindOfClass:NSDictionary.class]) return nil;
    id payload = options[SGStoreOverlayPayloadKey];
    id identifier = [payload isKindOfClass:NSDictionary.class] ? payload[UIApplicationLaunchOptionsSourceApplicationKey] : nil;
    // Reuse the captured generation only for the host named by the actual payload.
    if ([identifier isKindOfClass:NSString.class] && [tapIdentity.applicationIdentifier isEqualToString:identifier])
        return tapIdentity;
    SGStoreOverlayBinding *binding = objc_getAssociatedObject(view, &SGStoreOverlayBindingKey);
    return SGStoreOverlayIdentityForBoundView(view, binding.context, identifier, nil);
}

static UIView *SGStoreOverlayBoundOfferView(id offerPresenter, id *sourceContext, NSString **hostIdentifier) {
    if (!NSThread.isMainThread || !SGStoreOverlayFallback.offerPresenter ||
        object_getClass(offerPresenter) != SGStoreOverlayFallback.offerPresenter) return nil;
    id innerView = SGStoreOverlayGetOfferObserver(offerPresenter, sel_registerName("observer"));
    if (![innerView isKindOfClass:SGStoreOverlayInnerView] ||
        SGStoreOverlayGetInnerOfferPresenter(innerView, sel_registerName("offerPresenter")) != offerPresenter) return nil;
    UIView *view = SGStoreOverlayGetInnerDelegate(innerView, @selector(delegate));
    if (object_getClass(view) != SGStoreOverlayView) return nil;
    SGStoreOverlayBinding *binding = objc_getAssociatedObject(view, &SGStoreOverlayBindingKey);
    id context = binding.context;
    if (object_getClass(context) != SGStoreOverlayContext) return nil;
    id host = SGStoreOverlayGetContextHost(context, sel_registerName("hostBundleIdentifier"));
    if (![host isKindOfClass:NSString.class]) return nil;
    *sourceContext = context;
    *hostIdentifier = host;
    return view;
}

SGStoreOverlayIdentity *SGStoreOverlayIdentityForOfferPresenter(id offerPresenter) {
    id context;
    NSString *identifier;
    UIView *view = SGStoreOverlayBoundOfferView(offerPresenter, &context, &identifier);
    return view ? SGStoreOverlayIdentityForBoundView(view, context, identifier, offerPresenter) : nil;
}

@implementation SGStoreOverlayIdentity
- (instancetype)initWithView:(UIView *)view context:(id)context presenter:(id)presenter
                   controller:(UIViewController *)controller window:(UIWindow *)window
                   connection:(NSXPCConnection *)connection token:(audit_token_t)token
                   identifier:(NSString *)identifier path:(NSString *)path offerPresenter:(id)offerPresenter
            requestGeneration:(id)requestGeneration {
    self = [super init];
    if (self) {
        _view = view;
        _context = context;
        _presenter = presenter;
        _offerPresenter = offerPresenter;
        _tracksOfferPresenter = offerPresenter != nil;
        _controller = controller;
        _window = window;
        _connection = connection;
        _token = token;
        _requestGeneration = requestGeneration;
        _applicationIdentifier = [identifier copy];
        _processPath = [path copy];
    }
    return self;
}

- (BOOL)isCurrent {
    UIView *view = self.view;
    id context = self.context;
    if (self.tracksOfferPresenter) {
        id offerContext;
        NSString *host;
        UIView *offerView = SGStoreOverlayBoundOfferView(self.offerPresenter, &offerContext, &host);
        if (!offerView || offerView != view || offerContext != context ||
            ![host isEqualToString:self.applicationIdentifier]) return NO;
    }
    UIViewController *controller;
    UIWindow *window;
    id presenter = view ? SGStoreOverlayActivePresenter(view, context, &controller, &window, NULL) : nil;
    if (!presenter || presenter != self.presenter || controller != self.controller || window != self.window) return NO;
    NSXPCConnection *connection;
    audit_token_t token, initialToken = self.token;
    if (!SGStoreOverlayReadPeer(context, &connection, &token) || connection != self.connection ||
        memcmp(&token, &initialToken, sizeof(token))) return NO;
    return [self.processPath isEqualToString:SGStoreOverlayVerifiedPath(context, connection, token, self.applicationIdentifier)] &&
        self.requestGeneration == objc_getAssociatedObject(controller, &SGStoreOverlayRequestGenerationKey);
}
@end
