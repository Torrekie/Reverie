#import "SGRuntime.h"
#import "SGAppCaller.h"
#import "SGDocumentCameraSupport.h"
#import "SGFunctionRange.h"
#import <CoreGraphics/CoreGraphics.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <os/lock.h>
#include <stdatomic.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

typedef id (*SGDocumentInitializer)(id __attribute__((ns_consumed)), SEL) __attribute__((ns_returns_retained));
typedef id (*SGDocumentChildInitializer)(id __attribute__((ns_consumed)), SEL, id) __attribute__((ns_returns_retained));
typedef id (*SGDocumentUIKitInitializer)(id __attribute__((ns_consumed)), SEL, id, id) __attribute__((ns_returns_retained));
typedef id (*SGDocumentDefaultFactory)(Class, SEL) __attribute__((ns_returns_retained));
typedef id (*SGDocumentObjectGetter)(id, SEL);

@protocol SGDocumentCameraDelegate <NSObject>
- (void)documentCameraViewControllerDidCancel:(UIViewController *)controller;
@end

@protocol SGDocumentCameraAvailability <NSObject>
+ (BOOL)isSupported;
@end

static Class SGDocumentControllerClass;
static SEL SGDocumentChildInitializerSelector;
static _Atomic(IMP) SGDocumentInitPredecessor, SGDocumentFactoryInitPredecessor, SGDocumentDefaultFactoryPredecessor;
static SGDocumentChildInitializer SGDocumentInitWithChild;
static SGDocumentUIKitInitializer SGDocumentUIKitInit;
static SGFunctionRange SGDocumentInitializerRange;
static _Atomic(BOOL) SGDocumentFactoryReady;
static SGDocumentObjectGetter SGDocumentDelegate;
static _Atomic(IMP) SGDocumentAppearancePredecessor;
static BOOL SGDocumentAppearanceInstalled;
static void (*SGDocumentBaseViewDidLoad)(id, SEL);
static _Atomic(IMP) SGDocumentServiceAppearancePredecessor, SGDocumentServiceLoadPredecessor;
static _Atomic(IMP) SGDocumentExtensionLookupPredecessor;
static _Atomic(IMP) SGDocumentServiceResultPredecessor, SGDocumentServiceCancelPredecessor;
static _Atomic(IMP) SGDocumentLocalCollectionPredecessor, SGDocumentLocalImagePredecessor, SGDocumentLocalCancelPredecessor;
static _Atomic(BOOL) SGDocumentServiceStartupReady, SGDocumentServiceResultsReady;
static atomic_uint SGDocumentLocalResultsReady;
static BOOL SGDocumentLocalGroupReady;
static Class SGDocumentServiceStartupClass, SGDocumentExtensionClass;
static BOOL SGDocumentExtensionLookupAttempted;
static IMP SGDocumentExtensionLookupImplementation;
static IMP SGDocumentExtensionLookupInstalled;
static SGDocumentObjectGetter SGDocumentStartupChild, SGDocumentStartupSession;
static SGFunctionRange SGDocumentServiceLoadRange;
static Class SGDocumentContainerClass;
static IMP SGDocumentContainerImplementation, SGDocumentSetChildImplementation;
static _Atomic(IMP) SGDocumentContainerPredecessor, SGDocumentSetChildPredecessor;
static BOOL SGDocumentContainerHooksAttempted, SGDocumentContainerHooksInstalled;
static Class SGDocumentServiceHostClass, SGDocumentRemoteClass, SGDocumentServiceSessionClass;
static SGDocumentObjectGetter SGDocumentHostRemote, SGDocumentHostSession, SGDocumentRemoteHost;
static void (*SGDocumentRemoteDismissed)(id, SEL);
static Class SGDocumentDeliveryContainerClass;
static SGDocumentObjectGetter SGDocumentDeliveryChild, SGDocumentDeliveryContainerRemote;
static Class SGDocumentLocalHostClass, SGDocumentLocalCameraClass;
static SGDocumentObjectGetter SGDocumentLocalCamera, SGDocumentCameraDelegate;
static SGFunctionRange SGDocumentSaveActionRange, SGDocumentFinishImageRange;
static os_unfair_lock SGDocumentTerminalLock = OS_UNFAIR_LOCK_INIT;
static char SGDocumentCancelPendingKey, SGDocumentTerminalKey;
static _Atomic(IMP) SGDocumentPagePredecessor, SGDocumentSavePredecessor;
static UIImage *SGDocumentBlackPage;

typedef NS_ENUM(NSUInteger, SGDocumentTerminal) {
    SGDocumentTerminalNone,
    SGDocumentTerminalNative,
    SGDocumentTerminalProtected,
};

typedef NS_ENUM(NSUInteger, SGDocumentLocalHookIndex) {
    SGDocumentCollectionHook,
    SGDocumentImageHook,
    SGDocumentCancelHook,
    SGDocumentLocalHookCount,
};

typedef struct {
    __weak id receiver;
    BOOL protectedAtEntry;
} SGDocumentFactoryRequest;

static _Thread_local const SGDocumentFactoryRequest *SGDocumentActiveFactory;

typedef struct {
    __unsafe_unretained id containerHost;
    BOOL protectedAtEntry;
    BOOL withheld;
    BOOL pendingEmptyChild;
} SGDocumentServiceLoad;

static _Thread_local SGDocumentServiceLoad *SGDocumentActiveServiceLoad;

static BOOL SGDocumentMethodMatches(Class cls, SEL selector, const char *encoding, const struct mach_header_64 *image) {
    return SGDocumentMethodCapability(cls, selector, encoding, image, class_getInstanceMethod, NULL) == SGCapabilityPresent;
}

static BOOL SGDocumentInstallPublishedHook(Class cls, SEL selector, Method method, IMP replacement,
                                           _Atomic(IMP) *slot, BOOL classMethod) {
    if (!method) return NO;
    IMP current = method_getImplementation(method);
    if (!current || current == replacement) return NO;
    // The backend can publish the replacement before returning its predecessor.
    atomic_store_explicit(slot, current, memory_order_release);
    IMP predecessor = NULL;
    BOOL installed = classMethod ? SGInstallClassHook(cls, selector, replacement, &predecessor)
                                 : SGInstallInstanceHook(cls, selector, replacement, &predecessor);
    if (!installed) return NO;
    atomic_store_explicit(slot, predecessor, memory_order_release);
    return YES;
}

static BOOL SGDocumentFromRange(const void *caller, const SGFunctionRange *source) {
#if __has_feature(ptrauth_calls)
    caller = ptrauth_strip(caller, ptrauth_key_return_address);
#endif
    uintptr_t address = (uintptr_t)caller;
    return source->begin && address > source->begin && address < source->end;
}

static id SGDocumentInit(id self __attribute__((ns_consumed)), SEL selector) __attribute__((ns_returns_retained));
static id SGDocumentInit(id self __attribute__((ns_consumed)), SEL selector) {
    SGDocumentInitializer original =
        (SGDocumentInitializer)atomic_load_explicit(&SGDocumentInitPredecessor, memory_order_acquire);
    if (SGCurrentMode(@"camera") == SGModeNative) return original(self, selector);
    Class<SGDocumentCameraAvailability> cameraClass = (Class<SGDocumentCameraAvailability>)[self class];
    if (![cameraClass isSupported])
        @throw [NSException exceptionWithName:NSGenericException reason:@"Document camera is not available" userInfo:nil];

    // Both qualified initializers prepare an empty scanner without opening the camera.
    id receiver = object_getClass(self) == SGDocumentControllerClass ? self : [SGDocumentControllerClass alloc];
    id controller;
    if (SGDocumentUIKitInit)
        controller = SGDocumentUIKitInit(receiver, @selector(initWithNibName:bundle:), nil, nil);
    else
        controller = SGDocumentInitWithChild(receiver, SGDocumentChildInitializerSelector, nil);
    if (controller) objc_setAssociatedObject(controller, &SGDocumentCancelPendingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return controller;
}

static id SGDocumentInitThroughFactory(id self __attribute__((ns_consumed)), SEL selector) __attribute__((ns_returns_retained));
static id SGDocumentInitThroughFactory(id self __attribute__((ns_consumed)), SEL selector) {
    SGDocumentInitializer original =
        (SGDocumentInitializer)atomic_load_explicit(&SGDocumentFactoryInitPredecessor, memory_order_acquire);
    const SGDocumentFactoryRequest *previous = SGDocumentActiveFactory;
    __attribute__((objc_precise_lifetime)) id retainedReceiver = nil;
    SGDocumentFactoryRequest request = {0};
    SGDocumentActiveFactory = NULL;
    @try {
        if (atomic_load_explicit(&SGDocumentFactoryReady, memory_order_acquire)) {
            request.protectedAtEntry = SGCurrentMode(@"camera") != SGModeNative;
            if (request.protectedAtEntry) retainedReceiver = self;
            // The native initializer controls the receiver's lifetime while
            // protection is off. Only an exact root can be reused.
            if (object_getClass(self) == SGDocumentControllerClass) request.receiver = self;
            SGDocumentActiveFactory = &request;
        }
        // The original initializer owns the support check and exception.
        return original(self, selector);
    } @finally {
        SGDocumentActiveFactory = previous;
        retainedReceiver = nil;
        self = nil;
    }
}

static id SGDocumentNewDefault(Class cls, SEL selector) __attribute__((ns_returns_retained));
static id SGDocumentNewDefault(Class cls, SEL selector) {
    SGDocumentDefaultFactory original =
        (SGDocumentDefaultFactory)atomic_load_explicit(&SGDocumentDefaultFactoryPredecessor, memory_order_acquire);
    const SGDocumentFactoryRequest *request = SGDocumentActiveFactory;
    if (!request || cls != SGDocumentControllerClass ||
        !SGDocumentFromRange(__builtin_return_address(0), &SGDocumentInitializerRange) ||
        (!request->protectedAtEntry && SGCurrentMode(@"camera") == SGModeNative))
        return original(cls, selector);

    // The native init releases its incoming reference after this factory.
    // The consumed UIKit initializer and new-family return supply a separate
    // owned result, including when the receiver is also the result.
    id receiver = request->receiver;
    if (object_getClass(receiver) != cls) receiver = [cls alloc];
    id controller = SGDocumentUIKitInit(receiver, @selector(initWithNibName:bundle:), nil, nil);
    if (controller) objc_setAssociatedObject(controller, &SGDocumentCancelPendingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return controller;
}

static SGDocumentTerminal SGDocumentTerminalForController(UIViewController *controller) {
    return [objc_getAssociatedObject(controller, &SGDocumentTerminalKey) unsignedIntegerValue];
}

static SGDocumentTerminal SGDocumentBeginTerminal(UIViewController *controller, SGDocumentTerminal terminal) {
    os_unfair_lock_lock(&SGDocumentTerminalLock);
    SGDocumentTerminal previous = SGDocumentTerminalForController(controller);
    if (previous == SGDocumentTerminalNone)
        objc_setAssociatedObject(controller, &SGDocumentTerminalKey, @(terminal), OBJC_ASSOCIATION_RETAIN);
    os_unfair_lock_unlock(&SGDocumentTerminalLock);
    return previous;
}

static id SGDocumentServiceRemote(UIViewController *controller) {
    SEL selector = sel_registerName("remoteViewController");
    id remote = SGDocumentHostRemote(controller, selector);
    if (!remote && SGDocumentDeliveryContainerRemote) {
        // The host's protocol cast can fail while its UIKit child still owns the remote.
        id child = SGDocumentDeliveryChild(controller, sel_registerName("childViewController"));
        if (object_getClass(child) != SGDocumentDeliveryContainerClass) return nil;
        remote = SGDocumentDeliveryContainerRemote(child, selector);
    }
    if (object_getClass(remote) != SGDocumentRemoteClass ||
        SGDocumentRemoteHost(remote, sel_registerName("publicViewController")) != controller) return nil;
    return remote;
}

static void SGDocumentDismissWithoutDelegate(UIViewController *controller) {
    SEL sessionSelector = sel_registerName("viewServiceSession");
    id session = nil;
    id remote = nil;
    if (atomic_load_explicit(&SGDocumentServiceResultsReady, memory_order_acquire) && SGDocumentRemoteDismissed &&
        NSThread.isMainThread && object_getClass(controller) == SGDocumentServiceHostClass) {
        session = SGDocumentHostSession(controller, sessionSelector);
        if (object_getClass(session) == SGDocumentServiceSessionClass) remote = SGDocumentServiceRemote(controller);
    }

    [controller dismissViewControllerAnimated:YES completion:nil];

    // The native host closes UIKit first, then asks the remote to notify the service and clear its host link.
    if (remote && SGDocumentHostSession(controller, sessionSelector) == session && SGDocumentServiceRemote(controller) == remote)
        SGDocumentRemoteDismissed(remote, sel_registerName("viewControllerWasDismissed"));
}

static void SGDocumentDeliverCancellation(UIViewController *controller) {
    id<SGDocumentCameraDelegate> delegate = SGDocumentDelegate(controller, @selector(delegate));
    if ([delegate respondsToSelector:@selector(documentCameraViewControllerDidCancel:)]) {
        [delegate documentCameraViewControllerDidCancel:controller];
    } else if (controller.presentingViewController) {
        SGDocumentDismissWithoutDelegate(controller);
    }
}

static void SGDocumentCancel(UIViewController *controller) {
    // Claim the terminal before a reentrant delegate or another native reply.
    if (SGDocumentBeginTerminal(controller, SGDocumentTerminalProtected) != SGDocumentTerminalNone) return;
    if (NSThread.isMainThread) {
        SGDocumentDeliverCancellation(controller);
    } else {
        // A caller can invoke a verified host callback outside UIKit's queue.
        dispatch_async(dispatch_get_main_queue(), ^{ SGDocumentDeliverCancellation(controller); });
    }
}

static void SGDocumentSchedulePendingCancellation(UIViewController *controller) {
    if (!objc_getAssociatedObject(controller, &SGDocumentCancelPendingKey)) return;
    __weak UIViewController *weakController = controller;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *visible = weakController;
        if (!visible.viewIfLoaded.window || !objc_getAssociatedObject(visible, &SGDocumentCancelPendingKey)) return;
        if (visible.isBeingDismissed) {
            // A cancelled dismissal may leave the scanner on screen without another appearance callback.
            [visible.transitionCoordinator animateAlongsideTransition:nil
                completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
                    if (context.cancelled) SGDocumentSchedulePendingCancellation(weakController);
                }];
            return;
        }
        objc_setAssociatedObject(visible, &SGDocumentCancelPendingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        SGDocumentCancel(visible);
    });
}

static void SGDocumentViewDidAppear(UIViewController *controller, SEL selector, BOOL animated) {
    void (*original)(id, SEL, BOOL) =
        (void (*)(id, SEL, BOOL))atomic_load_explicit(&SGDocumentAppearancePredecessor, memory_order_acquire);
    original(controller, selector, animated);
    SGDocumentSchedulePendingCancellation(controller);
}

static void SGDocumentServiceViewDidAppear(UIViewController *controller, SEL selector, BOOL animated) {
    void (*original)(id, SEL, BOOL) =
        (void (*)(id, SEL, BOOL))atomic_load_explicit(&SGDocumentServiceAppearancePredecessor, memory_order_acquire);
    original(controller, selector, animated);
    SGDocumentSchedulePendingCancellation(controller);
}

static id SGDocumentExtensionLookup(Class cls, SEL selector, NSString *identifier, NSError *__autoreleasing *error) {
    id (*original)(Class, SEL, NSString *, NSError *__autoreleasing *) =
        (void *)atomic_load_explicit(&SGDocumentExtensionLookupPredecessor, memory_order_acquire);
    SGDocumentServiceLoad *load = SGDocumentActiveServiceLoad;
    if (load && cls == SGDocumentExtensionClass && error &&
        SGDocumentFromRange(__builtin_return_address(0), &SGDocumentServiceLoadRange) &&
        [identifier isEqualToString:@"com.apple.DocumentCamera.ViewService"]) {
        if (!load->protectedAtEntry && SGCurrentMode(@"camera") == SGModeNative) {
            id extension = original(cls, selector, identifier, error);
            if (!extension || SGCurrentMode(@"camera") == SGModeNative) return extension;
        }
        // The native caller starts with a nil error slot and releases it on failure.
        load->withheld = YES;
        return nil;
    }
    return original(cls, selector, identifier, error);
}

static BOOL SGDocumentInstallExtensionLookup(void) {
    // Only an eligible main-thread load reaches this point.
    SEL selector = sel_registerName("extensionWithIdentifier:error:");
    Method lookup = class_getClassMethod(SGDocumentExtensionClass, selector);
    if (!SGDocumentExtensionLookupAttempted) {
        SGDocumentExtensionLookupAttempted = YES;
        if (lookup && method_getImplementation(lookup) == SGDocumentExtensionLookupImplementation &&
            SGDocumentInstallPublishedHook(SGDocumentExtensionClass, selector, lookup, (IMP)SGDocumentExtensionLookup,
                &SGDocumentExtensionLookupPredecessor, YES)) {
            // A class hook can publish a new method entry on the metaclass.
            lookup = class_getClassMethod(SGDocumentExtensionClass, selector);
            SGDocumentExtensionLookupInstalled = method_getImplementation(lookup);
        }
    }
    // A saved original does not prove that new lookups still enter our hook.
    return lookup && SGDocumentExtensionLookupInstalled &&
        method_getImplementation(lookup) == SGDocumentExtensionLookupInstalled;
}

static BOOL SGDocumentServiceHasNoChild(id controller) {
    return !SGDocumentStartupChild(controller, sel_registerName("childViewController")) &&
        !SGDocumentStartupSession(controller, sel_registerName("viewServiceSession"));
}

static id SGDocumentContainer(Class cls, SEL selector, id extension, id completion);
static void SGDocumentSetChild(id controller, SEL selector, id child);
static const void *SGDocumentCodeAddress(IMP imp);

static BOOL SGDocumentContainerHooksCurrent(void) {
    Method factory = class_getClassMethod(SGDocumentContainerClass, sel_registerName("instantiateWithExtension:completion:"));
    Method setter = class_getInstanceMethod(SGDocumentServiceStartupClass, sel_registerName("setChildViewController:"));
    return SGDocumentContainerHooksInstalled && factory && setter &&
        method_getImplementation(factory) == (IMP)SGDocumentContainer &&
        method_getImplementation(setter) == (IMP)SGDocumentSetChild;
}

static BOOL SGDocumentMatchesServiceExtension(id extension) {
    Class cls = object_getClass(extension);
    Class ancestor = cls;
    while (ancestor && ancestor != SGDocumentExtensionClass) ancestor = class_getSuperclass(ancestor);
    if (!ancestor) return NO;

    SEL selector = sel_registerName("identifier");
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || strcmp(method_getTypeEncoding(method), "@16@0:8")) return NO;
    IMP implementation = method_getImplementation(method);
    Dl_info owner = {0};
    if (!dladdr(SGDocumentCodeAddress(implementation), &owner) || !owner.dli_fname ||
        (strcmp(owner.dli_fname, "/System/Library/PrivateFrameworks/ExtensionKit.framework/ExtensionKit") &&
         strcmp(owner.dli_fname, "/System/Library/PrivateFrameworks/ExtensionFoundation.framework/ExtensionFoundation"))) return NO;
    id identifier = ((SGDocumentObjectGetter)implementation)(extension, selector);
    return [identifier isKindOfClass:NSString.class] && [identifier isEqualToString:@"com.apple.DocumentCamera.ViewService"];
}

static id SGDocumentContainer(Class cls, SEL selector, id extension, id completion) {
    SGDocumentServiceLoad *load = SGDocumentActiveServiceLoad;
    if (load && load->containerHost && !load->pendingEmptyChild && !load->withheld &&
        cls == SGDocumentContainerClass && completion &&
        SGDocumentFromRange(__builtin_return_address(0), &SGDocumentServiceLoadRange)) {
        const char *encoding = SGAppBlockTypeEncoding(completion);
        if (encoding && !strcmp(encoding, "v32@?0@\"<NSCopying>\"8@\"DCDocumentCameraRemoteViewController\"16@\"NSError\"24") &&
            SGDocumentMatchesServiceExtension(extension) && SGDocumentServiceHasNoChild(load->containerHost) &&
            SGDocumentContainerHooksCurrent() &&
            (load->protectedAtEntry || SGCurrentMode(@"camera") != SGModeNative)) {
            // Native load still sends setChildViewController: with the empty factory result.
            load->pendingEmptyChild = YES;
            return nil;
        }
    }
    IMP predecessor = atomic_load_explicit(&SGDocumentContainerPredecessor, memory_order_acquire);
    return ((id (*)(Class, SEL, id, id))predecessor)(cls, selector, extension, completion);
}

static void SGDocumentSetChild(id controller, SEL selector, id child) {
    SGDocumentServiceLoad *load = SGDocumentActiveServiceLoad;
    if (load && load->pendingEmptyChild && controller == load->containerHost && !child &&
        SGDocumentFromRange(__builtin_return_address(0), &SGDocumentServiceLoadRange)) {
        load->pendingEmptyChild = NO;
        load->withheld = YES;
        return;
    }
    IMP predecessor = atomic_load_explicit(&SGDocumentSetChildPredecessor, memory_order_acquire);
    ((void (*)(id, SEL, id))predecessor)(controller, selector, child);
}

static BOOL SGDocumentInstallContainerHooks(void) {
    if (!SGDocumentContainerClass) return NO;
    if (!SGDocumentContainerHooksAttempted) {
        SGDocumentContainerHooksAttempted = YES;
        SEL factory = sel_registerName("instantiateWithExtension:completion:");
        SEL setter = sel_registerName("setChildViewController:");
        Method factoryMethod = class_getClassMethod(SGDocumentContainerClass, factory);
        Method setterMethod = class_getInstanceMethod(SGDocumentServiceStartupClass, setter);
        if (!factoryMethod || !setterMethod ||
            method_getImplementation(factoryMethod) != SGDocumentContainerImplementation ||
            method_getImplementation(setterMethod) != SGDocumentSetChildImplementation) return NO;

        // These methods also serve unrelated callers while the hooks are being installed.
        atomic_store_explicit(&SGDocumentSetChildPredecessor, SGDocumentSetChildImplementation, memory_order_release);
        IMP setterOriginal = NULL;
        if (!SGInstallInstanceHook(SGDocumentServiceStartupClass, setter, (IMP)SGDocumentSetChild, &setterOriginal)) return NO;
        atomic_store_explicit(&SGDocumentSetChildPredecessor, setterOriginal, memory_order_release);

        atomic_store_explicit(&SGDocumentContainerPredecessor, SGDocumentContainerImplementation, memory_order_release);
        IMP factoryOriginal = NULL;
        if (!SGInstallClassHook(SGDocumentContainerClass, factory, (IMP)SGDocumentContainer, &factoryOriginal)) return NO;
        atomic_store_explicit(&SGDocumentContainerPredecessor, factoryOriginal, memory_order_release);
        SGDocumentContainerHooksInstalled = YES;
    }
    return SGDocumentContainerHooksCurrent();
}

static void SGDocumentServiceViewDidLoad(id controller, SEL selector) {
    void (*original)(id, SEL) =
        (void (*)(id, SEL))atomic_load_explicit(&SGDocumentServiceLoadPredecessor, memory_order_acquire);
    SGDocumentServiceLoad load = {.protectedAtEntry = SGCurrentMode(@"camera") != SGModeNative};
    SGDocumentServiceLoad *previous = SGDocumentActiveServiceLoad;
    SGDocumentActiveServiceLoad = NULL;
    @try {
        if (!atomic_load_explicit(&SGDocumentServiceStartupReady, memory_order_acquire) ||
            !NSThread.isMainThread || object_getClass(controller) != SGDocumentServiceStartupClass ||
            !SGDocumentServiceHasNoChild(controller)) {
            original(controller, selector);
            return;
        }
        BOOL lookupReady = SGDocumentExtensionLookupImplementation && SGDocumentInstallExtensionLookup();
        if (!lookupReady && SGDocumentBaseViewDidLoad && (load.protectedAtEntry || SGCurrentMode(@"camera") != SGModeNative)) {
            // The empty lookup path has no other service effects to reproduce.
            SGDocumentBaseViewDidLoad(controller, selector);
            objc_setAssociatedObject(controller, &SGDocumentCancelPendingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }

        // Protection can change after the lookup returns a valid extension.
        if (SGDocumentInstallContainerHooks()) load.containerHost = controller;
        if (!lookupReady && !load.containerHost) {
            original(controller, selector);
            return;
        }
        SGDocumentActiveServiceLoad = &load;
        original(controller, selector);
        SGDocumentActiveServiceLoad = NULL;
        if (load.withheld && SGDocumentServiceHasNoChild(controller))
            objc_setAssociatedObject(controller, &SGDocumentCancelPendingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @finally {
        SGDocumentActiveServiceLoad = previous;
    }
}

static BOOL SGDocumentForwardNativeTerminal(UIViewController *controller) {
    return SGDocumentBeginTerminal(controller, SGDocumentTerminalNative) != SGDocumentTerminalProtected;
}

static BOOL SGDocumentForwardResult(UIViewController *controller, BOOL eligible) {
    if (!eligible) return SGDocumentForwardNativeTerminal(controller);
    if (SGCurrentMode(@"camera") == SGModeNative && !objc_getAssociatedObject(controller, &SGDocumentCancelPendingKey))
        return SGDocumentForwardNativeTerminal(controller);
    // Stop before native scan construction, which can copy cached pages to disk.
    SGDocumentCancel(controller);
    return NO;
}

static void SGDocumentServiceResult(UIViewController *controller, SEL selector, id collection) {
    // Startup can already have issued cancellation even without the sender hook.
    if (SGDocumentTerminalForController(controller) == SGDocumentTerminalProtected) return;
    BOOL ready = atomic_load_explicit(&SGDocumentServiceResultsReady, memory_order_acquire);
    if (!SGDocumentForwardResult(controller, ready)) return;
    IMP predecessor = atomic_load_explicit(&SGDocumentServiceResultPredecessor, memory_order_acquire);
    ((void (*)(id, SEL, id))predecessor)(controller, selector, collection);
}

static void SGDocumentServiceCancel(UIViewController *controller, SEL selector, id remote) {
    if (!SGDocumentForwardNativeTerminal(controller)) return;
    IMP predecessor = atomic_load_explicit(&SGDocumentServiceCancelPredecessor, memory_order_acquire);
    ((void (*)(id, SEL, id))predecessor)(controller, selector, remote);
}

static BOOL SGDocumentForwardLocalResult(UIViewController *controller, id camera, const void *caller,
                                        SGDocumentLocalHookIndex index, const SGFunctionRange *source) {
    unsigned ready = atomic_load_explicit(&SGDocumentLocalResultsReady, memory_order_acquire);
    if (!ready) return YES;
    // The cancellation delegate can detach the camera and synchronously reenter.
    if (SGDocumentTerminalForController(controller) == SGDocumentTerminalProtected) return NO;
    if (!(ready & (1u << index))) return YES;
    if (SGDocumentLocalGroupReady) return SGDocumentForwardResult(controller, YES);
    BOOL confirmed = SGDocumentFromRange(caller, source) &&
        NSThread.isMainThread && object_getClass(controller) == SGDocumentLocalHostClass &&
        object_getClass(camera) == SGDocumentLocalCameraClass &&
        SGDocumentLocalCamera(controller, sel_registerName("viewController")) == camera &&
        SGDocumentCameraDelegate(camera, @selector(delegate)) == controller;
    return SGDocumentForwardResult(controller, confirmed);
}

static void SGDocumentLocalCollection(UIViewController *controller, SEL selector, id camera, id collection, id cache, BOOL warn) {
    if (SGDocumentForwardLocalResult(controller, camera, __builtin_return_address(0),
        SGDocumentCollectionHook, &SGDocumentSaveActionRange)) {
        IMP predecessor = atomic_load_explicit(&SGDocumentLocalCollectionPredecessor, memory_order_acquire);
        ((void (*)(id, SEL, id, id, id, BOOL))predecessor)(controller, selector, camera, collection, cache, warn);
    }
}

static void SGDocumentLocalImage(UIViewController *controller, SEL selector, id camera, id image) {
    if (SGDocumentForwardLocalResult(controller, camera, __builtin_return_address(0),
        SGDocumentImageHook, &SGDocumentFinishImageRange)) {
        IMP predecessor = atomic_load_explicit(&SGDocumentLocalImagePredecessor, memory_order_acquire);
        ((void (*)(id, SEL, id, id))predecessor)(controller, selector, camera, image);
    }
}

static void SGDocumentLocalCancel(UIViewController *controller, SEL selector, id camera) {
    if (!atomic_load_explicit(&SGDocumentLocalResultsReady, memory_order_acquire) || SGDocumentForwardNativeTerminal(controller)) {
        IMP predecessor = atomic_load_explicit(&SGDocumentLocalCancelPredecessor, memory_order_acquire);
        ((void (*)(id, SEL, id))predecessor)(controller, selector, camera);
    }
}

typedef struct {
    const char *name;
    const char *encoding;
    IMP replacement;
    _Atomic(IMP) *predecessor;
    const char *protocolEncoding;
    BOOL protocolRequired;
} SGDocumentHook;

static BOOL SGDocumentInstallResultHook(Class cls, const SGDocumentHook *hook) {
    SEL selector = sel_registerName(hook->name);
    return SGDocumentInstallPublishedHook(cls, selector, class_getInstanceMethod(cls, selector),
        hook->replacement, hook->predecessor, NO);
}

static BOOL SGDocumentResultHooksMatch(Class cls, const struct mach_header_64 *image,
    const SGDocumentHook *hooks, NSUInteger count) {
    if (class_getSuperclass(cls) != SGDocumentControllerClass) return NO;
    for (NSUInteger i = 0; i < count; i++)
        if (!SGDocumentMethodMatches(cls, sel_registerName(hooks[i].name), hooks[i].encoding, image)) return NO;
    return YES;
}

static BOOL SGDocumentInstallResultHooks(Class cls, const struct mach_header_64 *image,
    const SGDocumentHook *hooks, NSUInteger count) {
    if (!SGDocumentResultHooksMatch(cls, image, hooks, count)) return NO;
    for (NSUInteger i = 0; i < count; i++)
        if (!SGDocumentInstallResultHook(cls, &hooks[i])) return NO;
    return YES;
}

static const void *SGDocumentCodeAddress(IMP imp) {
    const void *address = (const void *)imp;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    return address;
}

static BOOL SGDocumentProtocolMatches(Class cls, const char *name, const SGDocumentHook *hooks, NSUInteger count) {
    typedef const char *(*ExtendedTypes)(Protocol *, SEL, BOOL, BOOL);
    ExtendedTypes extendedTypes = (ExtendedTypes)dlsym(RTLD_DEFAULT, "_protocol_getMethodTypeEncoding");
    Dl_info runtime = {0};
    if (!extendedTypes || !dladdr(SGDocumentCodeAddress((IMP)extendedTypes), &runtime) || !runtime.dli_fname ||
        strcmp(runtime.dli_fname, "/usr/lib/libobjc.A.dylib")) return NO;
    Protocol *protocol = objc_getProtocol(name);
    if (!protocol || !class_conformsToProtocol(cls, protocol)) return NO;
    for (NSUInteger i = 0; i < count; i++) {
        SEL selector = sel_registerName(hooks[i].name);
        struct objc_method_description basic = protocol_getMethodDescription(protocol, selector, hooks[i].protocolRequired, YES);
        if (basic.name != selector || !basic.types || strcmp(basic.types, hooks[i].encoding)) return NO;
        const char *full = extendedTypes(protocol, selector, hooks[i].protocolRequired, YES);
        if (!full || strcmp(full, hooks[i].protocolEncoding)) return NO;
    }
    return YES;
}

static const char SGDocumentUIKitPath[] = "/System/Library/PrivateFrameworks/UIKitCore.framework/UIKitCore";

static BOOL SGDocumentOwnIvarMatches(Class cls, const char *name, const char *encoding) {
    Ivar ivar = class_getInstanceVariable(cls, name);
    return ivar && ivar != class_getInstanceVariable(class_getSuperclass(cls), name) &&
        !strcmp(ivar_getTypeEncoding(ivar), encoding);
}

static BOOL SGDocumentResultHostMatches(Class host, Class child, const char *ivar, const char *type) {
    const char *provider = class_getImageName(SGDocumentControllerClass);
    return SGDocumentClassFromProvider(host, provider) && SGDocumentClassFromProvider(child, provider) &&
        class_getSuperclass(SGDocumentControllerClass) == UIViewController.class &&
        class_getSuperclass(host) == SGDocumentControllerClass &&
        class_getInstanceMethod(host, @selector(delegate)) == class_getInstanceMethod(SGDocumentControllerClass, @selector(delegate)) &&
        SGDocumentOwnIvarMatches(host, ivar, type);
}

static unsigned SGDocumentPrepareLocalDelivery(Class host, Class camera, const struct mach_header_64 *image,
                                               const SGDocumentHook *hooks) {
    Method childGetter = NULL, delegateGetter = NULL;
    if (!SGDocumentOwnIvarMatches(camera, "_delegate", "@\"<ICDocCamViewControllerDelegate>\"") ||
        SGDocumentMethodCapability(host, sel_registerName("viewController"), "@16@0:8", image,
            class_getInstanceMethod, &childGetter) != SGCapabilityPresent ||
        SGDocumentMethodCapability(camera, @selector(delegate), "@16@0:8", image,
            class_getInstanceMethod, &delegateGetter) != SGCapabilityPresent) return 0;

    const char *protocol = "ICDocCamViewControllerDelegate";
    const SGDocumentHook *cancel = &hooks[SGDocumentCancelHook];
    if (!SGDocumentProtocolMatches(host, protocol, cancel, 1) ||
        !SGDocumentMethodMatches(host, sel_registerName(cancel->name), cancel->encoding, image)) return 0;

    const char *producers[SGDocumentCancelHook] = {
        [SGDocumentCollectionHook] = "saveAction:",
        [SGDocumentImageHook] = "didFinishWithImage:",
    };
    SGFunctionRange ranges[SGDocumentCancelHook] = {{0}};
    unsigned found = 0;
    for (NSUInteger i = 0; i < sizeof(producers) / sizeof(*producers); i++) {
        const SGDocumentHook *result = &hooks[i];
        Method producer = NULL;
        if (!SGDocumentProtocolMatches(host, protocol, result, 1) ||
            !SGDocumentMethodMatches(host, sel_registerName(result->name), result->encoding, image) ||
            SGDocumentMethodCapability(camera, sel_registerName(producers[i]), "v24@0:8@16", image,
                class_getInstanceMethod, &producer) != SGCapabilityPresent) continue;
        const void *start = SGDocumentCodeAddress(method_getImplementation(producer));
        SGFunctionRange resolved;
        if (SGResolveFunctionRanges(image, &start, &resolved, 1)) {
            ranges[i] = resolved;
            found |= 1u << i;
        }
    }
    SGFunctionRange collection = ranges[SGDocumentCollectionHook], imageRange = ranges[SGDocumentImageHook];
    if (!found || (collection.begin < imageRange.end && imageRange.begin < collection.end)) return 0;

    SGDocumentLocalHostClass = host;
    SGDocumentLocalCameraClass = camera;
    SGDocumentLocalCamera = (SGDocumentObjectGetter)method_getImplementation(childGetter);
    SGDocumentCameraDelegate = (SGDocumentObjectGetter)method_getImplementation(delegateGetter);
    SGDocumentSaveActionRange = collection;
    SGDocumentFinishImageRange = imageRange;
    return found;
}

static void SGDocumentPrepareServiceContainerDelivery(Class host, const struct mach_header_64 *image) {
    Class container = objc_lookUpClass("_UIResilientRemoteViewContainerViewController");
    if (!SGDocumentClassFromProvider(container, SGDocumentUIKitPath)) return;
    SEL childSelector = sel_registerName("childViewController");
    Method child = NULL;
    if (!SGDocumentOwnIvarMatches(SGDocumentControllerClass, "_childViewController", "@\"UIViewController\"") ||
        SGDocumentMethodCapability(SGDocumentControllerClass, childSelector, "@16@0:8", image,
            class_getInstanceMethod, &child) != SGCapabilityPresent ||
        class_getInstanceMethod(host, childSelector) != child) return;

    Method remote = class_getInstanceMethod(container, sel_registerName("remoteViewController"));
    if (!remote || strcmp(method_getTypeEncoding(remote), "@16@0:8")) return;
    IMP implementation = method_getImplementation(remote);
    Dl_info owner = {0};
    if (!dladdr(SGDocumentCodeAddress(implementation), &owner) || !owner.dli_fname ||
        strcmp(owner.dli_fname, SGDocumentUIKitPath)) return;

    SGDocumentDeliveryContainerClass = container;
    SGDocumentDeliveryChild = (SGDocumentObjectGetter)method_getImplementation(child);
    SGDocumentDeliveryContainerRemote = (SGDocumentObjectGetter)implementation;
}

static void SGDocumentPrepareServiceDismissal(Class host, Class session, const struct mach_header_64 *image,
                                              const SGDocumentHook *hooks, NSUInteger count) {
    Class remote = objc_lookUpClass("DCDocumentCameraRemoteViewController");
    if (!SGDocumentClassFromProvider(remote, class_getImageName(SGDocumentControllerClass)) ||
        class_getSuperclass(remote) != objc_lookUpClass("_UIRemoteViewController") ||
        !SGDocumentProtocolMatches(remote, "DCDocumentCameraRemoteViewController", hooks, count)) return;

    for (NSUInteger i = 0; i < count; i++)
        if (!SGDocumentMethodMatches(remote, sel_registerName(hooks[i].name), hooks[i].encoding, image)) return;

    Method hostRemote = NULL, hostSession = NULL, remoteHost = NULL;
    if (!SGDocumentOwnIvarMatches(remote, "_publicViewController", "@\"UIViewController<DCDocumentCameraPublicViewController>\"") ||
        SGDocumentMethodCapability(host, sel_registerName("remoteViewController"), "@16@0:8", image,
            class_getInstanceMethod, &hostRemote) != SGCapabilityPresent ||
        SGDocumentMethodCapability(host, sel_registerName("viewServiceSession"), "@16@0:8", image,
            class_getInstanceMethod, &hostSession) != SGCapabilityPresent ||
        SGDocumentMethodCapability(remote, sel_registerName("publicViewController"), "@16@0:8", image,
            class_getInstanceMethod, &remoteHost) != SGCapabilityPresent) return;

    Method dismissed = NULL;
    if (!SGDocumentMethodMatches(host, sel_registerName("dismiss"), "v16@0:8", image) ||
        SGDocumentMethodCapability(remote, sel_registerName("viewControllerWasDismissed"), "v16@0:8", image,
            class_getInstanceMethod, &dismissed) != SGCapabilityPresent) return;

    SGDocumentServiceHostClass = host;
    SGDocumentRemoteClass = remote;
    SGDocumentServiceSessionClass = session;
    SGDocumentHostRemote = (SGDocumentObjectGetter)method_getImplementation(hostRemote);
    SGDocumentHostSession = (SGDocumentObjectGetter)method_getImplementation(hostSession);
    SGDocumentRemoteHost = (SGDocumentObjectGetter)method_getImplementation(remoteHost);
    SGDocumentPrepareServiceContainerDelivery(host, image);
    SGDocumentRemoteDismissed = (void (*)(id, SEL))method_getImplementation(dismissed);
}

static UIImage *SGDocumentPage(id scan, SEL selector, NSUInteger index) {
    UIImage *(*original)(id, SEL, NSUInteger) =
        (void *)atomic_load_explicit(&SGDocumentPagePredecessor, memory_order_acquire);
    // Let the framework preserve its page-index validation and failure behavior.
    UIImage *page = original(scan, selector, index);
    if (!page) return nil;
    return SGCurrentMode(@"camera") == SGModeNative ? page : SGDocumentBlackPage;
}

static BOOL SGDocumentSave(id scan, SEL selector, NSURL *destination, NSError *__autoreleasing *error) {
    BOOL (*original)(id, SEL, NSURL *, NSError *__autoreleasing *) =
        (void *)atomic_load_explicit(&SGDocumentSavePredecessor, memory_order_acquire);
    // Preserve Reverie's existing compatibility failure reply: return NO while
    // leaving the destination and the caller's error output untouched.
    if (SGCurrentMode(@"camera") != SGModeNative) return NO;
    return original(scan, selector, destination, error);
}

static UIImage *SGDocumentMakeBlackPage(void) {
    static const uint8_t pixel[] = {0, 0, 0, 255};
    NSData *data = [NSData dataWithBytes:pixel length:sizeof(pixel)];
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
    CGColorSpaceRef color = CGColorSpaceCreateDeviceRGB();
    CGImageRef image = provider && color ? CGImageCreate(1, 1, 8, 32, sizeof(pixel), color,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big, provider, NULL, false, kCGRenderingIntentDefault) : NULL;
    UIImage *page = image ? [UIImage imageWithCGImage:image] : nil;
    if (image) CGImageRelease(image);
    if (color) CGColorSpaceRelease(color);
    if (provider) CGDataProviderRelease(provider);
    return page;
}

static void SGInstallDocumentPageHooks(void) {
    Class scan = NSClassFromString(@"VNDocumentCameraScan");
    SEL selector = sel_registerName("imageOfPageAtIndex:");
    BOOL pages = NO;
    if (SGDocumentCameraPageCapability(scan, class_getInstanceMethod, NULL) == SGCapabilityPresent) {
        SGDocumentBlackPage = SGDocumentMakeBlackPage();
        pages = SGDocumentBlackPage && SGDocumentInstallPublishedHook(scan, selector,
            class_getInstanceMethod(scan, selector), (IMP)SGDocumentPage, &SGDocumentPagePredecessor, NO);
    }
    SEL save = sel_registerName("saveToURL:error:");
    BOOL saves = SGDocumentCameraSaveCapability(scan, class_getInstanceMethod) == SGCapabilityPresent &&
        SGDocumentInstallPublishedHook(scan, save, class_getInstanceMethod(scan, save),
            (IMP)SGDocumentSave, &SGDocumentSavePredecessor, NO);
    NSMutableArray<NSString *> *entries = [NSMutableArray array];
    if (pages) [entries addObject:@"Document camera pages return a black image while camera protection is active"];
    if (saves) [entries addObject:@"Protected document camera scans cannot export their original image files"];
    SGRegisterModule(@"documentCameraPages", pages || saves ? @"partial" : @"unsupported", entries);
}

static BOOL SGPrepareDocumentExtensionLookup(const char *foundationPath) {
    Class extension = SGDocumentExtensionClass;
    SEL lookupSelector = sel_registerName("extensionWithIdentifier:error:");
    Method lookup = class_getClassMethod(extension, lookupSelector);
    if (!lookup || lookup == class_getClassMethod(class_getSuperclass(extension), lookupSelector) ||
        strcmp(method_getTypeEncoding(lookup), "@32@0:8@16^@24")) return NO;
    IMP lookupImplementation = method_getImplementation(lookup);
    Dl_info foundation = {0};
    // The declaration suffices to check a path which skips this call. Only
    // Foundation's own implementation may be used for a live lookup.
    if (dladdr(SGDocumentCodeAddress(lookupImplementation), &foundation) && foundation.dli_fname &&
        !strcmp(foundation.dli_fname, foundationPath))
        SGDocumentExtensionLookupImplementation = lookupImplementation;
    return YES;
}

static BOOL SGPrepareDocumentContainer(Class cls, Class service, const struct mach_header_64 *image,
                                       const char *uiKitPath) {
    SEL setter = sel_registerName("setChildViewController:");
    Method setChild = NULL;
    if (SGDocumentMethodCapability(cls, setter, "v24@0:8@16", image, class_getInstanceMethod,
            &setChild) != SGCapabilityPresent || class_getInstanceMethod(service, setter) != setChild) return NO;

    Class container = objc_lookUpClass("_UIResilientRemoteViewContainerViewController");
    if (!SGDocumentClassFromProvider(container, uiKitPath)) return NO;
    SEL factory = sel_registerName("instantiateWithExtension:completion:");
    Method create = class_getClassMethod(container, factory);
    if (!create || create == class_getClassMethod(class_getSuperclass(container), factory) ||
        strcmp(method_getTypeEncoding(create), "@32@0:8@16@?24")) return NO;
    IMP implementation = method_getImplementation(create);
    Dl_info owner = {0};
    if (!dladdr(SGDocumentCodeAddress(implementation), &owner) || !owner.dli_fname ||
        strcmp(owner.dli_fname, uiKitPath)) return NO;

    SGDocumentContainerClass = container;
    SGDocumentContainerImplementation = implementation;
    SGDocumentSetChildImplementation = method_getImplementation(setChild);
    return YES;
}

static BOOL SGInstallDocumentServiceStartup(Class cls, Class service, const struct mach_header_64 *image) {
    SEL load = @selector(viewDidLoad), appear = @selector(viewDidAppear:);
    Method baseLoad = class_getInstanceMethod(cls, load);
    Method serviceLoad = NULL;
    if (!SGDocumentClassFromProvider(service, class_getImageName(cls)) ||
        class_getSuperclass(cls) != UIViewController.class || class_getSuperclass(service) != cls ||
        !baseLoad || baseLoad != class_getInstanceMethod(UIViewController.class, load) ||
        strcmp(method_getTypeEncoding(baseLoad), "v16@0:8") ||
        SGDocumentMethodCapability(service, load, "v16@0:8", image,
            class_getInstanceMethod, &serviceLoad) != SGCapabilityPresent) return NO;

    Method child = NULL, session = NULL;
    SEL childSelector = sel_registerName("childViewController");
    if (!SGDocumentOwnIvarMatches(cls, "_childViewController", "@\"UIViewController\"") ||
        !SGDocumentOwnIvarMatches(service, "_viewServiceSession", "@\"DCDocumentCameraViewServiceSession\"") ||
        SGDocumentMethodCapability(cls, childSelector, "@16@0:8", image, class_getInstanceMethod, &child) != SGCapabilityPresent ||
        class_getInstanceMethod(service, childSelector) != child ||
        SGDocumentMethodCapability(service, sel_registerName("viewServiceSession"), "@16@0:8", image,
            class_getInstanceMethod, &session) != SGCapabilityPresent) return NO;

    Method appearance = class_getInstanceMethod(service, appear);
    if (!appearance || appearance != class_getInstanceMethod(cls, appear) ||
        strcmp(method_getTypeEncoding(appearance), "v20@0:8B16")) return NO;

    IMP baseImplementation = NULL;
    // An existing service uses this UIKit method even if the scanner's init hook failed.
    BOOL parentIsUIKit = SGDocumentUIKitLifecycleImage(baseLoad, class_getInstanceMethod, &baseImplementation) != NULL;
    BOOL emptyService = NO;
    const void *start = SGDocumentCodeAddress(method_getImplementation(serviceLoad));
    if (SGResolveFunctionRanges(image, &start, &SGDocumentServiceLoadRange, 1)) {
        const char *foundationPath = "/System/Library/Frameworks/Foundation.framework/Foundation";
        Class extension = objc_lookUpClass("NSExtension");
        if (SGDocumentClassFromProvider(extension, foundationPath)) {
            SGDocumentExtensionClass = extension;
            if (SGPrepareDocumentExtensionLookup(foundationPath) && parentIsUIKit)
                emptyService = SGDocumentEmptyServiceUsesUIKit(service, image, SGDocumentServiceLoadRange, extension);
            SGPrepareDocumentContainer(cls, service, image, SGDocumentUIKitPath);
        }
    }
    if (!SGDocumentExtensionLookupImplementation && !SGDocumentContainerClass && !emptyService) return NO;
    if (!SGDocumentAppearanceInstalled) {
        if (appearance != class_getInstanceMethod(UIViewController.class, appear) ||
            !SGDocumentUIKitLifecycleImage(appearance, class_getInstanceMethod, NULL) ||
            !SGDocumentInstallPublishedHook(service, appear, appearance, (IMP)SGDocumentServiceViewDidAppear,
                &SGDocumentServiceAppearancePredecessor, NO)) return NO;
    }

    SGDocumentServiceStartupClass = service;
    SGDocumentStartupChild = (SGDocumentObjectGetter)method_getImplementation(child);
    SGDocumentStartupSession = (SGDocumentObjectGetter)method_getImplementation(session);
    if (emptyService) SGDocumentBaseViewDidLoad = (void (*)(id, SEL))baseImplementation;
    if (!SGDocumentInstallPublishedHook(service, load, serviceLoad, (IMP)SGDocumentServiceViewDidLoad,
        &SGDocumentServiceLoadPredecessor, NO)) return NO;

    atomic_store_explicit(&SGDocumentServiceStartupReady, YES, memory_order_release);
    return YES;
}

static void SGInstallDocumentServiceHooks(Class cls, const struct mach_header_64 *image,
                                          NSMutableArray<NSString *> *entries) {
    Class service = NSClassFromString(@"VNDocumentCameraViewController_ViewService");
    BOOL startup = SGInstallDocumentServiceStartup(cls, service, image);
    if (startup) {
        if (SGDocumentBaseViewDidLoad)
            [entries addObject:@"The document camera view service is withheld if protection starts before its view is loaded"];
        else
            [entries addObject:@"Document camera service startup protection prepared"];
    }
    const SGDocumentHook hooks[] = {
        {"didFinishWithDocumentInfoCollection:", "v24@0:8@16", (IMP)SGDocumentServiceResult,
            &SGDocumentServiceResultPredecessor, "v24@0:8@\"ICDocCamDocumentInfoCollection\"16", YES},
        {"didCancel:", "v24@0:8@16", (IMP)SGDocumentServiceCancel, &SGDocumentServiceCancelPredecessor,
            "v24@0:8@\"ICDocCamViewController\"16", YES},
    };
    NSUInteger count = sizeof(hooks) / sizeof(*hooks);
    Class session = objc_lookUpClass("DCDocumentCameraViewServiceSession");
    BOOL complete = SGDocumentResultHostMatches(service, session, "_viewServiceSession", "@\"DCDocumentCameraViewServiceSession\"") &&
        SGDocumentProtocolMatches(service, "DCDocumentCameraPublicViewController", hooks, count);
    // Startup alone still needs the two host methods to suppress late replies.
    if (!startup && !complete) return;
    if (!SGDocumentInstallResultHooks(service, image, hooks, count) || !complete) return;
    SGDocumentPrepareServiceDismissal(service, session, image, hooks, count);
    atomic_store_explicit(&SGDocumentServiceResultsReady, YES, memory_order_release);
    [entries addObject:@"In-flight document camera view-service results use the current camera rule"];
}

static BOOL SGInstallDocumentConstruction(Class cls, const SGDocumentCameraCancellationMethods *methods) {
    SEL appear = @selector(viewDidAppear:);
    SGDocumentAppearanceInstalled = SGDocumentInstallPublishedHook(cls, appear, class_getInstanceMethod(cls, appear),
        (IMP)SGDocumentViewDidAppear, &SGDocumentAppearancePredecessor, NO);
    if (!SGDocumentAppearanceInstalled) return NO;
    SEL init = @selector(init);
    if (methods->uiKitInitializer)
        SGDocumentUIKitInit = (SGDocumentUIKitInitializer)method_getImplementation(methods->uiKitInitializer);
    if (methods->defaultFactory) {
        SGDocumentInitializerRange = methods->initializerRange;
        if (SGDocumentInstallPublishedHook(cls, method_getName(methods->defaultFactory), methods->defaultFactory,
                (IMP)SGDocumentNewDefault, &SGDocumentDefaultFactoryPredecessor, YES) &&
            SGDocumentInstallPublishedHook(cls, init, class_getInstanceMethod(cls, init),
                (IMP)SGDocumentInitThroughFactory, &SGDocumentFactoryInitPredecessor, NO)) {
            atomic_store_explicit(&SGDocumentFactoryReady, YES, memory_order_release);
            return YES;
        }
        // A factory hook without its initializer scope still passes through.
    } else if (methods->childInitializer) {
        Method child = methods->childInitializer;
        SGDocumentChildInitializerSelector = method_getName(child);
        SGDocumentInitWithChild = (SGDocumentChildInitializer)method_getImplementation(child);
    }
    return SGDocumentInstallPublishedHook(cls, init, class_getInstanceMethod(cls, init),
        (IMP)SGDocumentInit, &SGDocumentInitPredecessor, NO);
}

void SGInstallDocumentCameraHooks(void) {
    Class cls = NSClassFromString(@"VNDocumentCameraViewController");
    if (!cls) {
        dlopen("/System/Library/Frameworks/VisionKit.framework/VisionKit", RTLD_LOCAL | RTLD_LAZY);
        cls = NSClassFromString(@"VNDocumentCameraViewController");
    }
    SGInstallDocumentPageHooks();
    NSMutableArray<NSString *> *entries = [NSMutableArray array];
    SGDocumentControllerClass = cls;
    const struct mach_header_64 *image = NULL;
    SGDocumentCameraCancellationMethods methods;
    SGCapability capability = SGDocumentCameraCancellationCapability(cls, UIViewController.class, class_getInstanceMethod, &methods);

    if (capability == SGCapabilityPresent) {
        image = methods.image;
        SGDocumentDelegate = (SGDocumentObjectGetter)method_getImplementation(methods.delegate);
        if (SGInstallDocumentConstruction(cls, &methods))
            [entries addObject:atomic_load_explicit(&SGDocumentFactoryReady, memory_order_acquire) ?
                @"Prepared to cancel new document scans opened through the default system scanner." :
                @"New system document scans cancel without starting the camera while camera protection is active"];
    } else {
        Method delegate = SGDocumentCameraInFlightDelegate(cls, &image);
        if (delegate) SGDocumentDelegate = (SGDocumentObjectGetter)method_getImplementation(delegate);
    }
    if (image) {
        // In-flight results operate on existing controllers and do not need
        // the initializer or appearance hook used for new scanners.
        SGInstallDocumentServiceHooks(cls, image, entries);
    }

    const SGDocumentHook localHooks[SGDocumentLocalHookCount] = {
        [SGDocumentCollectionHook] = {"documentCameraController:didFinishWithDocInfoCollection:imageCache:warnUser:", "v44@0:8@16@24@32B40",
            (IMP)SGDocumentLocalCollection, &SGDocumentLocalCollectionPredecessor,
            "v44@0:8@\"ICDocCamViewController\"16@\"ICDocCamDocumentInfoCollection\"24@\"ICDocCamImageCache\"32B40", NO},
        [SGDocumentImageHook] = {"documentCameraController:didFinishWithImage:", "v32@0:8@16@24",
            (IMP)SGDocumentLocalImage, &SGDocumentLocalImagePredecessor,
            "v32@0:8@\"ICDocCamViewController\"16@\"NSData\"24", NO},
        [SGDocumentCancelHook] = {"documentCameraControllerDidCancel:", "v24@0:8@16",
            (IMP)SGDocumentLocalCancel, &SGDocumentLocalCancelPredecessor,
            "v24@0:8@\"ICDocCamViewController\"16", YES},
    };
    Class local = objc_lookUpClass("VNDocumentCameraViewController_InProcess");
    const unsigned allResults = (1u << SGDocumentCollectionHook) | (1u << SGDocumentImageHook);
    Class camera = objc_lookUpClass("ICDocCamViewController");
    BOOL host = image && SGDocumentResultHostMatches(local, camera, "_viewController", "@\"ICDocCamViewController\"") &&
        !class_getInstanceMethod(local, sel_registerName("documentCameraController:didFinishWithDocInfoCollection:imageCache:warnUser:closeViewController:"));
    BOOL complete = host && SGDocumentProtocolMatches(local, "ICDocCamViewControllerDelegate", localHooks, SGDocumentLocalHookCount) &&
        SGDocumentResultHooksMatch(local, image, localHooks, SGDocumentLocalHookCount);
    unsigned typed = host ? SGDocumentPrepareLocalDelivery(local, camera, image, localHooks) : 0;
    unsigned candidates = complete ? allResults : typed;
    unsigned installed = 0;
    if (candidates && SGDocumentInstallResultHook(local, &localHooks[SGDocumentCancelHook])) {
        for (NSUInteger i = 0; i < SGDocumentCancelHook; i++) {
            if ((candidates & (1u << i)) && SGDocumentInstallResultHook(local, &localHooks[i]))
                installed |= 1u << i;
        }
    }
    // Only the independently attributed results can be enabled on a partial installation.
    SGDocumentLocalGroupReady = complete && installed == allResults;
    if (!SGDocumentLocalGroupReady) installed &= typed;
    atomic_store_explicit(&SGDocumentLocalResultsReady, installed, memory_order_release);
    if (installed & (1u << SGDocumentCollectionHook))
        [entries addObject:@"In-flight document camera collections use the current camera rule"];
    if (installed & (1u << SGDocumentImageHook))
        [entries addObject:@"In-flight document camera images use the current camera rule"];
    if (entries.count) SGRegisterModule(@"documentCamera", @"partial", entries);
    else SGRegisterModule(@"documentCamera", @"unsupported", capability == SGCapabilityIncompatible ?
        @[@"The system document camera controller has a different implementation"] : @[]);
}
