#import "SGRuntime.h"
#import "SGSystemCameraPickerResults.h"
#import "SGFrameworkHooks.h"
#import "SGFunctionRange.h"
#import <dlfcn.h>
#import <mach-o/loader.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

@interface SGSystemCameraResultOrigin : NSObject
@property(nonatomic, weak) id picker;
@property(atomic) BOOL cancelled;
@end

@implementation SGSystemCameraResultOrigin
@end

typedef NS_ENUM(NSUInteger, SGCameraResultKind) {
    SGCameraStillResult,
    SGCameraVideoResult,
    SGCameraCropCancellation,
};

typedef struct {
    __unsafe_unretained id child;
    __unsafe_unretained SGSystemCameraResultOrigin *origin;
    id __weak *nativePicker;
    SGCameraResultKind kind;
    BOOL delivered;
} SGSystemCameraResultDelivery;

static _Thread_local SGSystemCameraResultDelivery *SGCameraResultDelivery;
static const char SGCameraUIImagePath[] = "/System/Library/PrivateFrameworks/CameraUI.framework/CameraUI";
static const char SGCameraResultChildName[] = "CAMImagePickerCameraViewController";
static Class SGCameraResultChildClass;
static SGFunctionRange SGCameraResultProducerRanges[SGCameraCropCancellation + 1];
static atomic_bool SGCameraResultObservesPicker;
static atomic_bool SGCameraResultNeedsCancellation;
static atomic_bool SGCameraResultWaitingForImage;
static dispatch_queue_t SGCameraResultInstallQueue;
static char SGCameraResultOriginKey;
typedef void (*SGCameraResultCallback)(id, SEL, id);
typedef void (*SGCameraVideoCallback)(id, SEL, id, id);
typedef id (*SGCameraPickerGetter)(id, SEL);
static _Atomic(IMP) SGCameraResultPhotoPredecessor, SGCameraResultVideoPredecessor;
static _Atomic(IMP) SGCameraCropCancelledPredecessor, SGCameraResultContainingPickerPredecessor;

typedef struct {
    Method method;
    IMP original;
} SGCameraSuspensionMethod;

static SGCameraSuspensionMethod SGCameraResultSuspend;

static struct {
    Class viewfinderClass, controllerClass, queueClass;
    SGCameraSuspensionMethod viewfinder, cameraController, viewfinderController, engine;
    SGCameraSuspensionMethod viewfinderStop, controllerStop, engineStop, session, sessionQueue, recoveryQueue;
} SGCameraSuspension;

static Method SGCameraOwnMethod(Class cls, SEL selector) {
    Method method = class_getInstanceMethod(cls, selector);
    return method != class_getInstanceMethod(class_getSuperclass(cls), selector) ? method : NULL;
}

static const struct mach_header_64 *SGCameraResultMethodImage(Method method, const char *encoding) {
    if (!method || strcmp(method_getTypeEncoding(method), encoding)) return NULL;
    const void *implementation = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    implementation = ptrauth_strip(implementation, ptrauth_key_function_pointer);
#endif
    Dl_info info = {0};
    if (!dladdr(implementation, &info) || !info.dli_fname ||
        strcmp(info.dli_fname, SGCameraUIImagePath)) return NULL;
    return info.dli_fbase;
}

static BOOL SGCameraResultClassMatches(Class cls, const struct mach_header_64 *image) {
    const char *path = class_getImageName(cls);
    Dl_info info = {0};
    return path && !strcmp(path, SGCameraUIImagePath) && dladdr((__bridge const void *)cls, &info) &&
        info.dli_fbase == image;
}

static BOOL SGPrepareCameraSuspension(Class child, Class camera, Method suspend,
    const struct mach_header_64 *image) {
    Class finder = objc_lookUpClass("CAMViewfinderViewController");
    Class controller = objc_lookUpClass("CUCaptureController");
    Class engine = objc_lookUpClass("CAMCaptureEngine");
    Class queue = objc_lookUpClass("OS_dispatch_queue");
    if (!finder || !controller || !engine || !queue || !SGCameraResultClassMatches(finder, image) ||
        !SGCameraResultClassMatches(controller, image) || !SGCameraResultClassMatches(engine, image) ||
        SGCameraResultMethodImage(suspend, "v16@0:8") != image ||
        class_getInstanceMethod(child, method_getName(suspend)) != suspend) return NO;

    const struct { Class owner; const char *name; const char *encoding; SGCameraSuspensionMethod *saved; } methods[] = {
        {camera, "viewfinderViewController", "@16@0:8", &SGCameraSuspension.viewfinder},
        {camera, "captureController", "@16@0:8", &SGCameraSuspension.cameraController},
        {camera, "cameraSessionDelegate", "@16@0:8", NULL},
        {finder, "suspendCameraSessionWithCompletion:", "v24@0:8@?16", &SGCameraSuspension.viewfinderStop},
        {finder, "_captureController", "@16@0:8", &SGCameraSuspension.viewfinderController},
        {finder, "_locationController", "@16@0:8", NULL},
        {finder, "_idleController", "@16@0:8", NULL},
        {finder, "automaticallyAdjustsApplicationIdleTimer", "B16@0:8", NULL},
        {controller, "stopCaptureSessionWithCompletion:", "v24@0:8@?16", &SGCameraSuspension.controllerStop},
        {controller, "_captureEngine", "@16@0:8", &SGCameraSuspension.engine},
        {engine, "stopWithCompletion:", "v24@0:8@?16", &SGCameraSuspension.engineStop},
        {engine, "_captureSession", "@16@0:8", &SGCameraSuspension.session},
        {engine, "_captureSessionQueue", "@16@0:8", &SGCameraSuspension.sessionQueue},
        {engine, "_recoveryMutexQueue", "@16@0:8", &SGCameraSuspension.recoveryQueue},
    };
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(*methods); i++) {
        SEL selector = sel_registerName(methods[i].name);
        Method method = SGCameraOwnMethod(methods[i].owner, selector);
        if (SGCameraResultMethodImage(method, methods[i].encoding) != image) return NO;
        if (methods[i].owner == camera && class_getInstanceMethod(child, selector) != method) return NO;
        if (methods[i].saved) *methods[i].saved = (SGCameraSuspensionMethod){method, method_getImplementation(method)};
    }
    SGCameraSuspension.viewfinderClass = finder;
    SGCameraSuspension.controllerClass = controller;
    SGCameraSuspension.queueClass = queue;
    return YES;
}

static BOOL SGCameraSuspensionUses(id receiver, SGCameraSuspensionMethod entry) {
    return class_getInstanceMethod(object_getClass(receiver), method_getName(entry.method)) == entry.method &&
        method_getImplementation(entry.method) == entry.original;
}

static id SGCameraSuspensionRead(id receiver, SGCameraSuspensionMethod entry) {
    if (!SGCameraSuspensionUses(receiver, entry)) return nil;
    return ((id (*)(id, SEL))entry.original)(receiver, method_getName(entry.method));
}

static BOOL SGCameraSuspensionIsQueue(id object) {
    for (Class cls = object_getClass(object); cls; cls = class_getSuperclass(cls))
        if (cls == SGCameraSuspension.queueClass) return YES;
    return NO;
}

static BOOL SGCameraSuspensionMatchesChild(id child) {
    id viewfinder = SGCameraSuspensionRead(child, SGCameraSuspension.viewfinder);
    id controller = SGCameraSuspensionRead(child, SGCameraSuspension.cameraController);
    if (object_getClass(viewfinder) != SGCameraSuspension.viewfinderClass ||
        object_getClass(controller) != SGCameraSuspension.controllerClass ||
        !SGCameraSuspensionUses(viewfinder, SGCameraSuspension.viewfinderStop) ||
        !SGCameraSuspensionUses(controller, SGCameraSuspension.controllerStop) ||
        SGCameraSuspensionRead(viewfinder, SGCameraSuspension.viewfinderController) != controller) return NO;
    id engine = SGCameraSuspensionRead(controller, SGCameraSuspension.engine);
    // The factory can wrap this engine in a KVO subclass. Match its actual
    // methods so overrides cannot stand in for the native stop or getters.
    if (!SGCameraSuspensionUses(engine, SGCameraSuspension.engineStop)) return NO;

    id session = SGCameraSuspensionRead(engine, SGCameraSuspension.session);
    id queue = SGCameraSuspensionRead(engine, SGCameraSuspension.sessionQueue);
    id recovery = SGCameraSuspensionRead(engine, SGCameraSuspension.recoveryQueue);
    return queue != recovery && SGCameraSuspensionIsQueue(queue) && SGCameraSuspensionIsQueue(recovery) &&
        SGCaptureSessionHasNativeStop(session);
}

static uintptr_t SGCameraResultCaller(const void *returnAddress) {
#if __has_feature(ptrauth_calls)
    returnAddress = ptrauth_strip(returnAddress, ptrauth_key_return_address);
#endif
    return returnAddress ? (uintptr_t)returnAddress - 1 : 0;
}

static BOOL SGCameraResultFromPhotoLibrary(const void *returnAddress, SGCameraResultKind kind) {
    uintptr_t caller = SGCameraResultCaller(returnAddress);
    if (!caller) return NO;
    const char *path = "/System/Library/PrivateFrameworks/PhotoLibrary.framework/PhotoLibrary";
    Dl_info info = {0};
    if (!dladdr((const void *)caller, &info) || !info.dli_fbase || !info.dli_fname || strcmp(info.dli_fname, path)) return NO;

    static SGFunctionRange ranges[2];
    static dispatch_once_t once[2];
    dispatch_once(&once[kind], ^{
        // CameraUI loads PhotoLibrary on demand. Resolve only while its native sender is on the stack.
        void *handle = dlopen(path, RTLD_NOLOAD | RTLD_LAZY | RTLD_LOCAL | RTLD_FIRST);
        if (!handle) return;
        const char *name = kind == SGCameraStillResult ? "PLNotifyImagePickerOfImageAvailability" :
                                                       "PLNotifyImagePickerOfVideoAvailability";
        const void *start = dlsym(handle, name);
#if __has_feature(ptrauth_calls)
        start = ptrauth_strip(start, ptrauth_key_function_pointer);
#endif
        SGFunctionRange range;
        if (start && SGResolveFunctionRanges(info.dli_fbase, &start, &range, 1)) ranges[kind] = range;
        dlclose(handle);
    });
    return caller >= ranges[kind].begin && caller < ranges[kind].end;
}

static id SGCameraResultObservePicker(id child, SEL selector) {
    SGCameraPickerGetter original =
        (SGCameraPickerGetter)atomic_load_explicit(&SGCameraResultContainingPickerPredecessor, memory_order_acquire);
    SGSystemCameraResultDelivery *delivery = SGCameraResultDelivery;
    id picker = original(child, selector);
    if (delivery && SGCameraResultDelivery == delivery && delivery->child == child &&
        atomic_load_explicit(&SGCameraResultObservesPicker, memory_order_acquire) &&
        object_getClass(child) == SGCameraResultChildClass) {
        SGFunctionRange range = SGCameraResultProducerRanges[delivery->kind];
        uintptr_t caller = SGCameraResultCaller(__builtin_return_address(0));
        if (caller >= range.begin && caller < range.end) *delivery->nativePicker = picker;
    }
    return picker;
}

static void SGCameraResultWithOrigin(id cameraChild, SGCameraResultKind kind, void (^deliver)(void)) {
    // The inspected PhotoLibrary handoff calls UIKit synchronously. The native
    // producer still has work to do after that call, even when UIKit drops it.
    __attribute__((objc_precise_lifetime)) SGSystemCameraResultOrigin *origin =
        objc_getAssociatedObject(cameraChild, &SGCameraResultOriginKey);
    __weak id nativePicker = nil;
    SGSystemCameraResultDelivery delivery = {.child = cameraChild, .origin = origin,
        .nativePicker = &nativePicker, .kind = kind};
    SGSystemCameraResultDelivery *previous = SGCameraResultDelivery;
    SGCameraResultDelivery = &delivery;
    @try { deliver(); }
    @finally { SGCameraResultDelivery = previous; }
}

static void SGCameraResultPhoto(id cameraChild, SEL selector, id photo) {
    SGCameraResultCallback original =
        (SGCameraResultCallback)atomic_load_explicit(&SGCameraResultPhotoPredecessor, memory_order_acquire);
    SGCameraResultWithOrigin(cameraChild, SGCameraStillResult, ^{
        original(cameraChild, selector, photo);
    });
}

static void SGCameraResultVideo(id cameraChild, SEL selector, id path, id metadata) {
    SGCameraVideoCallback original =
        (SGCameraVideoCallback)atomic_load_explicit(&SGCameraResultVideoPredecessor, memory_order_acquire);
    SGCameraResultWithOrigin(cameraChild, SGCameraVideoResult, ^{
        original(cameraChild, selector, path, metadata);
    });
}

static void SGCameraCropCancelled(id cameraChild, SEL selector, id overlay) {
    SGCameraResultCallback original =
        (SGCameraResultCallback)atomic_load_explicit(&SGCameraCropCancelledPredecessor, memory_order_acquire);
    SGCameraResultWithOrigin(cameraChild, SGCameraCropCancellation, ^{
        original(cameraChild, selector, overlay);
    });
}

static SGFunctionRange SGCameraResultMethodRange(const struct mach_header_64 *image, Method method) {
    const void *start = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    start = ptrauth_strip(start, ptrauth_key_function_pointer);
#endif
    SGFunctionRange range;
    return SGResolveFunctionRanges(image, &start, &range, 1) ? range : (SGFunctionRange){0};
}

static BOOL SGInstallCameraResultHook(Class cls, Method method, IMP replacement, _Atomic(IMP) *predecessor) {
    SEL selector = method_getName(method);
    IMP current = method_getImplementation(method);
    if (!current || current == replacement || class_getInstanceMethod(cls, selector) != method) return NO;
    // The replacement can run before the installer writes back its predecessor.
    atomic_store_explicit(predecessor, current, memory_order_release);
    IMP original = NULL;
    if (!SGInstallInstanceHook(cls, selector, replacement, &original)) return NO;
    atomic_store_explicit(predecessor, original, memory_order_release);
    return YES;
}

static SGSystemCameraPickerTracking SGInstallCameraResultHooks(Class cameraChild) {
    Class camera = class_getSuperclass(cameraChild);
    if (camera != objc_getClass("CAMCameraViewController")) return SGSystemCameraPickerUntracked;
    SEL photo = sel_registerName("_handleCapturedImagePickerPhotoWithCropOverlayOutput:");
    SEL video = sel_registerName("_handleCapturedImagePickerVideoAtPath:withEditingMetadata:");
    SEL containing = sel_registerName("_containingImagePickerController");
    SEL suspend = sel_registerName("suspendCameraSession");
    Method photoMethod = SGCameraOwnMethod(cameraChild, photo);
    Method videoMethod = SGCameraOwnMethod(cameraChild, video);
    Method containingMethod = SGCameraOwnMethod(cameraChild, containing);
    const struct mach_header_64 *photoImage = SGCameraResultMethodImage(photoMethod, "v24@0:8@16");
    const struct mach_header_64 *videoImage = SGCameraResultMethodImage(videoMethod, "v32@0:8@16@24");
    const struct mach_header_64 *image = photoImage;
    if (!image || !SGCameraResultClassMatches(cameraChild, image)) image = videoImage;
    if (!image || !SGCameraResultClassMatches(cameraChild, image) || !SGCameraResultClassMatches(camera, image))
        return SGSystemCameraPickerUntracked;

    BOOL containsPicker = SGCameraResultMethodImage(containingMethod, "@16@0:8") == image;
    Method suspendMethod = SGCameraOwnMethod(camera, suspend);
    // Resolve the original starts before either method is replaced.
    SGFunctionRange photoRange = containsPicker && photoImage == image ?
        SGCameraResultMethodRange(image, photoMethod) : (SGFunctionRange){0};
    SGFunctionRange videoRange = containsPicker && videoImage == image ?
        SGCameraResultMethodRange(image, videoMethod) : (SGFunctionRange){0};
    if (photoRange.begin && videoRange.begin && photoRange.end > videoRange.begin && videoRange.end > photoRange.begin) {
        photoRange = (SGFunctionRange){0};
        videoRange = (SGFunctionRange){0};
    }

    BOOL photoInstalled = photoImage == image &&
        SGInstallCameraResultHook(cameraChild, photoMethod, (IMP)SGCameraResultPhoto, &SGCameraResultPhotoPredecessor);
    BOOL videoInstalled = videoImage == image &&
        SGInstallCameraResultHook(cameraChild, videoMethod, (IMP)SGCameraResultVideo, &SGCameraResultVideoPredecessor);
    if (!photoInstalled && !videoInstalled) return SGSystemCameraPickerUntracked;
    if (!photoInstalled) photoRange = (SGFunctionRange){0};
    if (!videoInstalled) videoRange = (SGFunctionRange){0};

    SEL crop = sel_registerName("cropOverlayWasCancelled:");
    Method cropMethod = SGCameraOwnMethod(cameraChild, crop);
    SGFunctionRange cropRange = containsPicker &&
        atomic_load_explicit(&SGCameraResultNeedsCancellation, memory_order_acquire) &&
        SGCameraResultMethodImage(cropMethod, "v24@0:8@16") == image ?
        SGCameraResultMethodRange(image, cropMethod) : (SGFunctionRange){0};
    BOOL canObserve = photoRange.begin || videoRange.begin || cropRange.begin;
    BOOL scopedCancellation = NO;
    if (canObserve && SGInstallCameraResultHook(cameraChild, containingMethod, (IMP)SGCameraResultObservePicker,
        &SGCameraResultContainingPickerPredecessor)) {
        SGCameraResultChildClass = cameraChild;
        SGCameraResultProducerRanges[SGCameraStillResult] = photoRange;
        SGCameraResultProducerRanges[SGCameraVideoResult] = videoRange;
        scopedCancellation = cropRange.begin && SGInstallCameraResultHook(cameraChild, cropMethod,
            (IMP)SGCameraCropCancelled, &SGCameraCropCancelledPredecessor);
        if (scopedCancellation) SGCameraResultProducerRanges[SGCameraCropCancellation] = cropRange;
        atomic_store_explicit(&SGCameraResultObservesPicker, true, memory_order_release);
    }
    if (!scopedCancellation) return SGSystemCameraPickerTracksResults;

    // A verified child can still own the cancellation during navigation,
    // even if its capture graph cannot be qualified for suspension.
    if (SGPrepareCameraSuspension(cameraChild, camera, suspendMethod, image))
        SGCameraResultSuspend = (SGCameraSuspensionMethod){suspendMethod, method_getImplementation(suspendMethod)};
    return SGSystemCameraPickerTracksCancellation;
}

static SGSystemCameraPickerTracking SGPrepareCameraResultClass(Class cls) {
    static dispatch_once_t onceToken;
    static SGSystemCameraPickerTracking tracking;
    dispatch_once(&onceToken, ^{ tracking = SGInstallCameraResultHooks(cls); });
    return tracking;
}

static void SGCameraResultClassWillInitialize(__unused void *context, Class cls) {
    if (strcmp(class_getName(cls), SGCameraResultChildName)) return;
    const char *path = class_getImageName(cls);
    if (path && !strcmp(path, SGCameraUIImagePath)) SGPrepareCameraResultClass(cls);
}

static void SGCameraResultInstallMappedImage(void *header) {
    Dl_info image = {0};
    if (!dladdr(header, &image) || image.dli_fbase != header ||
        !image.dli_fname || strcmp(image.dli_fname, SGCameraUIImagePath)) return;
    if (!atomic_exchange_explicit(&SGCameraResultWaitingForImage, false, memory_order_acq_rel)) return;
    Class cls = objc_lookUpClass(SGCameraResultChildName);
    if (cls) SGCameraResultClassWillInitialize(NULL, cls);
}

static void SGCameraResultImageDidLoad(const struct mach_header *header) {
    if (!atomic_load_explicit(&SGCameraResultWaitingForImage, memory_order_acquire)) return;
    const char *name = SGFrameworkInstallName(header);
    if (!name || strcmp(name, SGCameraUIImagePath)) return;
    // The ObjC image callback runs under the runtime lock. Submit to the main queue without an ObjC block.
    dispatch_async_f(SGCameraResultInstallQueue, (void *)header, SGCameraResultInstallMappedImage);
}

BOOL SGPrepareSystemCameraPickerResults(BOOL observeCancellation) {
    atomic_store_explicit(&SGCameraResultNeedsCancellation, observeCancellation, memory_order_release);
    Class cls = objc_lookUpClass(SGCameraResultChildName);
    if (cls) {
        SGCameraResultClassWillInitialize(NULL, cls);
        return atomic_load_explicit(&SGCameraResultObservesPicker, memory_order_acquire) &&
            (SGCameraResultProducerRanges[SGCameraStillResult].begin || SGCameraResultProducerRanges[SGCameraVideoResult].begin);
    }
    SGClassInitializationObserver observe = SGGetClassInitializationObserver();
    if (observe) {
        observe(SGCameraResultClassWillInitialize, NULL);
        return YES;
    }
    SGImageLoadObserver imageObserver = SGGetImageLoadObserver();
    if (!imageObserver) return NO;
    SGCameraResultInstallQueue = dispatch_get_main_queue();
    atomic_store_explicit(&SGCameraResultWaitingForImage, true, memory_order_release);
    imageObserver(SGCameraResultImageDidLoad);
    return YES;
}

SGSystemCameraPickerTracking SGTrackSystemCameraPickerResults(id picker, id cameraChild) {
    Class cls = objc_lookUpClass(SGCameraResultChildName);
    if (!picker || !cameraChild || !cls || object_getClass(cameraChild) != cls) return SGSystemCameraPickerUntracked;
    SGSystemCameraPickerTracking tracking = SGPrepareCameraResultClass(cls);
    if (tracking == SGSystemCameraPickerUntracked) return tracking;

    @synchronized (cameraChild) {
        SGSystemCameraResultOrigin *origin = objc_getAssociatedObject(cameraChild, &SGCameraResultOriginKey);
        if (origin) return origin.picker == picker ? tracking : SGSystemCameraPickerUntracked;
        origin = [SGSystemCameraResultOrigin new];
        origin.picker = picker;
        objc_setAssociatedObject(cameraChild, &SGCameraResultOriginKey, origin, OBJC_ASSOCIATION_RETAIN);
        return tracking;
    }
}

void SGCancelSystemCameraPickerResults(id cameraChild) {
    SGSystemCameraResultOrigin *origin = objc_getAssociatedObject(cameraChild, &SGCameraResultOriginKey);
    origin.cancelled = YES;
}

BOOL SGSuspendSystemCameraPickerChild(id cameraChild) {
    SGSystemCameraResultOrigin *origin = objc_getAssociatedObject(cameraChild, &SGCameraResultOriginKey);
    id picker = origin.picker;
    SGCameraPickerGetter containingPicker =
        (SGCameraPickerGetter)atomic_load_explicit(&SGCameraResultContainingPickerPredecessor, memory_order_acquire);
    if (!picker || !origin.cancelled || !SGCameraResultSuspend.method ||
        containingPicker(cameraChild, sel_registerName("_containingImagePickerController")) != picker)
        return NO;
    if (!NSThread.isMainThread || !SGCameraSuspensionMatchesChild(cameraChild) ||
        !SGCameraSuspensionUses(cameraChild, SGCameraResultSuspend)) return NO;
    ((void (*)(id, SEL))SGCameraResultSuspend.original)(cameraChild, method_getName(SGCameraResultSuspend.method));
    return YES;
}

BOOL SGSystemCameraPickerRejectResult(id picker, const void *caller) {
    SGSystemCameraResultDelivery *delivery = SGCameraResultDelivery;
    if (!delivery || delivery->kind == SGCameraCropCancellation || delivery->delivered || !picker) return NO;
    id registeredPicker = delivery->origin.picker;
    id nativePicker = *delivery->nativePicker;
    if ((nativePicker ?: registeredPicker) != picker || !SGCameraResultFromPhotoLibrary(caller, delivery->kind)) return NO;
    // The native handoff has one completion. A delegate can reenter UIKit
    // with its own picker operation while that handoff unwinds.
    delivery->delivered = YES;
    return (registeredPicker == picker && delivery->origin.cancelled) || SGCurrentMode(@"camera") != SGModeNative;
}

SGSystemCameraPickerCancellation SGSystemCameraPickerCancellationOrigin(id picker, id cameraChild, const void *returnAddress) {
    SGSystemCameraResultDelivery *delivery = SGCameraResultDelivery;
    if (!delivery || delivery->kind != SGCameraCropCancellation ||
        !atomic_load_explicit(&SGCameraResultObservesPicker, memory_order_acquire))
        return SGSystemCameraPickerUnrelatedCancellation;

    SGFunctionRange range = SGCameraResultProducerRanges[SGCameraCropCancellation];
    uintptr_t caller = SGCameraResultCaller(returnAddress);
    if (caller < range.begin || caller >= range.end || *delivery->nativePicker != picker)
        return SGSystemCameraPickerUnrelatedCancellation;
    if (delivery->child == cameraChild) return SGSystemCameraPickerCurrentCancellation;
    if (delivery->origin.picker == picker && delivery->origin.cancelled)
        return SGSystemCameraPickerReplacedProtectedCancellation;
    return SGSystemCameraPickerUnrelatedCancellation;
}
