#import "SGRuntime.h"
#import "SGAppCaller.h"
#import "SGFunctionRange.h"
#import "SGSystemCameraPickerResults.h"
#import "SGSystemCameraPickerSupport.h"
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

@interface SGSystemCameraAttempt : NSObject
@property(nonatomic, weak) UIViewController *cameraChild;
@property(nonatomic) BOOL suppressed;
@property(nonatomic) BOOL suspensionRequested;
@property(nonatomic) BOOL cancelled;
@end

@implementation SGSystemCameraAttempt
@end

typedef void (^SGPickerChildCompletion)(UIViewController *, BOOL);
typedef id (*SGPickerAllocator)(Class, SEL) __attribute__((ns_returns_retained));

typedef struct {
    __unsafe_unretained UIImagePickerController *picker;
    __strong SGSystemCameraAttempt *attempt;
    BOOL protectedAtEntry;
    BOOL typed;
} SGPickerConstruction;

static _Atomic(IMP) SGPickerSetupPredecessor, SGPickerCreateChildPredecessor;
static _Atomic(IMP) SGPickerCameraChildPredecessor, SGPickerPresentationPredecessor;
static _Atomic(IMP) SGPickerAppearPredecessor, SGPickerDisappearPredecessor;
static _Atomic(IMP) SGPickerCancelPredecessor, SGPickerResultPredecessor;
static SEL SGPickerCancelSelector;
static char SGPickerAppearedKey, SGPickerAttemptKey, SGPickerChildRequestKey;
static SGSystemCameraPickerConstruction SGPickerMethods;
static atomic_bool SGPickerReady, SGPickerChildTrackingReady;
static NSHashTable<UIImagePickerController *> *SGTrackedSystemPickers;
static SGPickerAllocator SGPickerAllocateOriginal;
static Class SGPickerCameraUIClass;
static atomic_bool SGPickerObservedAllocation;
static _Thread_local __unsafe_unretained UIImagePickerController *SGPickerActiveSetup;
static _Thread_local SGPickerConstruction *SGPickerActiveConstruction;

static void SGPickerCancelAfterAppearance(UIImagePickerController *picker, SGSystemCameraAttempt *attempt) {
    if (!attempt.suppressed || attempt.cancelled || !objc_getAssociatedObject(picker, &SGPickerAppearedKey)) return;
    __weak UIImagePickerController *weakPicker = picker;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIImagePickerController *visible = weakPicker;
        if (!visible.viewIfLoaded.window || visible.isBeingDismissed ||
            !objc_getAssociatedObject(visible, &SGPickerAppearedKey) || attempt.cancelled ||
            objc_getAssociatedObject(visible, &SGPickerAttemptKey) != attempt ||
            visible.sourceType != UIImagePickerControllerSourceTypeCamera) return;
        // UIKit invokes the App delegate synchronously. Claim this attempt before it can reenter.
        attempt.cancelled = YES;
        IMP cancel = [visible methodForSelector:SGPickerCancelSelector];
        ((void (*)(id, SEL))cancel)(visible, SGPickerCancelSelector);
    });
}

static void SGPickerSuppressAttempt(UIImagePickerController *picker, SGSystemCameraAttempt *attempt) {
    UIViewController *child = attempt.cameraChild;
    if (!attempt.suppressed) {
        attempt.suppressed = YES;
        if (child) SGCancelSystemCameraPickerResults(child);
    }
    // UIKit may have received the child before installing it on the picker.
    if (child && !attempt.suspensionRequested && picker.viewControllers.firstObject == child &&
        child.parentViewController == picker) {
        attempt.suspensionRequested = YES;
        if (!SGSuspendSystemCameraPickerChild(child)) attempt.suspensionRequested = NO;
    }
}

static BOOL SGPickerFromRange(const void *caller, const SGFunctionRange *range) {
#if __has_feature(ptrauth_calls)
    caller = ptrauth_strip(caller, ptrauth_key_return_address);
#endif
    return (uintptr_t)caller > range->begin && (uintptr_t)caller < range->end;
}

static const void *SGPickerMethodAddress(Method method) {
    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    return address;
}

static id SGPickerAllocateCamera(Class cls, SEL selector) __attribute__((ns_returns_retained));
static id SGPickerAllocateCamera(Class cls, SEL selector) {
    SGPickerConstruction *construction = SGPickerActiveConstruction;
    if (!construction || cls != SGPickerCameraUIClass ||
        !SGPickerFromRange(__builtin_return_address(0), &SGPickerMethods.create) ||
        (construction->typed && construction->picker.sourceType != UIImagePickerControllerSourceTypeCamera))
        return SGPickerAllocateOriginal(cls, selector);
    SGPickerActiveConstruction = NULL;
    UIImagePickerController *picker = construction->picker;
    SGSystemCameraAttempt *attempt = construction->attempt;
    if (!attempt && (construction->protectedAtEntry || SGCurrentMode(@"camera") != SGModeNative)) {
        // The native initializer can request capture before UIKit reports the child.
        attempt = objc_getAssociatedObject(picker, &SGPickerAttemptKey);
        if (!attempt) {
            attempt = [SGSystemCameraAttempt new];
            objc_setAssociatedObject(picker, &SGPickerAttemptKey, attempt, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        construction->attempt = attempt;
    }
    if (attempt) {
        SGPickerSuppressAttempt(picker, attempt);
        // UIKit sends initialization to nil and delivers it through its own completion.
        return nil;
    }
    id child = SGPickerAllocateOriginal(cls, selector);
    if (object_getClass(child) == cls)
        atomic_store_explicit(&SGPickerObservedAllocation, true, memory_order_release);
    return child;
}

static BOOL SGPickerPrepareCameraAllocation(void) {
    Class child = objc_lookUpClass("CAMImagePickerCameraViewController");
    if (!child) return NO;
    static dispatch_once_t once;
    SEL alloc = @selector(alloc);
    dispatch_once(&once, ^{
        const char *path = class_getImageName(child);
        if (!path || strcmp(path, "/System/Library/PrivateFrameworks/CameraUI.framework/CameraUI")) return;
        Method method = class_getClassMethod(child, alloc);
        Dl_info image = {0};
        if (!method || method != class_getClassMethod(NSObject.class, alloc) ||
            strcmp(method_getTypeEncoding(method), "@16@0:8") ||
            !dladdr(SGPickerMethodAddress(method), &image) || !image.dli_fname ||
            strcmp(image.dli_fname, "/usr/lib/libobjc.A.dylib")) return;
        SGPickerAllocateOriginal = (SGPickerAllocator)method_getImplementation(method);
        if (class_addMethod(object_getClass(child), alloc, (IMP)SGPickerAllocateCamera, method_getTypeEncoding(method)))
            SGPickerCameraUIClass = child;
    });
    return child == SGPickerCameraUIClass &&
        method_getImplementation(class_getClassMethod(child, alloc)) == (IMP)SGPickerAllocateCamera;
}

static void SGPickerCallCreateChild(UIImagePickerController *picker, SEL selector, SGPickerChildCompletion completion,
    SGPickerConstruction *construction) {
    void (*original)(UIImagePickerController *, SEL, SGPickerChildCompletion) =
        (void *)atomic_load_explicit(&SGPickerCreateChildPredecessor, memory_order_acquire);
    SGPickerConstruction *previous = SGPickerActiveConstruction;
    SGPickerActiveConstruction = construction;
    @try { original(picker, selector, completion); }
    @finally { SGPickerActiveConstruction = previous; }
    if (construction && construction->attempt &&
        objc_getAssociatedObject(picker, &SGPickerAttemptKey) == construction->attempt)
        SGPickerCancelAfterAppearance(picker, construction->attempt);
}

static void SGPickerReadPolicy(UIImagePickerController *picker) {
    if (picker.sourceType != UIImagePickerControllerSourceTypeCamera) return;
    SGSystemCameraAttempt *attempt = objc_getAssociatedObject(picker, &SGPickerAttemptKey);
    if (!attempt || (!attempt.suppressed && SGCurrentMode(@"camera") == SGModeNative)) return;
    SGPickerSuppressAttempt(picker, attempt);
    SGPickerCancelAfterAppearance(picker, attempt);
}

static SGPickerChildCompletion SGPickerObserveChildCompletion(UIImagePickerController *picker,
    SGPickerChildCompletion completion) {
    if (!completion || !NSThread.isMainThread ||
        !atomic_load_explicit(&SGPickerChildTrackingReady, memory_order_acquire)) return completion;

    SGSystemCameraAttempt *request = [SGSystemCameraAttempt new];
    objc_setAssociatedObject(picker, &SGPickerChildRequestKey, request, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak UIImagePickerController *weakPicker = picker;
    return ^(UIViewController *child, BOOL placeholder) {
        UIImagePickerController *current = weakPicker;
        BOOL ownsRequest = NSThread.isMainThread && current &&
            objc_getAssociatedObject(current, &SGPickerChildRequestKey) == request;
        if (ownsRequest && !request.cameraChild && current.sourceType == UIImagePickerControllerSourceTypeCamera &&
            SGTrackSystemCameraPickerResults(current, child) == SGSystemCameraPickerTracksCancellation &&
            SGTrackedSystemPickers && objc_getAssociatedObject(current, &SGPickerChildRequestKey) == request) {
            request.cameraChild = child;
            objc_setAssociatedObject(current, &SGPickerAttemptKey, request, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [SGTrackedSystemPickers addObject:current];
        }

        completion(child, placeholder);
        if (ownsRequest && objc_getAssociatedObject(current, &SGPickerChildRequestKey) == request &&
            objc_getAssociatedObject(current, &SGPickerAttemptKey) == request) {
            objc_setAssociatedObject(current, &SGPickerChildRequestKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            // UIKit can install a new child or publish a new policy during completion.
            SGPickerReadPolicy(current);
        }
    };
}

static void SGPickerDeliverResult(UIImagePickerController *picker, SEL selector, id info) {
    if (SGSystemCameraPickerRejectResult(picker, __builtin_return_address(0))) return;
    void (*original)(UIImagePickerController *, SEL, id) =
        (void *)atomic_load_explicit(&SGPickerResultPredecessor, memory_order_acquire);
    original(picker, selector, info);
}

static void SGPickerNativeCancel(UIImagePickerController *picker, SEL selector) {
    SGSystemCameraAttempt *attempt = objc_getAssociatedObject(picker, &SGPickerAttemptKey);
    SGSystemCameraPickerCancellation origin =
        SGSystemCameraPickerCancellationOrigin(picker, attempt.cameraChild, __builtin_return_address(0));
    if (origin == SGSystemCameraPickerReplacedProtectedCancellation) return;
    if (origin == SGSystemCameraPickerCurrentCancellation) {
        if (attempt.suppressed && attempt.cancelled) return;
        attempt.cancelled = YES;
    }
    void (*original)(UIImagePickerController *, SEL) =
        (void *)atomic_load_explicit(&SGPickerCancelPredecessor, memory_order_acquire);
    original(picker, selector);
}

static void SGPickerSetup(UIImagePickerController *picker, SEL selector, dispatch_block_t completion) {
    void (*original)(UIImagePickerController *, SEL, dispatch_block_t) =
        (void *)atomic_load_explicit(&SGPickerSetupPredecessor, memory_order_acquire);
    UIImagePickerController *previous = SGPickerActiveSetup;
    SGPickerActiveSetup = picker;
    @try { original(picker, selector, completion); }
    @finally { SGPickerActiveSetup = previous; }
}

static void SGPickerCreateChild(UIImagePickerController *picker, SEL selector, SGPickerChildCompletion completion) {
    objc_setAssociatedObject(picker, &SGPickerChildRequestKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!atomic_load_explicit(&SGPickerReady, memory_order_acquire) ||
        picker.sourceType != UIImagePickerControllerSourceTypeCamera) {
        objc_setAssociatedObject(picker, &SGPickerAttemptKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        SGPickerCallCreateChild(picker, selector, completion, NULL);
        return;
    }
    BOOL fromSetup = SGPickerFromRange(__builtin_return_address(0), &SGPickerMethods.setup) &&
        object_getClass(picker) == UIImagePickerController.class;
    SGSystemCameraAttempt *attempt = objc_getAssociatedObject(picker, &SGPickerAttemptKey);
    const char *encoding = fromSetup && picker == SGPickerActiveSetup && completion ?
        SGAppBlockTypeEncoding(completion) : NULL;
    BOOL qualifiedCompletion = encoding && !strcmp(encoding, SGPickerChildCompletionSignature);
    BOOL protectedAtEntry = attempt.suppressed || SGCurrentMode(@"camera") != SGModeNative;
    BOOL scoped = qualifiedCompletion && SGPickerPrepareCameraAllocation();
    if (scoped || !SGPickerMethods.emptyChild) {
        SGPickerConstruction construction = {.picker = picker, .protectedAtEntry = protectedAtEntry, .typed = YES};
        if (qualifiedCompletion) completion = SGPickerObserveChildCompletion(picker, completion);
        SGPickerCallCreateChild(picker, selector, completion, scoped ? &construction : NULL);
        return;
    }
    if (!protectedAtEntry) {
        SGPickerConstruction construction = {.picker = picker};
        SGPickerConstruction *scope = fromSetup && SGPickerPrepareCameraAllocation() ? &construction : NULL;
        SGPickerCallCreateChild(picker, selector, SGPickerObserveChildCompletion(picker, completion), scope);
        return;
    }
    if (!attempt) {
        attempt = [SGSystemCameraAttempt new];
        objc_setAssociatedObject(picker, &SGPickerAttemptKey, attempt, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // A prepared method alone does not establish that UIKit's allocation uses it.
    // Until a native call reaches the method, keep the existing pre-construction cancellation.
    if (fromSetup && atomic_load_explicit(&SGPickerObservedAllocation, memory_order_acquire) &&
        SGPickerPrepareCameraAllocation()) {
        SGPickerConstruction construction = {.picker = picker, .attempt = attempt};
        SGPickerCallCreateChild(picker, selector, completion, &construction);
        return;
    }
    SGPickerSuppressAttempt(picker, attempt);
    if (completion) completion(nil, NO);
    SGPickerCancelAfterAppearance(picker, attempt);
}

static UIViewController *SGPickerCameraChild(UIImagePickerController *picker, SEL selector) {
    // Changing sources can leave the old gallery child in the navigation stack.
    // UIKit's camera accessor would otherwise send camera-only messages to it.
    SGSystemCameraAttempt *attempt = objc_getAssociatedObject(picker, &SGPickerAttemptKey);
    if (atomic_load_explicit(&SGPickerReady, memory_order_acquire) && attempt.suppressed &&
        picker.sourceType == UIImagePickerControllerSourceTypeCamera) return nil;
    UIViewController *(*original)(UIImagePickerController *, SEL) =
        (void *)atomic_load_explicit(&SGPickerCameraChildPredecessor, memory_order_acquire);
    return original(picker, selector);
}

static void SGPickerPresentation(UIImagePickerController *picker, SEL selector) {
    SGSystemCameraAttempt *attempt = objc_getAssociatedObject(picker, &SGPickerAttemptKey);
    if (attempt.cancelled && !objc_getAssociatedObject(picker, &SGPickerAppearedKey)) {
        objc_setAssociatedObject(picker, &SGPickerAttemptKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (objc_getAssociatedObject(picker, &SGPickerChildRequestKey) == attempt)
            objc_setAssociatedObject(picker, &SGPickerChildRequestKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    void (*original)(UIImagePickerController *, SEL) =
        (void *)atomic_load_explicit(&SGPickerPresentationPredecessor, memory_order_acquire);
    original(picker, selector);
}

static void SGPickerAppear(UIImagePickerController *picker, SEL selector, BOOL animated) {
    void (*original)(UIImagePickerController *, SEL, BOOL) =
        (void *)atomic_load_explicit(&SGPickerAppearPredecessor, memory_order_acquire);
    original(picker, selector, animated);
    if (!atomic_load_explicit(&SGPickerReady, memory_order_acquire) ||
        !picker.viewIfLoaded.window || picker.isBeingDismissed) return;
    objc_setAssociatedObject(picker, &SGPickerAppearedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    SGPickerReadPolicy(picker);
}

static void SGPickerDisappear(UIImagePickerController *picker, SEL selector, BOOL animated) {
    objc_setAssociatedObject(picker, &SGPickerAppearedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    SGSystemCameraAttempt *attempt = objc_getAssociatedObject(picker, &SGPickerAttemptKey);
    BOOL ending = picker.isBeingDismissed || picker.isMovingFromParentViewController ||
        (!picker.parentViewController && !picker.presentingViewController);
    if (ending) objc_setAssociatedObject(picker, &SGPickerChildRequestKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    void (*original)(UIImagePickerController *, SEL, BOOL) =
        (void *)atomic_load_explicit(&SGPickerDisappearPredecessor, memory_order_acquire);
    original(picker, selector, animated);
    // A temporarily covered picker stays in the same presentation.
    if (ending && attempt && objc_getAssociatedObject(picker, &SGPickerAttemptKey) == attempt)
        objc_setAssociatedObject(picker, &SGPickerAttemptKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static BOOL SGInstallPickerHook(Class picker, SEL selector, IMP replacement, _Atomic(IMP) *predecessor) {
    Method method = class_getInstanceMethod(picker, selector);
    if (!method) return NO;
    IMP current = method_getImplementation(method);
    if (!current || current == replacement) return NO;
    // The backend can publish a replacement before returning its predecessor.
    atomic_store_explicit(predecessor, current, memory_order_release);
    IMP original = NULL;
    if (!SGInstallInstanceHook(picker, selector, replacement, &original)) return NO;
    atomic_store_explicit(predecessor, original, memory_order_release);
    return YES;
}

void SGInstallSystemCameraPickerHooks(void) {
    Class picker = UIImagePickerController.class, navigation = UINavigationController.class;
    SEL setup = sel_registerName("_setupControllersForCurrentSourceTypeWithCompletion:");
    SEL create = sel_registerName("_createInitialControllerWithCompletion:");
    SEL cameraChild = sel_registerName("_cameraViewController");
    SEL presentation = sel_registerName("_viewControllerPresentationDidInitiate");
    SEL appear = @selector(viewDidAppear:), disappear = @selector(viewDidDisappear:);
    SEL cancel = sel_registerName("_imagePickerDidCancel");
    BOOL ready = NO, resultMatches = NO;
    BOOL cancellationMatches = SGSystemCameraPickerCancellationCapability(picker, navigation,
        class_getInstanceMethod, &resultMatches, &SGPickerMethods) == SGCapabilityPresent;
    if (cancellationMatches) {
        SGPickerCancelSelector = cancel;
        BOOL setupInstalled = SGPickerMethods.setup.begin &&
            SGInstallPickerHook(picker, setup, (IMP)SGPickerSetup, &SGPickerSetupPredecessor);
        // Install the constructor hook last so a partially installed set never suppresses the child.
        ready = (setupInstalled || SGPickerMethods.emptyChild) &&
            SGInstallPickerHook(picker, cameraChild, (IMP)SGPickerCameraChild, &SGPickerCameraChildPredecessor) &&
            SGInstallPickerHook(picker, presentation, (IMP)SGPickerPresentation, &SGPickerPresentationPredecessor) &&
            SGInstallPickerHook(picker, appear, (IMP)SGPickerAppear, &SGPickerAppearPredecessor) &&
            SGInstallPickerHook(picker, disappear, (IMP)SGPickerDisappear, &SGPickerDisappearPredecessor) &&
            SGInstallPickerHook(picker, create, (IMP)SGPickerCreateChild, &SGPickerCreateChildPredecessor);
        atomic_store_explicit(&SGPickerReady, ready, memory_order_release);
    }
    SGRegisterModule(@"systemCameraPicker", ready ? @"partial" : @"unsupported",
        ready ? @[@"A protected camera picker reports cancellation after appearing",
            @"Camera availability and the photo library picker keep their native behavior"] :
        (cancellationMatches ? @[@"Camera picker hooks unavailable"] : @[@"Camera picker runtime unavailable"]));

    SEL result = sel_registerName("_imagePickerDidCompleteWithInfo:");
    BOOL resultInstalled = (resultMatches ||
        SGSystemCameraPickerResultCapability(picker, class_getInstanceMethod) == SGCapabilityPresent) &&
        SGInstallPickerHook(picker, result, (IMP)SGPickerDeliverResult, &SGPickerResultPredecessor);
    if (!resultInstalled) {
        SGRegisterModule(@"systemCameraPickerLive", @"unsupported", @[]);
        return;
    }

    NSMutableArray<NSString *> *entries = [NSMutableArray array];
    if (ready && resultMatches &&
        SGInstallPickerHook(picker, cancel, (IMP)SGPickerNativeCancel, &SGPickerCancelPredecessor)) {
        SGTrackedSystemPickers = [NSHashTable weakObjectsHashTable];
        [NSNotificationCenter.defaultCenter addObserverForName:@"SGConfigurationDidChange" object:nil
            queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *notification) {
                if (SGCurrentMode(@"camera") == SGModeNative) return;
                for (UIImagePickerController *visible in SGTrackedSystemPickers.allObjects) SGPickerReadPolicy(visible);
            }];
        [entries addObject:@"Continuing camera pickers are cancelled if the loaded CameraUI matches"];
    }
    if (SGPrepareSystemCameraPickerResults(SGTrackedSystemPickers != nil) ||
        (ready && SGPickerMethods.emptyChild && resultMatches))
        [entries addObject:@"Results from that camera child are filtered at UIKit delivery"];
    // Child tracking can initialize CameraUI once. Prepare cancellation before publishing it.
    atomic_store_explicit(&SGPickerChildTrackingReady, true, memory_order_release);
    SGRegisterModule(@"systemCameraPickerLive", entries.count ? @"partial" : @"unsupported", entries);
}
