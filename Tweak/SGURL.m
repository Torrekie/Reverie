#import "SGRuntime.h"
#import "SGAppCaller.h"
#import "SGWebAppLink.h"
#import "SGSafariURLIdentity.h"
#import "SGStandaloneSafariIdentity.h"
#import "SGStoreOverlayIdentity.h"
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#include <stdatomic.h>
#include <stdlib.h>
#import <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

typedef NS_ENUM(NSUInteger, SGURLAction) {
    SGURLActionAllow,
    SGURLActionBlock,
    SGURLActionAsk,
};

typedef void (^SGURLCompletion)(BOOL);
typedef void (^SGURLNativeOpen)(NSURL *, SGURLCompletion);
typedef void (^SGURLAppLinkCompletion)(BOOL, NSError *);
typedef void (^SGURLWorkspaceCompletion)(NSDictionary *, NSError *);
typedef NSDictionary *(^SGURLActiveRule)(void);

static _Atomic(IMP) SGCanOpenURLPredecessor, SGOpenURLPredecessor;
static _Atomic(IMP) SGOpenURLWithOptionsPredecessor, SGSceneOpenURLPredecessor;
static _Atomic(IMP) SGWorkspaceOpenURLPredecessor, SGWorkspaceOpenURLWithErrorPredecessor;
static _Atomic(IMP) SGWorkspaceOpenSensitiveURLWithOptionsPredecessor, SGWorkspaceOpenSensitiveURLPredecessor;
static _Atomic(IMP) SGWorkspaceOpenURLWithConfigurationPredecessor;
static NSDictionary *(*SGWorkspaceFrontBoardOptions)(id, SEL);
static id (*SGWorkspaceTargetEndpoint)(id, SEL);
static _Atomic(IMP) SGWorkspaceCanOpenURLPredecessor, SGWorkspaceCanOpenURLWithPrivateSchemesPredecessor;
static const struct mach_header *SGWorkspaceAppImage;
static _Atomic(IMP) SGURLAlertDisappearPredecessor;
static atomic_bool SGURLPromptReady;
static _Atomic(IMP) SGURLAppLinkOpenPredecessor, SGURLAppLinkOpenWithConfigurationPredecessor;
static BOOL SGURLDirectAppLinkSupported;
static BOOL SGURLDirectConfiguredAppLinkSupported;
static SGURLServiceRuleReader SGSafariRule;
static Class SGURLOpenConfigurationClass;
static BOOL SGURLOpenConfigurationCanCopy;
static char SGURLPromptKey;
static char SGURLSourcePromptKey;
static NSNotificationName SGURLSceneWillDeactivate, SGURLSceneDidDisconnect;

static BOOL SGURLMethodImage(Method method, Dl_info *info) {
    if (!method) return NO;
    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    return dladdr(address, info) && info->dli_fname;
}

static BOOL SGURLMethodFromUIKit(Method method) {
    Dl_info info = {0};
    if (!SGURLMethodImage(method, &info)) return NO;
    const char *path = info.dli_fname;
    return strstr(path, "/UIKitCore.framework/") != NULL || strstr(path, "/UIKit.framework/") != NULL;
}

static BOOL SGURLSelectorMatches(Method method, const char *encoding) {
    return method && SGURLMethodFromUIKit(method) && !strcmp(method_getTypeEncoding(method), encoding);
}

static Method SGURLCoreServicesOwnedMethod(Class cls, BOOL classMethod, SEL selector, const char *encoding) {
    const char *path = cls ? class_getImageName(cls) : NULL;
    if (!path || strcmp(path, "/System/Library/Frameworks/CoreServices.framework/CoreServices")) return NULL;
    Class owner = classMethod ? object_getClass(cls) : cls;
    Method method = class_getInstanceMethod(owner, selector);
    Dl_info image = {0};
    if (!method || strcmp(method_getTypeEncoding(method), encoding) ||
        !SGURLMethodImage(method, &image) || strcmp(image.dli_fname, path)) return NULL;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(owner, &count);
    Method result = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (methods[i] != method) continue;
        result = method;
        break;
    }
    free(methods);
    return result;
}

static void SGURLResolveOpenConfiguration(void) {
    Class configuration = objc_lookUpClass("_LSOpenConfiguration");
    if (!configuration) return;
    SGURLOpenConfigurationClass = configuration;
    SGURLOpenConfigurationCanCopy = class_conformsToProtocol(configuration, @protocol(NSCopying)) &&
        SGURLCoreServicesOwnedMethod(configuration, NO, @selector(copyWithZone:), "@24@0:8^{_NSZone=}16");
    Method frontBoardOptions = SGURLCoreServicesOwnedMethod(configuration, NO,
        sel_registerName("frontBoardOptions"), "@16@0:8");
    SGWorkspaceFrontBoardOptions = frontBoardOptions ? (void *)method_getImplementation(frontBoardOptions) : NULL;
    Method targetEndpoint = NULL;
    unsigned count = 0;
    objc_property_t *properties = class_copyPropertyList(configuration, &count);
    for (unsigned i = 0; i < count; i++) {
        if (strcmp(property_getName(properties[i]), "targetConnectionEndpoint")) continue;
        char *type = property_copyAttributeValue(properties[i], "T");
        char *getter = property_copyAttributeValue(properties[i], "G");
        if (type && !strcmp(type, "@\"BSServiceConnectionEndpoint\"") &&
            (!getter || !strcmp(getter, "targetConnectionEndpoint")))
            targetEndpoint = SGURLCoreServicesOwnedMethod(configuration, NO,
                sel_registerName("targetConnectionEndpoint"), "@16@0:8");
        free(type);
        free(getter);
        break;
    }
    free(properties);
    SGWorkspaceTargetEndpoint = targetEndpoint ? (void *)method_getImplementation(targetEndpoint) : NULL;
}

static BOOL SGURLSnapshotOpenConfiguration(id configuration, id *snapshot) {
    if (!configuration) return YES;
    if (!SGURLOpenConfigurationCanCopy || object_getClass(configuration) != SGURLOpenConfigurationClass) return NO;
    id copy = [configuration copyWithZone:NULL];
    if (copy == configuration || object_getClass(copy) != SGURLOpenConfigurationClass) return NO;
    *snapshot = copy;
    return YES;
}

static BOOL SGWorkspaceCanConfirmConfiguration(id configuration) {
    if (!configuration) return YES;
    if (object_getClass(configuration) != SGURLOpenConfigurationClass ||
        !SGWorkspaceFrontBoardOptions || !SGWorkspaceTargetEndpoint) return NO;
    // The native options builder includes a non-nil endpoint in the open request.
    if (SGWorkspaceTargetEndpoint(configuration, sel_registerName("targetConnectionEndpoint"))) return NO;
    NSDictionary *options = SGWorkspaceFrontBoardOptions(configuration, sel_registerName("frontBoardOptions"));
    return !options || ([options isKindOfClass:NSDictionary.class] && !options.count);
}

static NSString *SGURLScheme(NSURL *url) {
    NSString *scheme = url.scheme;
    return scheme.length ? scheme.lowercaseString : @"";
}

static BOOL SGURLListContains(id list, NSString *scheme) {
    if (!scheme.length || ![list isKindOfClass:NSArray.class]) return NO;
    for (id value in list) {
        if ([value isKindOfClass:NSString.class] && [[(NSString *)value lowercaseString] isEqual:scheme]) return YES;
    }
    return NO;
}

static SGURLAction SGURLDecision(NSURL *url, NSDictionary *rule, BOOL probing) {
    NSString *mode = rule[@"mode"];
    if ([mode isEqual:@"native"]) return SGURLActionAllow;
    if ([mode isEqual:@"unavailable"]) return SGURLActionBlock;
    if (![mode isEqual:@"spoof"]) return SGURLActionAllow;
    NSString *scheme = SGURLScheme(url);
    NSString *allowedKey = probing ? @"probeAllowedSchemes" : @"allowedSchemes";
    NSString *blockedKey = probing ? @"probeBlockedSchemes" : @"blockedSchemes";
    NSString *defaultKey = probing ? @"probeDefaultAction" : @"defaultAction";
    if (SGURLListContains(rule[blockedKey], scheme)) return SGURLActionBlock;
    NSString *defaultAction = rule[defaultKey];
    if (SGURLListContains(rule[allowedKey], scheme) || [defaultAction isEqual:@"allow"])
        return !probing && [rule[@"askEveryTime"] boolValue] ? SGURLActionAsk : SGURLActionAllow;
    if (probing) return SGURLActionBlock;
    if ([defaultAction isEqual:@"ask"]) return [rule[@"prompt"] boolValue] ? SGURLActionAsk : SGURLActionBlock;
    return SGURLActionBlock;
}

static BOOL SGURLIsWebAppLinkCaller(const void *address, SGURLAppLinkCompletion completion, BOOL configured) {
    BOOL first = NO;
    if (!SGWebAppLinkMatches(address, completion, configured, &first)) return NO;
    if (first) SGRegisterModule(@"urlWebAppLinks", @"partial", @[@"A supported web link transfer was detected"]);
    return YES;
}

static void SGURLAppLinkOpen(id receiver, SEL selector, NSURL *url, SGURLAppLinkCompletion completion);
static void SGURLAppLinkOpenWithConfiguration(id receiver, SEL selector, NSURL *url, id configuration,
                                             SGURLAppLinkCompletion completion);

static BOOL SGURLInstallPublishedHook(Class cls, SEL selector, IMP replacement, _Atomic(IMP) *slot, BOOL classMethod);

static BOOL SGURLInstallAppLinks(NSMutableArray<NSString *> *openEntries) {
    NSBundle *bundle = NSBundle.mainBundle;
    NSString *identifier = bundle.bundleIdentifier;
    if (!SGSafariRule && (!identifier.length || [identifier hasPrefix:@"com.apple."] || !SGIsApplicationBundle(bundle))) return NO;

    // WebKit may load after this installer runs. The replacement verifies its caller.
    Class appLink = objc_lookUpClass("LSAppLink");
    SEL selector = sel_registerName("openWithURL:completionHandler:");
    // WebKit's LaunchServices SPI declares both open callbacks as (BOOL, NSError *).
    // The runtime supplies the owning class, complete outer ABI and original IMP.
    Method method = SGURLCoreServicesOwnedMethod(appLink, YES, selector, "v32@0:8@16@?24");
    BOOL webInstalled = NO;
    if (method) {
        SGURLDirectAppLinkSupported = SGWorkspaceAppImage != NULL;
        webInstalled = SGURLInstallPublishedHook(appLink, selector, (IMP)SGURLAppLinkOpen,
                                                &SGURLAppLinkOpenPredecessor, YES);
        if (webInstalled && SGURLDirectAppLinkSupported)
            [openEntries addObject:@"Direct application calls to LSAppLink openWithURL:completionHandler:"];
    }

    selector = sel_registerName("openWithURL:configuration:completionHandler:");
    method = SGURLCoreServicesOwnedMethod(appLink, YES, selector, "v40@0:8@16@24@?32");
    if (!method) return webInstalled;
    SGURLDirectConfiguredAppLinkSupported = SGWorkspaceAppImage != NULL;
    if (!SGURLInstallPublishedHook(appLink, selector, (IMP)SGURLAppLinkOpenWithConfiguration,
                                   &SGURLAppLinkOpenWithConfigurationPredecessor, YES)) return webInstalled;
    if (SGURLDirectConfiguredAppLinkSupported)
        [openEntries addObject:@"Direct application calls to LSAppLink openWithURL:configuration:completionHandler:"];
    return YES;
}

static UIViewController *SGURLTopViewController(UIViewController *controller) {
    for (NSUInteger i = 0; controller && i < 32; i++) {
        UIViewController *next = controller.presentedViewController;
        if (next && !next.isBeingDismissed) {
            controller = next;
            continue;
        }
        if ([controller isKindOfClass:UINavigationController.class]) {
            UIViewController *visible = ((UINavigationController *)controller).visibleViewController;
            if (visible && visible != controller) {
                controller = visible;
                continue;
            }
        }
        if ([controller isKindOfClass:UITabBarController.class]) {
            UIViewController *selected = ((UITabBarController *)controller).selectedViewController;
            if (selected && selected != controller) {
                controller = selected;
                continue;
            }
        }
        break;
    }
    return controller;
}

static id SGURLWindowScene(UIWindow *window) {
    SEL selector = sel_registerName("windowScene");
    return [window respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(window, selector) : nil;
}

static BOOL SGURLSceneIsActive(id scene) {
    SEL selector = sel_registerName("activationState");
    // UISceneActivationStateForegroundActive is zero in UIKit's public enum.
    return ((NSInteger (*)(id, SEL))objc_msgSend)(scene, selector) == 0;
}

static UIWindow *SGURLWindowForPresentation(NSArray<UIWindow *> *windows) {
    UIWindow *soleWindow = nil;
    NSUInteger visibleWindows = 0;
    for (UIWindow *window in windows) {
        if (window.hidden || window.alpha <= 0 || window.windowLevel != UIWindowLevelNormal) continue;
        if (window.isKeyWindow) return window;
        soleWindow = window;
        visibleWindows++;
    }
    return visibleWindows == 1 ? soleWindow : nil;
}

static UIWindow *SGURLSourceWindow(UIApplication *application, id scene) {
    if (application.applicationState != UIApplicationStateActive) return nil;
    Class windowScene = objc_lookUpClass("UIWindowScene");
    if (scene) {
        if (![scene isKindOfClass:windowScene] || !SGURLSceneIsActive(scene)) return nil;
    } else {
        SEL selector = sel_registerName("connectedScenes");
        if (windowScene && [application respondsToSelector:selector]) {
            BOOL hasWindowScenes = NO;
            NSSet *scenes = ((id (*)(id, SEL))objc_msgSend)(application, selector);
            for (id connected in scenes) {
                if (![connected isKindOfClass:windowScene]) continue;
                hasWindowScenes = YES;
                if (!SGURLSceneIsActive(connected)) continue;
                // UIApplication supplies no source scene. Require a unique candidate.
                if (scene) return nil;
                scene = connected;
            }
            if (hasWindowScenes && !scene) return nil;
        }
    }
    SEL windows = sel_registerName("windows");
    return SGURLWindowForPresentation(((id (*)(id, SEL))objc_msgSend)(scene ?: application, windows));
}

static BOOL SGURLSourceIsActive(UIApplication *application, UIWindow *window, id scene) {
    return window && !window.hidden && window.alpha > 0 && application.applicationState == UIApplicationStateActive &&
        SGURLWindowScene(window) == scene && (!scene || SGURLSceneIsActive(scene));
}

static void SGURLReject(SGURLCompletion completion) {
    if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
}

@interface SGURLPrompt : NSObject {
    atomic_bool _closing;
}
@property(nonatomic, copy) SGURLCompletion completion;
@property(nonatomic, copy) SGURLNativeOpen open;
@property(nonatomic, copy) NSArray *observers;
@property(nonatomic, weak) UIViewController *owner;
@property(nonatomic, weak) UIAlertController *alert;
@property(nonatomic) BOOL completesOnExpiration;
- (void)requestExpiration;
- (BOOL)isClosing;
- (void)resolve:(NSURL *)approved;
@end

@implementation SGURLPrompt
- (instancetype)init {
    self = [super init];
    if (self) atomic_init(&_closing, false);
    return self;
}

- (void)requestExpiration {
    atomic_store_explicit(&_closing, true, memory_order_release);
}

- (BOOL)isClosing {
    return atomic_load_explicit(&_closing, memory_order_acquire);
}

- (void)resolve:(NSURL *)approved {
    SGURLNativeOpen open = self.open;
    if (!open) return;
    BOOL expired = atomic_exchange_explicit(&_closing, true, memory_order_acq_rel);
    if (expired) approved = nil;
    self.open = nil;
    UIViewController *owner = self.owner;
    if (owner && objc_getAssociatedObject(owner, &SGURLSourcePromptKey) == self)
        objc_setAssociatedObject(owner, &SGURLSourcePromptKey, nil, OBJC_ASSOCIATION_RETAIN);
    for (id observer in self.observers) [NSNotificationCenter.defaultCenter removeObserver:observer];
    self.observers = nil;
    // Departure may have been marked before its main-queue cleanup runs.
    SGURLCompletion completion = expired && !self.completesOnExpiration ? nil : self.completion;
    self.completion = nil;
    if (approved) open(approved, completion);
    else SGURLReject(completion);
}

- (void)dealloc {
    for (id observer in _observers) [NSNotificationCenter.defaultCenter removeObserver:observer];
    SGURLReject(_completion);
}
@end

static void SGURLExpirePrompt(SGURLPrompt *prompt) {
    if (!prompt) return;
    [prompt requestExpiration];
    if (!NSThread.isMainThread) {
        // StoreKit can ask the service to hide from its presentation queue.
        // Invalidate the original answer before forwarding on that queue.
        dispatch_async(dispatch_get_main_queue(), ^{ SGURLExpirePrompt(prompt); });
        return;
    }
    UIAlertController *alert = prompt.alert;
    [prompt resolve:nil];
    // Release the editor before UIKit hands the remote view back to SafariServices.
    [alert.viewIfLoaded endEditing:YES];
    __weak UIAlertController *weakAlert = alert;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *alert = weakAlert;
        if (alert.presentingViewController && !alert.isBeingDismissed)
            [alert dismissViewControllerAnimated:NO completion:nil];
    });
}

static void SGURLAlertDidDisappear(UIAlertController *alert, SEL selector, BOOL animated) {
    SGURLPrompt *prompt = objc_getAssociatedObject(alert, &SGURLPromptKey);
    void (*original)(UIAlertController *, SEL, BOOL) =
        (void *)atomic_load_explicit(&SGURLAlertDisappearPredecessor, memory_order_acquire);
    original(alert, selector, animated);
    // UIKit can complete the dismissal for an action in the same turn as its handler.
    if (prompt) dispatch_async(dispatch_get_main_queue(), ^{ [prompt resolve:nil]; });
}

static SGURLPrompt *SGURLPresentPrompt(UIApplication *application, UIWindow *window, UIViewController *owner,
                                       NSURL *url, SGURLActiveRule activeRule, SGURLCompletion completion,
                                       BOOL completesOnExpiration, SGURLNativeOpen originalOpen, SGURLNativeOpen open) {
    id scene = SGURLWindowScene(window);
    if (!atomic_load_explicit(&SGURLPromptReady, memory_order_acquire) || !url.scheme.length || !window ||
        (scene && (!SGURLSceneWillDeactivate || !SGURLSceneDidDisconnect)) ||
        (owner && objc_getAssociatedObject(owner, &SGURLSourcePromptKey))) {
        SGURLReject(completion);
        return nil;
    }
    SGURLPrompt *prompt = [SGURLPrompt new];
    prompt.completion = completion;
    prompt.open = open;
    prompt.owner = owner;
    prompt.completesOnExpiration = completesOnExpiration;
    // Bind the request before queuing presentation so departure can also cancel queued UI.
    if (owner) objc_setAssociatedObject(owner, &SGURLSourcePromptKey, prompt, OBJC_ASSOCIATION_RETAIN);
    BOOL scopedToOwner = owner != nil;
    __weak UIWindow *weakWindow = window;
    __weak UIViewController *weakOwner = owner;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!prompt.open) return;
        if ([prompt isClosing]) {
            [prompt resolve:nil];
            return;
        }
        NSDictionary *rule = activeRule();
        SGURLAction action = rule ? SGURLDecision(url, rule, NO) : SGURLActionBlock;
        if (action == SGURLActionBlock) {
            [prompt resolve:nil];
            return;
        }
        if (action == SGURLActionAllow && originalOpen) {
            // No alert has been presented. Continue with the unmodified native request.
            prompt.open = originalOpen;
            [prompt resolve:url];
            return;
        }
        UIWindow *presentationWindow = weakWindow;
        UIViewController *presenter = SGURLTopViewController(scopedToOwner ? weakOwner : presentationWindow.rootViewController);
        if (!presentationWindow || presenter.viewIfLoaded.window != presentationWindow ||
            [presenter isKindOfClass:UIAlertController.class] ||
            presenter.isBeingPresented || presenter.isBeingDismissed) {
            [prompt resolve:nil];
            return;
        }
        // Keep the prompt's own translations available inside sandboxed processes.
        NSArray *languages = CFBridgingRelease(CFLocaleCopyPreferredLanguages());
        BOOL chinese = [[NSBundle preferredLocalizationsFromArray:@[@"en", @"zh-Hans"] forPreferences:languages].firstObject isEqual:@"zh-Hans"];
        NSString *originalText = url.absoluteString ?: @"";
        NSString *message = chinese ? [NSString stringWithFormat:@"原链接\n%@\n\n可在下方编辑。", originalText]
                                    : [NSString stringWithFormat:@"Original link\n%@\n\nEdit the link below.", originalText];
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:chinese ? @"打开链接" : @"Open Link"
                                                                         message:message
                                                                  preferredStyle:UIAlertControllerStyleAlert];
        prompt.alert = alert;
        objc_setAssociatedObject(alert, &SGURLPromptKey, prompt, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
            field.text = originalText;
            field.accessibilityLabel = chinese ? @"要打开的链接" : @"Link to open";
            field.autocapitalizationType = UITextAutocapitalizationTypeNone;
            field.autocorrectionType = UITextAutocorrectionTypeNo;
            field.keyboardType = UIKeyboardTypeURL;
            field.clearButtonMode = UITextFieldViewModeWhileEditing;
        }];
        __weak UIAlertController *weakAlert = alert;
        [alert addAction:[UIAlertAction actionWithTitle:chinese ? @"取消" : @"Cancel"
                                                  style:UIAlertActionStyleCancel
                                                handler:^(UIAlertAction *action) {
            [prompt resolve:nil];
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:chinese ? @"打开" : @"Open"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            NSString *text = weakAlert.textFields.firstObject.text;
            // The original URL can carry native context beyond its displayed string.
            NSURL *edited = [text isEqualToString:originalText] ? url : (text.length ? [NSURL URLWithString:text] : nil);
            NSDictionary *updatedRule = edited.scheme.length ? activeRule() : nil;
            BOOL allowed = updatedRule && SGURLDecision(edited, updatedRule, NO) != SGURLActionBlock;
            [prompt resolve:allowed ? edited : nil];
        }]];
        __weak SGURLPrompt *weakPrompt = prompt;
        void (^cancel)(NSNotification *) = ^(NSNotification *notification) {
            if (scopedToOwner) {
                SGURLExpirePrompt(weakPrompt);
            } else {
                [weakPrompt resolve:nil];
                [weakAlert dismissViewControllerAnimated:NO completion:nil];
            }
        };
        NSNotificationCenter *notifications = NSNotificationCenter.defaultCenter;
        NSOperationQueue *mainQueue = NSOperationQueue.mainQueue;
        if (scene) {
            prompt.observers = @[
                [notifications addObserverForName:SGURLSceneWillDeactivate object:scene queue:mainQueue usingBlock:cancel],
                [notifications addObserverForName:SGURLSceneDidDisconnect object:scene queue:mainQueue usingBlock:cancel],
            ];
        } else {
            prompt.observers = @[
                [notifications addObserverForName:UIApplicationWillResignActiveNotification object:application queue:mainQueue usingBlock:cancel],
            ];
        }
        if ([prompt isClosing]) {
            [prompt resolve:nil];
            return;
        }
        [presenter presentViewController:alert animated:YES completion:nil];
        if (!alert.presentingViewController) [prompt resolve:nil];
    });
    return prompt;
}

static void SGURLAsk(UIApplication *application, id senderScene, NSURL *url, SGURLCompletion completion,
                     SGURLNativeOpen open) {
    if (!NSThread.isMainThread) {
        SGURLReject(completion);
        return;
    }
    // Capture the window at the call site because focus can change before presentation.
    UIWindow *window = SGURLSourceWindow(application, senderScene);
    id scene = SGURLWindowScene(window);
    SGURLPresentPrompt(application, window, nil, url, ^NSDictionary *{
        return SGURLSourceIsActive(application, window, scene) ? SGRule(@"url") : nil;
    }, completion, NO, nil, open);
}

typedef void (^SGSafariWebOpen)(NSURL *, id);
static BOOL SGSafariHandleWebAppLink(const void *caller, NSURL *url, SGURLAppLinkCompletion completion,
                                     BOOL configured, id configuration, SGSafariWebOpen forward);

static void SGURLAppLinkOpen(id receiver, SEL selector, NSURL *url, SGURLAppLinkCompletion completion) {
    const void *caller = __builtin_return_address(0);
    __typeof__(&SGURLAppLinkOpen) original = (__typeof__(&SGURLAppLinkOpen))
        atomic_load_explicit(&SGURLAppLinkOpenPredecessor, memory_order_acquire);
    if (SGSafariRule) {
        if (!SGSafariHandleWebAppLink(caller, url, completion, NO, nil, ^(NSURL *edited, id unused) {
            original(receiver, selector, edited, completion);
        })) original(receiver, selector, url, completion);
        return;
    }
    BOOL web = SGURLIsWebAppLinkCaller(caller, completion, NO);
    BOOL direct = !web && SGURLDirectAppLinkSupported && SGIsDirectAppCaller(caller);
    SGURLAction action = web || direct ? SGURLDecision(url, SGRule(@"url"), NO) : SGURLActionAllow;
    if (action == SGURLActionAllow) {
        original(receiver, selector, url, completion);
        return;
    }

    SGURLCompletion declined = nil;
    if (completion) declined = ^(BOOL opened) { completion(opened, nil); };
    if (direct && action == SGURLActionAsk) {
        SGURLAsk(UIApplication.sharedApplication, nil, url, declined, ^(NSURL *edited, SGURLCompletion unused) {
            original(receiver, selector, edited, completion);
        });
        return;
    }

    // A WebKit attempt can be ordinary navigation. An unsuccessful transfer lets it continue.
    SGURLReject(declined);
}

static void SGURLAppLinkOpenWithConfiguration(id receiver, SEL selector, NSURL *url, id configuration,
                                             SGURLAppLinkCompletion completion) {
    const void *caller = __builtin_return_address(0);
    __typeof__(&SGURLAppLinkOpenWithConfiguration) original = (__typeof__(&SGURLAppLinkOpenWithConfiguration))
        atomic_load_explicit(&SGURLAppLinkOpenWithConfigurationPredecessor, memory_order_acquire);
    if (SGSafariRule) {
        if (!SGSafariHandleWebAppLink(caller, url, completion, YES, configuration, ^(NSURL *edited, id saved) {
            original(receiver, selector, edited, saved, completion);
        })) original(receiver, selector, url, configuration, completion);
        return;
    }
    BOOL web = SGURLIsWebAppLinkCaller(caller, completion, YES);
    BOOL direct = !web && SGURLDirectConfiguredAppLinkSupported && SGIsDirectAppCaller(caller);
    SGURLAction action = web || direct ? SGURLDecision(url, SGRule(@"url"), NO) : SGURLActionAllow;
    if (action == SGURLActionAllow) {
        original(receiver, selector, url, configuration, completion);
        return;
    }

    SGURLCompletion declined = nil;
    if (completion) declined = ^(BOOL opened) { completion(opened, nil); };
    id savedConfiguration = nil;
    if (direct && action == SGURLActionAsk && NSThread.isMainThread &&
        SGURLSnapshotOpenConfiguration(configuration, &savedConfiguration)) {
        SGURLAsk(UIApplication.sharedApplication, nil, url, declined, ^(NSURL *edited, SGURLCompletion unused) {
            original(receiver, selector, edited, savedConfiguration, completion);
        });
        return;
    }
    SGURLReject(declined);
}

static BOOL SGURLInstallPublishedHook(Class cls, SEL selector, IMP replacement, _Atomic(IMP) *slot, BOOL classMethod) {
    Method method = classMethod ? class_getClassMethod(cls, selector) : class_getInstanceMethod(cls, selector);
    if (!method) return NO;
    IMP current = method_getImplementation(method);
    if (!current || current == replacement) return NO;
    // The backend can publish a replacement before returning its predecessor.
    atomic_store_explicit(slot, current, memory_order_release);
    IMP predecessor = NULL;
    BOOL installed = classMethod ? SGInstallClassHook(cls, selector, replacement, &predecessor)
                                 : SGInstallInstanceHook(cls, selector, replacement, &predecessor);
    if (!installed) return NO;
    atomic_store_explicit(slot, predecessor, memory_order_release);
    return YES;
}

static BOOL SGURLInstallPromptSupport(void) {
    if (atomic_load_explicit(&SGURLPromptReady, memory_order_acquire)) return YES;
    NSNotificationName const __unsafe_unretained *deactivate =
        (NSNotificationName const __unsafe_unretained *)dlsym(RTLD_DEFAULT, "UISceneWillDeactivateNotification");
    NSNotificationName const __unsafe_unretained *disconnect =
        (NSNotificationName const __unsafe_unretained *)dlsym(RTLD_DEFAULT, "UISceneDidDisconnectNotification");
    if (deactivate) SGURLSceneWillDeactivate = *deactivate;
    if (disconnect) SGURLSceneDidDisconnect = *disconnect;
    Class alert = UIAlertController.class;
    SEL disappear = @selector(viewDidDisappear:);
    if (!SGURLSelectorMatches(class_getInstanceMethod(alert, disappear), "v20@0:8B16") ||
        !SGURLInstallPublishedHook(alert, disappear, (IMP)SGURLAlertDidDisappear, &SGURLAlertDisappearPredecessor, NO))
        return NO;
    atomic_store_explicit(&SGURLPromptReady, true, memory_order_release);
    return YES;
}

static Class SGSafariNavigationResult;
static SEL SGSafariCompleteSelector, SGSafariResolveSelector, SGSafariResultTypeSelector, SGSafariResultAppLinkSelector;
typedef void (^SGSafariNavigationReply)(NSInteger);
static _Atomic(IMP) SGSafariDecidePredecessor, SGSafariRedirectPredecessor, SGSafariNavigationRequestPredecessor;
static void (*SGSafariComplete)(id, SEL, id, NSURLRequest *, NSInteger);
static id (*SGSafariResolveExternalURL)(id, SEL, NSURL *, NSString *);
static NSInteger (*SGSafariResultType)(id, SEL);
static id (*SGSafariResultAppLink)(id, SEL);
static SGFunctionRange SGSafariDecisionRange;
static BOOL SGSafariFullRedirect;
static BOOL SGSafariCanAsk;
static _Atomic(IMP) SGSafariHostDidEnterBackgroundPredecessor, SGSafariViewWillDisappearPredecessor;
static _Atomic(IMP) SGSafariWebDecisionPredecessor;
static char SGSafariWebNavigationKey;

enum {
    SGSafariContinueWithoutPrompt = 0,
    SGSafariCancelRedirect = 2,
    SGSafariExternalNavigation = 3,
    SGSafariInitialPromptPolicy = 2,
    SGSafariAppLinkEnabled = 3,
};

@interface SGSafariDecisionObservation : NSObject
@property(nonatomic) NSUInteger replies;
@property(nonatomic) BOOL requestedCancel;
@end

@implementation SGSafariDecisionObservation
@end

typedef struct {
    __unsafe_unretained id receiver;
    __unsafe_unretained id result;
    __unsafe_unretained WKNavigationAction *action;
    __unsafe_unretained SGSafariDecisionObservation *observation;
    NSURLRequest *__strong *request;
    NSUInteger requestReads;
} SGSafariDecisionScope;

static _Thread_local SGSafariDecisionScope *SGSafariCurrentDecision;

static BOOL SGSafariFromDecisionMethod(const void *caller) {
#if __has_feature(ptrauth_calls)
    caller = ptrauth_strip(caller, ptrauth_key_return_address);
#endif
    return (uintptr_t)caller >= SGSafariDecisionRange.begin && (uintptr_t)caller < SGSafariDecisionRange.end;
}

static NSURLRequest *SGSafariNavigationRequest(WKNavigationAction *action, SEL selector) {
    __typeof__(&SGSafariNavigationRequest) original = (__typeof__(&SGSafariNavigationRequest))
        atomic_load_explicit(&SGSafariNavigationRequestPredecessor, memory_order_acquire);
    NSURLRequest *request = original(action, selector);
    SGSafariDecisionScope *scope = SGSafariCurrentDecision;
    if (scope && scope->action == action && scope->observation.requestedCancel && scope->observation.replies == 1 &&
        SGSafariFromDecisionMethod(__builtin_return_address(0))) {
        // Bind the request returned after cancellation to the same redirect.
        if (++scope->requestReads == 1 && [request isKindOfClass:NSURLRequest.class])
            *scope->request = request;
    }
    return request;
}

static void SGSafariDecide(id receiver, SEL selector, id webView, WKNavigationAction *action, id result,
                           SGSafariNavigationReply reply) {
    __typeof__(&SGSafariDecide) original = (__typeof__(&SGSafariDecide))
        atomic_load_explicit(&SGSafariDecidePredecessor, memory_order_acquire);
    const char *signature = NSThread.isMainThread && object_getClass(result) == SGSafariNavigationResult &&
        SGSafariResultType(result, SGSafariResultTypeSelector) == SGSafariExternalNavigation &&
        !SGSafariResultAppLink(result, SGSafariResultAppLinkSelector) && reply
        ? SGAppBlockTypeEncoding(reply) : NULL;
    SGSafariDecisionObservation *observation = nil;
    SGSafariNavigationReply forwarded = reply;
    if (signature && !strcmp(signature, "v16@?0q8")) {
        observation = [SGSafariDecisionObservation new];
        forwarded = ^(NSInteger policy) {
            SGSafariDecisionScope *current = SGSafariCurrentDecision;
            BOOL active = current && current->observation == observation;
            BOOL direct = active && SGSafariFromDecisionMethod(__builtin_return_address(0));
            if (active) observation.replies++;
            reply(policy);
            // The native policy block has returned, but its WebKit reply can still be pending.
            if (direct && policy == WKNavigationActionPolicyCancel && observation.replies == 1)
                observation.requestedCancel = YES;
        };
    }
    NSURLRequest *request = nil;
    SGSafariDecisionScope scope = {.receiver = receiver, .result = result, .action = action,
        .observation = observation, .request = &request};
    SGSafariDecisionScope *previous = SGSafariCurrentDecision;
    SGSafariCurrentDecision = &scope;
    @try {
        original(receiver, selector, webView, action, result, forwarded);
    } @finally {
        SGSafariCurrentDecision = previous;
    }
}

static void SGSafariHostDidEnterBackground(id controller, SEL selector) {
    __typeof__(&SGSafariHostDidEnterBackground) original = (__typeof__(&SGSafariHostDidEnterBackground))
        atomic_load_explicit(&SGSafariHostDidEnterBackgroundPredecessor, memory_order_acquire);
    objc_setAssociatedObject(controller, &SGSafariWebNavigationKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    SGURLExpirePrompt(objc_getAssociatedObject(controller, &SGURLSourcePromptKey));
    original(controller, selector);
}

static void SGSafariViewWillDisappear(id controller, SEL selector, BOOL animated) {
    __typeof__(&SGSafariViewWillDisappear) original = (__typeof__(&SGSafariViewWillDisappear))
        atomic_load_explicit(&SGSafariViewWillDisappearPredecessor, memory_order_acquire);
    objc_setAssociatedObject(controller, &SGSafariWebNavigationKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    SGURLExpirePrompt(objc_getAssociatedObject(controller, &SGURLSourcePromptKey));
    original(controller, selector, animated);
}

static SGURLActiveRule SGSafariActiveRule(UIViewController *controller, UIWindow *window,
                                         SGSafariURLIdentity *identity, BOOL webNavigation) {
    id scene = SGURLWindowScene(window);
    __weak UIViewController *weakController = controller;
    __weak UIWindow *weakWindow = window;
    return ^NSDictionary *{
        UIViewController *source = weakController;
        UIWindow *sourceWindow = weakWindow;
        if (!sourceWindow || source.viewIfLoaded.window != sourceWindow || sourceWindow.hidden ||
            sourceWindow.alpha <= 0 || source.isBeingDismissed || SGURLWindowScene(sourceWindow) != scene ||
            (scene && !SGURLSceneIsActive(scene))) return nil;
        NSDictionary *currentRule = SGSafariRule(identity.applicationIdentifier, identity.processPath);
        if (webNavigation && objc_getAssociatedObject(source, &SGSafariWebNavigationKey) != identity) return nil;
        return SGSafariURLIdentityIsCurrent(identity, source) ? currentRule : nil;
    };
}

typedef void (^SGSafariWebReply)(WKNavigationActionPolicy, id);
typedef struct {
    __weak UIViewController *controller;
    __unsafe_unretained SGSafariURLIdentity *identity;
    __unsafe_unretained NSURL *url;
    BOOL claimed;
} SGSafariWebScope;
static _Thread_local SGSafariWebScope *SGSafariCurrentWeb;

static void SGSafariWebDecision(UIViewController *controller, SEL selector, id webController,
                                WKNavigationAction *action, SGSafariWebReply reply) {
    __typeof__(&SGSafariWebDecision) original = (__typeof__(&SGSafariWebDecision))
        atomic_load_explicit(&SGSafariWebDecisionPredecessor, memory_order_acquire);
    if (!NSThread.isMainThread || !reply ||
        !SGSafariURLIsWebDecision(controller, webController, __builtin_return_address(0)) ||
        object_getClass(action) != objc_lookUpClass("WKNavigationAction") || !action.targetFrame.mainFrame) {
        original(controller, selector, webController, action, reply);
        return;
    }

    NSURL *url = action.request.URL;
    NSString *scheme = SGURLScheme(url);
    SGSafariURLIdentity *identity = ([scheme isEqual:@"https"] || [scheme isEqual:@"http"]) &&
        !SGSafariURLIsAuthenticationCallback(controller, url) ? SGSafariURLCaptureIdentity(controller) : nil;
    // A new main-frame action supersedes a pending answer even at the same URL.
    objc_setAssociatedObject(controller, &SGSafariWebNavigationKey, identity, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!identity) {
        original(controller, selector, webController, action, reply);
        return;
    }
    __weak UIViewController *weakController = controller;
    original(controller, selector, webController, action, ^(WKNavigationActionPolicy policy, id preferences) {
        // WebKit can try an App Link inside the policy reply without a Safari redirect.
        SGSafariWebScope scope = {.controller = weakController, .identity = identity, .url = url};
        SGSafariWebScope *previous = SGSafariCurrentWeb;
        SGSafariCurrentWeb = policy == WKNavigationActionPolicyAllow && NSThread.isMainThread ? &scope : NULL;
        @try {
            reply(policy, preferences);
        } @finally {
            SGSafariCurrentWeb = previous;
        }
    });
}

static void SGSafariCheckWebTarget(NSURL *url, void (^resolved)(BOOL)) {
    typedef id (*Initializer)(id __attribute__((ns_consumed)), SEL, NSURL *) __attribute__((ns_returns_retained));
    static Class linkClass;
    static Initializer initialize;
    static NSURL *(*getURL)(id, SEL);
    static void (*decide)(id, SEL, void (^)(NSInteger));
    static dispatch_once_t once;
    SEL strategy = sel_registerName("_sf_decideOpenStrategyAndCallCompletionHandlerOnMainThread:");
    dispatch_once(&once, ^{
        linkClass = objc_lookUpClass("WBSAppLink");
        if (class_getSuperclass(linkClass) != NSObject.class) return;
        initialize = (Initializer)SGSafariURLAppLinkMethod(linkClass, @selector(initWithURL:), "@24@0:8@16");
        getURL = (void *)SGSafariURLAppLinkURLGetter(linkClass);
        decide = (void *)SGSafariURLAppLinkStrategy(linkClass, strategy);
    });
    id link = initialize && getURL && decide ? initialize([linkClass alloc], @selector(initWithURL:), url) : nil;
    if (!link || object_getClass(link) != linkClass ||
        ![getURL(link, sel_registerName("url")).absoluteString isEqualToString:url.absoluteString]) {
        resolved(NO);
        return;
    }
    decide(link, strategy, ^(NSInteger result) {
        resolved(result == SGSafariAppLinkEnabled &&
            [getURL(link, sel_registerName("url")).absoluteString isEqualToString:url.absoluteString]);
    });
}

static BOOL SGSafariHandleWebAppLink(const void *caller, NSURL *url, SGURLAppLinkCompletion completion,
                                     BOOL configured, id configuration, SGSafariWebOpen forward) {
    SGSafariWebScope *scope = SGSafariCurrentWeb;
    BOOL first;
    if (!scope || scope->claimed || ![scope->url.absoluteString isEqualToString:url.absoluteString] ||
        !SGWebAppLinkMatches(caller, completion, configured, &first)) return NO;
    scope->claimed = YES;
    UIViewController *controller = scope->controller;
    SGSafariURLIdentity *identity = scope->identity;
    NSDictionary *rule = SGSafariRule(identity.applicationIdentifier, identity.processPath);
    SGURLAction action = SGURLDecision(url, rule, NO);
    if (action == SGURLActionAllow && ![rule[@"mode"] isEqual:@"spoof"]) return NO;
    SGURLCompletion decline = ^(BOOL opened) { completion(opened, nil); };
    if (action == SGURLActionBlock || objc_getAssociatedObject(controller, &SGSafariWebNavigationKey) != identity ||
        !SGSafariURLIdentityIsCurrent(identity, controller)) {
        SGURLReject(decline);
        return YES;
    }
    if (action == SGURLActionAllow) return NO;
    id saved = nil;
    if (!SGSafariCanAsk || !SGURLSnapshotOpenConfiguration(configuration, &saved)) {
        SGURLReject(decline);
        return YES;
    }
    SGURLNativeOpen open = ^(NSURL *target, SGURLCompletion unused) { forward(target, saved); };
    __weak UIViewController *weakController = controller;
    __weak UIWindow *weakWindow = controller.viewIfLoaded.window;
    SGURLActiveRule activeRule = SGSafariActiveRule(controller, weakWindow, identity, YES);
    // Only a resolved external target merits a prompt. Failure keeps WebKit on the web.
    SGSafariCheckWebTarget(url, ^(BOOL external) {
        UIViewController *source = weakController;
        if (!source || !external || !activeRule()) {
            SGURLReject(decline);
            return;
        }
        SGURLPresentPrompt(UIApplication.sharedApplication, weakWindow, source, url, activeRule, decline, YES, open,
            ^(NSURL *edited, SGURLCompletion reject) {
                if ([edited.absoluteString isEqualToString:url.absoluteString]) {
                    open(url, reject);
                    return;
                }
                SGSafariCheckWebTarget(edited, ^(BOOL canOpen) {
                    NSDictionary *current = activeRule();
                    if (canOpen && current && SGURLDecision(edited, current, NO) != SGURLActionBlock) open(edited, reject);
                    else SGURLReject(reject);
                });
            });
    });
    return YES;
}

static void SGSafariRedirect(id receiver, SEL selector, id result, NSURLRequest *request,
                             NSInteger promptPolicy, BOOL mainFrame, id userAction) {
    __typeof__(&SGSafariRedirect) original = (__typeof__(&SGSafariRedirect))
        atomic_load_explicit(&SGSafariRedirectPredecessor, memory_order_acquire);
    if (!SGSafariFullRedirect) {
        SGSafariDecisionScope *scope = SGSafariCurrentDecision;
        SGSafariDecisionObservation *observation = scope ? scope->observation : nil;
        BOOL directRedirect = scope && mainFrame && promptPolicy == SGSafariInitialPromptPolicy &&
            observation.requestedCancel && observation.replies == 1 && scope->receiver == receiver &&
            scope->result == result && SGSafariFromDecisionMethod(__builtin_return_address(0)) &&
            scope->requestReads == 1 && request && request == *scope->request &&
            !SGSafariResultAppLink(result, SGSafariResultAppLinkSelector);
        if (!directRedirect) {
            original(receiver, selector, result, request, promptPolicy, mainFrame, userAction);
            return;
        }
        observation.requestedCancel = NO;
    }
    NSURL *url = SGSafariURLResolvedURL(result);
    SGSafariURLIdentity *identity = NSThread.isMainThread && url.scheme.length &&
        !SGSafariURLIsAuthenticationCallback(receiver, url) ? SGSafariURLCaptureIdentity(receiver) : nil;
    NSDictionary *rule = identity ? SGSafariRule(identity.applicationIdentifier, identity.processPath) : nil;
    SGURLAction action = SGURLDecision(url, rule, NO);
    // A disconnect while reading the rule can invalidate both opening and native cancel.
    BOOL protectedRedirect = [rule[@"mode"] isEqual:@"spoof"] && (SGSafariFullRedirect || action == SGURLActionAllow);
    if ((action == SGURLActionBlock || protectedRedirect) &&
        !SGSafariURLIdentityIsCurrent(identity, receiver)) return;
    if (action == SGURLActionAllow || (action == SGURLActionAsk && !SGSafariFullRedirect)) {
        original(receiver, selector, result, request, promptPolicy, mainFrame, userAction);
        return;
    }
    if (action == SGURLActionBlock || !SGSafariCanAsk) {
        // Safari's decision still owns any pending WebKit reply.
        SGSafariComplete(receiver, SGSafariCompleteSelector, result, request, SGSafariCancelRedirect);
        return;
    }

    UIViewController *controller = receiver;
    UIWindow *window = controller.viewIfLoaded.window;
    __weak UIViewController *weakController = controller;
    __weak UIWindow *weakWindow = window;
    SGURLActiveRule activeRule = SGSafariActiveRule(controller, window, identity, NO);
    SGURLCompletion decline = ^(BOOL opened) {
        UIViewController *source = weakController;
        UIWindow *sourceWindow = weakWindow;
        if (!opened && sourceWindow && source.viewIfLoaded.window == sourceWindow && !source.isBeingDismissed &&
            SGSafariURLIdentityIsCurrent(identity, source))
            SGSafariComplete(source, SGSafariCompleteSelector, result, request, SGSafariCancelRedirect);
    };
    SGURLPresentPrompt(UIApplication.sharedApplication, window, controller, url, activeRule, decline, NO,
        ^(NSURL *unchanged, SGURLCompletion unused) {
            UIViewController *source = weakController;
            if (source) original(source, selector, result, request, promptPolicy, mainFrame, userAction);
        },
        ^(NSURL *edited, SGURLCompletion fallback) {
            id approvedResult = result;
            if (![edited.absoluteString isEqualToString:url.absoluteString]) {
                // Resolve again so an edited address cannot inherit the old target application.
                approvedResult = SGSafariResolveExternalURL(SGSafariNavigationResult, SGSafariResolveSelector, edited, nil);
                if (object_getClass(approvedResult) != SGSafariNavigationResult ||
                    ![SGSafariURLResolvedURL(approvedResult).absoluteString isEqualToString:edited.absoluteString] ||
                    SGSafariResultType(approvedResult, SGSafariResultTypeSelector) != SGSafariExternalNavigation) {
                    SGURLReject(fallback);
                    return;
                }
            }
            NSDictionary *updatedRule = activeRule();
            UIViewController *source = weakController;
            if (!updatedRule || !source || SGURLDecision(edited, updatedRule, NO) == SGURLActionBlock) {
                SGURLReject(fallback);
                return;
            }
            // Safari's own affirmative action continues with prompt policy zero.
            original(source, selector, approvedResult, request, SGSafariContinueWithoutPrompt, mainFrame, userAction);
        });
}

__attribute__((visibility("default"))) void SGInstallSafariViewServiceURLHooks(
    const SGHostInterface *host, SGURLServiceRuleReader readRule) {
    SGHost = *host;
    SGSafariURLNavigationHooks hooks;
    if (!SGSafariURLPrepareIdentity(&hooks)) {
        SGRegisterModule(@"urlSafariViewService", @"unavailable", @[]);
        return;
    }

    SGSafariRule = readRule;
    SGSafariNavigationResult = objc_lookUpClass("_SFNavigationResult");
    SGSafariCompleteSelector = sel_registerName("_completeRedirectToExternalNavigationResult:fromOriginalRequest:dialogResult:");
    SGSafariResolveSelector = sel_registerName("resultWithRedirectToExternalURL:preferredApplicationBundleIdentifier:");
    SGSafariResultTypeSelector = sel_registerName("type");
    SGSafariFullRedirect = hooks.fullRedirect;
    SGSafariDecisionRange = hooks.decisionRange;
    SGSafariComplete = (void *)SGSafariURLRedirectCompletion(hooks.browser, SGSafariCompleteSelector);
    SGSafariResultType = (void *)SGSafariURLResultPropertyGetter(SGSafariNavigationResult, SGSafariResultTypeSelector, "q", "q16@0:8");
    if (SGSafariFullRedirect) {
        SGSafariResolveExternalURL = (void *)SGSafariURLExternalResultFactory(SGSafariNavigationResult, SGSafariResolveSelector);
    }
    if (hooks.decide) {
        SGSafariResultAppLinkSelector = sel_registerName("appLink");
        SGSafariResultAppLink = (void *)SGSafariURLResultPropertyGetter(SGSafariNavigationResult, SGSafariResultAppLinkSelector,
                                                                      "@\"WBSAppLink\"", "@16@0:8");
    }
    Class controller = objc_lookUpClass("SFBrowserServiceViewController");
    SEL background = sel_registerName("_hostApplicationDidEnterBackground");
    SEL disappear = @selector(viewWillDisappear:);
    SGSafariCanAsk = SGSafariComplete && SGSafariResolveExternalURL && SGSafariResultType && SGURLInstallPromptSupport() &&
        SGSafariURLCanObserveHostBackground(controller, background) &&
        SGSafariURLCanObserveDisappearance(controller) &&
        SGURLInstallPublishedHook(controller, background, (IMP)SGSafariHostDidEnterBackground,
            &SGSafariHostDidEnterBackgroundPredecessor, NO) &&
        SGURLInstallPublishedHook(controller, disappear, (IMP)SGSafariViewWillDisappear,
            &SGSafariViewWillDisappearPredecessor, NO);
    BOOL observeRequest = NO;
    if (hooks.decide && SGSafariComplete && SGSafariResultType && SGSafariResultAppLink) {
        Class action = objc_lookUpClass("WKNavigationAction");
        SEL request = @selector(request);
        observeRequest = SGSafariURLCanObserveNavigationRequest(action, request) &&
            SGURLInstallPublishedHook(action, request, (IMP)SGSafariNavigationRequest,
                &SGSafariNavigationRequestPredecessor, NO);
    }
    BOOL redirectInstalled = SGSafariComplete && (SGSafariFullRedirect || observeRequest) &&
        SGURLInstallPublishedHook(hooks.browser, hooks.redirect, (IMP)SGSafariRedirect, &SGSafariRedirectPredecessor, NO);
    BOOL directInstalled = redirectInstalled && observeRequest && hooks.decide &&
        SGURLInstallPublishedHook(hooks.browser, hooks.decide, (IMP)SGSafariDecide, &SGSafariDecidePredecessor, NO);
    BOOL installed = redirectInstalled && (SGSafariFullRedirect || directInstalled);
    SEL webDecision = sel_registerName("webViewController:decidePolicyForNavigationAction:decisionHandler:");
    if (installed && SGSafariFullRedirect && SGSafariURLPrepareWebDecision(hooks.browser, webDecision)) {
        SGURLResolveOpenConfiguration();
        if (SGURLInstallAppLinks(nil))
            SGURLInstallPublishedHook(hooks.browser, webDecision, (IMP)SGSafariWebDecision, &SGSafariWebDecisionPredecessor, NO);
    }
    SGRegisterModule(@"urlSafariViewService", installed ? @"partial" : @"unavailable", installed ? @[
        @"SafariServices external navigation with a verified host",
    ] : @[]);
}

typedef void (^SGStandaloneSafariResolution)(id);
typedef void (^SGStandaloneSafariDialogReply)(NSInteger);
typedef void (^SGStandaloneSafariStrategyReply)(NSInteger);
typedef void (^SGStandaloneSafariAppLinkReply)(NSError *);

enum { SGStandaloneSafariWebResult = 1, SGStandaloneSafariAppLinkDisabled = 1 };

@interface SGStandaloneSafariRequest : NSObject
@property(nonatomic, strong) id result;
@property(nonatomic, strong) SGStandaloneSafariIdentity *identity;
@property(nonatomic, weak) id navigationTab;
@property(nonatomic, strong) NSObject *navigation;
@property(nonatomic) BOOL tracksAppLink;
@property(nonatomic, copy) NSURL *navigationURL;
@property(nonatomic, strong) id appLink;
@property(nonatomic) BOOL appLinkFromExternalResult;
@property(nonatomic) BOOL gateMatches;
@end

@implementation SGStandaloneSafariRequest
@end

typedef struct SGStandaloneSafariFrame {
    __unsafe_unretained SGStandaloneSafariRequest *request;
    struct SGStandaloneSafariFrame *previous;
} SGStandaloneSafariFrame;

static _Thread_local SGStandaloneSafariFrame *SGStandaloneSafariCurrent;
static NSMapTable *SGStandaloneSafariPrompts;
static BOOL SGStandaloneSafariCanAsk;
static _Atomic(BOOL) SGStandaloneSafariGateReady;
static _Atomic(BOOL) SGStandaloneSafariAppLinksReady;
static _Atomic(BOOL) SGStandaloneSafariAppLinkOpenReady;
static BOOL SGStandaloneSafariAppLinksCanAsk;
static char SGStandaloneSafariNavigationKey;
static _Atomic(IMP) SGStandaloneSafariResolvePredecessor, SGStandaloneSafariGatePredecessor;
static _Atomic(IMP) SGStandaloneSafariDialogPredecessor, SGStandaloneSafariOpenPredecessor;
static _Atomic(IMP) SGStandaloneSafariSetActivePredecessor, SGStandaloneSafariNavigationPredecessor;
static _Atomic(IMP) SGStandaloneSafariStrategyPredecessor, SGStandaloneSafariAppLinkOpenPredecessor;
static NSError *SGWorkspaceNoHandlerError(void);

static void SGStandaloneSafariWithRequest(SGStandaloneSafariRequest *request, dispatch_block_t invoke) {
    SGStandaloneSafariFrame frame = {request, SGStandaloneSafariCurrent};
    request.gateMatches = NO;
    SGStandaloneSafariCurrent = &frame;
    @try {
        invoke();
    } @finally {
        SGStandaloneSafariCurrent = frame.previous;
    }
}

static BOOL SGStandaloneSafariNavigationMatches(id tab, NSObject *navigation) {
    return !navigation || objc_getAssociatedObject(tab, &SGStandaloneSafariNavigationKey) == navigation;
}

static BOOL SGStandaloneSafariRequestIsCurrent(SGStandaloneSafariRequest *request) {
    SGStandaloneSafariIdentity *identity = request.identity;
    return [identity isCurrent] && SGStandaloneSafariNavigationMatches(identity.tab, request.navigation);
}

static void SGStandaloneSafariResolve(id receiver, SEL selector, NSURLRequest *request, BOOL mainFrame, BOOL disallow,
                                      id preferred, id decision, SGStandaloneSafariResolution completion) {
    __typeof__(&SGStandaloneSafariResolve) original = (__typeof__(&SGStandaloneSafariResolve))
        atomic_load_explicit(&SGStandaloneSafariResolvePredecessor, memory_order_acquire);
    BOOL verifiedCaller = mainFrame && completion && SGStandaloneSafariFromNavigationImage(__builtin_return_address(0));
    if (verifiedCaller) {
        // The outer method declares a block, but only its descriptor types the result slot.
        const char *encoding = SGAppBlockTypeEncoding(completion);
        verifiedCaller = encoding && !strcmp(encoding, "v16@?0@\"_SFNavigationResult\"8");
    }
    if (!verifiedCaller) {
        original(receiver, selector, request, mainFrame, disallow, preferred, decision, completion);
        return;
    }

    SGStandaloneSafariRequest *navigation = SGStandaloneSafariCurrent ? SGStandaloneSafariCurrent->request : nil;
    original(receiver, selector, request, mainFrame, disallow, preferred, decision, ^(id result) {
        if (!NSThread.isMainThread) {
            completion(result);
            return;
        }
        BOOL gateReady = atomic_load_explicit(&SGStandaloneSafariGateReady, memory_order_acquire);
        id appLink = navigation.tracksAppLink && gateReady &&
            atomic_load_explicit(&SGStandaloneSafariAppLinkOpenReady, memory_order_acquire) ?
            SGStandaloneSafariAppLinkForResult(result) : nil;
        BOOL webAppLinkCandidate = navigation.tracksAppLink && SGStandaloneSafariResultType(result) == SGStandaloneSafariWebResult;
        if (!appLink && !webAppLinkCandidate && (!gateReady || !SGStandaloneSafariExternalApplication(result))) {
            completion(result);
            return;
        }
        SGStandaloneSafariRequest *scoped = [SGStandaloneSafariRequest new];
        scoped.result = result;
        if (appLink || webAppLinkCandidate) {
            scoped.identity = navigation.identity;
            scoped.tracksAppLink = YES;
            scoped.navigationURL = request.URL;
            scoped.appLink = appLink;
            scoped.appLinkFromExternalResult = appLink != nil;
        }
        // Ordinary external results can inherit the original tab's navigation,
        // including when the separate App Link adapter was not installed.
        if (!navigation.result || scoped.tracksAppLink) {
            scoped.navigationTab = navigation.navigationTab;
            scoped.navigation = navigation.navigation;
        }
        SGStandaloneSafariWithRequest(scoped, ^{ completion(result); });
    });
}

static BOOL SGStandaloneSafariAppLinkReplyMatches(id block, const char *type) {
    const char *encoding = SGAppBlockTypeEncoding(block);
    return encoding && !strcmp(encoding, type);
}

static void SGStandaloneSafariStrategy(id link, SEL selector, SGStandaloneSafariStrategyReply reply) {
    __typeof__(&SGStandaloneSafariStrategy) original = (__typeof__(&SGStandaloneSafariStrategy))
        atomic_load_explicit(&SGStandaloneSafariStrategyPredecessor, memory_order_acquire);
    SGStandaloneSafariRequest *request = SGStandaloneSafariCurrent ? SGStandaloneSafariCurrent->request : nil;
    NSURL *url = SGStandaloneSafariAppLinkURL(link);
    if (!url || !reply || !request.navigation || SGStandaloneSafariResultType(request.result) != SGStandaloneSafariWebResult ||
        !SGStandaloneSafariFromNavigationImage(__builtin_return_address(0)) ||
        !SGStandaloneSafariAppLinkReplyMatches(reply, "v16@?0q8")) {
        original(link, selector, reply);
        return;
    }

    BOOL matchesTarget = [url.absoluteString isEqualToString:request.navigationURL.absoluteString];
    original(link, selector, ^(NSInteger strategy) {
        if (!matchesTarget || strategy != SGSafariAppLinkEnabled) {
            // Safari may check the committed page's strategy before resolving the new destination.
            SGStandaloneSafariWithRequest(request, ^{ reply(strategy); });
            return;
        }
        SGURLAction action = SGURLDecision(url, SGRule(@"url"), NO);
        if (action == SGURLActionBlock || (action == SGURLActionAsk &&
            (!SGStandaloneSafariAppLinksCanAsk || !SGStandaloneSafariRequestIsCurrent(request)))) {
            // Safari's disabled strategy loads the webpage without retrying the App Link.
            reply(SGStandaloneSafariAppLinkDisabled);
            return;
        }
        SGStandaloneSafariRequest *scoped = [SGStandaloneSafariRequest new];
        scoped.result = request.result;
        scoped.identity = request.identity;
        scoped.navigationTab = request.navigationTab;
        scoped.navigation = request.navigation;
        scoped.tracksAppLink = YES;
        scoped.navigationURL = request.navigationURL;
        scoped.appLink = link;
        SGStandaloneSafariWithRequest(scoped, ^{ reply(strategy); });
    });
}

static BOOL SGStandaloneSafariGate(id browser, SEL selector, id tab) {
    __typeof__(&SGStandaloneSafariGate) original = (__typeof__(&SGStandaloneSafariGate))
        atomic_load_explicit(&SGStandaloneSafariGatePredecessor, memory_order_acquire);
    BOOL allowed = original(browser, selector, tab);
    SGStandaloneSafariRequest *request = SGStandaloneSafariCurrent ? SGStandaloneSafariCurrent->request : nil;
    if (!allowed || !request || !SGStandaloneSafariFromNavigationImage(__builtin_return_address(0))) return allowed;

    SGStandaloneSafariIdentity *current = SGStandaloneSafariCaptureIdentity(browser, tab);
    SGStandaloneSafariIdentity *source = request.identity;
    NSURL *url = request.appLink ? SGStandaloneSafariAppLinkURL(request.appLink) : SGStandaloneSafariExternalURL(request.result);
    if (!url) return allowed;
    SGURLAction action = SGURLDecision(url, SGRule(@"url"), NO);
    if (source && (!current || !SGStandaloneSafariRequestIsCurrent(request) || source.tab != current.tab ||
                   source.controller != current.controller || source.window != current.window)) {
        request.gateMatches = NO;
        return action == SGURLActionAllow;
    }
    // Only the tab that originated this request can prove it was superseded.
    if (action == SGURLActionAsk && tab && request.navigationTab == tab &&
        !SGStandaloneSafariNavigationMatches(tab, request.navigation)) {
        request.gateMatches = NO;
        return NO;
    }
    if (!current) return allowed;

    if (!source) {
        request.identity = current;
        if (request.navigationTab != tab) request.navigation = nil;
    }
    request.gateMatches = YES;
    // The native false branch performs the tab's cancellation bookkeeping.
    BOOL canAsk = request.appLink ? SGStandaloneSafariAppLinksCanAsk : SGStandaloneSafariCanAsk;
    return action == SGURLActionAllow || (action == SGURLActionAsk && canAsk);
}

static id SGStandaloneSafariDialog(id receiver, SEL selector, id result, NSInteger policy,
                                   SGStandaloneSafariDialogReply reply) {
    __typeof__(&SGStandaloneSafariDialog) original = (__typeof__(&SGStandaloneSafariDialog))
        atomic_load_explicit(&SGStandaloneSafariDialogPredecessor, memory_order_acquire);
    SGStandaloneSafariRequest *request = SGStandaloneSafariCurrent ? SGStandaloneSafariCurrent->request : nil;
    // Private browsing can create a new result for the same already-resolved App Link.
    BOOL matches = request.appLink ? SGStandaloneSafariAppLinkForResult(result) == request.appLink :
        request.gateMatches && request.result == result;
    if (!matches || !reply ||
        !SGStandaloneSafariFromNavigationImage(__builtin_return_address(0))) {
        return original(receiver, selector, result, policy, reply);
    }
    const char *encoding = SGAppBlockTypeEncoding(reply);
    if (!encoding || strcmp(encoding, "v16@?0q8"))
        return original(receiver, selector, result, policy, reply);
    return original(receiver, selector, result, policy, ^(NSInteger action) {
        if (action != 0) {
            reply(action);
            return;
        }
        if (request.appLink) request.appLinkFromExternalResult = YES;
        SGStandaloneSafariWithRequest(request, ^{ reply(action); });
    });
}

static void SGStandaloneSafariAppLinkOpen(id link, SEL selector, id state, id referrer, SGStandaloneSafariAppLinkReply completion) {
    __typeof__(&SGStandaloneSafariAppLinkOpen) original = (__typeof__(&SGStandaloneSafariAppLinkOpen))
        atomic_load_explicit(&SGStandaloneSafariAppLinkOpenPredecessor, memory_order_acquire);
    SGStandaloneSafariRequest *request = SGStandaloneSafariCurrent ? SGStandaloneSafariCurrent->request : nil;
    // Safari's banner can open an App Link without a navigation reply.
    if (!request.identity || request.appLink != link || !completion ||
        !SGStandaloneSafariFromNavigationImage(__builtin_return_address(0)) ||
        !SGStandaloneSafariAppLinkReplyMatches(completion, "v16@?0@\"NSError\"8")) {
        original(link, selector, state, referrer, completion);
        return;
    }

    NSURL *url = SGStandaloneSafariAppLinkURL(link);
    SGURLAction action = SGURLDecision(url, SGRule(@"url"), NO);
    if (!url || action == SGURLActionAllow) {
        original(link, selector, state, referrer, completion);
        return;
    }
    BOOL settlesWebNavigation = !request.appLinkFromExternalResult;
    SGURLCompletion decline = ^(BOOL opened) {
        (void)opened;
        // The external result has already cancelled the WebKit decision.
        // Its failure reply would reload the old address in a superseded tab.
        if (!settlesWebNavigation && !SGStandaloneSafariRequestIsCurrent(request)) return;
        completion(SGWorkspaceNoHandlerError());
    };
    SGStandaloneSafariIdentity *identity = request.identity;
    if (action == SGURLActionBlock || !SGStandaloneSafariAppLinksCanAsk || !SGStandaloneSafariRequestIsCurrent(request)) {
        SGURLReject(decline);
        return;
    }

    SGURLActiveRule activeRule = ^NSDictionary *{
        return SGStandaloneSafariRequestIsCurrent(request) ? SGRule(@"url") : nil;
    };
    SGURLPrompt *prompt = SGURLPresentPrompt(UIApplication.sharedApplication, identity.window, identity.controller,
        url, activeRule, decline, settlesWebNavigation, nil, ^(NSURL *edited, SGURLCompletion rejectOpen) {
            if ([edited.absoluteString isEqualToString:url.absoluteString]) {
                original(link, selector, state, referrer, completion);
                return;
            }
            id editedLink = SGStandaloneSafariCreateAppLink(edited);
            if (!editedLink) {
                SGURLReject(rejectOpen);
                return;
            }
            __typeof__(&SGStandaloneSafariStrategy) decideStrategy = (__typeof__(&SGStandaloneSafariStrategy))
                atomic_load_explicit(&SGStandaloneSafariStrategyPredecessor, memory_order_acquire);
            decideStrategy(editedLink, sel_registerName("_sf_decideOpenStrategyAndCallCompletionHandlerOnMainThread:"), ^(NSInteger strategy) {
                NSDictionary *rule = activeRule();
                if (strategy != SGSafariAppLinkEnabled || !rule || SGURLDecision(edited, rule, NO) == SGURLActionBlock ||
                    ![SGStandaloneSafariAppLinkURL(editedLink).absoluteString isEqualToString:edited.absoluteString]) {
                    SGURLReject(rejectOpen);
                    return;
                }
                original(editedLink, selector, state, referrer, completion);
            });
        });
    if (prompt) [SGStandaloneSafariPrompts setObject:prompt forKey:identity.tab];
}

static void SGStandaloneSafariOpen(id workspace, SEL selector, NSURL *url, id application,
                                    NSDictionary *options, SGURLCompletion completion) {
    __typeof__(&SGStandaloneSafariOpen) original = (__typeof__(&SGStandaloneSafariOpen))
        atomic_load_explicit(&SGStandaloneSafariOpenPredecessor, memory_order_acquire);
    SGStandaloneSafariRequest *request = SGStandaloneSafariCurrent ? SGStandaloneSafariCurrent->request : nil;
    NSURL *resolved = SGStandaloneSafariExternalURL(request.result);
    if (!request.identity || !SGStandaloneSafariFromNavigationImage(__builtin_return_address(0)) ||
        ![resolved.absoluteString isEqualToString:url.absoluteString] ||
        !application || SGStandaloneSafariExternalApplication(request.result) != application) {
        original(workspace, selector, url, application, options, completion);
        return;
    }

    SGURLAction action = SGURLDecision(url, SGRule(@"url"), NO);
    if (action == SGURLActionAllow) {
        original(workspace, selector, url, application, options, completion);
        return;
    }
    if (completion) {
        const char *encoding = SGAppBlockTypeEncoding(completion);
        if (!encoding || strcmp(encoding, "v12@?0B8")) {
            original(workspace, selector, url, application, options, completion);
            return;
        }
    }

    SGStandaloneSafariIdentity *identity = request.identity;
    UIViewController *controller = identity.controller;
    UIWindow *window = identity.window;
    id tab = identity.tab;
    if (action == SGURLActionBlock || !SGStandaloneSafariCanAsk || !request.gateMatches ||
        !controller || !window || !tab || !SGStandaloneSafariRequestIsCurrent(request)) {
        // WebKit already completed its native external-navigation decision.
        SGURLReject(completion);
        return;
    }

    NSObject *navigation = request.navigation;
    SGURLActiveRule activeRule = ^NSDictionary *{
        return [identity isCurrent] && SGStandaloneSafariNavigationMatches(identity.tab, navigation) ? SGRule(@"url") : nil;
    };
    NSDictionary *savedOptions = [options copy];
    SGURLPrompt *prompt = SGURLPresentPrompt(UIApplication.sharedApplication, window, controller, url, activeRule, completion, YES, nil,
        ^(NSURL *edited, SGURLCompletion reply) {
            id target = application;
            if (![url.absoluteString isEqualToString:edited.absoluteString]) {
                id result = SGStandaloneSafariResolveEditedURL(edited);
                target = SGStandaloneSafariExternalApplication(result);
            }
            NSDictionary *updatedRule = activeRule();
            if (!target || !updatedRule || SGURLDecision(edited, updatedRule, NO) == SGURLActionBlock) {
                SGURLReject(reply);
                return;
            }
            original(workspace, selector, edited, target, savedOptions, reply);
        });
    if (prompt) [SGStandaloneSafariPrompts setObject:prompt forKey:tab];
}

static void SGStandaloneSafariSetActive(id tab, SEL selector, BOOL active) {
    __typeof__(&SGStandaloneSafariSetActive) original = (__typeof__(&SGStandaloneSafariSetActive))
        atomic_load_explicit(&SGStandaloneSafariSetActivePredecessor, memory_order_acquire);
    if (!active && NSThread.isMainThread) {
        objc_setAssociatedObject(tab, &SGStandaloneSafariNavigationKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        SGURLExpirePrompt([SGStandaloneSafariPrompts objectForKey:tab]);
    }
    original(tab, selector, active);
}

static void SGStandaloneSafariNavigation(id tab, SEL selector, id webView, WKNavigationAction *action,
                                         id preferences, id decision) {
    __typeof__(&SGStandaloneSafariNavigation) original = (__typeof__(&SGStandaloneSafariNavigation))
        atomic_load_explicit(&SGStandaloneSafariNavigationPredecessor, memory_order_acquire);
    BOOL onMainThread = NSThread.isMainThread;
    WKFrameInfo *target = onMainThread ? action.targetFrame : nil;
    if (!onMainThread || (target && !target.mainFrame)) {
        original(tab, selector, webView, action, preferences, decision);
        return;
    }
    SGStandaloneSafariIdentity *identity = atomic_load_explicit(&SGStandaloneSafariAppLinksReady, memory_order_acquire) ?
        SGStandaloneSafariCaptureNavigationIdentity(tab, webView) : nil;
    BOOL track = identity != nil || (atomic_load_explicit(&SGStandaloneSafariGateReady, memory_order_acquire) &&
        SGStandaloneSafariCanAsk);
    NSObject *navigation = nil;
    if (target) {
        navigation = track ? [NSObject new] : nil;
        objc_setAssociatedObject(tab, &SGStandaloneSafariNavigationKey, navigation, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        SGURLExpirePrompt([SGStandaloneSafariPrompts objectForKey:tab]);
    } else if (track) {
        // A new window may be denied or opened elsewhere without replacing this tab's page.
        navigation = objc_getAssociatedObject(tab, &SGStandaloneSafariNavigationKey);
        if (!navigation) {
            navigation = [NSObject new];
            objc_setAssociatedObject(tab, &SGStandaloneSafariNavigationKey, navigation, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    if (!navigation) {
        original(tab, selector, webView, action, preferences, decision);
        return;
    }
    SGStandaloneSafariRequest *request = [SGStandaloneSafariRequest new];
    request.identity = identity;
    request.navigationTab = tab;
    request.navigation = navigation;
    request.tracksAppLink = identity != nil;
    SGStandaloneSafariWithRequest(request, ^{
        original(tab, selector, webView, action, preferences, decision);
    });
}

static void SGInstallStandaloneSafariURLHooks(void) {
    if (![NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.mobilesafari"]) return;
    SGStandaloneSafariHooks hooks;
    BOOL resolved = SGStandaloneSafariResolveHooks(&hooks);
    SGStandaloneSafariAppLinkHooks appLink;
    BOOL appLinkResolved = resolved && hooks.tabNavigation && SGStandaloneSafariResolveAppLinkHooks(&appLink);
    BOOL installed = resolved && (hooks.gate || appLinkResolved) &&
        SGURLInstallPublishedHook(hooks.resultClass, hooks.resolve, (IMP)SGStandaloneSafariResolve,
            &SGStandaloneSafariResolvePredecessor, YES);
    if (!installed) {
        SGRegisterModule(@"urlStandaloneSafari", @"unavailable", @[]);
        return;
    }

    BOOL gate = hooks.gate && SGURLInstallPublishedHook(hooks.browserClass, hooks.gate, (IMP)SGStandaloneSafariGate,
        &SGStandaloneSafariGatePredecessor, NO);
    NSMutableArray<NSString *> *entries = [NSMutableArray new];
    if (gate) [entries addObject:@"Standalone Safari external-navigation rules"];
    BOOL opener = gate && hooks.open && SGURLInstallPublishedHook(hooks.workspaceClass, hooks.open, (IMP)SGStandaloneSafariOpen,
        &SGStandaloneSafariOpenPredecessor, NO);
    SGStandaloneSafariPrompts = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality
                                                     valueOptions:NSPointerFunctionsWeakMemory];
    BOOL navigation = hooks.tabNavigation && SGURLInstallPublishedHook(hooks.tabClass, hooks.tabNavigation,
        (IMP)SGStandaloneSafariNavigation, &SGStandaloneSafariNavigationPredecessor, NO);
    BOOL strategy = navigation && appLinkResolved &&
        SGURLInstallPublishedHook(appLink.appLinkClass, appLink.strategy, (IMP)SGStandaloneSafariStrategy,
            &SGStandaloneSafariStrategyPredecessor, NO);
    BOOL appLinkOpen = gate && strategy && appLink.open &&
        SGURLInstallPublishedHook(appLink.appLinkClass, appLink.open, (IMP)SGStandaloneSafariAppLinkOpen,
            &SGStandaloneSafariAppLinkOpenPredecessor, NO);
    // Safari can reenter the native gate after its own confirmation even
    // when neither final open method can be wrapped.
    BOOL nativeReplay = gate && hooks.dialog &&
        SGURLInstallPublishedHook(hooks.dialogClass, hooks.dialog, (IMP)SGStandaloneSafariDialog,
            &SGStandaloneSafariDialogPredecessor, YES);
    // Each editable prompt needs its own native target factory. The rule can
    // still allow or refuse a qualified request without that factory.
    BOOL canAskOrdinary = opener && hooks.canEditURL;
    BOOL canAskAppLink = appLinkOpen && appLink.canEditURL;
    BOOL canPrompt = nativeReplay && (canAskOrdinary || canAskAppLink) && navigation && hooks.tabSetActive &&
        SGURLInstallPromptSupport() &&
        SGURLInstallPublishedHook(hooks.tabClass, hooks.tabSetActive, (IMP)SGStandaloneSafariSetActive,
            &SGStandaloneSafariSetActivePredecessor, NO);
    SGStandaloneSafariCanAsk = canAskOrdinary && canPrompt;
    SGStandaloneSafariAppLinksCanAsk = canAskAppLink && canPrompt;
    atomic_store_explicit(&SGStandaloneSafariAppLinkOpenReady, appLinkOpen, memory_order_release);
    atomic_store_explicit(&SGStandaloneSafariGateReady, gate, memory_order_release);
    atomic_store_explicit(&SGStandaloneSafariAppLinksReady, strategy, memory_order_release);
    if (strategy) [entries addObject:@"Standalone Safari webpage App Link rules"];
    if (appLinkOpen) [entries addObject:@"Standalone Safari external App Link rules"];
    if (SGStandaloneSafariCanAsk || SGStandaloneSafariAppLinksCanAsk)
        [entries addObject:@"Confirmation tied to the active Safari tab"];
    if (nativeReplay) [entries addObject:@"External rules after Safari's native confirmation"];
    SGRegisterModule(@"urlStandaloneSafari", entries.count ? @"partial" : @"unavailable", entries);
}

typedef struct SGStoreOverlayTapFrame {
    __unsafe_unretained UIView *view;
    __unsafe_unretained SGStoreOverlayIdentity *identity;
    struct SGStoreOverlayTapFrame *previous;
} SGStoreOverlayTapFrame;

static _Thread_local SGStoreOverlayTapFrame *SGStoreOverlayCurrentTap;
static const void *SGStoreOverlayServiceImage;
static SGURLServiceRuleReader SGStoreOverlayRule;
static atomic_bool SGStoreOverlayCanAsk;
static _Atomic(IMP) SGStoreOverlayConfigurePredecessor, SGStoreOverlayTapPredecessor, SGStoreOverlayOpenPredecessor;
static _Atomic(IMP) SGStoreOverlayHostBackgroundPredecessor, SGStoreOverlayHidePredecessor;

typedef struct {
    __unsafe_unretained SGStoreOverlayIdentity *identity;
    __unsafe_unretained id center;
    __unsafe_unretained id offer;
    __unsafe_unretained id workspace;
    __unsafe_unretained NSURL *url;
} SGStoreOverlayFallbackFrame;

static _Thread_local SGStoreOverlayFallbackFrame *SGStoreOverlayCurrentFallback;
static SGStoreOverlayFallbackHooks SGStoreOverlayFallback;
static _Atomic(IMP) SGStoreOverlayOfferActionPredecessor, SGStoreOverlayPerformActionPredecessor;
static _Atomic(IMP) SGStoreOverlayPerformFallbackPredecessor, SGStoreOverlayFallbackOpenPredecessor;
static _Atomic(IMP) SGStoreOverlayLaunchFallbackPredecessor;
typedef void (*SGStoreOverlayLauncher)(id, SEL, NSURL *, id, SGURLWorkspaceCompletion);

static id SGStoreOverlayConfigure(id provider, SEL selector, id view, id configuration, id context, id reporter) {
    id (*original)(id, SEL, id, id, id, id) =
        (void *)atomic_load_explicit(&SGStoreOverlayConfigurePredecessor, memory_order_acquire);
    id result = original(provider, selector, view, configuration, context, reporter);
    if (result) SGStoreOverlayBindView(view, context);
    return result;
}

static void SGStoreOverlayTap(UIView *view, SEL selector) {
    void (*original)(UIView *, SEL) = (void *)atomic_load_explicit(&SGStoreOverlayTapPredecessor, memory_order_acquire);
    __attribute__((objc_precise_lifetime)) SGStoreOverlayIdentity *identity = SGStoreOverlayCaptureTapIdentity(view);
    SGStoreOverlayTapFrame frame = {view, identity, SGStoreOverlayCurrentTap};
    SGStoreOverlayCurrentTap = &frame;
    @try {
        original(view, selector);
    } @finally {
        SGStoreOverlayCurrentTap = frame.previous;
    }
}

static BOOL SGStoreOverlayCallerFromImage(const void *address, const void *image) {
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_return_address);
#endif
    Dl_info info = {0};
    return address && dladdr(address, &info) && info.dli_fbase == image;
}

static void SGStoreOverlayHostDidEnterBackground(id controller, SEL selector) {
    void (*original)(id, SEL) = (void *)atomic_load_explicit(&SGStoreOverlayHostBackgroundPredecessor, memory_order_acquire);
    SGStoreOverlayInvalidateRequests(controller);
    SGURLExpirePrompt(objc_getAssociatedObject(controller, &SGURLSourcePromptKey));
    original(controller, selector);
}

static id SGStoreOverlayHide(id controller, SEL selector, BOOL animated) {
    id (*original)(id, SEL, BOOL) = (void *)atomic_load_explicit(&SGStoreOverlayHidePredecessor, memory_order_acquire);
    SGStoreOverlayInvalidateRequests(controller);
    SGURLExpirePrompt(objc_getAssociatedObject(controller, &SGURLSourcePromptKey));
    return original(controller, selector, animated);
}

static SGURLActiveRule SGStoreOverlayActiveRule(SGStoreOverlayIdentity *identity,
                                                UIViewController *controller, UIWindow *window) {
    id scene = SGURLWindowScene(window);
    __weak UIViewController *weakController = controller;
    __weak UIWindow *weakWindow = window;
    return ^NSDictionary *{
        UIViewController *owner = weakController;
        UIWindow *sourceWindow = weakWindow;
        if (!owner || !sourceWindow || owner.viewIfLoaded.window != sourceWindow || sourceWindow.hidden ||
            sourceWindow.alpha <= 0 || owner.isBeingDismissed || SGURLWindowScene(sourceWindow) != scene ||
            (scene && !SGURLSceneIsActive(scene))) return nil;
        NSDictionary *rule = SGStoreOverlayRule(identity.applicationIdentifier, identity.processPath);
        return [identity isCurrent] ? rule : nil;
    };
}

static BOOL SGStoreOverlayOpen(id workspace, SEL selector, NSURL *url, NSDictionary *options) {
    BOOL (*original)(id, SEL, NSURL *, NSDictionary *) =
        (void *)atomic_load_explicit(&SGStoreOverlayOpenPredecessor, memory_order_acquire);
    UIView *view = SGStoreOverlayCurrentTap ? SGStoreOverlayCurrentTap->view : nil;
    SGStoreOverlayIdentity *identity = view && NSThread.isMainThread &&
        SGStoreOverlayCallerFromImage(__builtin_return_address(0), SGStoreOverlayServiceImage) ?
        SGStoreOverlayIdentityForTap(view, url, options, SGStoreOverlayCurrentTap->identity) : nil;
    NSDictionary *rule = identity ? SGStoreOverlayRule(identity.applicationIdentifier, identity.processPath) : nil;
    SGURLAction action = SGURLDecision(url, rule, NO);
    if (action != SGURLActionBlock && [rule[@"mode"] isEqual:@"spoof"] && ![identity isCurrent])
        action = SGURLActionBlock;
    if (action == SGURLActionAllow) return original(workspace, selector, url, options);

    // The card's native caller ignores the Boolean result and supplies no reply.
    if (action == SGURLActionBlock || !atomic_load_explicit(&SGStoreOverlayCanAsk, memory_order_acquire)) return NO;

    UIViewController *controller = identity.controller;
    UIWindow *window = identity.window;
    if (!controller || !window || controller.viewIfLoaded.window != window) return NO;
    SGURLActiveRule activeRule = SGStoreOverlayActiveRule(identity, controller, window);
    NSDictionary *savedOptions = [options copy];
    SGURLPresentPrompt(UIApplication.sharedApplication, window, controller, url, activeRule, nil, NO,
        ^(NSURL *unchanged, SGURLCompletion unused) {
            original(workspace, selector, unchanged, options);
        },
        ^(NSURL *edited, SGURLCompletion unused) {
            // Only StoreKit product links can use this service's native open options.
            if (!SGStoreOverlayURLIsProductURL(edited)) return;
            NSDictionary *updatedRule = activeRule();
            if (updatedRule && SGURLDecision(edited, updatedRule, NO) != SGURLActionBlock) {
                BOOL (*open)(id, SEL, NSURL *, NSDictionary *) =
                    (void *)atomic_load_explicit(&SGStoreOverlayOpenPredecessor, memory_order_acquire);
                open(workspace, selector, edited, savedOptions);
            }
        });
    return NO;
}

static void SGStoreOverlayOfferAction(id presenter, SEL selector) {
    void (*original)(id, SEL) = (void *)atomic_load_explicit(&SGStoreOverlayOfferActionPredecessor, memory_order_acquire);
    __attribute__((objc_precise_lifetime)) SGStoreOverlayIdentity *identity = SGStoreOverlayIdentityForOfferPresenter(presenter);
    SGStoreOverlayFallbackFrame frame = {.identity = identity};
    SGStoreOverlayFallbackFrame *previous = SGStoreOverlayCurrentFallback;
    SGStoreOverlayCurrentFallback = identity ? &frame : NULL;
    @try {
        original(presenter, selector);
    } @finally {
        SGStoreOverlayCurrentFallback = previous;
    }
}

static id SGStoreOverlayWithFallbackFrame(SGStoreOverlayFallbackFrame *frame, id (^original)(void)) {
    SGStoreOverlayFallbackFrame *previous = SGStoreOverlayCurrentFallback;
    SGStoreOverlayCurrentFallback = frame;
    @try {
        return original();
    } @finally {
        SGStoreOverlayCurrentFallback = previous;
    }
}

static id SGStoreOverlayPerformAction(id center, SEL selector, id offer, id activity) {
    id (*original)(id, SEL, id, id) =
        (void *)atomic_load_explicit(&SGStoreOverlayPerformActionPredecessor, memory_order_acquire);
    SGStoreOverlayFallbackFrame *current = SGStoreOverlayCurrentFallback;
    if (!current) return original(center, selector, offer, activity);
    SGStoreOverlayFallbackFrame frame = {.identity = current->identity, .center = center, .offer = offer};
    BOOL matches = !current->center && object_getClass(center) == SGStoreOverlayFallback.stateCenter &&
        object_getClass(offer) == SGStoreOverlayFallback.offer;
    return SGStoreOverlayWithFallbackFrame(matches ? &frame : NULL, ^id{
        return original(center, selector, offer, activity);
    });
}

static id SGStoreOverlayPerformFallback(id center, SEL selector, id offer) {
    id (*original)(id, SEL, id) =
        (void *)atomic_load_explicit(&SGStoreOverlayPerformFallbackPredecessor, memory_order_acquire);
    SGStoreOverlayFallbackFrame *current = SGStoreOverlayCurrentFallback;
    if (!current) return original(center, selector, offer);
    BOOL matches = current->center == center && current->offer == offer;
    __attribute__((objc_precise_lifetime)) id workspace = matches ?
        SGStoreOverlayFallback.centerWorkspace(center, sel_registerName("workspace")) : nil;
    SGStoreOverlayFallbackFrame frame = {.identity = matches ? current->identity : nil, .workspace = workspace};
    return SGStoreOverlayWithFallbackFrame(object_getClass(workspace) == SGStoreOverlayFallback.workspace ? &frame : NULL, ^id{
        return original(center, selector, offer);
    });
}

static id SGStoreOverlayFallbackOpen(id workspace, SEL selector, NSURL *url) {
    id (*original)(id, SEL, NSURL *) =
        (void *)atomic_load_explicit(&SGStoreOverlayFallbackOpenPredecessor, memory_order_acquire);
    SGStoreOverlayFallbackFrame *current = SGStoreOverlayCurrentFallback;
    if (!current) return original(workspace, selector, url);
    BOOL matches = current->workspace == workspace;
    SGStoreOverlayFallbackFrame frame = {.identity = current->identity, .url = url};
    return SGStoreOverlayWithFallbackFrame(matches ? &frame : NULL, ^id{
        return original(workspace, selector, url);
    });
}

static void SGStoreOverlayLaunchFallback(id workspace, SEL selector, NSURL *url, id configuration,
                                         SGURLWorkspaceCompletion completion) {
    SGStoreOverlayLauncher original =
        (SGStoreOverlayLauncher)atomic_load_explicit(&SGStoreOverlayLaunchFallbackPredecessor, memory_order_acquire);
    SGStoreOverlayFallbackFrame *current = SGStoreOverlayCurrentFallback;
    SGStoreOverlayIdentity *identity = current && current->url == url && completion &&
        SGStoreOverlayCallerFromImage(__builtin_return_address(0), SGStoreOverlayFallback.componentsImage) &&
        SGStoreOverlayURLIsProductURL(url) &&
        SGWorkspaceCanConfirmConfiguration(configuration) ? current->identity : nil;
    NSDictionary *rule = identity ? SGStoreOverlayRule(identity.applicationIdentifier, identity.processPath) : nil;
    SGURLAction action = SGURLDecision(url, rule, NO);
    // A protected offer can lose its card or host before native submission.
    if (action != SGURLActionBlock && [rule[@"mode"] isEqual:@"spoof"] && ![identity isCurrent])
        action = SGURLActionBlock;
    if (action == SGURLActionAllow) {
        original(workspace, selector, url, configuration, completion);
        return;
    }

    // The resolved Workspace method declares this reply type. ASCWorkspace
    // owns the promise and completes it through the original block.
    SGURLCompletion decline = ^(BOOL opened) {
        (void)opened;
        completion(nil, SGWorkspaceNoHandlerError());
    };
    UIViewController *controller = identity.controller;
    UIWindow *window = identity.window;
    if (action == SGURLActionBlock || !atomic_load_explicit(&SGStoreOverlayCanAsk, memory_order_acquire) ||
        !controller || !window) {
        SGURLReject(decline);
        return;
    }

    SGURLActiveRule activeRule = SGStoreOverlayActiveRule(identity, controller, window);
    SGURLPresentPrompt(UIApplication.sharedApplication, window, controller, url, activeRule, decline, YES,
        ^(NSURL *unchanged, SGURLCompletion unused) {
            original(workspace, selector, unchanged, configuration, completion);
        },
        ^(NSURL *edited, SGURLCompletion declineOpen) {
            NSDictionary *updatedRule = SGStoreOverlayURLIsProductURL(edited) &&
                SGWorkspaceCanConfirmConfiguration(configuration) ? activeRule() : nil;
            if (!updatedRule || SGURLDecision(edited, updatedRule, NO) == SGURLActionBlock) {
                SGURLReject(declineOpen);
                return;
            }
            // The native default configuration has no URL-specific target.
            SGStoreOverlayLauncher launch =
                (SGStoreOverlayLauncher)atomic_load_explicit(&SGStoreOverlayLaunchFallbackPredecessor, memory_order_acquire);
            launch(workspace, selector, edited, configuration, completion);
        });
}

static BOOL SGStoreOverlayInstallTap(void) {
    Class view = Nil, workspace = Nil;
    SEL tap = NULL, open = NULL;
    return SGStoreOverlayResolveTapHooks(&view, &tap, &workspace, &open, &SGStoreOverlayServiceImage) &&
        SGURLInstallPublishedHook(workspace, open, (IMP)SGStoreOverlayOpen, &SGStoreOverlayOpenPredecessor, NO) &&
        SGURLInstallPublishedHook(view, tap, (IMP)SGStoreOverlayTap, &SGStoreOverlayTapPredecessor, NO);
}

static BOOL SGStoreOverlayInstallFallback(void) {
    if (!SGStoreOverlayResolveFallbackHooks(&SGStoreOverlayFallback)) return NO;
    SGURLResolveOpenConfiguration();
    const SGStoreOverlayFallbackHooks *hooks = &SGStoreOverlayFallback;
    // Enable attribution last. A partial installation has no active tap frame.
    return SGURLInstallPublishedHook(hooks->launchWorkspace, hooks->launchURL, (IMP)SGStoreOverlayLaunchFallback,
                                     &SGStoreOverlayLaunchFallbackPredecessor, NO) &&
        SGURLInstallPublishedHook(hooks->workspace, hooks->openURL, (IMP)SGStoreOverlayFallbackOpen,
                                  &SGStoreOverlayFallbackOpenPredecessor, NO) &&
        SGURLInstallPublishedHook(hooks->stateCenter, hooks->performFallback, (IMP)SGStoreOverlayPerformFallback,
                                  &SGStoreOverlayPerformFallbackPredecessor, NO) &&
        SGURLInstallPublishedHook(hooks->stateCenter, hooks->performAction, (IMP)SGStoreOverlayPerformAction,
                                  &SGStoreOverlayPerformActionPredecessor, NO) &&
        SGURLInstallPublishedHook(hooks->offerPresenter, hooks->performOfferAction, (IMP)SGStoreOverlayOfferAction,
                                  &SGStoreOverlayOfferActionPredecessor, NO);
}

__attribute__((visibility("default"))) void SGInstallStoreOverlayURLHooks(
    const SGHostInterface *host, SGURLServiceRuleReader readRule) {
    SGHost = *host;
    Class provider = Nil;
    SEL configure = NULL;
    SGStoreOverlayRule = readRule;
    if (!SGStoreOverlayResolveBindingHook(&provider, &configure) ||
        !SGURLInstallPublishedHook(provider, configure, (IMP)SGStoreOverlayConfigure,
                                  &SGStoreOverlayConfigurePredecessor, YES)) {
        SGRegisterModule(@"urlStoreOverlayService", @"unavailable", @[]);
        return;
    }

    SEL background = NULL, hide = NULL;
    Class controller = SGStoreOverlayResolveLifecycle(&background, &hide);
    // Either event can invalidate a request before the native card is detached.
    BOOL backgroundInstalled = background &&
        SGURLInstallPublishedHook(controller, background, (IMP)SGStoreOverlayHostDidEnterBackground,
                                  &SGStoreOverlayHostBackgroundPredecessor, NO);
    BOOL hideInstalled = hide &&
        SGURLInstallPublishedHook(controller, hide, (IMP)SGStoreOverlayHide, &SGStoreOverlayHidePredecessor, NO);
    BOOL canAsk = backgroundInstalled && hideInstalled && SGURLInstallPromptSupport();
    atomic_store_explicit(&SGStoreOverlayCanAsk, canAsk, memory_order_release);

    // The asynchronous offer action uses the bound context's host identifier.
    BOOL tapInstalled = SGStoreOverlayInstallTap();
    BOOL fallbackInstalled = SGStoreOverlayInstallFallback();
    if (!tapInstalled && !fallbackInstalled) {
        SGRegisterModule(@"urlStoreOverlayService", @"unavailable", @[]);
        return;
    }

    NSMutableArray<NSString *> *entries = [NSMutableArray array];
    if (tapInstalled) [entries addObject:@"StoreKit recommendation card product links"];
    if (fallbackInstalled) [entries addObject:@"StoreKit product links when the store service is unavailable"];
    if (canAsk) [entries addObject:@"Confirmation tied to the active recommendation"];
    SGRegisterModule(@"urlStoreOverlayService", @"partial", entries);
}

static BOOL SGCanOpenURL(UIApplication *application, SEL selector, NSURL *url) {
    NSDictionary *rule = SGRule(@"url");
    SGURLAction action = SGURLDecision(url, rule, YES);
    if (action != SGURLActionAllow) return NO;
    __typeof__(&SGCanOpenURL) original = (__typeof__(&SGCanOpenURL))
        atomic_load_explicit(&SGCanOpenURLPredecessor, memory_order_acquire);
    return original(application, selector, url);
}

static BOOL SGOpenURL(UIApplication *application, SEL selector, NSURL *url) {
    SGURLAction action = SGURLDecision(url, SGRule(@"url"), NO);
    // The synchronous API returns before the user could confirm this request.
    if (action != SGURLActionAllow) return NO;
    __typeof__(&SGOpenURL) original = (__typeof__(&SGOpenURL))
        atomic_load_explicit(&SGOpenURLPredecessor, memory_order_acquire);
    return original(application, selector, url);
}

static BOOL SGWorkspaceOpenAllowed(NSURL *url, const void *caller) {
    // UIKit, WebKit and remote presenters apply policy at their own entry points.
    return !SGIsDirectAppCaller(caller) || SGURLDecision(url, SGRule(@"url"), NO) == SGURLActionAllow;
}

// Keep synchronous wrappers in the stack so framework forwarding between
// these methods cannot be mistaken for another direct App call.
__attribute__((disable_tail_calls))
static BOOL SGWorkspaceOpenURL(id workspace, SEL selector, NSURL *url, NSDictionary *options) {
    if (!SGWorkspaceOpenAllowed(url, __builtin_return_address(0))) return NO;
    __typeof__(&SGWorkspaceOpenURL) original = (__typeof__(&SGWorkspaceOpenURL))
        atomic_load_explicit(&SGWorkspaceOpenURLPredecessor, memory_order_acquire);
    return original(workspace, selector, url, options);
}

static NSError *SGWorkspaceNoHandlerError(void) {
    // Keep the established no-handler result without sending an open request.
    return [NSError errorWithDomain:NSOSStatusErrorDomain code:-10814 userInfo:nil];
}

static BOOL SGWorkspaceNoHandler(NSError *__autoreleasing *error) {
    if (error) *error = SGWorkspaceNoHandlerError();
    return NO;
}

__attribute__((disable_tail_calls))
static BOOL SGWorkspaceOpenURLWithError(id workspace, SEL selector, NSURL *url, NSDictionary *options,
                                        NSError *__autoreleasing *error) {
    if (!SGWorkspaceOpenAllowed(url, __builtin_return_address(0))) return SGWorkspaceNoHandler(error);
    __typeof__(&SGWorkspaceOpenURLWithError) original = (__typeof__(&SGWorkspaceOpenURLWithError))
        atomic_load_explicit(&SGWorkspaceOpenURLWithErrorPredecessor, memory_order_acquire);
    return original(workspace, selector, url, options, error);
}

__attribute__((disable_tail_calls))
static BOOL SGWorkspaceOpenSensitiveURLWithOptions(id workspace, SEL selector, NSURL *url, NSDictionary *options) {
    if (!SGWorkspaceOpenAllowed(url, __builtin_return_address(0))) return NO;
    __typeof__(&SGWorkspaceOpenSensitiveURLWithOptions) original = (__typeof__(&SGWorkspaceOpenSensitiveURLWithOptions))
        atomic_load_explicit(&SGWorkspaceOpenSensitiveURLWithOptionsPredecessor, memory_order_acquire);
    return original(workspace, selector, url, options);
}

__attribute__((disable_tail_calls))
static BOOL SGWorkspaceOpenSensitiveURL(id workspace, SEL selector, NSURL *url, NSDictionary *options,
                                       NSError *__autoreleasing *error) {
    if (!SGWorkspaceOpenAllowed(url, __builtin_return_address(0))) return SGWorkspaceNoHandler(error);
    __typeof__(&SGWorkspaceOpenSensitiveURL) original = (__typeof__(&SGWorkspaceOpenSensitiveURL))
        atomic_load_explicit(&SGWorkspaceOpenSensitiveURLPredecessor, memory_order_acquire);
    return original(workspace, selector, url, options, error);
}

__attribute__((disable_tail_calls))
static void SGWorkspaceOpenURLWithConfiguration(id workspace, SEL selector, NSURL *url, id configuration,
                                                SGURLWorkspaceCompletion completion) {
    __typeof__(&SGWorkspaceOpenURLWithConfiguration) original = (__typeof__(&SGWorkspaceOpenURLWithConfiguration))
        atomic_load_explicit(&SGWorkspaceOpenURLWithConfigurationPredecessor, memory_order_acquire);
    BOOL direct = SGIsDirectAppCaller(__builtin_return_address(0));
    SGURLAction action = direct ? SGURLDecision(url, SGRule(@"url"), NO) : SGURLActionAllow;
    if (action == SGURLActionAllow) {
        original(workspace, selector, url, configuration, completion);
        return;
    }

    SGURLCompletion declined = nil;
    if (completion) declined = ^(BOOL unused) { completion(nil, SGWorkspaceNoHandlerError()); };
    id savedConfiguration = nil;
    if (action == SGURLActionAsk && NSThread.isMainThread &&
        SGURLSnapshotOpenConfiguration(configuration, &savedConfiguration) &&
        SGWorkspaceCanConfirmConfiguration(savedConfiguration)) {
        SGURLAsk(UIApplication.sharedApplication, nil, url, declined, ^(NSURL *edited, SGURLCompletion unused) {
            original(workspace, selector, edited, savedConfiguration, completion);
        });
        return;
    }
    SGURLReject(declined);
}

// Like the open wrapper, this forwards by tail call into the longer native method.
__attribute__((disable_tail_calls))
static BOOL SGWorkspaceCanOpenURL(id workspace, SEL selector, NSURL *url, NSError *__autoreleasing *error) {
    if (SGIsDirectAppCaller(__builtin_return_address(0)) && SGURLDecision(url, SGRule(@"url"), YES) != SGURLActionAllow)
        return SGWorkspaceNoHandler(error);
    __typeof__(&SGWorkspaceCanOpenURL) original = (__typeof__(&SGWorkspaceCanOpenURL))
        atomic_load_explicit(&SGWorkspaceCanOpenURLPredecessor, memory_order_acquire);
    return original(workspace, selector, url, error);
}

__attribute__((disable_tail_calls))
static BOOL SGWorkspaceCanOpenURLWithPrivateSchemes(id workspace, SEL selector, NSURL *url, BOOL includePrivateSchemes,
                                                  NSError *__autoreleasing *error) {
    if (SGIsDirectAppCaller(__builtin_return_address(0)) && SGURLDecision(url, SGRule(@"url"), YES) != SGURLActionAllow)
        return SGWorkspaceNoHandler(error);
    __typeof__(&SGWorkspaceCanOpenURLWithPrivateSchemes) original = (__typeof__(&SGWorkspaceCanOpenURLWithPrivateSchemes))
        atomic_load_explicit(&SGWorkspaceCanOpenURLWithPrivateSchemesPredecessor, memory_order_acquire);
    return original(workspace, selector, url, includePrivateSchemes, error);
}

static BOOL SGURLInstallWorkspaceMethod(Class workspace, SEL selector, const char *encoding, IMP replacement,
                                        _Atomic(IMP) *slot) {
    if (!SGURLCoreServicesOwnedMethod(workspace, NO, selector, encoding)) return NO;
    return SGURLInstallPublishedHook(workspace, selector, replacement, slot, NO);
}

static void SGOpenURLWithOptions(UIApplication *application, SEL selector, NSURL *url,
                                 NSDictionary *options, SGURLCompletion completion) {
    __typeof__(&SGOpenURLWithOptions) original = (__typeof__(&SGOpenURLWithOptions))
        atomic_load_explicit(&SGOpenURLWithOptionsPredecessor, memory_order_acquire);
    SGURLAction action = SGURLDecision(url, SGRule(@"url"), NO);
    if (action == SGURLActionAllow) {
        original(application, selector, url, options, completion);
        return;
    }
    if (action == SGURLActionAsk) {
        NSDictionary *savedOptions = [options copy];
        SGURLAsk(application, nil, url, completion, ^(NSURL *edited, SGURLCompletion reply) {
            original(application, selector, edited, savedOptions, reply);
        });
        return;
    }
    SGURLReject(completion);
}

static id SGURLSnapshotSceneOptions(id options) {
    Class cls = objc_lookUpClass("UISceneOpenExternalURLOptions");
    if (!cls || ![options isKindOfClass:cls]) return nil;
    SEL universal = sel_registerName("universalLinksOnly");
    SEL setUniversal = sel_registerName("setUniversalLinksOnly:");
    if (!SGURLSelectorMatches(class_getInstanceMethod(cls, universal), "B16@0:8") ||
        !SGURLSelectorMatches(class_getInstanceMethod(cls, setUniversal), "v20@0:8B16")) return nil;

    SEL event = sel_registerName("eventAttribution");
    SEL setEvent = sel_registerName("setEventAttribution:");
    Method eventGetter = class_getInstanceMethod(cls, event);
    Method eventSetter = class_getInstanceMethod(cls, setEvent);
    if ((eventGetter || eventSetter) &&
        (!SGURLSelectorMatches(eventGetter, "@16@0:8") ||
         !SGURLSelectorMatches(eventSetter, "v24@0:8@16"))) return nil;

    // The scene API accepts mutable options. Keep the values from the call
    // so changing the same object cannot broaden a pending request.
    id snapshot = [cls new];
    BOOL universalOnly = ((BOOL (*)(id, SEL))objc_msgSend)(options, universal);
    ((void (*)(id, SEL, BOOL))objc_msgSend)(snapshot, setUniversal, universalOnly);
    if (eventGetter) {
        id attribution = ((id (*)(id, SEL))objc_msgSend)(options, event);
        ((void (*)(id, SEL, id))objc_msgSend)(snapshot, setEvent, attribution);
    }
    return snapshot;
}

static void SGSceneOpenURL(id scene, SEL selector, NSURL *url, id options, SGURLCompletion completion) {
    __typeof__(&SGSceneOpenURL) original = (__typeof__(&SGSceneOpenURL))
        atomic_load_explicit(&SGSceneOpenURLPredecessor, memory_order_acquire);
    SGURLAction action = SGURLDecision(url, SGRule(@"url"), NO);
    if (action == SGURLActionAllow) {
        original(scene, selector, url, options, completion);
        return;
    }
    if (action == SGURLActionAsk) {
        id savedOptions = nil;
        if (options && (!NSThread.isMainThread || !(savedOptions = SGURLSnapshotSceneOptions(options)))) {
            SGURLReject(completion);
            return;
        }
        SGURLAsk(UIApplication.sharedApplication, scene, url, completion, ^(NSURL *edited, SGURLCompletion reply) {
            original(scene, selector, edited, savedOptions, reply);
        });
        return;
    }
    SGURLReject(completion);
}

void SGInstallURLHooks(void) {
    NSMutableArray<NSString *> *probeEntries = [NSMutableArray array];
    NSMutableArray<NSString *> *openEntries = [NSMutableArray array];
    Class application = objc_getClass("UIApplication");
    Method canOpen = application ? class_getInstanceMethod(application, @selector(canOpenURL:)) : NULL;
    Method oldOpen = application ? class_getInstanceMethod(application, @selector(openURL:)) : NULL;
    Method open = application ? class_getInstanceMethod(application, @selector(openURL:options:completionHandler:)) : NULL;
    if (SGURLSelectorMatches(canOpen, "B24@0:8@16") &&
        SGURLInstallPublishedHook(application, @selector(canOpenURL:), (IMP)SGCanOpenURL,
                                  &SGCanOpenURLPredecessor, NO))
        [probeEntries addObject:@"UIApplication canOpenURL:"];
    if (SGURLSelectorMatches(oldOpen, "B24@0:8@16") &&
        SGURLInstallPublishedHook(application, @selector(openURL:), (IMP)SGOpenURL,
                                  &SGOpenURLPredecessor, NO))
        [openEntries addObject:@"UIApplication openURL:"];
    if (SGIsApplicationBundle(NSBundle.mainBundle)) {
        Class workspace = objc_lookUpClass("LSApplicationWorkspace");
        SGWorkspaceAppImage = _dyld_get_image_header(0);
        if (SGWorkspaceAppImage) SGURLResolveOpenConfiguration();
        if (workspace && SGWorkspaceAppImage) {
            if (SGURLInstallWorkspaceMethod(workspace, sel_registerName("openURL:withOptions:"),
                    "B32@0:8@16@24", (IMP)SGWorkspaceOpenURL, &SGWorkspaceOpenURLPredecessor))
                [openEntries addObject:@"Direct application calls to LSApplicationWorkspace openURL:withOptions:"];
            if (SGURLInstallWorkspaceMethod(workspace, sel_registerName("openURL:withOptions:error:"),
                    "B40@0:8@16@24^@32", (IMP)SGWorkspaceOpenURLWithError, &SGWorkspaceOpenURLWithErrorPredecessor))
                [openEntries addObject:@"Direct application calls to LSApplicationWorkspace openURL:withOptions:error:"];
            if (SGURLInstallWorkspaceMethod(workspace, sel_registerName("openSensitiveURL:withOptions:"),
                    "B32@0:8@16@24", (IMP)SGWorkspaceOpenSensitiveURLWithOptions,
                    &SGWorkspaceOpenSensitiveURLWithOptionsPredecessor))
                [openEntries addObject:@"Direct application calls to LSApplicationWorkspace openSensitiveURL:withOptions:"];
            if (SGURLInstallWorkspaceMethod(workspace, sel_registerName("openSensitiveURL:withOptions:error:"),
                    "B40@0:8@16@24^@32", (IMP)SGWorkspaceOpenSensitiveURL, &SGWorkspaceOpenSensitiveURLPredecessor))
                [openEntries addObject:@"Direct application calls to LSApplicationWorkspace openSensitiveURL:withOptions:error:"];
            // Apple's webpushd SPI declares the dictionary and error reply for this selector.
            if (SGURLInstallWorkspaceMethod(workspace, sel_registerName("openURL:configuration:completionHandler:"),
                    "v40@0:8@16@24@?32", (IMP)SGWorkspaceOpenURLWithConfiguration,
                    &SGWorkspaceOpenURLWithConfigurationPredecessor))
                [openEntries addObject:@"Direct application calls to LSApplicationWorkspace openURL:configuration:completionHandler:"];
            if (SGURLInstallWorkspaceMethod(workspace, sel_registerName("isApplicationAvailableToOpenURL:error:"),
                    "B32@0:8@16^@24", (IMP)SGWorkspaceCanOpenURL, &SGWorkspaceCanOpenURLPredecessor))
                [probeEntries addObject:@"Direct application calls to LSApplicationWorkspace isApplicationAvailableToOpenURL:error:"];
            if (SGURLInstallWorkspaceMethod(workspace,
                    sel_registerName("isApplicationAvailableToOpenURL:includePrivateURLSchemes:error:"),
                    "B36@0:8@16B24^@28", (IMP)SGWorkspaceCanOpenURLWithPrivateSchemes,
                    &SGWorkspaceCanOpenURLWithPrivateSchemesPredecessor))
                [probeEntries addObject:@"Direct application calls to LSApplicationWorkspace isApplicationAvailableToOpenURL:includePrivateURLSchemes:error:"];
        }
    }
    BOOL openInstalled = SGURLSelectorMatches(open, "v40@0:8@16@24@?32") &&
        SGURLInstallPublishedHook(application, @selector(openURL:options:completionHandler:),
                                  (IMP)SGOpenURLWithOptions, &SGOpenURLWithOptionsPredecessor, NO);
    if (openInstalled)
        [openEntries addObject:@"UIApplication openURL:options:completionHandler:"];

    Class scene = objc_getClass("UIScene");
    Method sceneOpen = scene ? class_getInstanceMethod(scene, @selector(openURL:options:completionHandler:)) : NULL;
    BOOL sceneInstalled = SGURLSelectorMatches(sceneOpen, "v40@0:8@16@24@?32") &&
        SGURLInstallPublishedHook(scene, @selector(openURL:options:completionHandler:),
                                  (IMP)SGSceneOpenURL, &SGSceneOpenURLPredecessor, NO);
    if (sceneInstalled)
        [openEntries addObject:@"UIScene openURL:options:completionHandler:"];
    if ((openInstalled || sceneInstalled) && SGURLInstallPromptSupport())
        [openEntries addObject:@"Reverie link prompt dismissal"];
    // The CoreServices hook can install before a compatible WebKit caller is known.
    SGRegisterModule(@"urlWebAppLinks", @"unverified", @[]);
    if (!SGURLInstallAppLinks(openEntries))
        SGRegisterModule(@"urlWebAppLinks", @"unavailable", @[]);
    SGRegisterModule(@"urlProbe", probeEntries.count ? @"partial" : @"unavailable", probeEntries);
    SGRegisterModule(@"urlOpen", openEntries.count ? @"partial" : @"unavailable", openEntries);
    SGInstallStandaloneSafariURLHooks();
}
