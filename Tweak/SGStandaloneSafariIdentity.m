#import "SGStandaloneSafariIdentity.h"
#import "SGAppCaller.h"
#import "SGFrameworkHooks.h"
#import "SGSafariURLIdentity.h"
#import <dlfcn.h>
#import <limits.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static const char SGStandaloneSafariPath[] = "/Applications/MobileSafari.app/MobileSafari";
static const char SGStandaloneSafariUIPath[] = "/System/Library/PrivateFrameworks/MobileSafariUI.framework/MobileSafariUI";
static const struct mach_header *SGStandaloneSafariImage;
static const struct mach_header *SGStandaloneSafariNavigationImage;
static SGStandaloneSafariHooks SGStandaloneSafariMethods;
static SGStandaloneSafariAppLinkHooks SGStandaloneSafariAppLinkMethods;
static Class SGStandaloneSafariResultClass, SGStandaloneSafariTabClass;

enum { SGStandaloneSafariExternalNavigation = 3 };

typedef id (*SGStandaloneSafariAppLinkInitializer)(id __attribute__((ns_consumed)), SEL, NSURL *)
    __attribute__((ns_returns_retained));
static NSInteger (*SGStandaloneSafariGetType)(id, SEL);
static NSURL *(*SGStandaloneSafariGetURL)(id, SEL);
static id (*SGStandaloneSafariGetAppLink)(id, SEL);
static id (*SGStandaloneSafariGetApplication)(id, SEL);
static id (*SGStandaloneSafariResolveExternal)(id, SEL, NSURL *, NSString *);
static id (*SGStandaloneSafariGetActiveDocument)(id, SEL);
static UIViewController *(*SGStandaloneSafariGetRootController)(id, SEL);
static UIView *(*SGStandaloneSafariGetWebView)(id, SEL);
static BOOL (*SGStandaloneSafariTabIsActive)(id, SEL);
static UIViewController *(*SGStandaloneSafariGetNavigationController)(id, SEL, UIView *);
static NSURL *(*SGStandaloneSafariGetAppLinkURL)(id, SEL);
static SGStandaloneSafariAppLinkInitializer SGStandaloneSafariInitAppLink;

static BOOL SGStandaloneSafariPrepareExecutable(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSBundle *bundle = NSBundle.mainBundle;
        if (![bundle.bundleIdentifier isEqualToString:@"com.apple.mobilesafari"] ||
            ![bundle.executablePath isEqualToString:@(SGStandaloneSafariPath)]) return;
        char canonical[PATH_MAX];
        if (!realpath(bundle.executablePath.fileSystemRepresentation, canonical) ||
            strcmp(canonical, SGStandaloneSafariPath)) return;
        const struct mach_header_64 *header = (const struct mach_header_64 *)
            SGLoadedExecutableImageForPath(canonical);
        if (header && header->magic == MH_MAGIC_64 && header->filetype == MH_EXECUTE)
            SGStandaloneSafariImage = (const struct mach_header *)header;
    });
    return SGStandaloneSafariImage != NULL;
}

static const struct mach_header *SGStandaloneSafariCodeImage(const void *address) {
    Dl_info image = {0};
    return address && dladdr(address, &image) ? image.dli_fbase : NULL;
}

BOOL SGStandaloneSafariFromNavigationImage(const void *returnAddress) {
#if __has_feature(ptrauth_calls)
    returnAddress = ptrauth_strip(returnAddress, ptrauth_key_return_address);
#endif
    return SGStandaloneSafariNavigationImage && SGStandaloneSafariCodeImage(returnAddress) == SGStandaloneSafariNavigationImage;
}

static BOOL SGStandaloneSafariLoadsUI(const struct mach_header_64 *executable) {
    const uint8_t *cursor = (const uint8_t *)(executable + 1);
    size_t remaining = executable->sizeofcmds;
    for (uint32_t index = 0; index < executable->ncmds && remaining >= sizeof(struct load_command); index++) {
        const struct load_command *command = (const void *)cursor;
        if (command->cmdsize < sizeof(*command) || command->cmdsize > remaining) return NO;
        if (command->cmd == LC_LOAD_DYLIB && command->cmdsize >= sizeof(struct dylib_command)) {
            uint32_t offset = ((const struct dylib_command *)command)->dylib.name.offset;
            if (offset >= sizeof(struct dylib_command) && offset <= command->cmdsize &&
                command->cmdsize - offset >= sizeof(SGStandaloneSafariUIPath) &&
                !memcmp(cursor + offset, SGStandaloneSafariUIPath, sizeof(SGStandaloneSafariUIPath))) return YES;
        }
        cursor += command->cmdsize;
        remaining -= command->cmdsize;
    }
    return NO;
}

static const void *SGStandaloneSafariUnsignedCodeAddress(const void *address) {
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    return address;
}

static const struct mach_header *SGStandaloneSafariLoadedUI(void) {
    if (!SGStandaloneSafariLoadsUI((const struct mach_header_64 *)SGStandaloneSafariImage)) return NULL;
    // The main executable's strong dependency keeps this image mapped.
    void *handle = dlopen(SGStandaloneSafariUIPath, RTLD_NOLOAD | RTLD_LAZY | RTLD_LOCAL | RTLD_FIRST);
    if (!handle) return NULL;
    const void *entry = SGStandaloneSafariUnsignedCodeAddress(dlsym(handle, "MobileSafariUIMain"));
    Dl_info image = {0};
    const struct mach_header *result = NULL;
    if (entry && dladdr(entry, &image) && image.dli_fbase && image.dli_fname &&
        !strcmp(image.dli_fname, SGStandaloneSafariUIPath)) {
        const char *name = SGFrameworkInstallName(image.dli_fbase);
        if (name && !strcmp(name, SGStandaloneSafariUIPath)) result = image.dli_fbase;
    }
    dlclose(handle);
    return result;
}

static IMP SGStandaloneSafariNavigationMethod(Class cls, SEL selector, const char *encoding) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || strcmp(method_getTypeEncoding(method), encoding)) return NULL;
    if (SGStandaloneSafariNavigationImage != SGStandaloneSafariImage) {
        const char *owner = class_getImageName(cls);
        if (!owner || strcmp(owner, SGStandaloneSafariUIPath) ||
            method == class_getInstanceMethod(class_getSuperclass(cls), selector)) return NULL;
    }
    IMP implementation = method_getImplementation(method);
    const void *address = SGStandaloneSafariUnsignedCodeAddress((const void *)implementation);
    return SGStandaloneSafariCodeImage(address) == SGStandaloneSafariNavigationImage ? implementation : NULL;
}

static BOOL SGStandaloneSafariPrepareNavigation(void) {
    if (!SGStandaloneSafariPrepareExecutable()) return NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class result = objc_lookUpClass("_SFNavigationResult");
        Class tab = objc_lookUpClass("TabDocument");
        const char *owner = tab ? class_getImageName(tab) : NULL;
        SGStandaloneSafariNavigationImage = owner && !strcmp(owner, SGStandaloneSafariUIPath) ?
            SGStandaloneSafariLoadedUI() : SGStandaloneSafariImage;
        if (!SGStandaloneSafariNavigationImage) return;
        SGStandaloneSafariGetType = (void *)SGSafariURLResultPropertyGetter(result, @selector(type), "q", "q16@0:8");
        SGStandaloneSafariGetAppLink = (void *)SGSafariURLResultPropertyGetter(result, sel_registerName("appLink"),
            "@\"WBSAppLink\"", "@16@0:8");
        SGStandaloneSafariGetWebView = (void *)SGStandaloneSafariNavigationMethod(tab, @selector(webView), "@16@0:8");
        SGStandaloneSafariTabIsActive = (void *)SGStandaloneSafariNavigationMethod(tab, @selector(isActive), "B16@0:8");
        if (SGStandaloneSafariGetType && SGStandaloneSafariGetWebView && SGStandaloneSafariTabIsActive) {
            SGStandaloneSafariResultClass = result;
            SGStandaloneSafariTabClass = tab;
        }
    });
    return SGStandaloneSafariResultClass != Nil;
}

BOOL SGStandaloneSafariResolveHooks(SGStandaloneSafariHooks *hooks) {
    static dispatch_once_t once;
    static BOOL ready;
    dispatch_once(&once, ^{
        if (!SGStandaloneSafariPrepareNavigation()) return;
        Class result = SGStandaloneSafariResultClass;
        Class browser = objc_lookUpClass("BrowserController");
        Class workspace = objc_lookUpClass("LSApplicationWorkspace");
        Class tab = SGStandaloneSafariTabClass;
        SEL resolve = sel_registerName("determineResultOfLoadingRequest:isMainFrame:disallowRedirectToExternalApps:preferredApplicationBundleIdentifier:redirectDecisionHandler:completionHandler:");
        SEL gate = sel_registerName("tabDocumentCanRedirectToExternalApplication:");
        SEL open = sel_registerName("_sf_openURL:inApplication:withOptions:completionHandler:");
        if (!SGSafariURLNavigationResultResolver(result, resolve)) return;

        SGStandaloneSafariGetURL = (void *)SGSafariURLResultPropertyGetter(result, @selector(URL), "@\"NSURL\"", "@16@0:8");
        SGStandaloneSafariGetApplication = (void *)SGSafariURLResultPropertyGetter(result,
            sel_registerName("externalApplication"), "@\"LSApplicationProxy\"", "@16@0:8");
        SGStandaloneSafariGetActiveDocument = (void *)SGStandaloneSafariNavigationMethod(
            browser, sel_registerName("activeDocument"), "@16@0:8");
        SGStandaloneSafariGetRootController = (void *)SGStandaloneSafariNavigationMethod(
            browser, @selector(rootViewController), "@16@0:8");
        if (!SGStandaloneSafariGetAppLink || !SGStandaloneSafariGetURL || !SGStandaloneSafariGetApplication ||
            !SGStandaloneSafariGetActiveDocument || !SGStandaloneSafariGetRootController ||
            !SGStandaloneSafariNavigationMethod(browser, gate, "B24@0:8@16")) gate = NULL;
        if (!gate || !SGSafariURLWorkspaceOpen(workspace, open)) open = NULL;
        if (open)
            SGStandaloneSafariResolveExternal = (void *)SGSafariURLExternalResultFactory(result,
                sel_registerName("resultWithRedirectToExternalURL:preferredApplicationBundleIdentifier:"));

        SGStandaloneSafariMethods = (SGStandaloneSafariHooks){
            .resultClass = result, .browserClass = browser, .workspaceClass = workspace, .tabClass = tab,
            .resolve = resolve,
            .canEditURL = SGStandaloneSafariResolveExternal != NULL, .gate = gate, .open = open,
        };
        Class dialogClass = Nil;
        SEL dialog = sel_registerName("redirectDialogWithNavigationResult:promptPolicy:completionHandler:");
        if (SGSafariURLRedirectDialogFactory(dialog, &dialogClass)) {
            SGStandaloneSafariMethods.dialogClass = dialogClass;
            SGStandaloneSafariMethods.dialog = dialog;
        }
        SEL setActive = sel_registerName("setActive:");
        if (SGStandaloneSafariNavigationMethod(tab, setActive, "v20@0:8B16"))
            SGStandaloneSafariMethods.tabSetActive = setActive;
        SEL navigation = sel_registerName("webView:decidePolicyForNavigationAction:preferences:decisionHandler:");
        if (SGStandaloneSafariNavigationMethod(tab, navigation, "v48@0:8@16@24@32@?40"))
            SGStandaloneSafariMethods.tabNavigation = navigation;
        ready = YES;
    });
    if (ready) *hooks = SGStandaloneSafariMethods;
    return ready;
}

BOOL SGStandaloneSafariResolveAppLinkHooks(SGStandaloneSafariAppLinkHooks *hooks) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (!SGStandaloneSafariPrepareNavigation()) return;
        Class appLink = objc_lookUpClass("WBSAppLink");
        SEL strategy = sel_registerName("_sf_decideOpenStrategyAndCallCompletionHandlerOnMainThread:");
        SEL open = sel_registerName("openExternallyWithWebBrowserState:referrerURL:completionHandler:");
        if (!SGSafariURLAppLinkStrategy(appLink, strategy)) return;
        SGStandaloneSafariGetAppLinkURL = (void *)SGSafariURLAppLinkURLGetter(appLink);
        SGStandaloneSafariGetNavigationController = (void *)SGStandaloneSafariNavigationMethod(
            SGStandaloneSafariTabClass, sel_registerName("_presentingViewControllerForWebView:"), "@24@0:8@16");
        if (!SGStandaloneSafariGetAppLinkURL || !SGStandaloneSafariGetNavigationController) return;
        if (class_getSuperclass(appLink) != NSObject.class ||
            !SGSafariURLAppLinkMethod(appLink, open, "v40@0:8@16@24@?32")) open = NULL;
        if (open)
            SGStandaloneSafariInitAppLink = (SGStandaloneSafariAppLinkInitializer)SGSafariURLAppLinkMethod(
                appLink, @selector(initWithURL:), "@24@0:8@16");
        SGStandaloneSafariAppLinkMethods = (SGStandaloneSafariAppLinkHooks){
            .appLinkClass = appLink, .strategy = strategy, .open = open,
            .canEditURL = SGStandaloneSafariInitAppLink != NULL,
        };
    });
    if (!SGStandaloneSafariAppLinkMethods.appLinkClass) return NO;
    *hooks = SGStandaloneSafariAppLinkMethods;
    return YES;
}

NSInteger SGStandaloneSafariResultType(id result) {
    if (!result || object_getClass(result) != SGStandaloneSafariResultClass) return -1;
    return SGStandaloneSafariGetType(result, @selector(type));
}

id SGStandaloneSafariAppLinkForResult(id result) {
    if (!SGStandaloneSafariAppLinkMethods.appLinkClass ||
        SGStandaloneSafariResultType(result) != SGStandaloneSafariExternalNavigation) return nil;
    id appLink = SGStandaloneSafariGetAppLink(result, sel_registerName("appLink"));
    return object_getClass(appLink) == SGStandaloneSafariAppLinkMethods.appLinkClass ? appLink : nil;
}

NSURL *SGStandaloneSafariAppLinkURL(id appLink) {
    if (!appLink || object_getClass(appLink) != SGStandaloneSafariAppLinkMethods.appLinkClass) return nil;
    NSURL *url = SGStandaloneSafariGetAppLinkURL(appLink, sel_registerName("url"));
    return [url isKindOfClass:NSURL.class] && url.scheme.length ? url : nil;
}

id SGStandaloneSafariCreateAppLink(NSURL *url) {
    if (!SGStandaloneSafariAppLinkMethods.canEditURL) return nil;
    Class appLinkClass = SGStandaloneSafariAppLinkMethods.appLinkClass;
    id appLink = SGStandaloneSafariInitAppLink([appLinkClass alloc], @selector(initWithURL:), url);
    NSURL *resolved = SGStandaloneSafariAppLinkURL(appLink);
    return [resolved.absoluteString isEqualToString:url.absoluteString] ? appLink : nil;
}

NSURL *SGStandaloneSafariExternalURL(id result) {
    if (!SGStandaloneSafariMethods.gate || SGStandaloneSafariResultType(result) != SGStandaloneSafariExternalNavigation ||
        SGStandaloneSafariGetAppLink(result, sel_registerName("appLink"))) return nil;
    NSURL *url = SGStandaloneSafariGetURL(result, @selector(URL));
    return [url isKindOfClass:NSURL.class] && url.scheme.length ? url : nil;
}

id SGStandaloneSafariExternalApplication(id result) {
    return SGStandaloneSafariExternalURL(result)
        ? SGStandaloneSafariGetApplication(result, sel_registerName("externalApplication")) : nil;
}

id SGStandaloneSafariResolveEditedURL(NSURL *url) {
    if (!SGStandaloneSafariMethods.canEditURL) return nil;
    id result = SGStandaloneSafariResolveExternal(SGStandaloneSafariMethods.resultClass,
        sel_registerName("resultWithRedirectToExternalURL:preferredApplicationBundleIdentifier:"), url, nil);
    NSURL *resolved = SGStandaloneSafariExternalURL(result);
    if (![resolved.absoluteString isEqualToString:url.absoluteString]) return nil;
    return SGStandaloneSafariGetApplication(result, sel_registerName("externalApplication")) ? result : nil;
}

static id SGStandaloneSafariWindowScene(UIWindow *window) {
    SEL selector = sel_registerName("windowScene");
    return [window respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(window, selector) : nil;
}

static BOOL SGStandaloneSafariWindowIsActive(UIWindow *window, id scene) {
    if (!window || window.hidden || window.alpha <= 0 || SGStandaloneSafariWindowScene(window) != scene) return NO;
    if (!scene) return UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    return ((NSInteger (*)(id, SEL))objc_msgSend)(scene, sel_registerName("activationState")) == 0;
}

static UIViewController *SGStandaloneSafariNavigationController(id tab, UIView *webView) {
    if (!SGStandaloneSafariTabIsActive(tab, @selector(isActive)) ||
        SGStandaloneSafariGetWebView(tab, @selector(webView)) != webView) return nil;
    return SGStandaloneSafariGetNavigationController(tab, sel_registerName("_presentingViewControllerForWebView:"), webView);
}

@interface SGStandaloneSafariIdentity ()
@property (nonatomic, readonly, weak) id browser;
@property (nonatomic, readonly, weak) UIView *webView;
@property (nonatomic, readonly) BOOL navigationBound;
- (instancetype)initWithBrowser:(id _Nullable)browser tab:(id)tab webView:(UIView *)webView
                      controller:(UIViewController *)controller window:(UIWindow *)window scene:(id)scene;
@end

@implementation SGStandaloneSafariIdentity
- (instancetype)initWithBrowser:(id)browser tab:(id)tab webView:(UIView *)webView
                      controller:(UIViewController *)controller window:(UIWindow *)window scene:(id)scene {
    self = [super init];
    if (self) {
        _browser = browser;
        _navigationBound = browser == nil;
        _tab = tab;
        _webView = webView;
        _controller = controller;
        _window = window;
        _scene = scene;
    }
    return self;
}

- (BOOL)isCurrent {
    if (!NSThread.isMainThread) return NO;
    id tab = self.tab, browser = self.browser;
    UIView *webView = self.webView;
    UIViewController *controller = self.controller;
    UIWindow *window = self.window;
    if (!tab || !webView || !controller || !SGStandaloneSafariWindowIsActive(window, self.scene)) return NO;
    if (controller.viewIfLoaded.window != window || webView.window != window) return NO;
    if (self.navigationBound) return SGStandaloneSafariNavigationController(tab, webView) == controller;
    return browser && SGStandaloneSafariGetActiveDocument(browser, sel_registerName("activeDocument")) == tab &&
        SGStandaloneSafariTabIsActive(tab, @selector(isActive)) &&
        SGStandaloneSafariGetRootController(browser, @selector(rootViewController)) == controller &&
        SGStandaloneSafariGetWebView(tab, @selector(webView)) == webView;
}
@end

SGStandaloneSafariIdentity *SGStandaloneSafariCaptureIdentity(id browser, id tab) {
    if (!NSThread.isMainThread || !browser || !tab ||
        object_getClass(browser) != SGStandaloneSafariMethods.browserClass ||
        object_getClass(tab) != SGStandaloneSafariMethods.tabClass) return nil;
    UIViewController *controller = SGStandaloneSafariGetRootController(browser, @selector(rootViewController));
    UIView *webView = SGStandaloneSafariGetWebView(tab, @selector(webView));
    UIWindow *window = controller.viewIfLoaded.window;
    SGStandaloneSafariIdentity *identity = [[SGStandaloneSafariIdentity alloc] initWithBrowser:browser tab:tab
        webView:webView controller:controller window:window scene:SGStandaloneSafariWindowScene(window)];
    return identity.isCurrent ? identity : nil;
}

SGStandaloneSafariIdentity *SGStandaloneSafariCaptureNavigationIdentity(id tab, UIView *webView) {
    if (!NSThread.isMainThread || !SGStandaloneSafariAppLinkMethods.appLinkClass || !webView ||
        object_getClass(tab) != SGStandaloneSafariTabClass) return nil;
    UIViewController *controller = SGStandaloneSafariNavigationController(tab, webView);
    UIWindow *window = controller.viewIfLoaded.window;
    id scene = SGStandaloneSafariWindowScene(window);
    if (webView.window != window || !SGStandaloneSafariWindowIsActive(window, scene)) return nil;
    return [[SGStandaloneSafariIdentity alloc] initWithBrowser:nil tab:tab
        webView:webView controller:controller window:window scene:scene];
}
