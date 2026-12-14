#import "SGSafariURLIdentity.h"
#import "SGAppCaller.h"
#import "SGRuntime.h"
#import <dlfcn.h>
#import <limits.h>
#import <mach/message.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <objc/runtime.h>
#import <os/lock.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static const char SGSafariURLServicePath[] = "/Applications/SafariViewService.app/SafariViewService";
static const char SGSafariURLFrameworkPath[] = "/System/Library/Frameworks/SafariServices.framework/SafariServices";
static const char SGSafariURLSharedUIPath[] = "/System/Library/PrivateFrameworks/SafariSharedUI.framework/SafariSharedUI";
static const char SGSafariURLUIKitPath[] = "/System/Library/PrivateFrameworks/UIKitCore.framework/UIKitCore";
static const char SGSafariURLSecurityPath[] = "/System/Library/Frameworks/Security.framework/Security";

typedef struct __SecTask *SGSafariURLTaskRef;
static SGSafariURLTaskRef (*SGSafariURLCreateTask)(CFAllocatorRef, audit_token_t);
static CFStringRef (*SGSafariURLCopySigningIdentifier)(SGSafariURLTaskRef, CFErrorRef *);
static int (*SGSafariURLProcessPath)(pid_t, void *, uint32_t);
static Class SGSafariURLControllerClass, SGSafariURLResultClass;
static SEL SGSafariURLResultSelector, SGSafariURLCallbackSchemeSelector;
static SEL SGSafariURLHostIdentifierSelector, SGSafariURLHostPIDSelector, SGSafariURLHostTokenSelector;
static SEL SGSafariURLProxySelector;
static NSURL *(*SGSafariURLGetResultURL)(id, SEL);
static NSString *(*SGSafariURLGetCallbackScheme)(id, SEL);
static NSString *(*SGSafariURLGetHostIdentifier)(id, SEL);
static pid_t (*SGSafariURLGetHostPID)(id, SEL);
static audit_token_t (*SGSafariURLGetHostToken)(id, SEL);
static id (*SGSafariURLGetProxy)(id, SEL);
static BOOL SGSafariURLControllerHostReady;

@interface SGSafariURLPeer : NSObject
@property (nonatomic, weak) id session;
@property (nonatomic, weak) NSXPCConnection *connection;
@property (nonatomic) BOOL accepted;
@property (nonatomic) BOOL rejected;
@end
@implementation SGSafariURLPeer
@end

@interface SGSafariURLBinding : NSObject
@property (nonatomic, strong) SGSafariURLPeer *peer;
@property (nonatomic, weak) id serviceOperator;
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic) audit_token_t token;
@property (nonatomic) BOOL revoked;
@end
@implementation SGSafariURLBinding
@end

static Class SGSafariURLSessionClass, SGSafariURLOperatorClass, SGSafariURLBehaviorProxyClass;
static Ivar SGSafariURLSessionConnection, SGSafariURLOperatorProxy;
static id (*SGSafariURLLocalController)(id, SEL);
static pid_t (*SGSafariURLPeerPID)(id, SEL);
static audit_token_t (*SGSafariURLPeerToken)(id, SEL);
@protocol _UIViewServiceDeputy;
typedef void (^SGSafariURLDeputyReply)(id<_UIViewServiceDeputy>);
typedef void (^SGSafariURLOperatorHandler)(id, pid_t, NSString *, audit_token_t, SGSafariURLDeputyReply);
static _Atomic(IMP) SGSafariURLAcceptPredecessor, SGSafariURLRegisterPredecessor;
static _Atomic(IMP) SGSafariURLOperatorPredecessor, SGSafariURLWrapExportPredecessor;
static _Atomic(IMP) SGSafariURLInvalidatePredecessor, SGSafariURLInvalidateThenPredecessor;
static _Atomic(IMP) SGSafariURLSetProxyPredecessor;
static SGFunctionRange SGSafariURLDefaultRegistration;
static atomic_bool SGSafariURLPeerReady;
static atomic_bool SGSafariURLPeerObserved;
static os_unfair_lock SGSafariURLBindingLock = OS_UNFAIR_LOCK_INIT;
static NSMapTable<id, SGSafariURLBinding *> *SGSafariURLBindings;
static uint64_t SGSafariURLBindingGeneration;
static char SGSafariURLControllerBindingKey;

typedef struct {
    __unsafe_unretained NSXPCConnection *connection;
    __unsafe_unretained NSMutableArray<SGSafariURLPeer *> *peers;
} SGSafariURLAcceptance;
typedef struct {
    __unsafe_unretained SGSafariURLPeer *peer;
    __unsafe_unretained id hostObject;
    __unsafe_unretained NSString *identifier;
    pid_t pid;
    audit_token_t token;
} SGSafariURLHandlerScope;
typedef struct {
    id __weak *exportedOperator;
    id __strong *exportedProxy;
    pid_t pid;
    BOOL ambiguous;
} SGSafariURLFactoryScope;
static _Thread_local SGSafariURLAcceptance *SGSafariURLAccepting;
static _Thread_local SGSafariURLHandlerScope *SGSafariURLHandling;
static _Thread_local SGSafariURLFactoryScope *SGSafariURLCreatingOperator;
static NSString *SGSafariURLVerifiedProcessPath(NSString *identifier, audit_token_t token);

@interface SGSafariURLIdentity ()
@property (nonatomic, readonly, weak) id receiver;
@property (nonatomic, readonly, weak) id proxy;
@property (nonatomic, readonly) audit_token_t token;
@property (nonatomic, readonly, strong) SGSafariURLBinding *binding;
- (instancetype)initWithReceiver:(id)receiver proxy:(id)proxy token:(audit_token_t)token
          applicationIdentifier:(NSString *)identifier processPath:(NSString *)processPath binding:(SGSafariURLBinding *)binding;
@end

@implementation SGSafariURLIdentity
- (instancetype)initWithReceiver:(id)receiver proxy:(id)proxy token:(audit_token_t)token
          applicationIdentifier:(NSString *)identifier processPath:(NSString *)processPath binding:(SGSafariURLBinding *)binding {
    self = [super init];
    if (self) {
        _receiver = receiver;
        _proxy = proxy;
        _token = token;
        _applicationIdentifier = [identifier copy];
        _processPath = [processPath copy];
        _binding = binding;
    }
    return self;
}
@end

static BOOL SGSafariURLCodeImage(const void *address, const char *path, Dl_info *image) {
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    return address && dladdr(address, image) && image->dli_fname && !strcmp(image->dli_fname, path);
}

static IMP SGSafariURLDeclaredMethod(Class cls, SEL selector, const char *encoding, BOOL classMethod,
                                     const char *ownerPath, const char *implementationPath, BOOL own) {
    Method method = classMethod ? class_getClassMethod(cls, selector) : class_getInstanceMethod(cls, selector);
    if (!method || strcmp(method_getTypeEncoding(method), encoding)) return NULL;
    for (Class owner = cls; owner; owner = class_getSuperclass(owner)) {
        unsigned count = 0;
        Method *methods = class_copyMethodList(classMethod ? object_getClass(owner) : owner, &count);
        BOOL declares = NO;
        for (unsigned i = 0; i < count; i++) if (methods[i] == method) { declares = YES; break; }
        free(methods);
        if (!declares) continue;
        const char *path = class_getImageName(owner);
        Dl_info image = {0};
        IMP implementation = method_getImplementation(method);
        return (!own || owner == cls) && path && !strcmp(path, ownerPath) &&
            SGSafariURLCodeImage((const void *)implementation, implementationPath, &image) ? implementation : NULL;
    }
    return NULL;
}

static IMP SGSafariURLActualMethod(Class cls, SEL selector, const char *encoding, BOOL classMethod,
                                   const char *provider, BOOL own) {
    return SGSafariURLDeclaredMethod(cls, selector, encoding, classMethod, provider, provider, own);
}

IMP SGSafariURLWorkspaceOpen(Class workspace, SEL selector) {
    // SafariServicesExtras declares this category on the CoreServices class.
    return SGSafariURLDeclaredMethod(workspace, selector, "v48@0:8@16@24@32@?40", NO,
        "/System/Library/Frameworks/CoreServices.framework/CoreServices", SGSafariURLFrameworkPath, YES);
}

IMP SGSafariURLAppLinkStrategy(Class appLink, SEL selector) {
    return SGSafariURLDeclaredMethod(appLink, selector, "v24@0:8@?16", NO,
        SGSafariURLSharedUIPath, SGSafariURLFrameworkPath, YES);
}

IMP SGSafariURLRedirectCompletion(Class browser, SEL selector) {
    return SGSafariURLActualMethod(browser, selector, "v40@0:8@16@24q32", NO, SGSafariURLFrameworkPath, YES);
}

static Ivar SGSafariURLTypedIvar(Class cls, const char *name, const char *type) {
    unsigned count = 0;
    Ivar *ivars = class_copyIvarList(cls, &count);
    Ivar result = NULL;
    for (unsigned i = 0; i < count; i++) {
        if (!strcmp(ivar_getName(ivars[i]), name) && !strcmp(ivar_getTypeEncoding(ivars[i]), type)) {
            result = ivars[i];
            break;
        }
    }
    free(ivars);
    return result;
}

static BOOL SGSafariURLPropertyMatches(Class cls, SEL selector, const char *encoding, BOOL requireReadOnly) {
    const char *name = sel_getName(selector);
    objc_property_t property = class_getProperty(cls, name);
    if (!property) return NO;
    char *type = property_copyAttributeValue(property, "T");
    char *readOnly = requireReadOnly ? property_copyAttributeValue(property, "R") : NULL;
    char *getter = property_copyAttributeValue(property, "G");
    BOOL result = type && !strcmp(type, encoding) && (!requireReadOnly || readOnly) && !strcmp(getter ?: name, name);
    free(type);
    free(readOnly);
    free(getter);
    return result;
}

IMP SGSafariURLResultPropertyGetter(Class cls, SEL selector, const char *type, const char *encoding) {
    if (!SGSafariURLPropertyMatches(cls, selector, type, YES)) return NULL;
    return SGSafariURLActualMethod(cls, selector, encoding, NO, SGSafariURLFrameworkPath, YES);
}

BOOL SGSafariURLCanObserveNavigationRequest(Class action, SEL selector) {
    return action && SGSafariURLPropertyMatches(action, selector, "@\"NSURLRequest\"", YES) &&
        SGSafariURLActualMethod(action, selector, "@16@0:8", NO,
            "/System/Library/Frameworks/WebKit.framework/WebKit", YES);
}

IMP SGSafariURLAppLinkMethod(Class appLink, SEL selector, const char *encoding) {
    return SGSafariURLActualMethod(appLink, selector, encoding, NO, SGSafariURLSharedUIPath, YES);
}

IMP SGSafariURLAppLinkURLGetter(Class appLink) {
    SEL selector = sel_registerName("url");
    if (!SGSafariURLPropertyMatches(appLink, selector, "@\"NSURL\"", YES)) return NULL;
    return SGSafariURLAppLinkMethod(appLink, selector, "@16@0:8");
}

IMP SGSafariURLExternalResultFactory(Class cls, SEL selector) {
    if (!SGSafariURLActualMethod(cls, sel_registerName("_initWithType:URL:externalApplication:appLink:"),
                                 "@48@0:8q16@24@32@40", NO, SGSafariURLFrameworkPath, YES) ||
        !SGSafariURLActualMethod(cls, sel_registerName("resultOfType:withURL:"),
                                 "@32@0:8q16@24", YES, SGSafariURLFrameworkPath, YES)) return NULL;
    return SGSafariURLActualMethod(cls, selector, "@32@0:8@16@24", YES, SGSafariURLFrameworkPath, YES);
}

IMP SGSafariURLRedirectDialogFactory(SEL selector, Class *dialogClass) {
    Class dialog = objc_lookUpClass("_SFDialog");
    const char *owner = SGSafariURLFrameworkPath;
    // SafariServices also ships this factory as a category on MobileSafari's SFDialog.
    // A conflicting declaration on the original class must still fail validation.
    if (!class_getClassMethod(dialog, selector)) {
        dialog = objc_lookUpClass("SFDialog");
        owner = "/System/Library/PrivateFrameworks/MobileSafari.framework/MobileSafari";
    }
    IMP factory = SGSafariURLDeclaredMethod(dialog, selector, "@40@0:8@16q24@?32", YES,
                                            owner, SGSafariURLFrameworkPath, YES);
    if (dialogClass) *dialogClass = factory ? dialog : Nil;
    return factory;
}

typedef struct {
    SEL selector;
    const char *encoding;
} SGSafariURLControllerMethod;

static BOOL SGSafariURLInheritsMethods(Class owner, const char *path, const void *image,
                                       const SGSafariURLControllerMethod *methods, size_t count) {
    if (!owner || ![SGSafariURLControllerClass isSubclassOfClass:owner]) return NO;
    for (size_t i = 0; i < count; i++) {
        SEL selector = methods[i].selector;
        if (class_getInstanceMethod(SGSafariURLControllerClass, selector) != class_getInstanceMethod(owner, selector))
            return NO;
        IMP implementation = SGSafariURLActualMethod(owner, selector, methods[i].encoding, NO, path, YES);
        Dl_info info = {0};
        if (!SGSafariURLCodeImage((const void *)implementation, path, &info) || info.dli_fbase != image) return NO;
    }
    return YES;
}

static BOOL SGSafariURLControllerHostMatches(void) {
    // Validate the native setter before installing the proxy observer.
    const SGSafariURLControllerMethod methods[] = {
        {SGSafariURLHostIdentifierSelector, "@16@0:8"},
        {sel_registerName("_setHostApplicationBundleIdentifier:"), "v24@0:8@16"},
        {SGSafariURLHostPIDSelector, "i16@0:8"},
        {sel_registerName("_setHostProcessIdentifier:"), "v20@0:8i16"},
        {SGSafariURLHostTokenSelector, "{?=[8I]}16@0:8"},
        {sel_registerName("_setHostAuditToken:"), "v48@0:8{?=[8I]}16"},
        {SGSafariURLProxySelector, "@16@0:8"},
        {sel_registerName("_setRemoteViewControllerProxy:"), "v24@0:8@16"},
    };
    Dl_info image = {0};
    return SGSafariURLCodeImage((const void *)SGSafariURLGetProxy, SGSafariURLUIKitPath, &image) &&
        SGSafariURLInheritsMethods(objc_lookUpClass("UIViewController"), SGSafariURLUIKitPath, image.dli_fbase,
                                   methods, sizeof(methods) / sizeof(*methods));
}

static BOOL SGSafariURLFullRedirectMatches(Class browser, SEL redirect, const char *encoding, const void *image) {
    const SGSafariURLControllerMethod methods[] = {
        {redirect, encoding},
        {sel_registerName("_queueAlertForRedirectToExternalNavigationResult:fromOriginalRequest:isMainFrame:promptPolicy:userAction:"),
            "v52@0:8@16@24B32q36@44"},
        {sel_registerName("_completeRedirectToExternalNavigationResult:fromOriginalRequest:dialogResult:"), "v40@0:8@16@24q32"},
        {sel_registerName("_cleanUpAfterRedirectToExternalApp"), "v16@0:8"},
    };
    IMP factory = SGSafariURLRedirectDialogFactory(
        sel_registerName("redirectDialogWithNavigationResult:promptPolicy:completionHandler:"), NULL);
    Dl_info info = {0};
    return SGSafariURLCodeImage((const void *)factory, SGSafariURLFrameworkPath, &info) && info.dli_fbase == image &&
        SGSafariURLInheritsMethods(browser, SGSafariURLFrameworkPath, image, methods, sizeof(methods) / sizeof(*methods));
}

static SGFunctionRange SGSafariURLWebDecisionCaller;
static id (*SGSafariURLWebController)(id, SEL);

// The WebKit reply may have no block signature. Both sides of the forwarding
// call declare the policy and the webpage preferences in their protocols.
static BOOL SGSafariURLPolicyMatches(Class owner, const char *protocolName, SEL selector, BOOL required,
                                     const char *basic, const char *complete) {
    Protocol *protocol = objc_getProtocol(protocolName);
    if (!protocol || !class_conformsToProtocol(owner, protocol)) return NO;
    struct objc_method_description method = protocol_getMethodDescription(protocol, selector, required, YES);
    if (method.name != selector || !method.types || strcmp(method.types, basic) ||
        protocol_getMethodDescription(protocol, selector, !required, YES).name) return NO;
    typedef const char *(*ReadTypes)(Protocol *, SEL, BOOL, BOOL);
    ReadTypes read = (ReadTypes)dlsym(RTLD_DEFAULT, "_protocol_getMethodTypeEncoding");
    Dl_info image = {0};
    if (!SGSafariURLCodeImage((const void *)read, "/usr/lib/libobjc.A.dylib", &image)) return NO;
    const char *types = read(protocol, selector, required, YES);
    return types && !strcmp(types, complete);
}

BOOL SGSafariURLPrepareWebDecision(Class browser, SEL selector) {
    Class web = objc_lookUpClass("SFWebViewController");
    SEL policy = sel_registerName("webView:decidePolicyForNavigationAction:preferences:decisionHandler:");
    SEL controller = sel_registerName("webViewController");
    const char *outer = "v48@0:8@16@24@32@?40", *inner = "v40@0:8@16@24@?32";
    IMP entry = SGSafariURLActualMethod(web, policy, outer, NO, SGSafariURLFrameworkPath, YES);
    Dl_info image = {0};
    const SGSafariURLControllerMethod methods[] = {{selector, inner}, {controller, "@16@0:8"}};
    if (!SGSafariURLCodeImage((const void *)entry, SGSafariURLFrameworkPath, &image) ||
        !SGSafariURLInheritsMethods(browser, SGSafariURLFrameworkPath, image.dli_fbase, methods, 2) ||
        !SGSafariURLPolicyMatches(web, "WKNavigationDelegate", policy, NO, outer,
            "v48@0:8@\"WKWebView\"16@\"WKNavigationAction\"24@\"WKWebpagePreferences\"32@?<v@?q@\"WKWebpagePreferences\">40") ||
        !SGSafariURLPolicyMatches(browser, "SFWebViewControllerDelegate", selector, YES, inner,
            "v40@0:8@\"SFWebViewController\"16@\"WKNavigationAction\"24@?<v@?q@\"WKWebpagePreferences\">32") ||
        !SGSafariURLCanObserveNavigationRequest(objc_lookUpClass("WKNavigationAction"), sel_registerName("request"))) return NO;
    const void *start = (const void *)entry;
#if __has_feature(ptrauth_calls)
    start = ptrauth_strip(start, ptrauth_key_function_pointer);
#endif
    if (!SGResolveFunctionRanges(image.dli_fbase, &start, &SGSafariURLWebDecisionCaller, 1)) return NO;
    SGSafariURLWebController = (void *)class_getMethodImplementation(browser, controller);
    return YES;
}

BOOL SGSafariURLIsWebDecision(id receiver, id webController, const void *caller) {
#if __has_feature(ptrauth_calls)
    caller = ptrauth_strip(caller, ptrauth_key_return_address);
#endif
    return (uintptr_t)caller >= SGSafariURLWebDecisionCaller.begin &&
        (uintptr_t)caller < SGSafariURLWebDecisionCaller.end && object_getClass(receiver) == SGSafariURLControllerClass &&
        webController && SGSafariURLWebController(receiver, sel_registerName("webViewController")) == webController;
}

IMP SGSafariURLNavigationResultResolver(Class result, SEL selector) {
    return SGSafariURLActualMethod(result, selector, "v56@0:8@16B24B28@32@?40@?48", YES, SGSafariURLFrameworkPath, YES);
}

BOOL SGSafariURLCanObserveHostBackground(Class controller, SEL selector) {
    Class viewController = objc_lookUpClass("UIViewController");
    Class serviceOperator = objc_lookUpClass("_UIViewServiceViewControllerOperator");
    SEL localController = sel_registerName("localViewController");
    return controller == SGSafariURLControllerClass && viewController && [controller isSubclassOfClass:viewController] &&
        SGSafariURLActualMethod(controller, selector, "v16@0:8", NO, SGSafariURLFrameworkPath, YES) &&
        SGSafariURLActualMethod(viewController, selector, "v16@0:8", NO, SGSafariURLUIKitPath, YES) &&
        SGSafariURLActualMethod(serviceOperator, sel_registerName("__hostDidEnterBackground"),
                               "v16@0:8", NO, SGSafariURLUIKitPath, YES) &&
        SGSafariURLTypedIvar(serviceOperator, "_localViewController", "@\"UIViewController\"") &&
        SGSafariURLPropertyMatches(serviceOperator, localController, "@\"UIViewController\"", YES);
}

BOOL SGSafariURLCanObserveDisappearance(Class controller) {
    Class viewController = objc_lookUpClass("UIViewController");
    SEL disappear = sel_registerName("viewWillDisappear:");
    if (controller != SGSafariURLControllerClass || !viewController || ![controller isSubclassOfClass:viewController]) return NO;
    if (SGSafariURLActualMethod(controller, disappear, "v20@0:8B16", NO, SGSafariURLFrameworkPath, NO)) return YES;
    return class_getInstanceMethod(controller, disappear) == class_getInstanceMethod(viewController, disappear) &&
        SGSafariURLActualMethod(viewController, disappear, "v20@0:8B16", NO, SGSafariURLUIKitPath, YES) != NULL;
}

static BOOL SGSafariURLReadPeer(SGSafariURLPeer *record, BOOL requireAccepted, NSXPCConnection **peer,
                                pid_t *pid, audit_token_t *token) {
    id session = record.session;
    NSXPCConnection *connection = record.connection;
    os_unfair_lock_lock(&SGSafariURLBindingLock);
    BOOL eligible = !record.rejected && (!requireAccepted || record.accepted);
    os_unfair_lock_unlock(&SGSafariURLBindingLock);
    if (!eligible || !session || !connection || object_getClass(session) != SGSafariURLSessionClass ||
        ![connection isKindOfClass:NSXPCConnection.class] || object_getIvar(session, SGSafariURLSessionConnection) != connection) return NO;
    pid_t currentPID = SGSafariURLPeerPID(connection, @selector(processIdentifier));
    audit_token_t currentToken = SGSafariURLPeerToken(connection, sel_registerName("auditToken"));
    if (currentPID <= 0 || currentToken.val[5] != (uint32_t)currentPID) return NO;
    *peer = connection;
    *pid = currentPID;
    *token = currentToken;
    return YES;
}

static BOOL SGSafariURLPeerMatches(SGSafariURLPeer *record, NSString *identifier, pid_t pid, audit_token_t token) {
    NSXPCConnection *peer;
    pid_t currentPID;
    audit_token_t currentToken;
    return [identifier isKindOfClass:NSString.class] && identifier.length &&
        SGSafariURLReadPeer(record, NO, &peer, &currentPID, &currentToken) && currentPID == pid &&
        !memcmp(&currentToken, &token, sizeof(token)) && SGSafariURLVerifiedProcessPath(identifier, token) != nil;
}

static BOOL SGSafariURLAccept(id receiver, SEL selector, NSXPCListener *listener, NSXPCConnection *connection) {
    __typeof__(&SGSafariURLAccept) original = (__typeof__(&SGSafariURLAccept))
        atomic_load_explicit(&SGSafariURLAcceptPredecessor, memory_order_acquire);
    NSMutableArray<SGSafariURLPeer *> *peers = [NSMutableArray array];
    SGSafariURLAcceptance scope = {.connection = connection, .peers = peers};
    SGSafariURLAcceptance *previous = SGSafariURLAccepting;
    SGSafariURLAccepting = atomic_load_explicit(&SGSafariURLPeerReady, memory_order_acquire) ? &scope : NULL;
    BOOL accepted = NO;
    @try {
        accepted = original(receiver, selector, listener, connection);
    } @finally {
        SGSafariURLAccepting = previous;
        os_unfair_lock_lock(&SGSafariURLBindingLock);
        for (SGSafariURLPeer *peer in peers) {
            peer.accepted = accepted;
            peer.rejected = !accepted;
        }
        if (peers.count) SGSafariURLBindingGeneration++;
        os_unfair_lock_unlock(&SGSafariURLBindingLock);
    }
    return accepted;
}

static void SGSafariURLRegister(id session, SEL selector, Class deputyClass, SGSafariURLOperatorHandler handler) {
    __typeof__(&SGSafariURLRegister) original = (__typeof__(&SGSafariURLRegister))
        atomic_load_explicit(&SGSafariURLRegisterPredecessor, memory_order_acquire);
    SGSafariURLAcceptance *acceptance = SGSafariURLAccepting;
    const void *caller = __builtin_return_address(0);
#if __has_feature(ptrauth_calls)
    caller = ptrauth_strip(caller, ptrauth_key_function_pointer);
#endif
    const char *signature = handler ? SGAppBlockTypeEncoding(handler) : NULL;
    if (!acceptance || deputyClass != SGSafariURLOperatorClass || object_getClass(session) != SGSafariURLSessionClass ||
        object_getIvar(session, SGSafariURLSessionConnection) != acceptance->connection ||
        (uintptr_t)caller < SGSafariURLDefaultRegistration.begin || (uintptr_t)caller >= SGSafariURLDefaultRegistration.end ||
        !signature || strcmp(signature, "v68@?0@8i16@\"NSString\"20{?=[8I]}28@?<v@?@\"<_UIViewServiceDeputy>\">60")) {
        original(session, selector, deputyClass, handler);
        return;
    }
    SGSafariURLPeer *record = [SGSafariURLPeer new];
    record.session = session;
    record.connection = acceptance->connection;
    [acceptance->peers addObject:record];
    original(session, selector, deputyClass,
        ^(id hostObject, pid_t pid, NSString *identifier, audit_token_t token, SGSafariURLDeputyReply reply) {
            SGSafariURLHandlerScope scope = {.peer = record, .hostObject = hostObject, .identifier = identifier,
                                            .pid = pid, .token = token};
            SGSafariURLHandlerScope *previous = SGSafariURLHandling;
            SGSafariURLHandling = NULL;
            @try {
                if (SGSafariURLPeerMatches(record, identifier, pid, token)) SGSafariURLHandling = &scope;
                handler(hostObject, pid, identifier, token, reply);
            } @finally {
                SGSafariURLHandling = previous;
            }
        });
}

static id SGSafariURLWrapExport(id receiver, SEL selector, id exported, pid_t pid, Protocol *protocol) {
    __typeof__(&SGSafariURLWrapExport) original = (__typeof__(&SGSafariURLWrapExport))
        atomic_load_explicit(&SGSafariURLWrapExportPredecessor, memory_order_acquire);
    id proxy = original(receiver, selector, exported, pid, protocol);
    SGSafariURLFactoryScope *scope = SGSafariURLCreatingOperator;
    if (scope && receiver == SGSafariURLBehaviorProxyClass && pid == scope->pid &&
        object_getClass(exported) == SGSafariURLOperatorClass && object_getClass(proxy) == SGSafariURLBehaviorProxyClass) {
        if (*scope->exportedProxy) {
            scope->ambiguous = YES;
        } else {
            *scope->exportedOperator = exported;
            *scope->exportedProxy = proxy;
        }
    }
    return proxy;
}

static id SGSafariURLCreateOperator(id receiver, SEL selector, id hostObject, pid_t pid,
                                     NSString *identifier, audit_token_t token) {
    __typeof__(&SGSafariURLCreateOperator) original = (__typeof__(&SGSafariURLCreateOperator))
        atomic_load_explicit(&SGSafariURLOperatorPredecessor, memory_order_acquire);
    SGSafariURLHandlerScope *scope = SGSafariURLHandling;
    BOOL matches = scope && receiver == SGSafariURLOperatorClass && scope->hostObject == hostObject &&
        scope->identifier == identifier && scope->pid == pid && !memcmp(&scope->token, &token, sizeof(token));
    __weak id exportedOperator = nil;
    id exportedProxy = nil;
    SGSafariURLFactoryScope factory = {.exportedOperator = &exportedOperator, .exportedProxy = &exportedProxy, .pid = pid};
    SGSafariURLFactoryScope *previous = SGSafariURLCreatingOperator;
    SGSafariURLCreatingOperator = matches ? &factory : NULL;
    id result;
    @try {
        result = original(receiver, selector, hostObject, pid, identifier, token);
    } @finally {
        SGSafariURLCreatingOperator = previous;
    }
    // A matching proxy return identifies the pair. The raw operator must
    // survive native construction on its own before it can be bound.
    id serviceOperator = object_getClass(result) == SGSafariURLOperatorClass ? result : nil;
    if (!serviceOperator && exportedProxy && result == exportedProxy && !factory.ambiguous)
        serviceOperator = exportedOperator;
    if (matches && serviceOperator && SGSafariURLPeerMatches(scope->peer, identifier, pid, token)) {
        SGSafariURLBinding *binding = [SGSafariURLBinding new];
        binding.peer = scope->peer;
        binding.serviceOperator = serviceOperator;
        binding.identifier = identifier;
        binding.token = token;
        os_unfair_lock_lock(&SGSafariURLBindingLock);
        if (!binding.peer.rejected) {
            [SGSafariURLBindings setObject:binding forKey:serviceOperator];
            SGSafariURLBindingGeneration++;
        }
        os_unfair_lock_unlock(&SGSafariURLBindingLock);
    }
    return result;
}

static void SGSafariURLRevokeOperator(id serviceOperator) {
    os_unfair_lock_lock(&SGSafariURLBindingLock);
    SGSafariURLBinding *binding = [SGSafariURLBindings objectForKey:serviceOperator];
    if (binding && !binding.revoked) {
        binding.revoked = YES;
        SGSafariURLBindingGeneration++;
    }
    os_unfair_lock_unlock(&SGSafariURLBindingLock);
    // Keep the revoked weak-key entry until native operator deallocation.
    // UIKit access belongs to its original setter and UI-thread reads.
}

static id SGSafariURLInvalidate(id serviceOperator, SEL selector) {
    __typeof__(&SGSafariURLInvalidate) original = (__typeof__(&SGSafariURLInvalidate))
        atomic_load_explicit(&SGSafariURLInvalidatePredecessor, memory_order_acquire);
    SGSafariURLRevokeOperator(serviceOperator);
    return original(serviceOperator, selector);
}

static void SGSafariURLInvalidateThen(id serviceOperator, SEL selector, id then) {
    __typeof__(&SGSafariURLInvalidateThen) original = (__typeof__(&SGSafariURLInvalidateThen))
        atomic_load_explicit(&SGSafariURLInvalidateThenPredecessor, memory_order_acquire);
    SGSafariURLRevokeOperator(serviceOperator);
    original(serviceOperator, selector, then);
}

static NSArray<NSArray *> *SGSafariURLBindingSnapshot(uint64_t *generation) {
    NSMutableArray<NSArray *> *entries = [NSMutableArray array];
    os_unfair_lock_lock(&SGSafariURLBindingLock);
    *generation = SGSafariURLBindingGeneration;
    for (id serviceOperator in SGSafariURLBindings.keyEnumerator) {
        SGSafariURLBinding *binding = [SGSafariURLBindings objectForKey:serviceOperator];
        if (binding) [entries addObject:@[serviceOperator, binding]];
    }
    os_unfair_lock_unlock(&SGSafariURLBindingLock);
    return entries;
}

static NSArray<SGSafariURLBinding *> *SGSafariURLRelatedBindings(NSArray<NSArray *> *entries, id receiver, id proxy) {
    NSMutableArray<SGSafariURLBinding *> *bindings = [NSMutableArray array];
    for (NSArray *entry in entries) {
        id serviceOperator = entry[0];
        // Either endpoint precludes an unregistered host. A positive match needs both.
        if (SGSafariURLLocalController(serviceOperator, sel_registerName("localViewController")) == receiver ||
            object_getIvar(serviceOperator, SGSafariURLOperatorProxy) == proxy) [bindings addObject:entry[1]];
    }
    return bindings;
}

static void SGSafariURLSetProxy(id receiver, SEL selector, id proxy) {
    __typeof__(&SGSafariURLSetProxy) original = (__typeof__(&SGSafariURLSetProxy))
        atomic_load_explicit(&SGSafariURLSetProxyPredecessor, memory_order_acquire);
    uint64_t generation;
    __attribute__((objc_precise_lifetime)) NSArray<NSArray *> *entries = nil;
    if (NSThread.isMainThread && proxy && object_getClass(receiver) == SGSafariURLControllerClass &&
        atomic_load_explicit(&SGSafariURLPeerReady, memory_order_acquire))
        entries = SGSafariURLBindingSnapshot(&generation);
    @try {
        original(receiver, selector, proxy);
    } @finally {
        // These strong local operator keys outlive the native setter and the
        // publication below; the stored marker itself retains no UIKit object.
        if (entries.count && SGSafariURLGetProxy(receiver, SGSafariURLProxySelector) == proxy) {
            NSArray *bindings = SGSafariURLRelatedBindings(entries, receiver, proxy);
            if (bindings.count) {
                os_unfair_lock_lock(&SGSafariURLBindingLock);
                objc_setAssociatedObject(receiver, &SGSafariURLControllerBindingKey, bindings, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                os_unfair_lock_unlock(&SGSafariURLBindingLock);
            }
        }
    }
}

static BOOL SGSafariURLInstallPublishedHook(Class cls, SEL selector, IMP replacement,
                                             _Atomic(IMP) *predecessor, BOOL classMethod) {
    Method method = classMethod ? class_getClassMethod(cls, selector) : class_getInstanceMethod(cls, selector);
    IMP current = method_getImplementation(method);
    if (!current || current == replacement) return NO;
    // UIKit can enter the replacement before the backend writes its predecessor.
    atomic_store_explicit(predecessor, current, memory_order_release);
    IMP original = NULL;
    BOOL installed = classMethod ? SGInstallClassHook(cls, selector, replacement, &original)
                                 : SGInstallInstanceHook(cls, selector, replacement, &original);
    if (!installed) return NO;
    atomic_store_explicit(predecessor, original, memory_order_release);
    return YES;
}

static BOOL SGSafariURLInstallPeerHooks(void) {
    static const char foundation[] = "/System/Library/Frameworks/Foundation.framework/Foundation";
    Class manager = objc_lookUpClass("_UIViewServiceSessionManager");
    Class session = objc_lookUpClass("_UIViewServiceSession");
    Class serviceOperator = objc_lookUpClass("_UIViewServiceViewControllerOperator");
    Class classes[] = {manager, session, serviceOperator};
    for (unsigned i = 0; i < sizeof(classes) / sizeof(classes[0]); i++) {
        Class cls = classes[i];
        if (!cls) return NO;
        const char *path = class_getImageName(cls);
        if (!path || strcmp(path, SGSafariURLUIKitPath)) return NO;
    }
    SEL accept = sel_registerName("listener:shouldAcceptNewConnection:");
    SEL registerDeputy = sel_registerName("registerDeputyClass:withConnectionHandler:");
    SEL create = sel_registerName("operatorWithRemoteViewControllerProxy:hostPID:hostBundleID:hostAuditToken:");
    SEL invalidate = sel_registerName("invalidate"), invalidateThen = sel_registerName("_invalidateUnconditionallyThen:");
    SEL setProxy = sel_registerName("_setRemoteViewControllerProxy:");
    IMP registration = SGSafariURLActualMethod(manager, sel_registerName("_registerSessionForDefaultDeputies:"),
                                              "v24@0:8@16", NO, SGSafariURLUIKitPath, YES);
    const void *address = (const void *)registration;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    if (!registration || !SGSafariURLCodeImage(address, SGSafariURLUIKitPath, &image) ||
        !SGResolveFunctionRanges(image.dli_fbase, &address, &SGSafariURLDefaultRegistration, 1) ||
        !SGSafariURLActualMethod(manager, accept, "B32@0:8@16@24", NO, SGSafariURLUIKitPath, YES) ||
        !SGSafariURLActualMethod(session, registerDeputy, "v32@0:8#16@?24", NO, SGSafariURLUIKitPath, YES) ||
        !SGSafariURLActualMethod(serviceOperator, create, "@68@0:8@16i24@28{?=[8I]}36", YES, SGSafariURLUIKitPath, YES) ||
        !SGSafariURLActualMethod(serviceOperator, invalidate, "@16@0:8", NO, SGSafariURLUIKitPath, YES) ||
        !SGSafariURLActualMethod(serviceOperator, invalidateThen, "v24@0:8@?16", NO, SGSafariURLUIKitPath, YES) ||
        !SGSafariURLActualMethod(SGSafariURLControllerClass, setProxy, "v24@0:8@16", NO, SGSafariURLUIKitPath, NO)) return NO;
    SGSafariURLSessionConnection = SGSafariURLTypedIvar(session, "_connection", "@\"NSXPCConnection\"");
    SGSafariURLOperatorProxy = SGSafariURLTypedIvar(serviceOperator, "_remoteViewControllerProxyToViewController", "@");
    if (!SGSafariURLOperatorProxy)
        SGSafariURLOperatorProxy = SGSafariURLTypedIvar(serviceOperator, "_remoteViewControllerProxyToViewController",
                                                       "@\"_UIQueueingProxy\"");
    Ivar controller = SGSafariURLTypedIvar(serviceOperator, "_localViewController", "@\"UIViewController\"");
    SGSafariURLLocalController = (void *)SGSafariURLActualMethod(serviceOperator, sel_registerName("localViewController"),
                                                               "@16@0:8", NO, SGSafariURLUIKitPath, YES);
    Class connection = objc_lookUpClass("NSXPCConnection");
    SGSafariURLPeerPID = (void *)SGSafariURLActualMethod(connection, @selector(processIdentifier), "i16@0:8", NO, foundation, NO);
    SGSafariURLPeerToken = (void *)SGSafariURLActualMethod(connection, sel_registerName("auditToken"), "{?=[8I]}16@0:8", NO, foundation, NO);
    if (!SGSafariURLSessionConnection || !SGSafariURLOperatorProxy || !controller || !SGSafariURLLocalController ||
        !SGSafariURLPropertyMatches(serviceOperator, sel_registerName("localViewController"), "@\"UIViewController\"", YES) ||
        !SGSafariURLPeerPID || !SGSafariURLPeerToken) return NO;
    SGSafariURLSessionClass = session;
    SGSafariURLOperatorClass = serviceOperator;
    SGSafariURLBindings = [[NSMapTable alloc] initWithKeyOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality
                                                  valueOptions:NSPointerFunctionsStrongMemory capacity:0];
    SEL wrapExport = sel_registerName("proxyWrappingExportedObject:forCommunicationWithPID:exportedProtocol:");
    Class behaviorProxy = objc_lookUpClass("_UIViewServiceUIBehaviorProxy");
    if (SGSafariURLActualMethod(behaviorProxy, wrapExport, "@36@0:8@16i24@28", YES, SGSafariURLUIKitPath, YES)) {
        SGSafariURLBehaviorProxyClass = behaviorProxy;
        SGSafariURLInstallPublishedHook(behaviorProxy, wrapExport, (IMP)SGSafariURLWrapExport,
                                       &SGSafariURLWrapExportPredecessor, YES);
    }
    BOOL installed = SGSafariURLInstallPublishedHook(SGSafariURLControllerClass, setProxy,
        (IMP)SGSafariURLSetProxy, &SGSafariURLSetProxyPredecessor, NO) &&
        SGSafariURLInstallPublishedHook(serviceOperator, invalidate,
            (IMP)SGSafariURLInvalidate, &SGSafariURLInvalidatePredecessor, NO) &&
        SGSafariURLInstallPublishedHook(serviceOperator, invalidateThen,
            (IMP)SGSafariURLInvalidateThen, &SGSafariURLInvalidateThenPredecessor, NO) &&
        SGSafariURLInstallPublishedHook(serviceOperator, create,
            (IMP)SGSafariURLCreateOperator, &SGSafariURLOperatorPredecessor, YES) &&
        SGSafariURLInstallPublishedHook(session, registerDeputy,
            (IMP)SGSafariURLRegister, &SGSafariURLRegisterPredecessor, NO) &&
        SGSafariURLInstallPublishedHook(manager, accept,
            (IMP)SGSafariURLAccept, &SGSafariURLAcceptPredecessor, NO);
    atomic_store_explicit(&SGSafariURLPeerReady, installed, memory_order_release);
    return installed;
}

static BOOL SGSafariURLIsInspectedService(void) {
    if (![NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.SafariViewService"]) return NO;
    char executable[PATH_MAX], canonical[PATH_MAX];
    uint32_t size = sizeof(executable);
    if (_NSGetExecutablePath(executable, &size) != 0 || !realpath(executable, canonical) ||
        strcmp(canonical, SGSafariURLServicePath)) return NO;
    const struct mach_header *image = SGLoadedExecutableImageForPath(canonical);
    return image && image->magic == MH_MAGIC_64 && image->filetype == MH_EXECUTE;
}

BOOL SGSafariURLPrepareIdentity(SGSafariURLNavigationHooks *hooks) {
    static dispatch_once_t once;
    static SGSafariURLNavigationHooks resolved;
    static BOOL ready;
    dispatch_once(&once, ^{
        if (!SGSafariURLIsInspectedService()) return;
        Class browser = objc_lookUpClass("_SFBrowserContentViewController");
        SEL redirect = sel_registerName("_redirectToExternalNavigationResult:fromOriginalRequest:promptPolicy:isMainFrame:userAction:");
        const char *redirectEncoding = "v52@0:8@16@24q32B40@44";
        SGSafariURLControllerClass = objc_lookUpClass("SFBrowserServiceViewController");
        if (!browser || ![SGSafariURLControllerClass isSubclassOfClass:browser]) return;
        IMP redirectImplementation = SGSafariURLActualMethod(browser, redirect, redirectEncoding,
                                                               NO, SGSafariURLFrameworkPath, YES);
        Dl_info redirectImage = {0};
        if (!SGSafariURLCodeImage((const void *)redirectImplementation, SGSafariURLFrameworkPath, &redirectImage)) return;
        resolved.browser = browser;
        resolved.redirect = redirect;
        resolved.fullRedirect = SGSafariURLFullRedirectMatches(browser, redirect, redirectEncoding, redirectImage.dli_fbase);
        if (!resolved.fullRedirect) {
            SEL decide = sel_registerName("_internalWebViewController:decidePolicyForNavigationAction:withResult:decisionHandler:");
            IMP producer = SGSafariURLActualMethod(browser, decide, "v48@0:8@16@24@32@?40",
                                                   NO, SGSafariURLFrameworkPath, YES);
            const void *start = (const void *)producer;
#if __has_feature(ptrauth_calls)
            start = ptrauth_strip(start, ptrauth_key_function_pointer);
#endif
            Dl_info decisionImage = {0};
            if (!SGSafariURLCodeImage(start, SGSafariURLFrameworkPath, &decisionImage) ||
                decisionImage.dli_fbase != redirectImage.dli_fbase ||
                !SGResolveFunctionRanges(decisionImage.dli_fbase, &start, &resolved.decisionRange, 1)) return;
            resolved.decide = decide;
        }

        SGSafariURLResultClass = objc_lookUpClass("_SFNavigationResult");
        SGSafariURLResultSelector = sel_registerName("URL");
        SGSafariURLCallbackSchemeSelector = sel_registerName("hostApplicationCallbackURLScheme");
        SGSafariURLHostIdentifierSelector = sel_registerName("_hostApplicationBundleIdentifier");
        SGSafariURLHostPIDSelector = sel_registerName("_hostProcessIdentifier");
        SGSafariURLHostTokenSelector = sel_registerName("_hostAuditToken");
        SGSafariURLProxySelector = sel_registerName("_remoteViewControllerProxy");
        Class controller = SGSafariURLControllerClass;
        SGSafariURLGetResultURL = (void *)SGSafariURLResultPropertyGetter(SGSafariURLResultClass,
            SGSafariURLResultSelector, "@\"NSURL\"", "@16@0:8");
        if (SGSafariURLPropertyMatches(controller, SGSafariURLCallbackSchemeSelector, "@\"NSString\"", NO))
            SGSafariURLGetCallbackScheme = (void *)SGSafariURLActualMethod(controller, SGSafariURLCallbackSchemeSelector,
                                                                         "@16@0:8", NO, SGSafariURLFrameworkPath, YES);
        IMP host = SGSafariURLActualMethod(controller, SGSafariURLHostIdentifierSelector, "@16@0:8", NO, SGSafariURLUIKitPath, NO);
        IMP pid = SGSafariURLActualMethod(controller, SGSafariURLHostPIDSelector, "i16@0:8", NO, SGSafariURLUIKitPath, NO);
        IMP token = SGSafariURLActualMethod(controller, SGSafariURLHostTokenSelector, "{?=[8I]}16@0:8", NO, SGSafariURLUIKitPath, NO);
        IMP proxy = SGSafariURLActualMethod(controller, SGSafariURLProxySelector, "@16@0:8", NO, SGSafariURLUIKitPath, NO);
        if (!SGSafariURLGetResultURL || !SGSafariURLGetCallbackScheme || !host || !pid || !token || !proxy) return;
        SGSafariURLGetHostIdentifier = (void *)host;
        SGSafariURLGetHostPID = (void *)pid;
        SGSafariURLGetHostToken = (void *)token;
        SGSafariURLGetProxy = (void *)proxy;
        SGSafariURLControllerHostReady = SGSafariURLControllerHostMatches();

        void *security = dlopen(SGSafariURLSecurityPath, RTLD_LAZY | RTLD_LOCAL);
        if (!security) return;
        SGSafariURLCreateTask = dlsym(security, "SecTaskCreateWithAuditToken");
        SGSafariURLCopySigningIdentifier = dlsym(security, "SecTaskCopySigningIdentifier");
        SGSafariURLProcessPath = dlsym(RTLD_DEFAULT, "proc_pidpath");
        Dl_info image = {0};
        BOOL securityReady = SGSafariURLProcessPath &&
            SGSafariURLCodeImage((const void *)SGSafariURLCreateTask, SGSafariURLSecurityPath, &image) &&
            SGSafariURLCodeImage((const void *)SGSafariURLCopySigningIdentifier, SGSafariURLSecurityPath, &image);
        if (!securityReady) return;
        BOOL peerReady = SGSafariURLInstallPeerHooks();
        ready = SGSafariURLControllerHostReady || peerReady;
    });
    if (!ready) return NO;
    *hooks = resolved;
    return YES;
}

NSURL *SGSafariURLResolvedURL(id result) {
    if (![result isKindOfClass:SGSafariURLResultClass]) return nil;
    NSURL *URL = SGSafariURLGetResultURL(result, SGSafariURLResultSelector);
    return [URL isKindOfClass:NSURL.class] ? URL : nil;
}

BOOL SGSafariURLIsAuthenticationCallback(id receiver, NSURL *URL) {
    if (object_getClass(receiver) != SGSafariURLControllerClass) return NO;
    NSString *expected = SGSafariURLGetCallbackScheme(receiver, SGSafariURLCallbackSchemeSelector);
    NSString *scheme = URL.scheme;
    return expected.length && scheme.length && [expected caseInsensitiveCompare:scheme] == NSOrderedSame;
}

static BOOL SGSafariURLBindingMatches(SGSafariURLBinding *binding, id receiver, id proxy,
                                      NSString *identifier, audit_token_t token) {
    id serviceOperator = binding.serviceOperator;
    if (!serviceOperator || object_getClass(serviceOperator) != SGSafariURLOperatorClass ||
        SGSafariURLLocalController(serviceOperator, sel_registerName("localViewController")) != receiver ||
        object_getIvar(serviceOperator, SGSafariURLOperatorProxy) != proxy || ![binding.identifier isEqualToString:identifier]) return NO;
    NSXPCConnection *peer;
    pid_t pid;
    audit_token_t currentToken, boundToken = binding.token;
    if (memcmp(&boundToken, &token, sizeof(token)) ||
        !SGSafariURLReadPeer(binding.peer, YES, &peer, &pid, &currentToken) || pid != (pid_t)token.val[5] ||
        memcmp(&currentToken, &token, sizeof(token))) return NO;
    os_unfair_lock_lock(&SGSafariURLBindingLock);
    BOOL valid = !binding.revoked && binding.peer.accepted && !binding.peer.rejected &&
        [SGSafariURLBindings objectForKey:serviceOperator] == binding;
    os_unfair_lock_unlock(&SGSafariURLBindingLock);
    return valid;
}

static SGSafariURLBinding *SGSafariURLFindBinding(id receiver, id proxy, NSString *identifier,
                                                 audit_token_t token, BOOL *stable, uint64_t *readGeneration) {
    uint64_t generation;
    __attribute__((objc_precise_lifetime)) NSArray<NSArray *> *entries = SGSafariURLBindingSnapshot(&generation);
    NSArray<SGSafariURLBinding *> *bridges = SGSafariURLRelatedBindings(entries, receiver, proxy);
    NSMutableArray<SGSafariURLBinding *> *matches = [NSMutableArray array];
    for (SGSafariURLBinding *binding in bridges)
        if (SGSafariURLBindingMatches(binding, receiver, proxy, identifier, token)) [matches addObject:binding];
    SGSafariURLBinding *unique = nil;
    NSUInteger count = 0;
    os_unfair_lock_lock(&SGSafariURLBindingLock);
    if (bridges.count)
        objc_setAssociatedObject(receiver, &SGSafariURLControllerBindingKey, bridges, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    *stable = generation == SGSafariURLBindingGeneration;
    *readGeneration = generation;
    if (*stable) {
        for (SGSafariURLBinding *binding in matches) {
            id serviceOperator = binding.serviceOperator;
            if (!binding.revoked && binding.peer.accepted && !binding.peer.rejected &&
                [SGSafariURLBindings objectForKey:serviceOperator] == binding) {
                unique = binding;
                count++;
            }
        }
    }
    os_unfair_lock_unlock(&SGSafariURLBindingLock);
    return count == 1 ? unique : nil;
}

static BOOL SGSafariURLReadHost(id receiver, id *proxy, NSString **identifier, audit_token_t *token,
                                SGSafariURLBinding **binding, uint64_t *generation) {
    if (object_getClass(receiver) != SGSafariURLControllerClass) return NO;
    id currentProxy = SGSafariURLGetProxy(receiver, SGSafariURLProxySelector);
    if (!currentProxy) return NO;
    NSString *identifierValue = SGSafariURLGetHostIdentifier(receiver, SGSafariURLHostIdentifierSelector);
    if (![identifierValue isKindOfClass:NSString.class] || !identifierValue.length) return NO;
    NSString *host = [identifierValue copy];
    pid_t pid = SGSafariURLGetHostPID(receiver, SGSafariURLHostPIDSelector);
    audit_token_t auditToken = SGSafariURLGetHostToken(receiver, SGSafariURLHostTokenSelector);
    // XNU 7195.101.1 checks the process ID and its generation in words 5 and 7.
    if (pid <= 0 || auditToken.val[5] != (unsigned int)pid) return NO;
    SGSafariURLBinding *currentBinding = nil;
    if (atomic_load_explicit(&SGSafariURLPeerReady, memory_order_acquire)) {
        BOOL stable;
        currentBinding = SGSafariURLFindBinding(receiver, currentProxy, host, auditToken, &stable, generation);
        if (!stable) return NO;
    } else {
        os_unfair_lock_lock(&SGSafariURLBindingLock);
        *generation = SGSafariURLBindingGeneration;
        os_unfair_lock_unlock(&SGSafariURLBindingLock);
    }
    if (!currentBinding && !SGSafariURLControllerHostReady) return NO;
    *proxy = currentProxy;
    *identifier = host;
    *token = auditToken;
    *binding = currentBinding;
    return YES;
}

static BOOL SGSafariURLFinishRead(id receiver, id proxy, NSString *identifier, audit_token_t token,
                                  SGSafariURLBinding *binding, uint64_t generation) {
    // Path and signing lookups can outlive a controller's current host.
    if (binding) {
        if (!SGSafariURLBindingMatches(binding, receiver, proxy, identifier, token)) return NO;
    } else {
        Class cls = SGSafariURLControllerClass;
        if (class_getMethodImplementation(cls, SGSafariURLHostIdentifierSelector) != (IMP)SGSafariURLGetHostIdentifier ||
            class_getMethodImplementation(cls, SGSafariURLHostPIDSelector) != (IMP)SGSafariURLGetHostPID ||
            class_getMethodImplementation(cls, SGSafariURLHostTokenSelector) != (IMP)SGSafariURLGetHostToken ||
            class_getMethodImplementation(cls, SGSafariURLProxySelector) != (IMP)SGSafariURLGetProxy ||
            ![identifier isEqualToString:SGSafariURLGetHostIdentifier(receiver, SGSafariURLHostIdentifierSelector)] ||
            SGSafariURLGetHostPID(receiver, SGSafariURLHostPIDSelector) != (pid_t)token.val[5]) return NO;
        audit_token_t currentToken = SGSafariURLGetHostToken(receiver, SGSafariURLHostTokenSelector);
        if (memcmp(&currentToken, &token, sizeof(token))) return NO;
    }
    if (SGSafariURLGetProxy(receiver, SGSafariURLProxySelector) != proxy) return NO;
    // Releasing the last native owner can reenter invalidation; do it after unlock.
    __attribute__((objc_precise_lifetime)) id serviceOperator = binding.serviceOperator;
    os_unfair_lock_lock(&SGSafariURLBindingLock);
    BOOL valid = generation == SGSafariURLBindingGeneration;
    if (binding) {
        valid = valid && serviceOperator && !binding.revoked && binding.peer.accepted && !binding.peer.rejected &&
            [SGSafariURLBindings objectForKey:serviceOperator] == binding;
    } else {
        valid = valid && !objc_getAssociatedObject(receiver, &SGSafariURLControllerBindingKey);
    }
    os_unfair_lock_unlock(&SGSafariURLBindingLock);
    return valid;
}

static NSString *SGSafariURLVerifiedProcessPath(NSString *identifier, audit_token_t token) {
    char path[4 * PATH_MAX] = {0};
    if (SGSafariURLProcessPath((pid_t)token.val[5], path, sizeof(path)) <= 0 || path[0] != '/') return nil;
    NSURL *executable = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil].URLByResolvingSymlinksInPath;
    NSURL *applicationURL = executable.URLByDeletingLastPathComponent;
    if (![applicationURL.pathExtension isEqualToString:@"app"]) return nil;
    // The signing lookup passes the complete audit token to the kernel, so a
    // reused PID cannot validate the executable path that we just looked up.
    SGSafariURLTaskRef task = SGSafariURLCreateTask(NULL, token);
    if (!task) return nil;
    NSString *signingIdentifier = CFBridgingRelease(SGSafariURLCopySigningIdentifier(task, NULL));
    CFRelease(task);
    if (![signingIdentifier isEqualToString:identifier]) return nil;

    // SafariViewService can identify a running User app even when its bundle
    // is unreadable from the service sandbox. Check its metadata when available.
    NSBundle *application = [NSBundle bundleWithURL:applicationURL];
    if (application && (!SGIsApplicationBundle(application) || ![application.bundleIdentifier isEqualToString:identifier] ||
        ![application.executableURL.URLByResolvingSymlinksInPath.path isEqualToString:executable.path])) return nil;
    return executable.path;
}

SGSafariURLIdentity *SGSafariURLCaptureIdentity(id receiver) {
    id proxy;
    NSString *identifier;
    audit_token_t token;
    SGSafariURLBinding *binding;
    uint64_t generation;
    if (!SGSafariURLReadHost(receiver, &proxy, &identifier, &token, &binding, &generation)) return nil;
    NSString *path = SGSafariURLVerifiedProcessPath(identifier, token);
    if (!path || !SGSafariURLFinishRead(receiver, proxy, identifier, token, binding, generation)) return nil;
    if (binding && !atomic_exchange_explicit(&SGSafariURLPeerObserved, true, memory_order_relaxed))
        SGRegisterModule(@"urlSafariViewService", @"partial", @[
            @"SafariServices external navigation with a verified host",
            @"Native UIKit peer identity observed",
        ]);
    return [[SGSafariURLIdentity alloc] initWithReceiver:receiver proxy:proxy token:token
                                   applicationIdentifier:identifier processPath:path binding:binding];
}

BOOL SGSafariURLIdentityIsCurrent(SGSafariURLIdentity *identity, id receiver) {
    id priorProxy = identity.proxy;
    if (!priorProxy || identity.receiver != receiver) return NO;

    id proxy;
    NSString *identifier;
    audit_token_t token;
    audit_token_t priorToken = identity.token;
    SGSafariURLBinding *binding;
    uint64_t generation;
    if (!SGSafariURLReadHost(receiver, &proxy, &identifier, &token, &binding, &generation) ||
        binding != identity.binding || priorProxy != proxy ||
        memcmp(&priorToken, &token, sizeof(token)) || ![identity.applicationIdentifier isEqualToString:identifier]) return NO;

    NSString *path = SGSafariURLVerifiedProcessPath(identifier, token);
    return [identity.processPath isEqualToString:path] &&
        SGSafariURLFinishRead(receiver, proxy, identifier, token, binding, generation);
}
