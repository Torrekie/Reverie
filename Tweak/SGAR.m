#import "SGRuntime.h"
#import "SGAudioSample.h"
#import "SGARObserverContract.h"
#import "SGARSpriteDraw.h"
#import "SGARSpriteTexture.h"
#import "SGAppCaller.h"
#import "SGDepthAccess.h"
#import "../Shared/SGARWorldTrackingSupport.h"
#import "../Shared/SGFunctionRange.h"
#import <ARKit/ARCamera.h>
#import <ARKit/ARError.h>
#import <ARKit/ARFrame.h>
#import <ARKit/ARLightEstimate.h>
#import <ARKit/ARReferenceObject.h>
#import <CoreGraphics/CGGeometry.h>
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import <SceneKit/SceneKitTypes.h>
#import <UIKit/UIView.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <simd/math.h>
#import <substrate.h>
#include <execinfo.h>
#include <float.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <Block.h>
#include <mach/mach.h>
#include <os/lock.h>
#include <ptrauth.h>
#endif

static _Atomic(IMP) SGARCapturedImagePredecessor;
static void SGARSpriteObserveFrameImage(id frame, CVPixelBufferRef buffer, BOOL neutral, const void *caller);
static void *SGARFrameworkHandle;
static char SGARImageKey;
static char SGARLightSourceKey;
static NSObject *SGARStatusLock;
static NSMutableArray<NSString *> *SGARHookEntries;
static NSString *SGARLastFailure;
static NSUInteger SGARInstalledCount;

@interface SGARImage : NSObject
@property(nonatomic) CVPixelBufferRef buffer;
@end
@implementation SGARImage
- (void)dealloc { if (_buffer) CVPixelBufferRelease(_buffer); }
@end

static void SGARPublishStatus(void) {
    @synchronized (SGARStatusLock) {
        NSMutableArray<NSString *> *current = [SGARHookEntries mutableCopy];
        if (SGARLastFailure) [current addObject:SGARLastFailure];
        SGRegisterModule(@"arVisual", SGARInstalledCount ? @"partial" : @"unavailable", [current copy]);
    }
}

static void SGARRecordFailure(NSString *reason) {
    NSString *failure = [@"capturedImage synthesisFailed: " stringByAppendingString:reason];
    @synchronized (SGARStatusLock) {
        if ([SGARLastFailure isEqual:failure]) return;
        SGARLastFailure = failure;
    }
    SGARPublishStatus();
}

static BOOL SGARViewImagePath(const char *path) {
    return path && (!strcmp(path, "/System/Library/Frameworks/ARKit.framework/ARKit") ||
        !strcmp(path, "/System/Library/PrivateFrameworks/ARKitUI.framework/ARKitUI"));
}

static const struct mach_header_64 *SGARViewMethodImage(Method method) {
    Dl_info info = {0};
    return SGARMethodImage(method, &info) && SGARViewImagePath(info.dli_fname) ? info.dli_fbase : NULL;
}

static BOOL SGARSystemViewMethod(Class view, SEL selector, Method method) {
    return SGARViewImagePath(class_getImageName(view)) &&
        method != class_getInstanceMethod(class_getSuperclass(view), selector) &&
        SGARViewMethodImage(method) != NULL;
}

static BOOL SGARInstallPublishedMethod(Class cls, Method method, IMP replacement, _Atomic(IMP) *predecessor) {
    // A replacement may run before the backend writes its predecessor.
    IMP current = method_getImplementation(method);
    if (!current || current == replacement) return NO;
    atomic_store_explicit(predecessor, current, memory_order_release);
    IMP original = NULL;
    if (!SGInstallInstanceHook(cls, method_getName(method), replacement, &original)) return NO;
    atomic_store_explicit(predecessor, original, memory_order_release);
    return YES;
}

static BOOL SGARConnectPublished(Class cls, SEL selector, const char *result, NSUInteger count, const char **arguments,
    IMP replacement, _Atomic(IMP) *predecessor) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;
    BOOL installed = SGARMethodMatches(method, result, count, arguments) &&
        SGARInstallPublishedMethod(cls, method, replacement, predecessor);
    @synchronized (SGARStatusLock) {
        [SGARHookEntries addObject:[NSString stringWithFormat:@"%s %s%@", class_getName(cls), sel_getName(selector),
            installed ? @"" : @": not installed (ABI or hook unavailable)"]];
        if (installed) SGARInstalledCount++;
    }
    return installed;
}

static Class SGARCaptureOwnerClass;
static SGARCaptureMethods SGARCapture;
static _Atomic(IMP) SGARStartCapturePredecessor;

static void SGARStartCapture(id owner, SEL selector) {
    void (*original)(id, SEL) = (void *)atomic_load_explicit(&SGARStartCapturePredecessor, memory_order_acquire);
    if (object_getClass(owner) == SGARCaptureOwnerClass) {
        // The owner has created the session. Its image sensor configures it in start.
        AVCaptureSession *session = SGARCapture.ownerCaptureSession(owner, sel_registerName("captureSession"));
        if (session && session == object_getIvar(owner, SGARCapture.ownerSession)) {
            SGConfigureARCapture(session, owner, &SGARCapture, selector, original);
            return;
        }
    }
    original(owner, selector);
}

static BOOL SGARConnectCaptureSession(void) {
    Class owner = NSClassFromString(@"ARParentImageSensor");
    Class receiver = NSClassFromString(@"ARImageSensor");
    SEL start = @selector(start);
    if (!SGCaptureSupportsARFrames() ||
        SGARCaptureSessionCapability(owner, receiver, class_getInstanceMethod, &SGARCapture) != SGCapabilityPresent) return NO;
    SGARCaptureOwnerClass = owner;
    return SGARConnectPublished(owner, start, @encode(void), 0, NULL, (IMP)SGARStartCapture, &SGARStartCapturePredecessor);
}

static void SGARCopyColorAttachments(CVPixelBufferRef source, CVPixelBufferRef target) {
    // Preserve only interpretation of the black pixels, rather than propagating
    // arbitrary attachments that may contain image-derived measurements.
    const CFStringRef keys[] = {kCVImageBufferCGColorSpaceKey, kCVImageBufferYCbCrMatrixKey,
        kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey,
        kCVImageBufferGammaLevelKey, kCVImageBufferChromaLocationTopFieldKey,
        kCVImageBufferChromaLocationBottomFieldKey};
    for (NSUInteger i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        CVAttachmentMode mode;
        // The Get API is present on the deployment floor; CopyAttachment is newer.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        CFTypeRef value = CVBufferGetAttachment(source, keys[i], &mode);
#pragma clang diagnostic pop
        if (value) CVBufferSetAttachment(target, keys[i], value, mode);
    }
}

static CVPixelBufferRef SGARCreateBlackImageWithLayout(size_t width, size_t height, OSType format,
    CFDictionaryRef attributes, NSString **failure) CF_RETURNS_RETAINED {
    BOOL biPlanar = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
        format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    BOOL planar = format == kCVPixelFormatType_420YpCbCr8Planar ||
        format == kCVPixelFormatType_420YpCbCr8PlanarFullRange;
    BOOL rgb = format == kCVPixelFormatType_32BGRA || format == kCVPixelFormatType_32ARGB;
    if (!biPlanar && !planar && !rgb) {
        *failure = [NSString stringWithFormat:@"unsupported pixel format 0x%08x; returning NULL", (unsigned)format];
        return NULL;
    }
    CVPixelBufferRef image = NULL;
    CVReturn result = CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, attributes, &image);
    if (result != kCVReturnSuccess) {
        *failure = [NSString stringWithFormat:@"buffer creation failed (%d); returning NULL", result];
        return NULL;
    }
    result = CVPixelBufferLockBaseAddress(image, 0);
    if (result != kCVReturnSuccess) {
        CVPixelBufferRelease(image);
        *failure = [NSString stringWithFormat:@"buffer access failed (%d); returning NULL", result];
        return NULL;
    }
    // Match SGCapture's existing black BGRA/ARGB and 8-bit YUV layouts.
    if (biPlanar || planar) {
        BOOL fullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
            format == kCVPixelFormatType_420YpCbCr8PlanarFullRange;
        for (size_t plane = 0; plane < CVPixelBufferGetPlaneCount(image); plane++) {
            memset(CVPixelBufferGetBaseAddressOfPlane(image, plane), plane ? 128 : (fullRange ? 0 : 16),
                CVPixelBufferGetBytesPerRowOfPlane(image, plane) * CVPixelBufferGetHeightOfPlane(image, plane));
        }
    } else {
        uint8_t *base = CVPixelBufferGetBaseAddress(image);
        size_t stride = CVPixelBufferGetBytesPerRow(image);
        memset(base, 0, stride * height);
        size_t alpha = format == kCVPixelFormatType_32ARGB ? 0 : 3;
        for (size_t y = 0; y < height; y++) for (size_t x = 0; x < width; x++) base[y * stride + x * 4 + alpha] = 255;
    }
    CVPixelBufferUnlockBaseAddress(image, 0);
    return image;
}

static CVPixelBufferRef SGARCreateBlackImage(CVPixelBufferRef source, NSString **failure) CF_RETURNS_RETAINED {
    if (!source) { *failure = @"the existing frame has no image; returning NULL"; return NULL; }
    CVPixelBufferRef image = SGARCreateBlackImageWithLayout(CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source),
        CVPixelBufferGetPixelFormatType(source),
        (__bridge CFDictionaryRef)@{(__bridge id)kCVPixelBufferIOSurfacePropertiesKey: @{}}, failure);
    if (image) SGARCopyColorAttachments(source, image);
    return image;
}

static CVPixelBufferRef SGARCreateBackdropBlackImage(size_t width, size_t height) CF_RETURNS_RETAINED {
    NSString *failure;
    return SGARCreateBlackImageWithLayout(width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        (__bridge CFDictionaryRef)@{(__bridge id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (__bridge id)kCVPixelBufferMetalCompatibilityKey: @YES}, &failure);
}

static CVPixelBufferRef SGARCapturedImage(id self, SEL selector) CF_RETURNS_NOT_RETAINED {
    // Reading this existing frame's image obtains its public size/format only;
    // this hook never runs an ARSession or reads the source pixels.
    IMP predecessor = atomic_load_explicit(&SGARCapturedImagePredecessor, memory_order_acquire);
    CVPixelBufferRef (*original)(id, SEL) = (CVPixelBufferRef (*)(id, SEL))predecessor;
    CVPixelBufferRef source = original(self, selector);
    if (SGCurrentMode(@"camera") == SGModeNative) {
        SGARSpriteObserveFrameImage(self, source, NO, __builtin_return_address(0));
        return source;
    }
    SGARImage *cached;
    NSString *failure = nil;
    @synchronized (self) {
        cached = objc_getAssociatedObject(self, &SGARImageKey);
        if (!cached) {
            cached = [SGARImage new];
            cached.buffer = SGARCreateBlackImage(source, &failure);
            // A failed attempt is also cached for this immutable frame. A later
            // frame can try again without returning the old real image.
            objc_setAssociatedObject(self, &SGARImageKey, cached, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    if (failure) SGARRecordFailure(failure);
    // The frame owns this holder and its +1 buffer. The getter exposes +0;
    // callers may retain the buffer independently of the frame.
    SGARSpriteObserveFrameImage(self, cached.buffer, YES, __builtin_return_address(0));
    return cached.buffer;
}

static _Atomic(IMP) SGARLightEstimateOriginal;
typedef id (*SGARLightCopier)(id, SEL, NSZone *) __attribute__((ns_returns_retained));
static _Atomic(IMP) SGARLightCopyOriginal, SGARDirectionalLightCopyOriginal;
static _Thread_local const void *SGARLightCopySource;

static id SGARLightEstimate(id frame, SEL selector) {
    if (SGCurrentMode(@"camera") != SGModeNative) return nil;
    id (*original)(id, SEL) = (void *)atomic_load_explicit(&SGARLightEstimateOriginal, memory_order_acquire);
    id estimate = original(frame, selector);
    // Class associations are not inherited. Only an exact, supported frame result acquires the backing.
    id neutral = estimate ? objc_getAssociatedObject(object_getClass(estimate), &SGARLightSourceKey) : nil;
    if (neutral) objc_setAssociatedObject(estimate, &SGARLightSourceKey, neutral, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return SGCurrentMode(@"camera") == SGModeNative ? estimate : nil;
}

static id SGARLightReceiver(id estimate) {
    if ((__bridge const void *)estimate != SGARLightCopySource) {
        id neutral = objc_getAssociatedObject(estimate, &SGARLightSourceKey);
        if (neutral && SGCurrentMode(@"camera") != SGModeNative) return neutral;
    }
    return estimate;
}

#define SG_AR_LIGHT_GETTER(type, name) \
    static _Atomic(IMP) name##Original; \
    static type name(id estimate, SEL selector) { \
        type (*original)(id, SEL) = (void *)atomic_load_explicit(&name##Original, memory_order_acquire); \
        id receiver = SGARLightReceiver(estimate); \
        type value = original(receiver, selector); \
        if (receiver == estimate) { \
            receiver = SGARLightReceiver(estimate); \
            if (receiver != estimate) value = original(receiver, selector); \
        } \
        return value; \
    }

SG_AR_LIGHT_GETTER(CGFloat, SGARAmbientIntensity)
SG_AR_LIGHT_GETTER(CGFloat, SGARAmbientTemperature)
SG_AR_LIGHT_GETTER(id, SGARLightDescription)
SG_AR_LIGHT_GETTER(id, SGARLightCoefficients)
SG_AR_LIGHT_GETTER(id, SGARDirectionalLightDescription)
SG_AR_LIGHT_GETTER(id, SGARDirectionalLightCoefficients)
SG_AR_LIGHT_GETTER(CGFloat, SGARPrimaryLightIntensity)
SG_AR_LIGHT_GETTER(simd_float3, SGARPrimaryLightDirection)
#undef SG_AR_LIGHT_GETTER

static _Atomic(IMP) SGARLightEncodeOriginal;
static _Atomic(IMP) SGARDirectionalLightEncodeOriginal;

static void SGARLightEncode(id estimate, SEL selector, NSCoder *coder) {
    // The original encoder reads stored values directly. Choose the receiver
    // before calling the app's coder so both fields come from the same estimate.
    void (*original)(id, SEL, NSCoder *) = (void *)atomic_load_explicit(&SGARLightEncodeOriginal, memory_order_acquire);
    original(SGARLightReceiver(estimate), selector, coder);
}

static void SGARDirectionalLightEncode(id estimate, SEL selector, NSCoder *coder) {
    void (*original)(id, SEL, NSCoder *) = (void *)atomic_load_explicit(&SGARDirectionalLightEncodeOriginal, memory_order_acquire);
    original(SGARLightReceiver(estimate), selector, coder);
}

static id SGARCopyLight(id estimate, SEL selector, NSZone *zone, SGARLightCopier copier) __attribute__((ns_returns_retained));
static id SGARCopyLight(id estimate, SEL selector, NSZone *zone, SGARLightCopier copier) {
    id neutral = objc_getAssociatedObject(estimate, &SGARLightSourceKey);
    if (!neutral) return copier(estimate, selector, zone);
    // A native copier may use the getters. Its copy must still have the source's
    // original backing when the App later returns to native readings.
    const void *previous = SGARLightCopySource;
    SGARLightCopySource = (__bridge const void *)estimate;
    id copy;
    @try { copy = copier(estimate, selector, zone); }
    @finally { SGARLightCopySource = previous; }
    if (copy && copy != estimate && object_getClass(copy) == object_getClass(estimate))
        objc_setAssociatedObject(copy, &SGARLightSourceKey, neutral, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return copy;
}

static id SGARLightCopy(id estimate, SEL selector, NSZone *zone) __attribute__((ns_returns_retained));
static id SGARLightCopy(id estimate, SEL selector, NSZone *zone) {
    SGARLightCopier original = (SGARLightCopier)atomic_load_explicit(&SGARLightCopyOriginal, memory_order_acquire);
    return SGARCopyLight(estimate, selector, zone, original);
}

static id SGARDirectionalLightCopy(id estimate, SEL selector, NSZone *zone) __attribute__((ns_returns_retained));
static id SGARDirectionalLightCopy(id estimate, SEL selector, NSZone *zone) {
    SGARLightCopier original = (SGARLightCopier)atomic_load_explicit(&SGARDirectionalLightCopyOriginal, memory_order_acquire);
    return SGARCopyLight(estimate, selector, zone, original);
}

typedef id (*SGARLightInitializer)(id __attribute__((ns_consumed)), SEL, CGFloat, CGFloat)
    __attribute__((ns_returns_retained));

static Method SGARLightMethod(Class cls, SEL selector, const void *image) {
    Method method = class_getInstanceMethod(cls, selector);
    return method && method != class_getInstanceMethod(class_getSuperclass(cls), selector) &&
        SGARSystemMethodImage(method) == image ? method : NULL;
}

typedef struct { float coefficients[9]; } SGARLightHarmonics;
typedef id (*SGARDirectionalLightInitializer)(id __attribute__((ns_consumed)), SEL, SGARLightHarmonics, CGFloat, CGFloat)
    __attribute__((ns_returns_retained));

static BOOL SGARReadUniformHarmonics(NSData *data, SGARLightHarmonics *basis) {
    SGARLightHarmonics planes[3];
    if (![data isKindOfClass:NSData.class] || data.length != sizeof(planes)) return NO;
    [data getBytes:planes length:sizeof(planes)];
    float constant = planes[0].coefficients[0];
    if (!isfinite(constant)) return NO;
    for (NSUInteger channel = 0; channel < 3; channel++) {
        if (planes[channel].coefficients[0] != constant) return NO;
        for (NSUInteger term = 1; term < 9; term++) if (planes[channel].coefficients[term] != 0.0f) return NO;
    }
    *basis = planes[0];
    return YES;
}

static void SGARConnectDirectionalLight(Class light, ARLightEstimate *ambient, const void *image) {
    id (*readCoefficients)(id, SEL) = (void *)atomic_load_explicit(&SGARLightCoefficientsOriginal, memory_order_acquire);
    Class directional = objc_lookUpClass("ARDirectionalLightEstimate");
    if (!directional || class_getSuperclass(directional) != light ||
        strcmp(class_getImageName(directional) ?: "", class_getImageName(light)) || !readCoefficients) return;

    SEL coefficients = @selector(sphericalHarmonicsCoefficients);
    SEL initializer = sel_registerName("initWithSphericalHarmonics:ambientIntensity:temperature:");
    SEL directionSelector = @selector(primaryLightDirection);
    Method initialize = SGARLightMethod(directional, initializer, image);
    Method direction = SGARLightMethod(directional, directionSelector, image);
    objc_property_t directionProperty = class_getProperty(directional, "primaryLightDirection");
    // The SDK defines the vector return. This runtime omits it from the encoding.
    if (!initialize || strcmp(method_getTypeEncoding(initialize), "@68@0:8{?=[9f]}16d52d60") ||
        !direction || strcmp(method_getTypeEncoding(direction), "16@0:8") || !directionProperty ||
        class_getProperty(light, "primaryLightDirection") == directionProperty) return;

    const struct {
        SEL selector;
        const char *encoding;
        IMP replacement;
        _Atomic(IMP) *original;
    } hooks[] = {
        {coefficients, "@16@0:8", (IMP)SGARDirectionalLightCoefficients, &SGARDirectionalLightCoefficientsOriginal},
        {@selector(primaryLightIntensity), "d16@0:8", (IMP)SGARPrimaryLightIntensity, &SGARPrimaryLightIntensityOriginal},
        {directionSelector, "16@0:8", (IMP)SGARPrimaryLightDirection, &SGARPrimaryLightDirectionOriginal},
        {@selector(description), "@16@0:8", (IMP)SGARDirectionalLightDescription, &SGARDirectionalLightDescriptionOriginal},
        {@selector(encodeWithCoder:), "v24@0:8@16", (IMP)SGARDirectionalLightEncode, &SGARDirectionalLightEncodeOriginal},
        {@selector(copyWithZone:), "@24@0:8^{_NSZone=}16", (IMP)SGARDirectionalLightCopy, &SGARDirectionalLightCopyOriginal},
    };
    for (NSUInteger i = 0; i < sizeof(hooks) / sizeof(*hooks); i++) {
        Method method = SGARLightMethod(directional, hooks[i].selector, image);
        if (!method || strcmp(method_getTypeEncoding(method), hooks[i].encoding)) return;
    }

    SGARLightHarmonics basis, result;
    if (!SGARReadUniformHarmonics(readCoefficients(ambient, coefficients), &basis)) return;
    SGARDirectionalLightInitializer create = (SGARDirectionalLightInitializer)method_getImplementation(initialize);
    ARDirectionalLightEstimate *neutral = create([directional alloc], initializer, basis,
        ambient.ambientIntensity, ambient.ambientColorTemperature);
    if (object_getClass(neutral) != directional || neutral.ambientIntensity != ambient.ambientIntensity ||
        neutral.ambientColorTemperature != ambient.ambientColorTemperature || neutral.primaryLightIntensity != 0.0 ||
        !SGARReadUniformHarmonics(neutral.sphericalHarmonicsCoefficients, &result) ||
        result.coefficients[0] != basis.coefficients[0]) return;
    simd_float3 vector = neutral.primaryLightDirection;
    if (!isfinite(vector.x) || !isfinite(vector.y) || !isfinite(vector.z)) return;

    for (NSUInteger i = 0; i < sizeof(hooks) / sizeof(*hooks); i++) {
        Method method = class_getInstanceMethod(directional, hooks[i].selector);
        if (!SGARInstallPublishedMethod(directional, method, hooks[i].replacement, hooks[i].original)) return;
    }
    objc_setAssociatedObject(directional, &SGARLightSourceKey, neutral, OBJC_ASSOCIATION_RETAIN);
    [SGARHookEntries addObject:@"ARDirectionalLightEstimate retained readings, copy and encoding"];
}

static BOOL SGARConnectRetainedLight(Class frame) {
    Class light = NSClassFromString(@"ARLightEstimate");
    if (!light || class_getSuperclass(light) != NSObject.class) return NO;
    SEL initializer = sel_registerName("initWithAmbientIntensity:temperature:");
    Method initialize = class_getInstanceMethod(light, initializer);
    Dl_info owner = {0};
    const char *lightPath = class_getImageName(light), *framePath = class_getImageName(frame);
    if (!SGARMethodImage(initialize, &owner) || !SGARSystemImagePath(owner.dli_fname) ||
        !lightPath || strcmp(lightPath, owner.dli_fname) || !framePath || strcmp(framePath, owner.dli_fname)) return NO;
    const void *image = owner.dli_fbase;
    const char *initializeArguments[] = {@encode(CGFloat), @encode(CGFloat)};
    if (!SGARMethodMatches(SGARLightMethod(light, initializer, image), @encode(id), 2, initializeArguments) ||
        !SGARMethodMatches(SGARLightMethod(frame, @selector(lightEstimate), image), @encode(id), 0, NULL)) return NO;

    const char *objectArgument[] = {@encode(id)};
    const struct {
        const char *name, *result;
        NSUInteger count;
        IMP replacement;
        _Atomic(IMP) *original;
    } hooks[] = {
        {"ambientIntensity", @encode(CGFloat), 0, (IMP)SGARAmbientIntensity, &SGARAmbientIntensityOriginal},
        {"ambientColorTemperature", @encode(CGFloat), 0, (IMP)SGARAmbientTemperature, &SGARAmbientTemperatureOriginal},
        {"description", @encode(id), 0, (IMP)SGARLightDescription, &SGARLightDescriptionOriginal},
        {"encodeWithCoder:", @encode(void), 1, (IMP)SGARLightEncode, &SGARLightEncodeOriginal},
    };
    for (NSUInteger i = 0; i < sizeof(hooks) / sizeof(hooks[0]); i++) {
        Method method = SGARLightMethod(light, sel_registerName(hooks[i].name), image);
        if (!SGARMethodMatches(method, hooks[i].result, hooks[i].count, objectArgument)) return NO;
    }
    // Some native implementations also expose directional coefficients on the base class.
    SEL coefficients = sel_registerName("sphericalHarmonicsCoefficients");
    Method coefficientsMethod = class_getInstanceMethod(light, coefficients);
    if (coefficientsMethod && !SGARMethodMatches(SGARLightMethod(light, coefficients, image), @encode(id), 0, NULL))
        return NO;
    SEL copySelector = @selector(copyWithZone:);
    Method copyMethod = class_getInstanceMethod(light, copySelector);
    const char *copyArguments[] = {@encode(NSZone *)};
    if (copyMethod && !SGARMethodMatches(SGARLightMethod(light, copySelector, image), @encode(id), 1, copyArguments))
        return NO;

    // The documented neutral light is 1000 lumens at 6500 K.
    SGARLightInitializer create = (SGARLightInitializer)method_getImplementation(initialize);
    ARLightEstimate *neutral = create([light alloc], initializer, 1000.0, 6500.0);
    if (object_getClass(neutral) != light || neutral.ambientIntensity != 1000.0 ||
        neutral.ambientColorTemperature != 6500.0) return NO;
    if (!coefficientsMethod && [neutral respondsToSelector:coefficients]) return NO;
    // The public class does not require NSCopying. Keep a missing copier missing.
    if (!copyMethod && (class_conformsToProtocol(light, @protocol(NSCopying)) || [neutral respondsToSelector:copySelector]))
        return NO;
    for (NSUInteger i = 0; i < sizeof(hooks) / sizeof(hooks[0]); i++) {
        if (!SGARConnectPublished(light, sel_registerName(hooks[i].name), hooks[i].result, hooks[i].count, objectArgument,
            hooks[i].replacement, hooks[i].original)) return NO;
    }
    if (coefficientsMethod && !SGARConnectPublished(light, coefficients, @encode(id), 0, NULL,
        (IMP)SGARLightCoefficients, &SGARLightCoefficientsOriginal)) return NO;
    if (copyMethod) {
        if (!SGARInstallPublishedMethod(light, copyMethod, (IMP)SGARLightCopy, &SGARLightCopyOriginal)) return NO;
        [SGARHookEntries addObject:@"ARLightEstimate copy source tracking"];
    }
    objc_setAssociatedObject(light, &SGARLightSourceKey, neutral, OBJC_ASSOCIATION_RETAIN);
    SGARConnectDirectionalLight(light, neutral, image);
    return YES;
}

#define SG_AR_GETTER(type, name, protectedValue) \
    static _Atomic(IMP) name##Original; \
    static type name(id self, SEL selector) { \
        if (SGCurrentMode(@"camera") != SGModeNative) return protectedValue; \
        type (*original)(id, SEL) = (void *)atomic_load_explicit(&name##Original, memory_order_acquire); \
        type value = original(self, selector); \
        return SGCurrentMode(@"camera") == SGModeNative ? value : protectedValue; \
    }

static _Atomic(IMP) SGARCapturedDepthOriginal;
static id SGARCapturedDepth(id frame, SEL selector) {
    if (SGCurrentMode(@"camera") != SGModeNative) return nil;
    id (*original)(id, SEL) = (void *)atomic_load_explicit(&SGARCapturedDepthOriginal, memory_order_acquire);
    id depth = original(frame, selector);
    if (SGCurrentMode(@"camera") != SGModeNative) return nil;
    SGRememberDepthData(depth);
    return SGCurrentMode(@"camera") == SGModeNative ? depth : nil;
}

static Class SGARSceneDepthClass;
static Class SGARSceneDepthKeysClass;
static Ivar SGARSceneDepthIvar, SGARSmoothedSceneDepthIvar;
static BOOL SGARSceneDepthSourceVerified, SGARSmoothedSceneDepthSourceVerified;
static BOOL SGARSceneDepthKeysCoverCustomAccessors;
static char SGARSceneDepthKey;
static SGARImage *SGARSceneDepthFallback;
static _Atomic(IMP) SGARSceneDepthOriginal, SGARSmoothedSceneDepthOriginal;
static _Atomic(IMP) SGARFrameValueForKeyOriginal;
static _Atomic(IMP) SGARSceneDepthMapOriginal, SGARSceneConfidenceMapOriginal;

static id SGARPublishSceneDepth(id depth, BOOL verifiedSource) {
    if (verifiedSource && depth && object_getClass(depth) == SGARSceneDepthClass) {
        @synchronized (depth) {
            if (!objc_getAssociatedObject(depth, &SGARSceneDepthKey))
                objc_setAssociatedObject(depth, &SGARSceneDepthKey, NSNull.null, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    return SGCurrentMode(@"camera") == SGModeNative ? depth : nil;
}

static id SGARSceneDepth(id frame, SEL selector) {
    if (SGCurrentMode(@"camera") != SGModeNative) return nil;
    id (*original)(id, SEL) = (void *)atomic_load_explicit(&SGARSceneDepthOriginal, memory_order_acquire);
    return SGARPublishSceneDepth(original(frame, selector), SGARSceneDepthSourceVerified);
}

static id SGARSmoothedSceneDepth(id frame, SEL selector) {
    if (SGCurrentMode(@"camera") != SGModeNative) return nil;
    id (*original)(id, SEL) = (void *)atomic_load_explicit(&SGARSmoothedSceneDepthOriginal, memory_order_acquire);
    return SGARPublishSceneDepth(original(frame, selector), SGARSmoothedSceneDepthSourceVerified);
}

static BOOL SGARSceneDepthKeyUsesDirectIvar(Class frame, Ivar ivar) {
    const char *name = ivar_getName(ivar);
    if (class_getInstanceVariable(frame, name) != ivar) return NO;
    NSString *key = @(name);
    // NSObject searches simple getters, including its legacy form, and collection accessors before ivars.
    for (NSString *prefix in @[@"get", @"", @"is", @"_get", @"_", @"countOf"])
        if (class_getInstanceMethod(frame, NSSelectorFromString([prefix stringByAppendingString:key]))) return NO;
    return !class_getInstanceVariable(frame, [[@"_" stringByAppendingString:key] UTF8String]) &&
        !class_getInstanceVariable(frame, [[@"_is" stringByAppendingString:key] UTF8String]);
}

static id SGARFrameValueForKey(id frame, SEL selector, NSString *key) {
    id (*original)(id, SEL, NSString *) = (void *)atomic_load_explicit(&SGARFrameValueForKeyOriginal, memory_order_acquire);
    Ivar ivar;
    if ([key isEqual:@"_sceneDepth"]) ivar = SGARSceneDepthIvar;
    else if ([key isEqual:@"_smoothedSceneDepth"]) ivar = SGARSmoothedSceneDepthIvar;
    else return original(frame, selector, key);
    if (!ivar) return original(frame, selector, key);
    Class actual = object_getClass(frame);
    if (actual != SGARSceneDepthKeysClass && !SGARSceneDepthKeysCoverCustomAccessors) {
        // The inherited KVC accessor must still select the original slot for this key.
        if (class_getInstanceMethod(actual, selector) != class_getInstanceMethod(SGARSceneDepthKeysClass, selector) ||
            class_getClassMethod(actual, @selector(accessInstanceVariablesDirectly)) !=
                class_getClassMethod(SGARSceneDepthKeysClass, @selector(accessInstanceVariablesDirectly)) ||
            !SGARSceneDepthKeyUsesDirectIvar(actual, ivar))
            return original(frame, selector, key);
    }
    if (SGCurrentMode(@"camera") != SGModeNative) return nil;
    return SGARPublishSceneDepth(original(frame, selector, key), YES);
}

static SGARImage *SGARProtectedSceneDepth(id depth) {
    id state = objc_getAssociatedObject(depth, &SGARSceneDepthKey);
    if (!state || SGCurrentMode(@"camera") == SGModeNative) return nil;
    if (state == NSNull.null) @synchronized (depth) {
        state = objc_getAssociatedObject(depth, &SGARSceneDepthKey);
        if (state == NSNull.null) {
            SGARImage *image = [SGARImage new];
            image.buffer = SGCreateMissingDepthMap(kCVPixelFormatType_DepthFloat32);
            state = image.buffer ? image : SGARSceneDepthFallback;
            // Keep the borrowed map valid for the lifetime of the depth object.
            objc_setAssociatedObject(depth, &SGARSceneDepthKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    return state;
}

static CVPixelBufferRef SGARSceneDepthMap(id depth, SEL selector) CF_RETURNS_NOT_RETAINED {
    SGARImage *image = SGARProtectedSceneDepth(depth);
    if (image) return image.buffer;
    CVPixelBufferRef (*original)(id, SEL) = (void *)atomic_load_explicit(&SGARSceneDepthMapOriginal, memory_order_acquire);
    CVPixelBufferRef map = original(depth, selector);
    image = SGARProtectedSceneDepth(depth);
    return image ? image.buffer : map;
}

static CVPixelBufferRef SGARSceneConfidenceMap(id depth, SEL selector) CF_RETURNS_NOT_RETAINED {
    if (objc_getAssociatedObject(depth, &SGARSceneDepthKey) && SGCurrentMode(@"camera") != SGModeNative) return NULL;
    CVPixelBufferRef (*original)(id, SEL) = (void *)atomic_load_explicit(&SGARSceneConfidenceMapOriginal, memory_order_acquire);
    CVPixelBufferRef map = original(depth, selector);
    if (objc_getAssociatedObject(depth, &SGARSceneDepthKey) && SGCurrentMode(@"camera") != SGModeNative) return NULL;
    return map;
}

static IMP SGAROwnImplementationInImage(Class cls, SEL selector, const char *encoding, const char *path) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method == class_getInstanceMethod(class_getSuperclass(cls), selector) ||
        strcmp(method_getTypeEncoding(method), encoding)) return NULL;
    IMP implementation = method_getImplementation(method);
    const void *address = (const void *)implementation;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info info = {0};
    return dladdr(address, &info) && info.dli_fname && !strcmp(info.dli_fname, path) ? implementation : NULL;
}

static IMP SGAROwnSystemImplementation(Class cls, SEL selector, const char *encoding) {
    const char *path = cls ? class_getImageName(cls) : NULL;
    return SGARSystemImagePath(path) ? SGAROwnImplementationInImage(cls, selector, encoding, path) : NULL;
}

static BOOL SGARConnectRetainedSceneDepth(Class frame, Class depth) {
    SEL depthMap = @selector(depthMap), confidenceMap = @selector(confidenceMap);
    const char *buffer = @encode(CVPixelBufferRef);
    const char *mapEncoding = "^{__CVBuffer=}16@0:8";
    if (class_getSuperclass(depth) != NSObject.class) return NO;
    const char *framePath = class_getImageName(frame), *depthPath = class_getImageName(depth);
    if (!SGARSystemImagePath(framePath) || !depthPath) return NO;
    // ARKit can re-export ARDepthData separately from ARFrame. Both map
    // implementations must still belong to the image that owns ARDepthData.
    if (strcmp(depthPath, framePath) &&
        strcmp(depthPath, "/System/Library/PrivateFrameworks/ARKitFoundation.framework/ARKitFoundation") &&
        strcmp(depthPath, "/System/Library/SubFrameworks/ARKitFoundation.framework/ARKitFoundation")) return NO;
    if (!SGAROwnImplementationInImage(depth, depthMap, mapEncoding, depthPath) ||
        !SGAROwnImplementationInImage(depth, confidenceMap, mapEncoding, depthPath)) return NO;
    SGARImage *fallback = [SGARImage new];
    fallback.buffer = SGCreateMissingDepthMap(kCVPixelFormatType_DepthFloat32);
    if (!fallback.buffer ||
        !SGARConnectPublished(depth, depthMap, buffer, 0, NULL, (IMP)SGARSceneDepthMap, &SGARSceneDepthMapOriginal) ||
        !SGARConnectPublished(depth, confidenceMap, buffer, 0, NULL, (IMP)SGARSceneConfidenceMap, &SGARSceneConfidenceMapOriginal)) return NO;
    SGARSceneDepthFallback = fallback;
    SGARSceneDepthClass = depth;
    return YES;
}

typedef struct {
    Ivar scene;
    Ivar smoothed;
} SGARSceneDepthKeys;

static SGARSceneDepthKeys SGARResolveSceneDepthKeys(Class frame) {
    const char *path = class_getImageName(frame);
    Dl_info frameImage = {0};
    if (!SGARSystemImagePath(path) || !dladdr((__bridge const void *)frame, &frameImage) ||
        !frameImage.dli_fname || strcmp(path, frameImage.dli_fname)) return (SGARSceneDepthKeys){0};

    SEL selector = @selector(valueForKey:);
    SEL direct = @selector(accessInstanceVariablesDirectly);
    Method getter = class_getInstanceMethod(frame, selector);
    Method directMethod = class_getClassMethod(frame, direct);
    const char *argument[] = {@encode(id)};
    Ivar scene = class_getInstanceVariable(frame, "_sceneDepth");
    Ivar smoothed = class_getInstanceVariable(frame, "_smoothedSceneDepth");
    if (getter != class_getInstanceMethod(NSObject.class, selector) ||
        directMethod != class_getClassMethod(NSObject.class, direct) ||
        !SGARMethodMatches(getter, @encode(id), 1, argument)) return (SGARSceneDepthKeys){0};
    BOOL sceneTyped = scene && !strcmp(ivar_getTypeEncoding(scene), "@\"ARDepthData\"");
    BOOL smoothedTyped = smoothed && !strcmp(ivar_getTypeEncoding(smoothed), "@\"ARDepthData\"");
    Dl_info getterImage = {0}, directImage = {0};
    BOOL usesFoundationKVC = SGARMethodImage(getter, &getterImage) && SGARMethodImage(directMethod, &directImage) &&
        getterImage.dli_fbase == directImage.dli_fbase && getterImage.dli_fname &&
        !strcmp(getterImage.dli_fname, "/System/Library/Frameworks/Foundation.framework/Foundation") &&
        !strcmp(method_getTypeEncoding(getter), "@24@0:8@16") &&
        !strcmp(method_getTypeEncoding(directMethod), "B16@0:8") &&
        [frame accessInstanceVariablesDirectly];
    Class parent = class_getSuperclass(frame);
    BOOL sceneKey = usesFoundationKVC && sceneTyped && class_getInstanceVariable(parent, "_sceneDepth") != scene &&
        SGARSceneDepthKeyUsesDirectIvar(frame, scene);
    BOOL smoothedKey = usesFoundationKVC && smoothedTyped && class_getInstanceVariable(parent, "_smoothedSceneDepth") != smoothed &&
        SGARSceneDepthKeyUsesDirectIvar(frame, smoothed);
    return (SGARSceneDepthKeys){sceneKey ? scene : NULL, smoothedKey ? smoothed : NULL};
}

static BOOL SGARConnectSceneDepthKeys(Class frame, SGARSceneDepthKeys keys, BOOL coverCustomAccessors) {
    if (!keys.scene && !keys.smoothed) return NO;
    SGARSceneDepthKeysClass = frame;
    SGARSceneDepthIvar = keys.scene;
    SGARSmoothedSceneDepthIvar = keys.smoothed;
    SGARSceneDepthKeysCoverCustomAccessors = coverCustomAccessors;
    const char *argument[] = {@encode(id)};
    return SGARConnectPublished(frame, @selector(valueForKey:), @encode(id), 1, argument, (IMP)SGARFrameValueForKey,
        &SGARFrameValueForKeyOriginal);
}

// Zero is ARKit's documented timestamp when a color frame has no depth sample.
SG_AR_GETTER(NSTimeInterval, SGARCapturedDepthTimestamp, 0.0)
SG_AR_GETTER(id, SGARGrainTexture, nil)
SG_AR_GETTER(float, SGARGrainIntensity, 0.0f)
SG_AR_GETTER(NSTimeInterval, SGARExposureDuration, 0.0)
SG_AR_GETTER(float, SGARExposureOffset, 0.0f)
SG_AR_GETTER(id, SGARRawFeaturePoints, nil)
SG_AR_GETTER(ARWorldMappingStatus, SGARWorldMappingStatus, ARWorldMappingStatusNotAvailable)
SG_AR_GETTER(id, SGARDetectedBody, nil)
SG_AR_GETTER(id, SGARExifData, @{})
SG_AR_GETTER(id, SGAREnvironmentTexture, nil)
SG_AR_GETTER(id, SGARProbeHistogram, nil)
SG_AR_GETTER(float, SGARProbeOpacity, 0.0f)
#undef SG_AR_GETTER

#define SG_AR_BUFFER_GETTER(name) \
    static _Atomic(IMP) name##Original; \
    static CVPixelBufferRef name(id self, SEL selector) CF_RETURNS_NOT_RETAINED { \
        if (SGCurrentMode(@"camera") != SGModeNative) return NULL; \
        CVPixelBufferRef (*original)(id, SEL) = (void *)atomic_load_explicit(&name##Original, memory_order_acquire); \
        CVPixelBufferRef value = original(self, selector); \
        return SGCurrentMode(@"camera") == SGModeNative ? value : NULL; \
    }

SG_AR_BUFFER_GETTER(SGARSegmentation)
SG_AR_BUFFER_GETTER(SGAREstimatedDepth)
#undef SG_AR_BUFFER_GETTER

typedef void (^SGARWorldMapCompletion)(id map, NSError *error);
static _Atomic(IMP) SGARGetWorldMapOriginal;
static dispatch_queue_t (*SGARDelegateQueue)(id, SEL);

static NSError *SGARWorldMapError(void) {
    return [NSError errorWithDomain:@"dev.torrekie.reverie.ar" code:1
        userInfo:@{NSLocalizedDescriptionKey: @"Camera protection is on. A world map is unavailable."}];
}

static void SGARGetWorldMap(id session, SEL selector, SGARWorldMapCompletion completion) {
    if (SGCurrentMode(@"camera") == SGModeNative) {
        void (*original)(id, SEL, SGARWorldMapCompletion) =
            (void *)atomic_load_explicit(&SGARGetWorldMapOriginal, memory_order_acquire);
        if (!completion) {
            original(session, selector, nil);
            return;
        }
        original(session, selector, ^(id map, NSError *error) {
            if (SGCurrentMode(@"camera") == SGModeNative) completion(map, error);
            else completion(nil, SGARWorldMapError());
        });
        return;
    }
    if (!completion) return;
    dispatch_queue_t queue = SGARDelegateQueue(session, sel_registerName("delegateQueue"));
    dispatch_async(queue ?: dispatch_get_main_queue(), ^{ completion(nil, SGARWorldMapError()); });
}

static BOOL SGARConnectWorldMap(void) {
    Class session = NSClassFromString(@"ARSession");
    SEL request = sel_registerName("getCurrentWorldMapWithCompletionHandler:");
    SEL queue = sel_registerName("delegateQueue");
    Method requestMethod = class_getInstanceMethod(session, request);
    Method queueMethod = class_getInstanceMethod(session, queue);
    if (!requestMethod) return NO;

    const void *requestImage = SGARSystemMethodImage(requestMethod);
    if (!requestImage || SGARSystemMethodImage(queueMethod) != requestImage ||
        !SGARMethodMatches(queueMethod, @encode(dispatch_queue_t), 0, NULL)) {
        @synchronized (SGARStatusLock) {
            [SGARHookEntries addObject:@"ARSession world map request or delegate queue implementation is unrecognized"];
        }
        return NO;
    }
    SGARDelegateQueue = (dispatch_queue_t (*)(id, SEL))method_getImplementation(queueMethod);
    const char *completion[] = {"@?"};
    return SGARConnectPublished(session, request, @encode(void), 1, completion,
        (IMP)SGARGetWorldMap, &SGARGetWorldMapOriginal);
}

typedef void (^SGARReferenceObjectCompletion)(ARReferenceObject *, NSError *);
static _Atomic(IMP) SGARCreateReferenceObjectOriginal;
static dispatch_queue_t (*SGARReferenceDelegateQueue)(id, SEL);
static NSErrorDomain SGARReferenceErrorDomain;

static NSError *SGARReferenceObjectError(void) {
    return [NSError errorWithDomain:SGARReferenceErrorDomain code:ARErrorCodeInsufficientFeatures userInfo:nil];
}

static void SGARCreateReferenceObject(id session, SEL selector, simd_float4x4 transform, simd_float3 center,
    simd_float3 extent, SGARReferenceObjectCompletion completion) {
    if (SGCurrentMode(@"camera") == SGModeNative) {
        void (*original)(id, SEL, simd_float4x4, simd_float3, simd_float3, SGARReferenceObjectCompletion) =
            (void *)atomic_load_explicit(&SGARCreateReferenceObjectOriginal, memory_order_acquire);
        if (!completion) {
            original(session, selector, transform, center, extent, nil);
            return;
        }
        original(session, selector, transform, center, extent,
            ^(ARReferenceObject *object, NSError *error) {
                if (object && SGCurrentMode(@"camera") != SGModeNative) completion(nil, SGARReferenceObjectError());
                else completion(object, error);
            });
        return;
    }
    if (!completion) return;
    dispatch_queue_t queue = SGARReferenceDelegateQueue(session, @selector(delegateQueue));
    dispatch_async(queue ?: dispatch_get_main_queue(), ^{ completion(nil, SGARReferenceObjectError()); });
}

static void SGARConnectReferenceObject(void) {
    Class session = NSClassFromString(@"ARSession");
    if (!session || !SGARSystemImagePath(class_getImageName(session))) return;
    SEL selector = sel_registerName("createReferenceObjectWithTransform:center:extent:completionHandler:");
    Method method = class_getInstanceMethod(session, selector);
    Method queue = class_getInstanceMethod(session, @selector(delegateQueue));
    Dl_info requestImage = {0};
    if (!SGARMethodImage(method, &requestImage) || !SGARSystemImagePath(requestImage.dli_fname) ||
        method == class_getInstanceMethod(class_getSuperclass(session), selector) ||
        SGARSystemMethodImage(queue) != requestImage.dli_fbase ||
        !SGARMethodMatches(queue, @encode(dispatch_queue_t), 0, NULL))
        return;
    // The runtime encoding omits the SIMD element types and both vector types.
    // The public declaration for this exact selector supplies those types and the completion contract.
    const char *encoding = "v120@0:8{?=[4]}168096@?112";
    if (strcmp(method_getTypeEncoding(method), encoding)) return;
    // ARKit and ARKitCore can each define the domain. Resolve the request owner's copy.
    void *handle = dlopen(requestImage.dli_fname, RTLD_NOLOAD | RTLD_LAZY | RTLD_LOCAL | RTLD_FIRST);
    const CFStringRef *domain = handle ? dlsym(handle, "ARErrorDomain") : NULL;
    if (!domain) domain = dlsym(SGARFrameworkHandle ?: RTLD_DEFAULT, "ARErrorDomain");
    Dl_info domainImage = {0};
    NSErrorDomain errorDomain = domain && dladdr(domain, &domainImage) &&
        domainImage.dli_fbase == requestImage.dli_fbase ? (__bridge NSString *)*domain : nil;
    if (handle) dlclose(handle);
    if (!errorDomain.length) return;
    SGARReferenceErrorDomain = errorDomain;
    SGARReferenceDelegateQueue = (dispatch_queue_t (*)(id, SEL))method_getImplementation(queue);
    if (SGARInstallPublishedMethod(session, method, (IMP)SGARCreateReferenceObject, &SGARCreateReferenceObjectOriginal)) {
        @synchronized (SGARStatusLock) {
            SGARInstalledCount++;
            [SGARHookEntries addObject:@"Scanned object requests and pending results are protected"];
        }
    }
}

typedef void (^SGARTrackedRaycastUpdate)(NSArray *results);
static _Atomic(IMP) SGARRaycastPredecessor, SGARTrackedRaycastPredecessor, SGARSceneViewRaycastQueryPredecessor;

static NSArray *SGARRaycast(id session, SEL selector, id query) {
    if (SGCurrentMode(@"camera") != SGModeNative) return @[];
    NSArray *(*original)(id, SEL, id) = (void *)atomic_load_explicit(&SGARRaycastPredecessor, memory_order_acquire);
    NSArray *results = original(session, selector, query);
    return SGCurrentMode(@"camera") == SGModeNative ? results : @[];
}

static id SGARTrackedRaycast(id session, SEL selector, id query, SGARTrackedRaycastUpdate update) {
    if (SGCurrentMode(@"camera") != SGModeNative) return nil;
    id (*original)(id, SEL, id, SGARTrackedRaycastUpdate) =
        (void *)atomic_load_explicit(&SGARTrackedRaycastPredecessor, memory_order_acquire);
    if (!update) return original(session, selector, query, nil);
    return original(session, selector, query, ^(NSArray *results) {
        if (SGCurrentMode(@"camera") == SGModeNative) update(results);
    });
}

#define SG_AR_HIT_TEST(name) \
    static _Atomic(IMP) name##Predecessor; \
    static NSArray *name(id self, SEL selector, CGPoint point, NSUInteger types) { \
        if (SGCurrentMode(@"camera") != SGModeNative) return @[]; \
        NSArray *(*original)(id, SEL, CGPoint, NSUInteger) = \
            (void *)atomic_load_explicit(&name##Predecessor, memory_order_acquire); \
        NSArray *results = original(self, selector, point, types); \
        return SGCurrentMode(@"camera") == SGModeNative ? results : @[]; \
    }
SG_AR_HIT_TEST(SGARHitTest)
SG_AR_HIT_TEST(SGARSceneViewHitTest)
SG_AR_HIT_TEST(SGARSpriteViewHitTest)
#undef SG_AR_HIT_TEST

static id SGARSceneViewRaycastQuery(id view, SEL selector, CGPoint point, NSInteger target, NSInteger alignment) {
    if (SGCurrentMode(@"camera") != SGModeNative) return nil;
    id (*original)(id, SEL, CGPoint, NSInteger, NSInteger) =
        (void *)atomic_load_explicit(&SGARSceneViewRaycastQueryPredecessor, memory_order_acquire);
    id query = original(view, selector, point, target, alignment);
    return SGCurrentMode(@"camera") == SGModeNative ? query : nil;
}

static BOOL SGARConnectSurfaceQueries(Class frame) {
    Class session = NSClassFromString(@"ARSession");
    Class sceneView = NSClassFromString(@"ARSCNView");
    Class spriteView = NSClassFromString(@"ARSKView");
    const char *query[] = {@encode(id)};
    const char *tracked[] = {@encode(id), "@?"};
    const char *pointAndTypes[] = {@encode(CGPoint), @encode(NSUInteger)};
    const char *pointTargetAndAlignment[] = {@encode(CGPoint), @encode(NSInteger), @encode(NSInteger)};
    struct {
        Class cls;
        const char *name;
        NSUInteger count;
        const char **arguments;
        IMP replacement;
        _Atomic(IMP) *predecessor;
    } hooks[] = {
        {session, "raycast:", 1, query, (IMP)SGARRaycast, &SGARRaycastPredecessor},
        {session, "trackedRaycast:updateHandler:", 2, tracked, (IMP)SGARTrackedRaycast, &SGARTrackedRaycastPredecessor},
        {frame, "hitTest:types:", 2, pointAndTypes, (IMP)SGARHitTest, &SGARHitTestPredecessor},
        {sceneView, "hitTest:types:", 2, pointAndTypes, (IMP)SGARSceneViewHitTest, &SGARSceneViewHitTestPredecessor},
        {spriteView, "hitTest:types:", 2, pointAndTypes, (IMP)SGARSpriteViewHitTest, &SGARSpriteViewHitTestPredecessor},
        {sceneView, "raycastQueryFromPoint:allowingTarget:alignment:", 3, pointTargetAndAlignment,
            (IMP)SGARSceneViewRaycastQuery, &SGARSceneViewRaycastQueryPredecessor}
    };
    BOOL direct = NO, trackedQuery = NO;
    for (NSUInteger i = 0; i < sizeof(hooks) / sizeof(hooks[0]); i++) {
        SEL selector = sel_registerName(hooks[i].name);
        Method method = class_getInstanceMethod(hooks[i].cls, selector);
        if (!method) continue;
        Class cls = hooks[i].cls;
        BOOL view = cls == sceneView || cls == spriteView;
        BOOL system = view ? SGARSystemViewMethod(cls, selector, method) : SGARSystemMethodImage(method) != NULL;
        if (!system) {
            @synchronized (SGARStatusLock) {
                [SGARHookEntries addObject:[NSString stringWithFormat:@"%s %s: not installed (implementation outside system ARKit)",
                    class_getName(hooks[i].cls), hooks[i].name]];
            }
            continue;
        }
        BOOL installed = SGARConnectPublished(cls, selector, @encode(id), hooks[i].count, hooks[i].arguments,
            hooks[i].replacement, hooks[i].predecessor);
        if (hooks[i].predecessor == &SGARRaycastPredecessor) direct = installed;
        if (hooks[i].predecessor == &SGARTrackedRaycastPredecessor) trackedQuery = installed;
    }
    // Publishing the native implementation alone does not establish protection.
    return direct && trackedQuery;
}

static const char *const SGARDetectionAnchorNames[] = {
    "ARPlaneAnchor", "ARMeshAnchor", "ARFaceAnchor", "ARImageAnchor", "ARObjectAnchor",
    "ARBodyAnchor", "ARAppClipCodeAnchor",
};
static Class SGARDetectionAnchorClasses[sizeof(SGARDetectionAnchorNames) / sizeof(*SGARDetectionAnchorNames)];
static NSUInteger SGARDetectionAnchorCount;
static Class SGARAnchorClass;
static _Atomic(IMP) SGARFrameAnchorsPredecessor;

static BOOL SGARIsDetectionAnchor(id anchor) {
    Class cls = object_getClass(anchor);
    for (NSUInteger i = 0; i < SGARDetectionAnchorCount; i++) {
        if (cls == SGARDetectionAnchorClasses[i]) return YES;
    }
    return NO;
}

static BOOL SGARHideViewAnchor(id anchor) {
    return SGARIsDetectionAnchor(anchor) && SGCurrentMode(@"camera") != SGModeNative;
}

enum {
    SGARSceneNodeRequest = 1u << 0,
    SGARSceneNodeAdded = 1u << 1,
    SGARSceneNodeRemoved = 1u << 2,
    SGARSceneNodeWillUpdate = 1u << 3,
    SGARSceneNodeDidUpdate = 1u << 4,
    SGARSceneNodeCallbackCount = 5,
};

static void SGARObserveSceneAnchorCallback(unsigned callback, BOOL proxy) {
    static atomic_uint observed;
    const unsigned bit = proxy ? callback << SGARSceneNodeCallbackCount : callback;
    if ((atomic_load_explicit(&observed, memory_order_relaxed) & bit) ||
        (atomic_fetch_or_explicit(&observed, bit, memory_order_relaxed) & bit)) return;

    static NSString *const entries[2][SGARSceneNodeCallbackCount] = {
        {@"SceneKit node request through the direct delegate", @"SceneKit node addition through the direct delegate",
         @"SceneKit node removal through the direct delegate", @"SceneKit node will-update through the direct delegate",
         @"SceneKit node did-update through the direct delegate"},
        {@"SceneKit node request through the compatibility proxy", @"SceneKit node addition through the compatibility proxy",
         @"SceneKit node removal through the compatibility proxy", @"SceneKit node will-update through the compatibility proxy",
         @"SceneKit node did-update through the compatibility proxy"},
    };
    @synchronized (SGARStatusLock) {
        [SGARHookEntries addObject:entries[proxy][__builtin_ctz(callback)]];
    }
    SGARPublishStatus();
}

@interface SGARViewAnchorDelegate : NSObject
@property (nonatomic, strong) id target;
@end

@implementation SGARViewAnchorDelegate
- (BOOL)respondsToSelector:(SEL)selector {
    return [_target respondsToSelector:selector];
}
- (id)forwardingTargetForSelector:(SEL)selector {
    return _target;
}

// A nil custom node tells the native AR view to ignore this anchor. App
// delegates that don't provide custom nodes keep the native default behavior.
#define SG_AR_VIEW_NODE_REQUEST(receiver, callback) \
    - (id)receiver:(id)view nodeForAnchor:(id)anchor { \
        if (callback) SGARObserveSceneAnchorCallback(callback, YES); \
        if (SGARHideViewAnchor(anchor)) return nil; \
        return ((id (*)(id, SEL, id, id))objc_msgSend)(_target, _cmd, view, anchor); \
    }
SG_AR_VIEW_NODE_REQUEST(renderer, SGARSceneNodeRequest)
SG_AR_VIEW_NODE_REQUEST(view, 0)
#undef SG_AR_VIEW_NODE_REQUEST

#define SG_AR_VIEW_ANCHOR_EVENT(receiver, name, callback) \
    - (void)receiver:(id)view name:(id)node forAnchor:(id)anchor { \
        if (callback) SGARObserveSceneAnchorCallback(callback, YES); \
        if (!SGARHideViewAnchor(anchor)) \
            ((void (*)(id, SEL, id, id, id))objc_msgSend)(_target, _cmd, view, node, anchor); \
    }
SG_AR_VIEW_ANCHOR_EVENT(renderer, didAddNode, SGARSceneNodeAdded)
SG_AR_VIEW_ANCHOR_EVENT(renderer, willUpdateNode, SGARSceneNodeWillUpdate)
SG_AR_VIEW_ANCHOR_EVENT(renderer, didUpdateNode, SGARSceneNodeDidUpdate)
SG_AR_VIEW_ANCHOR_EVENT(renderer, didRemoveNode, SGARSceneNodeRemoved)
SG_AR_VIEW_ANCHOR_EVENT(view, didAddNode, 0)
SG_AR_VIEW_ANCHOR_EVENT(view, willUpdateNode, 0)
SG_AR_VIEW_ANCHOR_EVENT(view, didUpdateNode, 0)
SG_AR_VIEW_ANCHOR_EVENT(view, didRemoveNode, 0)
#undef SG_AR_VIEW_ANCHOR_EVENT
@end

typedef struct {
    __unsafe_unretained id view;
    const void *image;
    const SGFunctionRange *range;
    __weak id delegate;
    __unsafe_unretained Class delegateClass;
    IMP installedCallbacks[SGARSceneNodeCallbackCount];
    unsigned missingCallbacks;
    unsigned callbacks;
} SGARViewAnchorDelivery;

static _Thread_local SGARViewAnchorDelivery *SGARViewAnchorScope;
static const void *SGARSceneAnchorImage, *SGARSpriteAnchorImage;
static Class SGARDirectSceneAnchorView, SGARDirectSpriteAnchorView;
static SGFunctionRange SGARSceneAddAnchorRange, SGARSceneUpdateAnchorRange, SGARSceneRemoveAnchorRange;
static SGFunctionRange SGARSpriteUpdateAnchorRange;
static _Atomic(IMP) SGARSceneViewDelegatePredecessor, SGARSpriteViewDelegatePredecessor;
static _Atomic(IMP) SGARSceneAddAnchorsPredecessor, SGARSceneUpdateAnchorsPredecessor;
static _Atomic(IMP) SGARSceneRemoveAnchorsPredecessor, SGARSpriteUpdateAnchorsPredecessor;

static const void *SGARAnchorCaller(const void *caller);
static BOOL SGARConnectActualSceneAnchorDelegate(Class cls, SGARViewAnchorDelivery *scope);

static BOOL SGARDirectViewAnchorCaller(const SGARViewAnchorDelivery *scope, const void *caller) {
    uintptr_t address = (uintptr_t)SGARAnchorCaller(caller);
    return scope->range && address >= scope->range->begin && address < scope->range->end;
}

static void SGARWithViewAnchorDelivery(id view, const void *image, const SGFunctionRange *range,
                                      unsigned callbacks, void (^deliver)(void)) {
    SGARViewAnchorDelivery scope = {.view = view, .image = image, .callbacks = callbacks};
    Class directView = callbacks ? SGARDirectSceneAnchorView : SGARDirectSpriteAnchorView;
    if (range->begin && object_getClass(view) == directView) scope.range = range;
    SGARViewAnchorDelivery *previous = SGARViewAnchorScope;
    SGARViewAnchorScope = &scope;
    @try { deliver(); }
    @finally { SGARViewAnchorScope = previous; }
}

static id SGARDelegateForViewAnchorDelivery(id view, id delegate, const void *caller) {
    SGARViewAnchorDelivery *scope = SGARViewAnchorScope;
    if (!scope || scope->view != view) return delegate;
    BOOL direct = SGARDirectViewAnchorCaller(scope, caller);
    if (direct && scope->callbacks) {
        if (!delegate) {
            scope->delegate = nil;
            return nil;
        }
        BOOL connected = SGARConnectActualSceneAnchorDelegate(object_getClass(delegate), scope);
        if (connected || !scope->image) {
            scope->delegate = delegate;
            return delegate;
        }
        // The typed proxy also handles callbacks supplied by forwarding.
        scope->delegate = nil;
        direct = NO;
    }
    if (!delegate) return nil;
    if (!direct) {
        if (!scope->image) return delegate;
#if __has_feature(ptrauth_calls)
        caller = ptrauth_strip(caller, ptrauth_key_return_address);
#endif
        // This fallback covers native reads outside the direct update range.
        Dl_info info = {0};
        if (!dladdr(caller, &info) || info.dli_fbase != scope->image) return delegate;
    }
    // Native code reloads its weak delegate before sending each event.
    SGARViewAnchorDelegate *proxy = [SGARViewAnchorDelegate new];
    proxy.target = delegate;
    return proxy;
}

static id SGARSceneViewDelegate(id view, SEL selector) {
    id (*original)(id, SEL) = (void *)atomic_load_explicit(&SGARSceneViewDelegatePredecessor, memory_order_acquire);
    return SGARDelegateForViewAnchorDelivery(view, original(view, selector), __builtin_return_address(0));
}

static id SGARSpriteViewDelegate(id view, SEL selector) {
    id (*original)(id, SEL) = (void *)atomic_load_explicit(&SGARSpriteViewDelegatePredecessor, memory_order_acquire);
    return SGARDelegateForViewAnchorDelivery(view, original(view, selector), __builtin_return_address(0));
}

static void SGARSceneAddAnchors(id view, SEL selector, NSArray *anchors) {
    void (*original)(id, SEL, NSArray *) = (void *)atomic_load_explicit(&SGARSceneAddAnchorsPredecessor, memory_order_acquire);
    SGARWithViewAnchorDelivery(view, SGARSceneAnchorImage, &SGARSceneAddAnchorRange, SGARSceneNodeRequest | SGARSceneNodeAdded,
        ^{ original(view, selector, anchors); });
}

static void SGARSceneUpdateAnchors(id view, SEL selector, NSArray *anchors, id frame) {
    void (*original)(id, SEL, NSArray *, id) = (void *)atomic_load_explicit(&SGARSceneUpdateAnchorsPredecessor, memory_order_acquire);
    SGARWithViewAnchorDelivery(view, SGARSceneAnchorImage, &SGARSceneUpdateAnchorRange, SGARSceneNodeWillUpdate | SGARSceneNodeDidUpdate,
        ^{ original(view, selector, anchors, frame); });
}

static void SGARSceneRemoveAnchors(id view, SEL selector, NSArray *anchors) {
    void (*original)(id, SEL, NSArray *) = (void *)atomic_load_explicit(&SGARSceneRemoveAnchorsPredecessor, memory_order_acquire);
    SGARWithViewAnchorDelivery(view, SGARSceneAnchorImage, &SGARSceneRemoveAnchorRange, SGARSceneNodeRemoved,
        ^{ original(view, selector, anchors); });
}

static void SGARSpriteUpdateAnchors(id view, SEL selector, NSArray *anchors, id camera) {
    void (*original)(id, SEL, NSArray *, id) = (void *)atomic_load_explicit(&SGARSpriteUpdateAnchorsPredecessor, memory_order_acquire);
    SGARWithViewAnchorDelivery(view, SGARSpriteAnchorImage, &SGARSpriteUpdateAnchorRange, 0,
        ^{ original(view, selector, anchors, camera); });
}

static SGFunctionRange SGARSpriteFrameTask;
static NSHashTable *SGARSpriteBackdropScenes;
static CVPixelBufferRef SGARSpriteBlackBackdrop;

@interface SGARSpriteBackdropCandidate : NSObject
@property (nonatomic, weak) id view;
@property (nonatomic, weak) CAMetalLayer *presentedLayer;
// The two retained texture views own this buffer.
@property (nonatomic, assign) CVPixelBufferRef frame;
@property (nonatomic, strong) NSArray<id<MTLTexture>> *planes;
@property (nonatomic, strong) id blackReplay;
@end
@implementation SGARSpriteBackdropCandidate
@end

@interface SGARSpriteLegacyScene : NSObject
@property (nonatomic) NSUInteger generation;
@property (nonatomic) NSUInteger submissions;
@property (nonatomic, strong) SGARSpriteBackdropCandidate *candidate;
@end
@implementation SGARSpriteLegacyScene
@end

static char SGARSpriteLegacySceneKey;
static NSObject *SGARSpriteLegacyLock;
typedef void (*SGARSpriteBackdropImplementation)(id, SEL, CVPixelBufferRef);
typedef id (*SGARSpriteSceneImplementation)(id, SEL);
typedef void (*SGARSpriteFrameImplementation)(id, SEL, id, id);
typedef void (*SGARSpriteRenderImplementation)(id, SEL, NSTimeInterval, id, id);
static _Atomic(IMP) SGARSpriteBackdropPredecessor, SGARSpriteScenePredecessor;
static _Atomic(IMP) SGARSpriteFramePredecessor, SGARSpriteRenderPredecessor;

static Class SGARSpriteViewClass, SGARSpriteFrameClass;
static const struct mach_header_64 *SGARSpriteProducerImage;
static const struct mach_header_64 *SGARSpriteRendererImage;
static SGResolvedFunctionHook SGARSpriteTextureInstaller;
static Method SGARSpriteNativeSceneView;
static id (*SGARSpriteSessionGetter)(id, SEL);
static id (*SGARSpriteSceneViewGetter)(id, SEL);
static BOOL SGARSpriteProducerInstalled;
static _Atomic BOOL SGARSpriteProducerReady;
static BOOL SGARSpriteRenderInstalled;
static char SGARSpriteFrameOwnersKey;

// Qualified native deliveries read the scene and frame image on the main thread.
static __weak id SGARSpritePendingView, SGARSpritePendingScene, SGARSpritePendingFrame;
static SGFunctionRange SGARSpritePendingRange;
static SGFunctionRange SGARSpriteLastRange;
static CVPixelBufferRef SGARSpritePendingBuffer;
static BOOL SGARSpritePendingNeutral;
static BOOL SGARSpriteOriginReported;

static uintptr_t SGARSpriteCallerAddress(const void *caller) {
#if __has_feature(ptrauth_calls)
    caller = ptrauth_strip(caller, ptrauth_key_return_address);
#endif
    return (uintptr_t)caller;
}

static BOOL SGARSpriteRangeContains(SGFunctionRange range, uintptr_t caller) {
    return caller > range.begin && caller <= range.end;
}

static void SGARSpriteReceiveFrame(id view, SEL selector, id session, id frame) {
    SGARSpriteFrameImplementation original =
        (SGARSpriteFrameImplementation)atomic_load_explicit(&SGARSpriteFramePredecessor, memory_order_acquire);
    if (atomic_load_explicit(&SGARSpriteProducerReady, memory_order_acquire) &&
        object_getClass(view) == SGARSpriteViewClass && object_getClass(frame) == SGARSpriteFrameClass &&
        session && SGARSpriteSessionGetter(view, sel_registerName("session")) == session) {
        @synchronized (frame) {
            NSMapTable *owners = objc_getAssociatedObject(frame, &SGARSpriteFrameOwnersKey);
            if (!owners) {
                owners = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality
                    valueOptions:NSPointerFunctionsStrongMemory];
                objc_setAssociatedObject(frame, &SGARSpriteFrameOwnersKey, owners, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            [owners setObject:@([[owners objectForKey:view] unsignedIntegerValue] + 1) forKey:view];
        }
    }
    original(view, selector, session, frame);
}

static id SGARSpriteCurrentScene(id view, SEL selector) {
    SGARSpriteSceneImplementation original =
        (SGARSpriteSceneImplementation)atomic_load_explicit(&SGARSpriteScenePredecessor, memory_order_acquire);
    id scene = original(view, selector);
    if (!atomic_load_explicit(&SGARSpriteProducerReady, memory_order_acquire) ||
        object_getClass(view) != SGARSpriteViewClass || !scene || !NSThread.isMainThread ||
        class_getInstanceMethod(object_getClass(scene), sel_registerName("view")) != SGARSpriteNativeSceneView) return scene;
    uintptr_t caller = SGARSpriteCallerAddress(__builtin_return_address(0));
    SGFunctionRange range = SGARSpriteLastRange;
    if (!SGARSpriteRangeContains(range, caller)) {
        Dl_info info = {0};
        const void *callInstruction = (const void *)(caller - 1);
        if (!dladdr(callInstruction, &info) || info.dli_fbase != SGARSpriteProducerImage ||
            !SGResolveContainingFunctionRange(SGARSpriteProducerImage, callInstruction, &range)) return scene;
    }
    SGARSpritePendingView = view;
    SGARSpritePendingScene = scene;
    SGARSpritePendingRange = range;
    SGARSpritePendingFrame = nil;
    SGARSpritePendingBuffer = NULL;
    SGARSpritePendingNeutral = NO;
    return scene;
}

static void SGARSpriteObserveFrameImage(id frame, CVPixelBufferRef buffer, BOOL neutral, const void *caller) {
    if (!atomic_load_explicit(&SGARSpriteProducerReady, memory_order_acquire) ||
        !NSThread.isMainThread || !SGARSpriteRangeContains(SGARSpritePendingRange, SGARSpriteCallerAddress(caller))) return;
    id view = SGARSpritePendingView;
    if (!view) return;
    @synchronized (frame) {
        NSMapTable *owners = objc_getAssociatedObject(frame, &SGARSpriteFrameOwnersKey);
        NSUInteger pending = [[owners objectForKey:view] unsignedIntegerValue];
        if (!pending) return;
        if (pending == 1) [owners removeObjectForKey:view];
        else [owners setObject:@(pending - 1) forKey:view];
    }
    SGARSpritePendingFrame = frame;
    SGARSpritePendingBuffer = buffer;
    SGARSpritePendingNeutral = neutral;
}

static id SGARSpriteSubmissionView(id scene, CVPixelBufferRef buffer, uintptr_t caller, BOOL *neutral) {
    if (!atomic_load_explicit(&SGARSpriteProducerReady, memory_order_acquire) || !NSThread.isMainThread ||
        !SGARSpriteRangeContains(SGARSpritePendingRange, caller)) return nil;
    id view = SGARSpritePendingView;
    BOOL matches = view && SGARSpritePendingFrame && SGARSpritePendingScene == scene &&
        SGARSpritePendingBuffer == buffer;
    SGFunctionRange range = SGARSpritePendingRange;
    BOOL deliveredNeutral = SGARSpritePendingNeutral;
    // Consume this read pair before forwarding or calling another native getter.
    SGARSpritePendingRange = (SGFunctionRange){0};
    SGARSpritePendingView = SGARSpritePendingScene = SGARSpritePendingFrame = nil;
    SGARSpritePendingBuffer = NULL;
    SGARSpritePendingNeutral = NO;
    SGARSpriteSceneImplementation sceneGetter =
        (SGARSpriteSceneImplementation)atomic_load_explicit(&SGARSpriteScenePredecessor, memory_order_acquire);
    if (!matches || sceneGetter(view, sel_registerName("scene")) != scene ||
        SGARSpriteSceneViewGetter(scene, sel_registerName("view")) != view) return nil;
    *neutral = deliveredNeutral;
    SGARSpriteLastRange = range;
    if (!SGARSpriteOriginReported) {
        SGARSpriteOriginReported = YES;
        @synchronized (SGARStatusLock) {
            [SGARHookEntries addObject:@"SpriteKit background submission matched the native view and frame"];
        }
        SGARPublishStatus();
    }
    return view;
}

static void SGARSpriteFindLayer(CALayer *layer, CAMetalLayer *__strong *match, BOOL *ambiguous) {
    if ([layer isKindOfClass:CAMetalLayer.class]) {
        if (*match) *ambiguous = YES;
        else *match = (CAMetalLayer *)layer;
        return;
    }
    for (CALayer *child in layer.sublayers) {
        SGARSpriteFindLayer(child, match, ambiguous);
        if (*ambiguous) return;
    }
}

static CAMetalLayer *SGARSpriteLayer(id view) {
    CAMetalLayer *layer = nil;
    BOOL ambiguous = NO;
    SGARSpriteFindLayer([(UIView *)view layer], &layer, &ambiguous);
    return ambiguous ? nil : layer;
}

static id SGARSpriteViewForScene(id scene) {
    SEL viewSelector = sel_registerName("view");
    if (!scene || !atomic_load_explicit(&SGARSpriteProducerReady, memory_order_acquire) ||
        class_getInstanceMethod(object_getClass(scene), viewSelector) != SGARSpriteNativeSceneView) return nil;
    id view = SGARSpriteSceneViewGetter(scene, viewSelector);
    if (object_getClass(view) != SGARSpriteViewClass) return nil;
    SGARSpriteSceneImplementation sceneGetter =
        (SGARSpriteSceneImplementation)atomic_load_explicit(&SGARSpriteScenePredecessor, memory_order_acquire);
    return sceneGetter(view, sel_registerName("scene")) == scene ? view : nil;
}

static SGARSpriteLegacyScene *SGARSpriteBeginLegacySubmission(id scene, NSUInteger *generation,
    id currentView, CAMetalLayer *currentLayer, SGARSpriteBackdropCandidate **replaySource) {
    @synchronized (SGARSpriteLegacyLock) {
        SGARSpriteLegacyScene *state = objc_getAssociatedObject(scene, &SGARSpriteLegacySceneKey);
        if (!state) {
            state = [SGARSpriteLegacyScene new];
            objc_setAssociatedObject(scene, &SGARSpriteLegacySceneKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        SGARSpriteBackdropCandidate *candidate = state.candidate;
        if (replaySource && !state.submissions && currentLayer && candidate.presentedLayer == currentLayer &&
            candidate.view == currentView) {
            // A confirmed App plane stays in place. The draw path masks any
            // retained camera plane without replacing the App's background.
            if (!candidate.frame) return nil;
            *replaySource = candidate;
        }

        // Every nonempty submission, including replay, invalidates the previous presentation.
        state.generation++;
        state.candidate = nil;
        state.submissions++;
        if (generation && state.submissions == 1) *generation = state.generation;
        return state;
    }
}

static void SGARSpriteEndLegacySubmission(SGARSpriteLegacyScene *state, NSUInteger generation,
    SGARSpriteBackdropCandidate *candidate) {
    @synchronized (SGARSpriteLegacyLock) {
        state.submissions--;
        if (candidate && !state.submissions && state.generation == generation) state.candidate = candidate;
    }
}

static void SGARSpriteRender(id view, SEL selector, NSTimeInterval time, id before, id after) {
    SGARSpriteRenderImplementation original =
        (SGARSpriteRenderImplementation)atomic_load_explicit(&SGARSpriteRenderPredecessor, memory_order_acquire);
    id scene = nil;
    CAMetalLayer *layer = nil;
    if (atomic_load_explicit(&SGARSpriteProducerReady, memory_order_acquire) &&
        NSThread.isMainThread && object_getClass(view) == SGARSpriteViewClass) {
        SGARSpriteSceneImplementation sceneGetter =
            (SGARSpriteSceneImplementation)atomic_load_explicit(&SGARSpriteScenePredecessor, memory_order_acquire);
        id current = sceneGetter(view, sel_registerName("scene"));
        if (class_getInstanceMethod(object_getClass(current), sel_registerName("view")) == SGARSpriteNativeSceneView &&
            SGARSpriteSceneViewGetter(current, sel_registerName("view")) == view) {
            scene = current;
            layer = SGARSpriteLayer(view);
        }
    }
    // A nested draw with another view must not inherit the outer texture scope.
    SGARWithSpriteTextureRender(view, scene, layer, ^{ original(view, selector, time, before, after); });
}

static CVPixelBufferRef SGARSpriteProtectedBackdrop(void) {
    // ARKit's main-queue frame block and the settings observer are both main
    // thread clients. Allocate when rendering can use the buffer.
    if (!SGARSpriteBlackBackdrop) {
        SGARSpriteBlackBackdrop = SGARCreateBackdropBlackImage(16, 16);
        if (!SGARSpriteBlackBackdrop) SGARRecordFailure(@"Could not create a SpriteKit camera background");
    }
    return SGARSpriteBlackBackdrop;
}

static CVPixelBufferRef SGARSpriteTagBackdrop(CVPixelBufferRef buffer, id view, id scene,
    BOOL camera, SGARSpriteBackdropPresentation presentation, SGARSpriteBackdropRestore restore) CF_RETURNS_RETAINED {
    BOOL legacy = SGARSpriteBackdropScenes != nil;
    BOOL legacyCamera = legacy && camera;
    if (!SGARPrepareSpriteDraw(SGARSpriteLayer(view), legacy, legacyCamera)) return NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SGARInstallSpriteTextureHooks(SGARSpriteTextureInstaller, SGARSpriteRendererImage);
    });
    return SGARCreateSpriteTextureBuffer(buffer, view, scene, legacyCamera, presentation, restore);
}

static SGARSpriteBackdropPresentation SGARSpriteWatchBackdrop(id scene, SGARSpriteLegacyScene *state,
    SGARSpriteBackdropCandidate *candidate, BOOL camera) {
    __weak id weakScene = scene;
    __weak SGARSpriteLegacyScene *weakState = state;
    __weak SGARSpriteBackdropCandidate *weakCandidate = candidate;
    return ^(CAMetalLayer *layer, CVPixelBufferRef frame, NSArray<id<MTLTexture>> *planes) {
        SGARSpriteBackdropCandidate *current = weakCandidate;
        SGARSpriteLegacyScene *sceneState = weakState;
        id currentScene = weakScene;
        id view = SGARSpriteViewForScene(currentScene);
        if (!view || current.view != view || SGARSpriteLayer(view) != layer) return;
        @synchronized (SGARSpriteLegacyLock) {
            if (sceneState.submissions || sceneState.candidate != current) return;
            if (!camera && frame) {
                // The scene can outlive its ARSKView. The next camera submission registers it again.
                [SGARSpriteBackdropScenes removeObject:currentScene];
                sceneState.candidate = nil;
            } else if (!current.presentedLayer) {
                if (camera && frame) {
                    current.planes = planes;
                    current.frame = frame;
                }
                current.presentedLayer = layer;
            }
        }
    };
}

static CVPixelBufferRef SGARSpriteReplayBackdrop(id scene, id view, SGARSpriteLegacyScene *state,
    SGARSpriteBackdropCandidate *candidate) CF_RETURNS_RETAINED {
    if (candidate.blackReplay) return CVPixelBufferRetain((__bridge CVPixelBufferRef)candidate.blackReplay);
    CVPixelBufferRef frame = candidate.frame;
    NSString *failure;
    CVPixelBufferRef black = SGARCreateBlackImageWithLayout(CVPixelBufferGetWidth(frame), CVPixelBufferGetHeight(frame),
        CVPixelBufferGetPixelFormatType(frame),
        (__bridge CFDictionaryRef)@{(__bridge id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (__bridge id)kCVPixelBufferMetalCompatibilityKey: @YES}, &failure);
    if (!black) return NULL;
    SGARCopyColorAttachments(frame, black);

    __weak id expectedScene = scene;
    __weak SGARSpriteLegacyScene *weakState = state;
    __weak SGARSpriteBackdropCandidate *weakCandidate = candidate;
    CVPixelBufferRef tagged = SGARSpriteTagBackdrop(black, view, scene, NO, nil,
        ^NSArray<id<MTLTexture>> *(id drawView, id drawScene, CAMetalLayer *layer, BOOL presenting) {
            if (!drawView || !layer || !drawScene || drawScene != expectedScene) return nil;
            if (presenting && (!NSThread.isMainThread || SGARSpriteViewForScene(drawScene) != drawView ||
                SGARSpriteLayer(drawView) != layer)) return nil;
            SGARSpriteBackdropCandidate *current = weakCandidate;
            SGARSpriteLegacyScene *sceneState = weakState;
            @synchronized (SGARSpriteLegacyLock) {
                if (!sceneState.submissions && sceneState.candidate == current && current.view == drawView &&
                    current.presentedLayer == layer)
                    return current.planes;
            }
            return nil;
        });
    CVPixelBufferRelease(black);
    candidate.blackReplay = (__bridge id)tagged;
    return tagged;
}

static void SGARSpriteBackdrop(id scene, SEL selector, CVPixelBufferRef buffer) {
    SGARSpriteBackdropImplementation original =
        (SGARSpriteBackdropImplementation)atomic_load_explicit(&SGARSpriteBackdropPredecessor, memory_order_acquire);
    const void *caller = __builtin_return_address(0);
    NSUInteger generation = 0;
    SGARSpriteLegacyScene *state = SGARSpriteBackdropScenes && buffer
        ? SGARSpriteBeginLegacySubmission(scene, &generation, nil, nil, NULL) : nil;
    SGARSpriteBackdropCandidate *candidate = nil;
    CVPixelBufferRef tagged = NULL;
    BOOL submitted = NO;
    @try {
        uintptr_t address = SGARSpriteCallerAddress(caller);
        BOOL neutral = NO;
        id view = SGARSpriteSubmissionView(scene, buffer, address, &neutral);
        BOOL legacy = NO;
        if (SGARSpriteBackdropScenes) {
            if (!view) legacy = SGARSpriteRangeContains(SGARSpriteFrameTask, address);
            if ((view || legacy) && buffer && NSThread.isMainThread) [SGARSpriteBackdropScenes addObject:scene];
        }
        // A rule change between capturedImage and this setter does not turn its
        // synthesized result into an original camera frame for later recovery.
        if (view && buffer && !neutral && SGARSpriteRenderInstalled && SGCurrentMode(@"camera") == SGModeNative) {
            SGARSpriteBackdropPresentation presentation = nil;
            if (generation) {
                candidate = [SGARSpriteBackdropCandidate new];
                candidate.view = view;
                presentation = SGARSpriteWatchBackdrop(scene, state, candidate, YES);
            }
            tagged = SGARSpriteTagBackdrop(buffer, view, scene, YES, presentation, nil);
        } else if (state && generation && !view && !legacy && SGARSpriteRenderInstalled && NSThread.isMainThread &&
            [SGARSpriteBackdropScenes containsObject:scene] && SGIsDirectAppCaller(caller)) {
            id appView = SGARSpriteViewForScene(scene);
            if (appView) {
                candidate = [SGARSpriteBackdropCandidate new];
                candidate.view = appView;
                tagged = SGARSpriteTagBackdrop(buffer, appView, scene, NO,
                    SGARSpriteWatchBackdrop(scene, state, candidate, NO), nil);
            }
        }
        if ((view || legacy) && SGCurrentMode(@"camera") != SGModeNative) {
            buffer = NSThread.isMainThread ? SGARSpriteProtectedBackdrop() : NULL;
            candidate = nil;
        } else if (tagged) buffer = tagged;
        // A missing camera image can become a real black submission. It
        // replaces the old background just like a nonempty incoming buffer.
        if (!state && SGARSpriteBackdropScenes && buffer)
            state = SGARSpriteBeginLegacySubmission(scene, NULL, nil, nil, NULL);
        original(scene, selector, buffer);
        submitted = YES;
    } @finally {
        if (state) SGARSpriteEndLegacySubmission(state, generation, submitted && tagged ? candidate : nil);
        if (tagged) CVPixelBufferRelease(tagged);
    }
}

static void SGARConnectSpriteBackdrop(SGResolvedFunctionHook install) {
    Class view = NSClassFromString(@"ARSKView");
    SEL didUpdate = sel_registerName("session:didUpdateFrame:");
    Method deliverFrame = class_getInstanceMethod(view, didUpdate);
    const char *frameArguments[] = {@encode(id), @encode(id)};
    const struct mach_header_64 *viewImage = SGARViewMethodImage(deliverFrame);
    if (!viewImage || !SGARSystemViewMethod(view, didUpdate, deliverFrame) ||
        !SGARMethodMatches(deliverFrame, @encode(void), 2, frameArguments) ||
        strcmp(method_getTypeEncoding(deliverFrame), "v32@0:8@16@24")) return;

    Class scene = NSClassFromString(@"SKScene");
    SEL selector = sel_registerName("_setBackgroundContentsWithBuffer:");
    Method setter = class_getInstanceMethod(scene, selector);
    const char *argument[] = {@encode(CVPixelBufferRef)};
    Dl_info info = {0};
    if (setter == class_getInstanceMethod(class_getSuperclass(scene), selector) ||
        !SGARMethodMatches(setter, @encode(void), 1, argument) ||
        strcmp(method_getTypeEncoding(setter), "v24@0:8^{__CVBuffer=}16") || !SGARMethodImage(setter, &info) ||
        !info.dli_fname || strcmp(info.dli_fname, "/System/Library/Frameworks/SpriteKit.framework/SpriteKit")) return;
    SGFunctionRange frameTask = SGARSpriteFrameDelivery(deliverFrame, viewImage);

    SEL sceneSelector = sel_registerName("scene"), sessionSelector = sel_registerName("session");
    SEL viewSelector = sel_registerName("view");
    Class parent = class_getSuperclass(view), frame = objc_lookUpClass("ARFrame");
    Method sceneGetter = class_getInstanceMethod(view, sceneSelector);
    Method sessionGetter = class_getInstanceMethod(view, sessionSelector);
    Method viewGetter = class_getInstanceMethod(scene, viewSelector);
    Dl_info sceneOwner = {0}, viewOwner = {0};
    BOOL typedProducer = parent && parent == objc_lookUpClass("SKView") && frame &&
        sceneGetter == class_getInstanceMethod(parent, sceneSelector) &&
        SGARMethodMatches(sceneGetter, @encode(id), 0, NULL) && !strcmp(method_getTypeEncoding(sceneGetter), "@16@0:8") &&
        SGARMethodImage(sceneGetter, &sceneOwner) && sceneOwner.dli_fbase == info.dli_fbase &&
        viewGetter != class_getInstanceMethod(class_getSuperclass(scene), viewSelector) &&
        SGARMethodMatches(viewGetter, @encode(id), 0, NULL) && !strcmp(method_getTypeEncoding(viewGetter), "@16@0:8") &&
        SGARMethodImage(viewGetter, &viewOwner) && viewOwner.dli_fbase == info.dli_fbase &&
        SGARSystemViewMethod(view, sessionSelector, sessionGetter) && SGARViewMethodImage(sessionGetter) == viewImage &&
        !strcmp(method_getTypeEncoding(sessionGetter), "@16@0:8") &&
        SGAROwnSystemImplementation(frame, @selector(capturedImage), "^{__CVBuffer=}16@0:8");
    if (!frameTask.begin && !typedProducer) return;

    if (frameTask.begin) {
        SGARSpriteLegacyLock = [NSObject new];
        SGARSpriteFrameTask = frameTask;
        SGARSpriteBackdropScenes = [NSHashTable hashTableWithOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality];
    }
    if (!SGARConnectPublished(scene, selector, @encode(void), 1, argument,
        (IMP)SGARSpriteBackdrop, &SGARSpriteBackdropPredecessor))
        return;
    if (typedProducer) {
        SGARSpriteViewClass = view;
        SGARSpriteFrameClass = frame;
        SGARSpriteProducerImage = viewImage;
        SGARSpriteNativeSceneView = viewGetter;
        SGARSpriteSessionGetter = (id (*)(id, SEL))method_getImplementation(sessionGetter);
        SGARSpriteSceneViewGetter = (id (*)(id, SEL))method_getImplementation(viewGetter);
        SGARSpriteProducerInstalled =
            SGARConnectPublished(view, sceneSelector, @encode(id), 0, NULL,
                (IMP)SGARSpriteCurrentScene, &SGARSpriteScenePredecessor) &&
            SGARConnectPublished(view, didUpdate, @encode(void), 2, frameArguments,
                (IMP)SGARSpriteReceiveFrame, &SGARSpriteFramePredecessor);
    }
    if (install && SGARSpriteProducerInstalled) {
        SEL renderSelector = sel_registerName("_vsyncRenderForTime:preRender:postRender:");
        Method render = class_getInstanceMethod(parent, renderSelector);
        Dl_info renderImage = {0};
        const char *renderArguments[] = {@encode(NSTimeInterval), "@?", "@?"};
        if (render &&
            render != class_getInstanceMethod(class_getSuperclass(parent), renderSelector) &&
            SGARMethodImage(render, &renderImage) && renderImage.dli_fbase == info.dli_fbase &&
            !strcmp(method_getTypeEncoding(render), "v40@0:8d16@?24@?32") &&
            SGARConnectPublished(parent, renderSelector, @encode(void), 3, renderArguments,
                (IMP)SGARSpriteRender, &SGARSpriteRenderPredecessor)) {
            SGARSpriteRendererImage = info.dli_fbase;
            SGARSpriteTextureInstaller = install;
            SGARSpriteRenderInstalled = YES;
        }
    }
    if (!frameTask.begin) return;
    // The native frame block feeds tracked scene backdrops on the main queue.
    // A nil update leaves the old video behind, so submit black explicitly.
    [NSNotificationCenter.defaultCenter addObserverForName:@"SGConfigurationDidChange" object:nil queue:nil
        usingBlock:^(NSNotification *notification) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (SGCurrentMode(@"camera") == SGModeNative) return;
                NSArray *scenes = SGARSpriteBackdropScenes.allObjects;
                if (!scenes.count) return;
                CVPixelBufferRef black = SGARSpriteProtectedBackdrop();
                if (!black) return;
                SGARSpriteBackdropImplementation original =
                    (SGARSpriteBackdropImplementation)atomic_load_explicit(&SGARSpriteBackdropPredecessor, memory_order_acquire);
                for (id object in scenes) {
                    id view = SGARSpriteViewForScene(object);
                    CAMetalLayer *layer = view ? SGARSpriteLayer(view) : nil;
                    if (SGCurrentMode(@"camera") == SGModeNative) break;
                    NSUInteger generation = 0;
                    SGARSpriteBackdropCandidate *source = nil;
                    SGARSpriteLegacyScene *state = SGARSpriteBeginLegacySubmission(object, &generation, view, layer, &source);
                    if (!state) continue;
                    CVPixelBufferRef tagged = NULL;
                    BOOL forwarded = NO;
                    @try {
                        if (source) tagged = SGARSpriteReplayBackdrop(object, view, state, source);
                        if (SGCurrentMode(@"camera") == SGModeNative) break;
                        original(object, selector, tagged ?: black);
                        forwarded = YES;
                    } @finally {
                        SGARSpriteEndLegacySubmission(state, generation, tagged || !forwarded ? source : nil);
                        if (tagged) CVPixelBufferRelease(tagged);
                    }
                }
            });
        }];
}

static BOOL SGARResolveViewAnchorProducer(Class view, const void *image, SEL selector, NSUInteger count,
                                          SGFunctionRange *range) {
    const char *arguments[] = {@encode(id), @encode(id)};
    Method method = class_getInstanceMethod(view, selector);
    if (method == class_getInstanceMethod(class_getSuperclass(view), selector) ||
        SGARViewMethodImage(method) != image || !SGARMethodMatches(method, @encode(void), count, arguments)) return NO;
    const void *start = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    start = ptrauth_strip(start, ptrauth_key_function_pointer);
#endif
    // A native producer may call a helper to obtain the delegate. Only direct
    // dispatch additionally needs an exact function boundary.
    SGResolveFunctionRanges(image, &start, range, 1);
    return YES;
}

static void SGARConnectViewAnchors(Class view, BOOL scene) {
    if (!SGARDetectionAnchorCount || !SGARViewImagePath(class_getImageName(view))) return;
    Class parent = class_getSuperclass(view);
    Dl_info owner = {0};
    if (parent != objc_lookUpClass(scene ? "SCNView" : "SKView") ||
        !dladdr((__bridge const void *)view, &owner) || !owner.dli_fbase || !SGARViewImagePath(owner.dli_fname)) return;
    Method getter = class_getInstanceMethod(view, @selector(delegate));
    Dl_info getterImage = {0};
    const char *nativeGetterPath = scene ? "/System/Library/Frameworks/SceneKit.framework/SceneKit" :
        "/System/Library/Frameworks/SpriteKit.framework/SpriteKit";
    if (getter != class_getInstanceMethod(parent, @selector(delegate)) ||
        !SGARMethodMatches(getter, @encode(id), 0, NULL) || !SGARMethodImage(getter, &getterImage) ||
        !getterImage.dli_fname || strcmp(getterImage.dli_fname, nativeGetterPath)) return;

    // These public delegate protocols need not be registered by the process.
    // The view itself redeclares its inherited getter with the node delegate type.
    objc_property_t property = class_getProperty(view, "delegate");
    BOOL own = property && property != class_getProperty(parent, "delegate");
    char *type = own ? property_copyAttributeValue(property, "T") : NULL;
    char *weak = own ? property_copyAttributeValue(property, "W") : NULL;
    BOOL typed = type && !strcmp(type, scene ? "@\"<ARSCNViewDelegate>\"" : "@\"NSObject<ARSKViewDelegate>\"");
    BOOL proxy = typed && weak;
    free(weak);
    free(type);

    const char *argument[] = {@encode(id), @encode(id)};
    SEL update = sel_registerName(scene ? "_updateAnchors:frame:" : "_updateAnchors:camera:");
    const void *image = owner.dli_fbase;
    if (scene) {
        SEL add = sel_registerName("_addAnchors:"), remove = sel_registerName("_removeAnchors:");
        BOOL canAdd = SGARResolveViewAnchorProducer(view, image, add, 1, &SGARSceneAddAnchorRange);
        BOOL canUpdate = SGARResolveViewAnchorProducer(view, image, update, 2, &SGARSceneUpdateAnchorRange);
        BOOL canRemove = SGARResolveViewAnchorProducer(view, image, remove, 1, &SGARSceneRemoveAnchorRange);
        proxy = proxy && canAdd && canUpdate && canRemove;
        BOOL directAdd = canAdd && SGARSceneAddAnchorRange.begin;
        BOOL directUpdate = canUpdate && SGARSceneUpdateAnchorRange.begin;
        BOOL directRemove = canRemove && SGARSceneRemoveAnchorRange.begin;
        if (!proxy && !directAdd && !directUpdate && !directRemove) return;
        if (directAdd || directUpdate || directRemove) SGARDirectSceneAnchorView = view;
        if (proxy) SGARSceneAnchorImage = image;
        if (!SGARConnectPublished(view, @selector(delegate), @encode(id), 0, NULL,
            (IMP)SGARSceneViewDelegate, &SGARSceneViewDelegatePredecessor)) return;
        if (proxy || directAdd)
            SGARConnectPublished(view, add, @encode(void), 1, argument,
                (IMP)SGARSceneAddAnchors, &SGARSceneAddAnchorsPredecessor);
        if (proxy || directUpdate)
            SGARConnectPublished(view, update, @encode(void), 2, argument,
                (IMP)SGARSceneUpdateAnchors, &SGARSceneUpdateAnchorsPredecessor);
        if (proxy || directRemove)
            SGARConnectPublished(view, remove, @encode(void), 1, argument,
                (IMP)SGARSceneRemoveAnchors, &SGARSceneRemoveAnchorsPredecessor);
    } else {
        if (!typed || !SGARResolveViewAnchorProducer(view, image, update, 2, &SGARSpriteUpdateAnchorRange)) return;
        BOOL direct = SGARSpriteUpdateAnchorRange.begin && !strcmp(method_getTypeEncoding(getter), "@16@0:8") &&
            !strcmp(method_getTypeEncoding(class_getInstanceMethod(view, update)), "v32@0:8@16@24");
        if (!proxy && !direct) return;
        if (direct) SGARDirectSpriteAnchorView = view;
        if (proxy) SGARSpriteAnchorImage = image;
        if (SGARConnectPublished(view, @selector(delegate), @encode(id), 0, NULL,
            (IMP)SGARSpriteViewDelegate, &SGARSpriteViewDelegatePredecessor)) {
            SGARConnectPublished(view, update, @encode(void), 2, argument,
                (IMP)SGARSpriteUpdateAnchors, &SGARSpriteUpdateAnchorsPredecessor);
        }
    }
}

@interface SGARSceneBackdrop : NSObject
@property (nonatomic) size_t width;
@property (nonatomic) size_t height;
@property (nonatomic, strong) id blackSource;
@end

@implementation SGARSceneBackdrop
@end

static char SGARSceneBackdropKey;
static char SGARSceneBlackSurfaceKey, SGARSceneTextureStorageKey;
static Class SGARSceneBackdropClass;
static Ivar SGARSceneBackdropConsumer;
static Protocol *SGARSceneTextureProtocol;
typedef struct {
    __unsafe_unretained id source;
    CVPixelBufferRef buffer;
} SGARSceneBackdropSubmission;
static _Thread_local const SGARSceneBackdropSubmission *SGARSceneSubmission;
typedef struct {
    const void *engine;
    __unsafe_unretained id renderer;
    __unsafe_unretained id<MTLCommandBuffer> buffer;
} SGARSceneBackdropDraw;
static _Thread_local const SGARSceneBackdropDraw *SGARSceneDraw;
static Protocol *SGARSceneCommandBufferProtocol;
static const void *(*SGARSceneRenderEngineContext)(id, SEL);
static id<MTLCommandBuffer> (*SGARSceneRenderCommandBuffer)(id, SEL);
static _Atomic(IMP) SGARSceneDrawBackdropPredecessor, SGARSceneSubmitBackdropPredecessor;
static _Atomic(IMP) SGARSceneSetBackdropPredecessor, SGARSceneBackdropTexturePredecessor;
typedef id (*SGARSceneBackdropInitializer)(id __attribute__((ns_consumed)), SEL) __attribute__((ns_returns_retained));
static SGARSceneBackdropInitializer SGARSceneBackdropInit;

static void SGARSceneDrawBackdrop(id renderer, SEL selector, const void *image, const void *engine, const void *slot) {
    __typeof__(&SGARSceneDrawBackdrop) original = (__typeof__(&SGARSceneDrawBackdrop))
        atomic_load_explicit(&SGARSceneDrawBackdropPredecessor, memory_order_acquire);
    __attribute__((objc_precise_lifetime)) id<MTLCommandBuffer> buffer;
    if (engine && engine == SGARSceneRenderEngineContext(renderer, sel_registerName("engineContext"))) {
        id<MTLCommandBuffer> current = SGARSceneRenderCommandBuffer(renderer, sel_registerName("currentCommandBuffer"));
        if ([current conformsToProtocol:SGARSceneCommandBufferProtocol]) buffer = current;
    }
    SGARSceneBackdropDraw draw = {engine, renderer, buffer};
    const SGARSceneBackdropDraw *previous = SGARSceneDraw;
    SGARSceneDraw = buffer ? &draw : NULL;
    @try { original(renderer, selector, image, engine, slot); }
    @finally { SGARSceneDraw = previous; }
}

static void SGARSceneSubmitBackdrop(id view, SEL selector, CVPixelBufferRef buffer) {
    __typeof__(&SGARSceneSubmitBackdrop) original = (__typeof__(&SGARSceneSubmitBackdrop))
        atomic_load_explicit(&SGARSceneSubmitBackdropPredecessor, memory_order_acquire);
    // The native method tail-dispatches the same buffer to this view's consumer.
    // Keep the consumer alive through the synchronous call, including reentry.
    __attribute__((objc_precise_lifetime)) id source = object_getIvar(view, SGARSceneBackdropConsumer);
    SGARSceneBackdropSubmission submission = {source, buffer};
    const SGARSceneBackdropSubmission *previous = SGARSceneSubmission;
    SGARSceneSubmission = &submission;
    @try { original(view, selector, buffer); }
    @finally { SGARSceneSubmission = previous; }
}

static void SGARSceneSetBackdrop(id source, SEL selector, CVPixelBufferRef buffer) {
    __typeof__(&SGARSceneSetBackdrop) original = (__typeof__(&SGARSceneSetBackdrop))
        atomic_load_explicit(&SGARSceneSetBackdropPredecessor, memory_order_acquire);
    const SGARSceneBackdropSubmission *submission = SGARSceneSubmission;
    if (!submission || object_getClass(source) != SGARSceneBackdropClass || !buffer ||
        submission->source != source || submission->buffer != buffer) {
        original(source, selector, buffer);
        return;
    }
    size_t width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer);
    // SceneKit's own setter and texture read use this same recursive lock.
    @synchronized (source) {
        SGARSceneBackdrop *backdrop = objc_getAssociatedObject(source, &SGARSceneBackdropKey);
        if (!backdrop) {
            backdrop = [SGARSceneBackdrop new];
            objc_setAssociatedObject(source, &SGARSceneBackdropKey, backdrop, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (backdrop.width != width || backdrop.height != height) {
            backdrop.width = width;
            backdrop.height = height;
            backdrop.blackSource = nil;
        }
        original(source, selector, buffer);
    }
}

static BOOL SGARSceneKeepTextureStorage(id blackSource, id<MTLTexture> texture) {
    if (!SGARSceneTextureProtocol || ![texture conformsToProtocol:SGARSceneTextureProtocol]) return NO;
    IOSurfaceRef surface = (__bridge IOSurfaceRef)objc_getAssociatedObject(blackSource, &SGARSceneBlackSurfaceKey);
    if (!surface || texture.iosurface != surface) return NO;

    // Outside a background draw the caller owns the texture's lifetime. Keep
    // the same surface in use without retaining the source that caches it.
    @synchronized (blackSource) {
        id storage = objc_getAssociatedObject(texture, &SGARSceneTextureStorageKey);
        if (storage) return CVPixelBufferGetIOSurface((__bridge CVPixelBufferRef)storage) == surface;
        CVPixelBufferRef buffer = NULL;
        if (CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surface, NULL, &buffer) != kCVReturnSuccess)
            return NO;
        BOOL matches = CVPixelBufferGetIOSurface(buffer) == surface;
        if (matches) objc_setAssociatedObject(texture, &SGARSceneTextureStorageKey,
            (__bridge id)buffer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CVPixelBufferRelease(buffer);
        return matches;
    }
}

static id SGARSceneBackdropTexture(id source, SEL selector, void *context, const void *sampler, double *nextFrameTime) {
    __typeof__(&SGARSceneBackdropTexture) original = (__typeof__(&SGARSceneBackdropTexture))
        atomic_load_explicit(&SGARSceneBackdropTexturePredecessor, memory_order_acquire);
    SGARSceneBackdrop *backdrop = objc_getAssociatedObject(source, &SGARSceneBackdropKey);
    id nativeTexture = nil;
    BOOL readNative = !backdrop || SGCurrentMode(@"camera") == SGModeNative;
    if (readNative) {
        nativeTexture = original(source, selector, context, sampler, nextFrameTime);
        if (SGCurrentMode(@"camera") == SGModeNative) return nativeTexture;
        // A first AR submission can start while the renderer reads the source.
        if (!backdrop) backdrop = objc_getAssociatedObject(source, &SGARSceneBackdropKey);
        if (!backdrop) return nativeTexture;
    }

    __attribute__((objc_precise_lifetime)) id blackSource;
    for (;;) {
        @synchronized (source) {
            if (SGCurrentMode(@"camera") != SGModeNative) {
                blackSource = backdrop.blackSource;
                if (blackSource) break;
                CVPixelBufferRef black = SGARCreateBackdropBlackImage(backdrop.width, backdrop.height);
                if (!black) black = SGARCreateBackdropBlackImage(2, 2);
                if (black) {
                    @try {
                        blackSource = SGARSceneBackdropInit([SGARSceneBackdropClass alloc], @selector(init));
                        if (object_getClass(blackSource) == SGARSceneBackdropClass) {
                            __typeof__(&SGARSceneSetBackdrop) setPixelBuffer = (__typeof__(&SGARSceneSetBackdrop))
                                atomic_load_explicit(&SGARSceneSetBackdropPredecessor, memory_order_acquire);
                            setPixelBuffer(blackSource, sel_registerName("setPixelBuffer:"), black);
                            objc_setAssociatedObject(blackSource, &SGARSceneBlackSurfaceKey,
                                (__bridge id)CVPixelBufferGetIOSurface(black), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                            backdrop.blackSource = blackSource;
                        } else blackSource = nil;
                    } @finally {
                        CVPixelBufferRelease(black);
                    }
                }
                if (SGCurrentMode(@"camera") != SGModeNative) break;
            }
        }
        // The native getter takes the same lock. If it has already run, use
        // its result and the frame time it wrote. Only one new read is possible.
        if (readNative) return nativeTexture;
        nativeTexture = original(source, selector, context, sampler, nextFrameTime);
        readNative = YES;
    }
    if (!blackSource) {
        SGARRecordFailure(@"Could not create a SceneKit camera background");
        return nil;
    }
    id texture = original(blackSource, selector, context, sampler, nextFrameTime);
    if (!texture) return nil;
    const SGARSceneBackdropDraw *draw = SGARSceneDraw;
    id<MTLCommandBuffer> buffer = draw && draw->engine == context ? draw->buffer : nil;
    if (buffer && buffer == SGARSceneRenderCommandBuffer(draw->renderer, sel_registerName("currentCommandBuffer")) &&
        buffer.status <= MTLCommandBufferStatusEnqueued) {
        // A size change or view teardown may drop the source's IOSurface use
        // count. Keep this generation alive for every command that uses it.
        __block id sourceUntilComplete = blackSource;
        __block id textureUntilComplete = texture;
        [buffer addCompletedHandler:^(__unused id<MTLCommandBuffer> completed) {
            __attribute__((objc_precise_lifetime)) id source = sourceUntilComplete;
            __attribute__((objc_precise_lifetime)) id boundTexture = textureUntilComplete;
            textureUntilComplete = nil;
            sourceUntilComplete = nil;
            (void)source;
            (void)boundTexture;
        }];
        return texture;
    }
    if (SGARSceneKeepTextureStorage(blackSource, texture)) return texture;
    SGARRecordFailure(@"Could not retain the SceneKit camera background surface");
    return nil;
}

static const struct mach_header_64 *SGARSceneBackdropMethodImage(Method method) {
    Dl_info info = {0};
    if (!SGARMethodImage(method, &info) || !info.dli_fname ||
        strcmp(info.dli_fname, "/System/Library/Frameworks/SceneKit.framework/SceneKit")) return NULL;
    return info.dli_fbase;
}

static BOOL SGARConnectSceneBackdropDraw(const struct mach_header_64 *image) {
    Class renderer = objc_lookUpClass("SCNMTLRenderContext"), parent = class_getSuperclass(renderer);
    SEL draw = sel_registerName("renderVideoBackground:engineContext:slot:");
    SEL engine = sel_registerName("engineContext"), command = sel_registerName("currentCommandBuffer");
    Method render = class_getInstanceMethod(renderer, draw);
    Method context = class_getInstanceMethod(renderer, engine);
    Method buffer = class_getInstanceMethod(renderer, command);
    const char encoding[] = "v40@0:8^{__C3DImageProxy={__CFRuntimeBase=QAQ}{?=^?^?^?^?}^vC}16"
        "^{__C3DEngineContext=}24^{__C3DEffectSlot={__CFRuntimeBase=QAQ}{C3DColor4=(?=[4f]{?=ffff})}"
        "^v(?=^{__C3DImage}^v^{__C3DImageProxy}^{__C3DTexture})b8b1b1b1b4c^{__C3DTextureSampler}^(C3DMatrix4x4)fi^v}32";
    if (SGARSceneBackdropMethodImage(render) != image || SGARSceneBackdropMethodImage(context) != image ||
        SGARSceneBackdropMethodImage(buffer) != image || render == class_getInstanceMethod(parent, draw) ||
        context == class_getInstanceMethod(parent, engine) || buffer == class_getInstanceMethod(parent, command) ||
        strcmp(method_getTypeEncoding(render), encoding) ||
        strcmp(method_getTypeEncoding(context), "^{__C3DEngineContext=}16@0:8") ||
        strcmp(method_getTypeEncoding(buffer), "@16@0:8")) return NO;

    SGARSceneCommandBufferProtocol = objc_getProtocol("MTLCommandBuffer");
    if (!SGARSceneCommandBufferProtocol) return NO;
    SGARSceneRenderEngineContext = (const void *(*)(id, SEL))method_getImplementation(context);
    SGARSceneRenderCommandBuffer = (id<MTLCommandBuffer> (*)(id, SEL))method_getImplementation(buffer);
    return SGARInstallPublishedMethod(renderer, render, (IMP)SGARSceneDrawBackdrop, &SGARSceneDrawBackdropPredecessor);
}

static Ivar SGARSceneBackdropConsumerIvar(Class view, Class source, Method submit, Method setter) {
    Class viewParent = class_getSuperclass(view);
    Class sourceParent = class_getSuperclass(source);
    if (viewParent != objc_lookUpClass("SCNView") || sourceParent != objc_lookUpClass("SCNTextureSource")) return NULL;
    const Class sceneClasses[] = {viewParent, source, sourceParent};
    for (NSUInteger i = 0; i < sizeof(sceneClasses) / sizeof(*sceneClasses); i++) {
        const char *path = class_getImageName(sceneClasses[i]);
        if (!path || strcmp(path, "/System/Library/Frameworks/SceneKit.framework/SceneKit")) return NULL;
    }
    Dl_info implementation = {0};
    if (!SGARMethodImage(submit, &implementation) || strcmp(class_getImageName(view), implementation.dli_fname))
        return NULL;

    const char *name = "_captureDeviceOutputConsumer";
    Ivar consumer = class_getInstanceVariable(view, name);
    if (!consumer || consumer == class_getInstanceVariable(viewParent, name) ||
        strcmp(ivar_getTypeEncoding(consumer), "@\"<SCNCaptureDeviceOutputConsumer>\"")) return NULL;

    Protocol *protocol = objc_getProtocol("SCNCaptureDeviceOutputConsumer");
    if (!protocol || !class_conformsToProtocol(source, protocol)) return NULL;
    struct objc_method_description declaration = protocol_getMethodDescription(protocol, method_getName(setter), YES, YES);
    const char pixelBufferABI[] = "v24@0:8^{__CVBuffer=}16";
    if (!declaration.types || strcmp(declaration.types, pixelBufferABI) ||
        strcmp(method_getTypeEncoding(submit), pixelBufferABI) ||
        strcmp(method_getTypeEncoding(setter), pixelBufferABI)) return NULL;
    return consumer;
}

static void SGARConnectSceneBackdrop(Class view) {
    Class source = NSClassFromString(@"SCNCaptureDeviceOutputConsumerSource");
    Class parent = class_getSuperclass(source);
    SEL submit = sel_registerName("_renderCapturedPixelBuffer:");
    SEL set = sel_registerName("setPixelBuffer:");
    SEL create = @selector(init);
    SEL configure = sel_registerName("initWithOptions:");
    SEL texture = sel_registerName("metalTextureWithEngineContext:textureSampler:nextFrameTime:");
    Method submitMethod = class_getInstanceMethod(view, submit);
    Method setMethod = class_getInstanceMethod(source, set);
    Method createMethod = class_getInstanceMethod(source, create);
    Method configureMethod = class_getInstanceMethod(source, configure);
    Method textureMethod = class_getInstanceMethod(source, texture);
    Method parentTexture = class_getInstanceMethod(parent, texture);
    const struct mach_header_64 *image = SGARSceneBackdropMethodImage(textureMethod);
    const char *pixelArgument[] = {@encode(CVPixelBufferRef)};
    const char *objectArgument[] = {@encode(id)};
    if (!image || !SGARSystemViewMethod(view, submit, submitMethod) ||
        !SGARMethodMatches(submitMethod, @encode(void), 1, pixelArgument) ||
        SGARSceneBackdropMethodImage(setMethod) != image || SGARSceneBackdropMethodImage(createMethod) != image ||
        SGARSceneBackdropMethodImage(configureMethod) != image || SGARSceneBackdropMethodImage(parentTexture) != image ||
        setMethod == class_getInstanceMethod(parent, set) || createMethod == class_getInstanceMethod(parent, create) ||
        configureMethod == class_getInstanceMethod(parent, configure) || textureMethod == parentTexture ||
        !SGARMethodMatches(setMethod, @encode(void), 1, pixelArgument) ||
        strcmp(method_getTypeEncoding(createMethod), "@16@0:8") ||
        !SGARMethodMatches(configureMethod, @encode(id), 1, objectArgument)) return;
    // SceneKit's declaration and consumer override agree on the complete ABI.
    // Forward both opaque pointers without reading or storing their contents.
    const char encoding[] = "@40@0:8^{__C3DEngineContext=}16"
        "^{__C3DTextureSampler={__CFRuntimeBase=QAQ}iiiiii{C3DColor4=(?=[4f]{?=ffff})}fCiQ}24^d32";
    if (strcmp(method_getTypeEncoding(textureMethod), encoding) ||
        strcmp(method_getTypeEncoding(parentTexture), encoding)) return;

    Ivar consumer = SGARSceneBackdropConsumerIvar(view, source, submitMethod, setMethod);
    if (!consumer) return;
    SGARSceneTextureProtocol = objc_getProtocol("MTLTexture");
    if (!SGARConnectSceneBackdropDraw(image) && !SGARSceneTextureProtocol) return;
    SGARSceneBackdropConsumer = consumer;
    SGARSceneBackdropClass = source;
    SGARSceneBackdropInit = (SGARSceneBackdropInitializer)method_getImplementation(createMethod);
    if (!SGARConnectPublished(source, set, @encode(void), 1, pixelArgument, (IMP)SGARSceneSetBackdrop,
            &SGARSceneSetBackdropPredecessor) ||
        !SGARInstallPublishedMethod(source, textureMethod, (IMP)SGARSceneBackdropTexture,
            &SGARSceneBackdropTexturePredecessor)) return;
    if (SGARConnectPublished(view, submit, @encode(void), 1, pixelArgument, (IMP)SGARSceneSubmitBackdrop,
            &SGARSceneSubmitBackdropPredecessor)) {
        @synchronized (SGARStatusLock) {
            [SGARHookEntries addObject:@"SceneKit camera background texture masked when drawn"];
            SGARInstalledCount++;
        }
    }
}

static NSArray *SGARVisibleAnchors(NSArray *anchors) {
    NSMutableArray *visible = nil;
    NSUInteger count = anchors.count;
    for (NSUInteger i = 0; i < count; i++) {
        id anchor = anchors[i];
        if (SGARIsDetectionAnchor(anchor)) {
            if (!visible) visible = [[anchors subarrayWithRange:NSMakeRange(0, i)] mutableCopy];
        } else {
            [visible addObject:anchor];
        }
    }
    return visible ? [visible copy] : anchors;
}

static NSArray *SGARFrameAnchors(id frame, SEL selector) {
    IMP predecessor = atomic_load_explicit(&SGARFrameAnchorsPredecessor, memory_order_acquire);
    NSArray *anchors = ((NSArray *(*)(id, SEL))predecessor)(frame, selector);
    return SGCurrentMode(@"camera") == SGModeNative ? anchors : SGARVisibleAnchors(anchors);
}

static NSArray<NSString *> *SGARResolveDetectionAnchors(void) {
    SGARAnchorClass = objc_lookUpClass("ARAnchor");
    // App-created anchors can share a frame with detections. Probes and
    // geographic anchors have public placement APIs, so their class does not
    // distinguish their origin.
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSUInteger i = 0; i < sizeof(SGARDetectionAnchorNames) / sizeof(*SGARDetectionAnchorNames); i++) {
        const char *name = SGARDetectionAnchorNames[i];
        Class cls = objc_lookUpClass(name);
        if (cls && SGARSystemImagePath(class_getImageName(cls))) {
            SGARDetectionAnchorClasses[SGARDetectionAnchorCount++] = cls;
            [names addObject:@(name)];
        }
    }
    return names;
}

static void SGARConnectFrameAnchors(Class frame, NSArray<NSString *> *names) {
    SEL selector = sel_registerName("anchors");
    Method method = class_getInstanceMethod(frame, selector);
    if (!method) return;
    if (method == class_getInstanceMethod(class_getSuperclass(frame), selector) ||
        !SGARSystemImagePath(class_getImageName(frame)) || !SGARSystemMethodImage(method)) {
        @synchronized (SGARStatusLock) {
            [SGARHookEntries addObject:@"ARFrame anchors: not installed (implementation outside system ARFrame)"];
        }
        return;
    }
    if (SGARDetectionAnchorCount &&
        SGARConnectPublished(frame, selector, @encode(id), 0, NULL, (IMP)SGARFrameAnchors, &SGARFrameAnchorsPredecessor)) {
        @synchronized (SGARStatusLock) {
            [SGARHookEntries addObject:[@"Protected frame anchor classes: " stringByAppendingString:[names componentsJoinedByString:@", "]]];
        }
    }
}

@interface SGARAnchorInput : NSObject
@property(nonatomic, weak) id delegate;
@property(nonatomic) NSUInteger count;
@end
@implementation SGARAnchorInput
@end

typedef struct {
    __unsafe_unretained id session;
    SEL callback;
    __unsafe_unretained NSMapTable<id, SGARAnchorInput *> *pending;
    __unsafe_unretained NSArray *anchors;
} SGARSyncAnchorEvent;

static _Thread_local const SGARSyncAnchorEvent *SGARSyncAnchorScope;
static Class SGARAnchorSessionClass;
static const struct mach_header_64 *SGARAnchorDelegateImage;
static const void *SGARAnchorForwardingImage;
static _Atomic(IMP) SGARSessionDelegatePredecessor;
static _Atomic(IMP) SGARAnchorEventPredecessors[3];
static NSObject *SGARAnchorDelegateLock;
static NSMutableDictionary<NSNumber *, NSValue *> *SGARAnchorCallerRanges;
static NSMutableDictionary<NSValue *, NSNumber *> *SGARPreparedAnchorDelegates;
static pthread_key_t SGARAnchorReadKey;
static atomic_uint SGARTypedAnchorEvents;

@interface SGARAnchorReadContext : NSObject
@property(nonatomic, weak) id session;
@property(nonatomic, weak) id target;
@property(nonatomic, weak) id forwardedTarget;
@property(nonatomic) SEL forwardedSelector;
@property(nonatomic) SGFunctionRange caller;
@property(nonatomic) uintptr_t readAddress;
@property(nonatomic) uintptr_t forwardedAddress;
@property(nonatomic) NSUInteger revision;
- (void)clear;
@end
@implementation SGARAnchorReadContext
- (void)clear {
    self.session = nil;
    self.target = nil;
    self.forwardedTarget = nil;
    self.forwardedSelector = NULL;
    self.caller = (SGFunctionRange){0};
    self.readAddress = 0;
    self.forwardedAddress = 0;
    self.revision++;
}
@end

@interface SGARAnchorDelegateEntry : NSObject {
@public
    IMP original;
}
@property(nonatomic) IMP replacement;
@property(nonatomic) SEL selector;
@property(nonatomic) BOOL sourceObserved;
@property(nonatomic) Class delegateClass;
@property(nonatomic) Method ownedMethod;
@property(nonatomic) IMP displacedImplementation;
@property(atomic) IMP publishedOriginal;
@end
@implementation SGARAnchorDelegateEntry
@end

static NSMutableArray<SGARAnchorDelegateEntry *> *SGARAnchorDelegateEntries;

static void SGARDestroyAnchorReadContext(void *context) { CFRelease(context); }

static const void *SGARAnchorCaller(const void *caller) {
#if __has_feature(ptrauth_calls)
    caller = ptrauth_strip(caller, ptrauth_key_return_address);
#endif
    return caller ? (const uint8_t *)caller - 1 : NULL;
}

static BOOL SGARAnchorSignatureMatches(NSMethodSignature *signature) {
    if (signature.numberOfArguments != 4 || strcmp(signature.methodReturnType, @encode(void)) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    for (NSUInteger i = 2; i < 4; i++) {
        const char *argument = [signature getArgumentTypeAtIndex:i];
        if (argument[0] != '@' || argument[1] == '?') return NO;
    }
    return YES;
}

enum {
    SGARAnchorEventCount = 3,
    SGARFullForwardingIndex = SGARAnchorEventCount,
    SGARFastForwardingIndex,
    SGARAnchorMethodCount
};

static const SEL *SGARAnchorCallbacks(void) {
    static SEL callbacks[SGARAnchorMethodCount];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        callbacks[0] = @selector(session:didAddAnchors:);
        callbacks[1] = @selector(session:didUpdateAnchors:);
        callbacks[2] = @selector(session:didRemoveAnchors:);
        callbacks[SGARFullForwardingIndex] = @selector(forwardInvocation:);
        callbacks[SGARFastForwardingIndex] = @selector(forwardingTargetForSelector:);
    });
    return callbacks;
}

static BOOL SGARAnchorCallbackEnabled(SEL callback, unsigned events) {
    const SEL *callbacks = SGARAnchorCallbacks();
    for (NSUInteger kind = 0; kind < SGARAnchorEventCount; kind++) {
        if (callbacks[kind] == callback) return (events & (1u << kind)) != 0;
    }
    return NO;
}

static SGARObserverDispatch SGARAnchorDispatches[SGARAnchorEventCount];
static char SGARAnchorInputKeys[SGARAnchorEventCount];

static BOOL SGARAnchorNativeCaller(const void *caller) {
    Dl_info image = {0};
    return caller && dladdr(caller, &image) && image.dli_fbase == SGARAnchorDelegateImage;
}

static SGFunctionRange SGARAnchorFunction(const void *caller) {
    SGFunctionRange range = {0};
    NSNumber *key = @((uintptr_t)caller);
    @synchronized (SGARAnchorDelegateLock) {
        NSValue *cached = SGARAnchorCallerRanges[key];
        if (cached) [cached getValue:&range];
        else if (SGResolveContainingFunctionRange(SGARAnchorDelegateImage, caller, &range))
            SGARAnchorCallerRanges[key] = [NSValue valueWithBytes:&range objCType:@encode(SGFunctionRange)];
    }
    return range;
}

// Some ARSession implementations rebuild the array and send it from a
// different function. Track the inputs by identity, separately for each
// session and event. Neither the array nor any of its anchors is retained.
static NSMapTable *SGARRememberAnchorInputs(id session, NSUInteger kind, NSArray *anchors) {
    if (SGARAnchorDispatches[kind].original || ![anchors isKindOfClass:NSArray.class] || !anchors.count) return nil;
    const void *key = &SGARAnchorInputKeys[kind];
    NSMapTable<id, SGARAnchorInput *> *inputs = objc_getAssociatedObject(session, key);
    if (!inputs) {
        @synchronized (SGARAnchorDelegateLock) {
            inputs = objc_getAssociatedObject(session, key);
            if (!inputs) {
                inputs = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality
                                                valueOptions:NSPointerFunctionsStrongMemory];
                objc_setAssociatedObject(session, key, inputs, OBJC_ASSOCIATION_RETAIN);
            }
        }
    }
    @synchronized (inputs) {
        for (id anchor in anchors) {
            if (object_getClass(anchor) != SGARAnchorClass && !SGARIsDetectionAnchor(anchor)) continue;
            SGARAnchorInput *input = [inputs objectForKey:anchor];
            if (!input) {
                input = [SGARAnchorInput new];
                [inputs setObject:input forKey:anchor];
            }
            input.count++;
            input.delegate = nil;
        }
    }
    return inputs;
}

// A dispatcher can read the delegate before enqueueing and send on a
// different thread. Only bind reads made inside the corresponding event.
static void SGARBindAnchorInputs(id session, id delegate) {
    const SGARSyncAnchorEvent *scope = SGARSyncAnchorScope;
    if (!scope || scope->session != session || !scope->pending) return;
    @synchronized (scope->pending) {
        for (id anchor in scope->anchors) [scope->pending objectForKey:anchor].delegate = delegate;
    }
}

static BOOL SGARTakeAnchorInputs(id session, SEL callback, NSArray *anchors, id requiredDelegate) {
    const SEL *callbacks = SGARAnchorCallbacks();
    NSUInteger kind = 0;
    while (kind < SGARAnchorEventCount && callbacks[kind] != callback) kind++;
    if (kind == SGARAnchorEventCount || SGARAnchorDispatches[kind].original) return NO;
    NSMapTable<id, SGARAnchorInput *> *inputs = objc_getAssociatedObject(session, &SGARAnchorInputKeys[kind]);
    if (!inputs || ![anchors isKindOfClass:NSArray.class]) return NO;
    BOOL matched = NO;
    @synchronized (inputs) {
        for (id anchor in anchors) {
            if (object_getClass(anchor) != SGARAnchorClass && !SGARIsDetectionAnchor(anchor)) continue;
            SGARAnchorInput *input = [inputs objectForKey:anchor];
            if (!input || (requiredDelegate && input.delegate != requiredDelegate)) return NO;
            matched = YES;
        }
        // A partial match must not consume entries for a different send.
        for (id anchor in anchors) {
            SGARAnchorInput *input = [inputs objectForKey:anchor];
            if (input && --input.count == 0) [inputs removeObjectForKey:anchor];
        }
    }
    return matched;
}

static BOOL SGARAnchorSendMatches(SGARAnchorReadContext *context, id target, SEL callback, const void *caller) {
    uintptr_t address = (uintptr_t)SGARAnchorCaller(caller);
    if (!address || !context.session) return NO;
    if (context.forwardedSelector) {
        if (context.forwardedTarget != target || context.forwardedSelector != callback ||
            context.forwardedAddress != address) return NO;
    } else if (context.target != target) return NO;
    if (address >= context.caller.begin && address < context.caller.end) return YES;
    return SGARAnchorNativeCaller((const void *)address) && SGARAnchorFunction((const void *)address).begin;
}

static BOOL SGARConsumeAnchorRead(id target, id session, SEL callback, const void *caller, NSArray *anchors) {
    const SGARSyncAnchorEvent *synchronous = SGARSyncAnchorScope;
    if (synchronous && synchronous->session == session && synchronous->callback == callback) return NO;
    SGARAnchorReadContext *context = (__bridge id)pthread_getspecific(SGARAnchorReadKey);
    const void *site = SGARAnchorCaller(caller);
    if (context.session == session && SGARAnchorSendMatches(context, target, callback, caller)) {
        BOOL same = (uintptr_t)site >= context.caller.begin && (uintptr_t)site < context.caller.end;
        // Consume before App code, including a super call or a reentrant event.
        [context clear];
        return SGARTakeAnchorInputs(session, callback, anchors, nil) || same;
    }
    return SGARAnchorNativeCaller(site) && SGARAnchorFunction(site).begin &&
        SGARTakeAnchorInputs(session, callback, anchors, target);
}

static unsigned SGARFindAnchorCallbacks(Class cls, const SEL *selectors, NSUInteger selectorCount,
                                         unsigned missing, Method *callbacks) {
    unsigned found = 0;
    for (Class owner = cls; owner && missing; owner = class_getSuperclass(owner)) {
        unsigned count = 0;
        Method *methods = class_copyMethodList(owner, &count);
        for (unsigned i = 0; i < count && missing; i++) {
            SEL selector = method_getName(methods[i]);
            for (NSUInteger event = 0; event < selectorCount; event++) {
                unsigned bit = 1u << event;
                if ((missing & bit) && selectors[event] == selector) {
                    callbacks[event] = methods[i];
                    missing &= ~bit;
                    found |= bit;
                    break;
                }
            }
        }
        free(methods);
    }
    return found;
}

static BOOL SGARHideDirectSceneAnchor(id target, id view, id anchor, unsigned callback, const void *caller) {
    SGARViewAnchorDelivery *scope = SGARViewAnchorScope;
    if (!scope || scope->view != view || scope->delegate != target || !(scope->callbacks & callback) ||
        !SGARDirectViewAnchorCaller(scope, caller)) return NO;
    SGARObserveSceneAnchorCallback(callback, NO);
    return SGARHideViewAnchor(anchor);
}

static BOOL SGARSceneUsesDefaultOptionalLookup(Class cls) {
    Class root = NSObject.class;
    Class owner = cls;
    while (owner && owner != root) owner = class_getSuperclass(owner);
    if (!owner) return NO;

    // NSObject's query looks up the selector on [self class] and can invoke
    // its resolver. Check all three before treating a missing method as absent.
    const struct { Class cls; Class root; SEL selector; } methods[] = {
        {cls, root, @selector(class)},
        {cls, root, @selector(respondsToSelector:)},
        {object_getClass(cls), object_getClass(root), @selector(resolveInstanceMethod:)},
    };
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(*methods); i++) {
        SEL selector = methods[i].selector;
        Method method = class_getInstanceMethod(methods[i].cls, selector);
        Dl_info image = {0};
        if (method != class_getInstanceMethod(methods[i].root, selector) ||
            !SGARMethodImage(method, &image) || !image.dli_fname ||
            strcmp(image.dli_fname, "/usr/lib/libobjc.A.dylib")) return NO;
    }
    return YES;
}

static BOOL SGARConnectActualSceneAnchorDelegate(Class cls, SGARViewAnchorDelivery *scope) {
    static NSMutableArray<SGARAnchorDelegateEntry *> *entries;
    const SEL selectors[SGARSceneNodeCallbackCount] = {@selector(renderer:nodeForAnchor:), @selector(renderer:didAddNode:forAnchor:),
        @selector(renderer:didRemoveNode:forAnchor:), @selector(renderer:willUpdateNode:forAnchor:),
        @selector(renderer:didUpdateNode:forAnchor:)};
    const char *arguments[] = {@encode(id), @encode(id), @encode(id)};
    if (scope->delegateClass != cls) {
        scope->delegateClass = cls;
        scope->missingCallbacks = scope->callbacks;
        memset(scope->installedCallbacks, 0, sizeof(scope->installedCallbacks));
    }

    unsigned connected = 0;
    for (NSUInteger i = 0; i < SGARSceneNodeCallbackCount; i++) {
        IMP expected = scope->installedCallbacks[i];
        if (!expected) continue;
        unsigned callback = 1u << i;
        Method current = class_getInstanceMethod(cls, selectors[i]);
        if (current && method_getImplementation(current) == expected) connected |= callback;
        else {
            // The optional-method query can replace an implementation in place.
            scope->installedCallbacks[i] = NULL;
            scope->missingCallbacks |= callback;
        }
    }
    if (!scope->missingCallbacks) return connected == scope->callbacks;
    @synchronized (SGARViewAnchorDelegate.class) {
        if (!entries) entries = [NSMutableArray new];
        Method callbacks[SGARSceneNodeCallbackCount] = {0};
        // Inspect declarations without resolving optional methods ahead of the native query.
        unsigned found = SGARFindAnchorCallbacks(cls, selectors, SGARSceneNodeCallbackCount, scope->missingCallbacks, callbacks);
        scope->missingCallbacks &= ~found;
        for (NSUInteger i = 0; i < SGARSceneNodeCallbackCount; i++) {
            unsigned callback = 1u << i;
            if (!(found & callback)) continue;
            SEL selector = selectors[i];
            BOOL request = i == 0;
            Method method = class_getInstanceMethod(cls, selector);
            if (!SGARMethodMatches(method, request ? @encode(id) : @encode(void), request ? 2 : 3, arguments)) continue;
            IMP current = method_getImplementation(method);
            for (SGARAnchorDelegateEntry *entry in entries) {
                if (entry.selector == selector && entry.replacement == current) {
                    connected |= callback;
                    scope->installedCallbacks[i] = current;
                    break;
                }
            }
            if (connected & callback) continue;

            SGARAnchorDelegateEntry *entry = [SGARAnchorDelegateEntry new];
            entry.selector = selector;
            // The delegate may already be receiving other events on a different queue.
            entry.publishedOriginal = current;
            if (request) {
                entry.replacement = imp_implementationWithBlock(^id(id target, id view, id anchor) {
                    if (SGARHideDirectSceneAnchor(target, view, anchor, callback, __builtin_return_address(0))) return nil;
                    return ((id (*)(id, SEL, id, id))entry.publishedOriginal)(target, selector, view, anchor);
                });
            } else {
                entry.replacement = imp_implementationWithBlock(^(id target, id view, id node, id anchor) {
                    if (!SGARHideDirectSceneAnchor(target, view, anchor, callback, __builtin_return_address(0)))
                        ((void (*)(id, SEL, id, id, id))entry.publishedOriginal)(target, selector, view, node, anchor);
                });
            }
            if (SGInstallInstanceHook(cls, selector, entry.replacement, &entry->original)) {
                entry.publishedOriginal = entry->original;
                [entries addObject:entry];
                Method installed = class_getInstanceMethod(cls, selector);
                if (installed && method_getImplementation(installed) == entry.replacement) {
                    connected |= callback;
                    scope->installedCallbacks[i] = entry.replacement;
                }
            } else imp_removeBlock(entry.replacement);
        }
    }
    if (connected == scope->callbacks) return YES;
    // SceneKit creates its default node when the delegate has no node factory.
    return scope->callbacks == (SGARSceneNodeRequest | SGARSceneNodeAdded) &&
        connected == SGARSceneNodeAdded && (scope->missingCallbacks & SGARSceneNodeRequest) &&
        SGARSceneUsesDefaultOptionalLookup(cls);
}

static const void *SGARAnchorForwardingCaller(void) __attribute__((noinline));
static const void *SGARAnchorForwardingCaller(void) {
    void *frames[10];
    int count = backtrace(frames, sizeof(frames) / sizeof(*frames));
    Dl_info wrapper = {0};
    if (!count || !dladdr(SGARAnchorCaller(frames[0]), &wrapper)) return NULL;
    BOOL inForwarding = NO, prep = NO;
    for (int i = 1; i < count; i++) {
        Dl_info frame = {0};
        if (!dladdr(SGARAnchorCaller(frames[i]), &frame)) return NULL;
        if (!inForwarding && frame.dli_fbase == wrapper.dli_fbase) continue;
        if (frame.dli_fbase == SGARAnchorForwardingImage) {
            inForwarding = YES;
            prep = frame.dli_sname && !strcmp(frame.dli_sname, "_CF_forwarding_prep_0");
            continue;
        }
        // The native forwarding trampoline must return straight to ARKit.
        return prep && frame.dli_fbase == SGARAnchorDelegateImage ? frames[i] : NULL;
    }
    return NULL;
}

static BOOL SGARAnchorDelegateMethodConnected(Class cls, Method method, IMP current, BOOL reuse) {
    SEL selector = method_getName(method);
    for (SGARAnchorDelegateEntry *known in SGARAnchorDelegateEntries) {
        if (known.selector != selector) continue;
        if (known.replacement == current) return YES;
        if (reuse && known.delegateClass == cls && known.ownedMethod == method &&
            known.displacedImplementation == current) {
            // This wrapper already owns the predecessor for this class-local implementation.
            method_setImplementation(method, known.replacement);
            return YES;
        }
    }
    return NO;
}

static SGARAnchorDelegateEntry *SGARAnchorMethodEntry(Class cls, Method method, IMP current) {
    SGARAnchorDelegateEntry *entry = [SGARAnchorDelegateEntry new];
    entry.selector = method_getName(method);
    entry.delegateClass = cls;
    entry.displacedImplementation = current;
    unsigned count = 0;
    Method *declared = class_copyMethodList(cls, &count);
    for (unsigned j = 0; j < count; j++) {
        if (declared[j] == method) { entry.ownedMethod = method; break; }
    }
    free(declared);
    entry.publishedOriginal = current;
    return entry;
}

static SGARAnchorDelegateEntry *SGARAnchorForwardingEntry(Class cls, Method method, SEL selector, const char *encoding) {
    if (!method || method == class_getInstanceMethod(NSObject.class, selector) ||
        method == class_getInstanceMethod(NSProxy.class, selector) || strcmp(method_getTypeEncoding(method), encoding)) return nil;
    IMP current = method_getImplementation(method);
    if (SGARAnchorDelegateMethodConnected(cls, method, current, YES)) return nil;
    return SGARAnchorMethodEntry(cls, method, current);
}

static void SGARInstallSessionAnchorEntry(Class cls, SGARAnchorDelegateEntry *entry) {
    // The delegate can receive a message before the hook backend reports its predecessor.
    if (SGInstallInstanceHook(cls, entry.selector, entry.replacement, &entry->original)) {
        entry.publishedOriginal = entry->original;
        [SGARAnchorDelegateEntries addObject:entry];
    } else imp_removeBlock(entry.replacement);
}

static void SGARConnectFullAnchorForwarding(Class cls, Method method) {
    SEL forward = @selector(forwardInvocation:);
    SGARAnchorDelegateEntry *entry = SGARAnchorForwardingEntry(cls, method, forward, "v24@0:8@16");
    if (!entry) return;
    entry.replacement = imp_implementationWithBlock(^(id target, NSInvocation *invocation) {
        __attribute__((objc_precise_lifetime)) NSArray *visible = nil;
        if (object_getClass(invocation) == NSInvocation.class && invocation.target == target) {
            SEL callback = invocation.selector;
            unsigned events = atomic_load_explicit(&SGARTypedAnchorEvents, memory_order_acquire);
            if (SGARAnchorCallbackEnabled(callback, events) && SGARAnchorSignatureMatches(invocation.methodSignature)) {
                __unsafe_unretained id session = nil;
                [invocation getArgument:&session atIndex:2];
                __unsafe_unretained id anchors = nil;
                [invocation getArgument:&anchors atIndex:3];
                if (SGARConsumeAnchorRead(target, session, callback, SGARAnchorForwardingCaller(), anchors) &&
                    SGCurrentMode(@"camera") != SGModeNative) {
                    if ([anchors isKindOfClass:NSArray.class]) {
                        visible = SGARVisibleAnchors(anchors);
                        if (visible != anchors) {
                            if (!visible.count) return;
                            [invocation setArgument:&visible atIndex:3];
                        }
                    }
                }
            }
        }
        ((void (*)(id, SEL, NSInvocation *))entry.publishedOriginal)(target, forward, invocation);
    });
    SGARInstallSessionAnchorEntry(cls, entry);
}

static void SGARConnectActualAnchorDelegate(Class cls, unsigned events, BOOL rereadAfterQuery);

static void SGARConnectFastAnchorForwarding(Class cls, Method method) {
    SEL forward = @selector(forwardingTargetForSelector:);
    SGARAnchorDelegateEntry *entry = SGARAnchorForwardingEntry(cls, method, forward, "@24@0:8:16");
    if (!entry) return;
    entry.replacement = imp_implementationWithBlock(^id(id target, SEL callback) {
        SGARAnchorReadContext *context = (__bridge id)pthread_getspecific(SGARAnchorReadKey);
        unsigned events = atomic_load_explicit(&SGARTypedAnchorEvents, memory_order_acquire);
        const void *caller = NULL;
        NSUInteger revision = context.revision;
        if (!SGARSyncAnchorScope && (context.forwardedSelector ? context.forwardedTarget : context.target) == target &&
            SGARAnchorCallbackEnabled(callback, events)) caller = SGARAnchorForwardingCaller();
        // Fast forwarding has no arguments yet. Check the actual anchors
        // when the forwarded message reaches its recipient.
        BOOL native = SGARAnchorSendMatches(context, target, callback, caller);
        id recipient = ((id (*)(id, SEL, SEL))entry.publishedOriginal)(target, forward, callback);
        if (native && revision == context.revision && recipient && recipient != target) {
            // Keep the weak delegate identity and rebind only this native send.
            SGARConnectActualAnchorDelegate(object_getClass(recipient), events, YES);
            context.forwardedTarget = recipient;
            context.forwardedSelector = callback;
            context.forwardedAddress = (uintptr_t)SGARAnchorCaller(caller);
        }
        return recipient;
    });
    SGARInstallSessionAnchorEntry(cls, entry);
}

static void SGARConnectActualAnchorDelegate(Class cls, unsigned events, BOOL rereadAfterQuery) {
    @synchronized (SGARAnchorDelegateLock) {
        NSValue *identity = [NSValue valueWithPointer:(__bridge const void *)cls];
        NSNumber *prepared = SGARPreparedAnchorDelegates[identity];
        unsigned discovered = prepared.unsignedIntValue;
        unsigned missing = events & ~discovered;
        if (prepared && !rereadAfterQuery) return;

        const SEL *selectors = SGARAnchorCallbacks();
        Method callbacks[SGARAnchorMethodCount] = {0};
        // A query can install forwarding instead of declaring the optional method.
        // Look up both during the same walk, without invoking the App's resolver.
        unsigned lookup = missing;
        if (missing && SGARAnchorForwardingImage)
            lookup |= (1u << SGARFullForwardingIndex) | (1u << SGARFastForwardingIndex);
        unsigned found = SGARFindAnchorCallbacks(cls, selectors, SGARAnchorMethodCount, lookup, callbacks) & missing;
        if (!prepared || found) SGARPreparedAnchorDelegates[identity] = @(discovered | found);
        if (found != missing) {
            SGARConnectFullAnchorForwarding(cls, callbacks[SGARFullForwardingIndex]);
            SGARConnectFastAnchorForwarding(cls, callbacks[SGARFastForwardingIndex]);
        }
        // The native query may also replace a previously discovered implementation.
        unsigned recheck = rereadAfterQuery ? events & discovered : 0;
        for (NSUInteger i = 0; i < SGARAnchorEventCount; i++) {
            unsigned bit = 1u << i;
            SEL selector = selectors[i];
            Method method = (recheck & bit) ? class_getInstanceMethod(cls, selector) : callbacks[i];
            if (!method) continue;
            IMP current = method_getImplementation(method);
            if (SGARAnchorDelegateMethodConnected(cls, method, current, (recheck & bit) != 0) ||
                !SGARAnchorSignatureMatches([NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)])) continue;
            SGARAnchorDelegateEntry *entry = SGARAnchorMethodEntry(cls, method, current);
            entry.replacement = imp_implementationWithBlock(^(id target, id session, NSArray *anchors) {
                const void *caller = __builtin_return_address(0);
                NSArray *visible = anchors;
                BOOL matched = SGARConsumeAnchorRead(target, session, selector, caller, anchors);
                if (matched) {
                    BOOL publish = NO;
                    @synchronized (SGARStatusLock) {
                        if (!entry.sourceObserved) {
                            entry.sourceObserved = YES;
                            [SGARHookEntries addObject:[NSString stringWithFormat:@"Native delegate callback source observed: %s %s",
                                class_getName(cls), sel_getName(selector)]];
                            publish = YES;
                        }
                    }
                    if (publish) SGARPublishStatus();
                }
                if (matched && SGCurrentMode(@"camera") != SGModeNative && [anchors isKindOfClass:NSArray.class]) {
                    visible = SGARVisibleAnchors(anchors);
                    if (visible != anchors && !visible.count) return;
                }
                ((void (*)(id, SEL, id, NSArray *))entry.publishedOriginal)(target, selector, session, visible);
            });
            SGARInstallSessionAnchorEntry(cls, entry);
        }
    }
}

static void SGARTrackAnchorDelegateRead(id session, id delegate, const void *returnAddress) {
    unsigned events = atomic_load_explicit(&SGARTypedAnchorEvents, memory_order_acquire);
    if (!events) return;
    const void *caller = SGARAnchorCaller(returnAddress);
    if (!SGARAnchorNativeCaller(caller)) return;
    SGARAnchorReadContext *context = (__bridge id)pthread_getspecific(SGARAnchorReadKey);
    if (!delegate) {
        SGARBindAnchorInputs(session, nil);
        [context clear];
        return;
    }
    SGFunctionRange range = SGARAnchorFunction(caller);
    if (!range.begin) {
        SGARBindAnchorInputs(session, nil);
        [context clear];
        return;
    }
    SGARBindAnchorInputs(session, delegate);
    // The native dispatcher reads the weak delegate slot again after its
    // optional-method query. The query can add a method or replace the delegate.
    BOOL rereadAfterQuery = !SGARSyncAnchorScope && context.session == session &&
        context.caller.begin == range.begin && context.readAddress != (uintptr_t)caller;
    SGARConnectActualAnchorDelegate(object_getClass(delegate), events, rereadAfterQuery);
    if (!context) {
        context = [SGARAnchorReadContext new];
        pthread_setspecific(SGARAnchorReadKey, (__bridge_retained void *)context);
    }
    [context clear];
    context.session = session;
    context.target = delegate;
    context.caller = range;
    context.readAddress = (uintptr_t)caller;
}

static id SGARSessionAnchorDelegate(id session, SEL selector) {
    id (*original)(id, SEL) = (void *)atomic_load_explicit(&SGARSessionDelegatePredecessor, memory_order_acquire);
    id delegate = original(session, selector);
    SGARTrackAnchorDelegateRead(session, delegate, __builtin_return_address(0));
    return delegate;
}

static void SGARConnectSessionDelegateOverride(Class cls, SEL event) {
    Class session = SGARAnchorSessionClass;
    if (cls == session || class_getInstanceMethod(cls, event) != class_getInstanceMethod(session, event)) return;
    SEL delegate = @selector(delegate);
    @synchronized (SGARAnchorDelegateLock) {
        Method method = class_getInstanceMethod(cls, delegate);
        if (!method || method == class_getInstanceMethod(session, delegate)) return;

        // Keep an inherited override in its declaring class, including when it calls super.
        Class owner = cls;
        for (Class parent = class_getSuperclass(owner);
             parent && class_getInstanceMethod(parent, delegate) == method;
             parent = class_getSuperclass(owner))
            owner = parent;
        IMP current = method_getImplementation(method);
        if (SGARAnchorDelegateMethodConnected(owner, method, current, YES) ||
            !SGARMethodMatches(method, @encode(id), 0, NULL)) return;

        SGARAnchorDelegateEntry *entry = [SGARAnchorDelegateEntry new];
        entry.selector = delegate;
        entry.delegateClass = owner;
        entry.ownedMethod = method;
        entry.displacedImplementation = current;
        entry.publishedOriginal = current;
        entry.replacement = imp_implementationWithBlock(^id(id target) {
            id result = ((id (*)(id, SEL))entry.publishedOriginal)(target, delegate);
            SGARTrackAnchorDelegateRead(target, result, __builtin_return_address(0));
            return result;
        });
        SGARInstallSessionAnchorEntry(owner, entry);
    }
}

static void SGARObserveAnchorEvent(id session, SEL selector, NSArray *anchors, NSUInteger kind) {
    unsigned events = atomic_load_explicit(&SGARTypedAnchorEvents, memory_order_acquire);
    void (*original)(id, SEL, NSArray *) = (void *)atomic_load_explicit(&SGARAnchorEventPredecessors[kind], memory_order_acquire);
    NSMapTable *pending = nil;
    if (events & (1u << kind)) {
        SGARConnectSessionDelegateOverride(object_getClass(session), selector);
        pending = SGARRememberAnchorInputs(session, kind, anchors);
    }
    const SGARSyncAnchorEvent scope = {session, SGARAnchorCallbacks()[kind], pending, anchors};
    const SGARSyncAnchorEvent *previous = SGARSyncAnchorScope;
    SGARSyncAnchorScope = &scope;
    @try { original(session, selector, anchors); }
    @finally { SGARSyncAnchorScope = previous; }
}
static void SGARObserveAddedAnchors(id session, SEL selector, NSArray *anchors) { SGARObserveAnchorEvent(session, selector, anchors, 0); }
static void SGARObserveUpdatedAnchors(id session, SEL selector, NSArray *anchors) { SGARObserveAnchorEvent(session, selector, anchors, 1); }
static void SGARObserveRemovedAnchors(id session, SEL selector, NSArray *anchors) { SGARObserveAnchorEvent(session, selector, anchors, 2); }

static BOOL SGARConnectTypedAnchorDelegates(void) {
    Class session = NSClassFromString(@"ARSession");
    if (!SGARDetectionAnchorCount || !SGARSystemImagePath(class_getImageName(session))) return NO;
    Method getter = class_getInstanceMethod(session, @selector(delegate));
    const struct mach_header_64 *image = SGARSystemMethodImage(getter);
    if (!image || getter == class_getInstanceMethod(class_getSuperclass(session), @selector(delegate)) ||
        !SGARMethodMatches(getter, @encode(id), 0, NULL)) return NO;
    const char *names[] = {"_sessionDidAddAnchors:", "_sessionDidUpdateAnchors:", "_sessionDidRemoveAnchors:"};
    IMP replacements[] = {(IMP)SGARObserveAddedAnchors, (IMP)SGARObserveUpdatedAnchors, (IMP)SGARObserveRemovedAnchors};
    const char *argument[] = {@encode(id)};
    unsigned installed = 0;
    for (NSUInteger i = 0; i < 3; i++) {
        SEL selector = sel_registerName(names[i]);
        Method method = class_getInstanceMethod(session, selector);
        if (method == class_getInstanceMethod(class_getSuperclass(session), selector) ||
            SGARSystemMethodImage(method) != image || !SGARMethodMatches(method, @encode(void), 1, argument)) continue;
        if (SGARConnectPublished(session, selector, @encode(void), 1, argument, replacements[i],
                &SGARAnchorEventPredecessors[i])) installed |= 1u << i;
    }
    if (!installed || pthread_key_create(&SGARAnchorReadKey, SGARDestroyAnchorReadContext)) return NO;
    SGARAnchorDelegateImage = image;
    Dl_info invocation = {0};
    if (dladdr((__bridge const void *)NSInvocation.class, &invocation) && invocation.dli_fname &&
        !strcmp(invocation.dli_fname, "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"))
        SGARAnchorForwardingImage = invocation.dli_fbase;
    SGARAnchorDelegateLock = [NSObject new];
    SGARAnchorCallerRanges = [NSMutableDictionary dictionary];
    SGARAnchorDelegateEntries = [NSMutableArray array];
    SGARPreparedAnchorDelegates = [NSMutableDictionary dictionary];
    if (!SGARConnectPublished(session, @selector(delegate), @encode(id), 0, NULL, (IMP)SGARSessionAnchorDelegate,
            &SGARSessionDelegatePredecessor)) {
        pthread_key_delete(SGARAnchorReadKey);
        return NO;
    }
    // A callback requires its own synchronous observer exclusion and the native delegate read.
    SGARAnchorSessionClass = session;
    atomic_store_explicit(&SGARTypedAnchorEvents, installed, memory_order_release);
    return YES;
}

static BOOL SGARImageSlide(const struct mach_header_64 *image, intptr_t *slide) {
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        if ((const void *)_dyld_get_image_header(i) == image) {
            *slide = _dyld_get_image_vmaddr_slide(i);
            return YES;
        }
    }
    return NO;
}

static void SGARDeliverAnchors(const SGARObserverBlock *event, const SGARObserverDispatch *dispatch) {
    if (event->descriptor != dispatch->descriptor || SGCurrentMode(@"camera") == SGModeNative) {
        dispatch->original(event);
        return;
    }
    __attribute__((objc_precise_lifetime)) NSArray *visible = SGARVisibleAnchors(event->payload);
    if (visible == event->payload) {
        dispatch->original(event);
    } else if (visible.count) {
        // The verified invoke reads only these captures. GCD retains its
        // original block, and this temporary view is used synchronously.
        SGARObserverBlock filtered = *event;
        filtered.payload = visible;
        dispatch->original(&filtered);
    }
}

static void SGARDeliverAddedAnchors(const SGARObserverBlock *event) { SGARDeliverAnchors(event, &SGARAnchorDispatches[0]); }
static void SGARDeliverUpdatedAnchors(const SGARObserverBlock *event) { SGARDeliverAnchors(event, &SGARAnchorDispatches[1]); }
static void SGARDeliverRemovedAnchors(const SGARObserverBlock *event) { SGARDeliverAnchors(event, &SGARAnchorDispatches[2]); }

static NSUInteger SGARConnectQueuedAnchorDelivery(void) {
    if (!SGARDetectionAnchorCount) return 0;
    Class session = NSClassFromString(@"ARSession");
    const char *selectors[] = {"_sessionDidAddAnchors:", "_sessionDidUpdateAnchors:", "_sessionDidRemoveAnchors:"};
    const SGARObserverInvoke replacements[] = {SGARDeliverAddedAnchors, SGARDeliverUpdatedAnchors, SGARDeliverRemovedAnchors};
    const char *argument[] = {@encode(id)};
    if (!SGARSystemImagePath(class_getImageName(session))) return 0;
    const SEL *callbacks = SGARAnchorCallbacks();
    for (NSUInteger i = 0; i < SGARAnchorEventCount; i++) {
        SEL selector = sel_registerName(selectors[i]);
        Method method = class_getInstanceMethod(session, selector);
        const struct mach_header_64 *image = SGARSystemMethodImage(method);
        intptr_t slide;
        if (!image || method == class_getInstanceMethod(class_getSuperclass(session), selector) ||
            !SGARMethodMatches(method, @encode(void), 1, argument) || !SGARImageSlide(image, &slide)) continue;
        SGARAnchorDispatches[i] = SGARResolveObserverDispatch(method, image, slide, callbacks[i]);
    }

    NSUInteger installed = 0;
    for (NSUInteger i = 0; i < SGARAnchorEventCount; i++) {
        SGARObserverDispatch *dispatch = &SGARAnchorDispatches[i];
        if (!dispatch->address) continue;
        void *address = (void *)dispatch->address;
#if __has_feature(ptrauth_calls)
        address = ptrauth_sign_unauthenticated(address, ptrauth_key_function_pointer, 0);
#endif
        MSHookFunction(address, (void *)replacements[i], (void **)&dispatch->original);
        if (dispatch->original) {
            @synchronized (SGARStatusLock) {
                [SGARHookEntries addObject:[NSString stringWithFormat:@"ARSession %s delegate delivery", selectors[i]]];
                SGARInstalledCount++;
            }
            installed++;
        }
    }
    return installed;
}

static NSUInteger SGARConnectAnchorDelivery(void) {
    NSUInteger queued = SGARConnectQueuedAnchorDelivery();
    if (SGARConnectTypedAnchorDelegates()) {
        @synchronized (SGARStatusLock) {
            [SGARHookEntries addObject:@"Anchor callbacks and forwarded recipients require a matching native delegate read and send"];
        }
    }
    // Discovery does not mean all three optional methods exist on an App delegate.
    return queued;
}

static Class SGARAudioDataClass;
static char SGARMutedAudioKey;
static SGARObserverDispatch SGARAudioDispatch;
static id SGARDiscardedAudio;
typedef void (*SGARAudioOutput)(id, SEL, id);
static _Atomic(IMP) SGAROutputAudioOriginal;
static void (*SGARCopyAudioWorkOriginal)(SGARObserverBlock *, const SGARObserverBlock *);
static CMSampleBufferRef (*SGARAudioSample)(id, SEL);
typedef id (*SGARAudioInitializer)(id __attribute__((ns_consumed)), SEL, CMSampleBufferRef)
    __attribute__((ns_returns_retained));
static SGARAudioInitializer SGARInitializeAudio;

typedef struct {
    __unsafe_unretained id session;
    __unsafe_unretained id audio;
} SGARAudioSubmission;
static _Thread_local const SGARAudioSubmission *SGARSubmittingAudio;

static SGMode SGARMicrophoneMode(void) {
    return SGReadRealtimeMicrophoneMode ? SGReadRealtimeMicrophoneMode() : SGCurrentMode(@"microphone");
}

static id SGARMutedAudio(id audio) {
    if (object_getClass(audio) != SGARAudioDataClass) return nil;
    if (objc_getAssociatedObject(audio, &SGARMutedAudioKey)) return audio;
    CMSampleBufferRef sample = SGARAudioSample(audio, sel_registerName("sampleBuffer"));
    if (!sample) return nil;
    CMSampleBufferRef silence = SGCreateSilentPCMSample(sample);
    if (!silence) return nil;
    id muted;
    @try {
        muted = SGARInitializeAudio([SGARAudioDataClass alloc], sel_registerName("initWithSampleBuffer:"), silence);
    } @finally {
        CFRelease(silence);
    }
    if (muted) objc_setAssociatedObject(muted, &SGARMutedAudioKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return muted;
}

static void SGARSubmitAudio(SGARAudioOutput original, id session, SEL selector, id audio) {
    SGMode mode = SGARMicrophoneMode();
    if (mode != SGModeNative) {
        if (mode != SGModeSpoof) return;
        audio = SGARMutedAudio(audio);
        if (!audio || SGARMicrophoneMode() != SGModeSpoof) return;
    }
    const SGARAudioSubmission submission = {session, audio};
    const SGARAudioSubmission *previous = SGARSubmittingAudio;
    SGARSubmittingAudio = &submission;
    @try { original(session, selector, audio); }
    @finally { SGARSubmittingAudio = previous; }
}

static void SGAROutputAudio(id session, SEL selector, id audio) {
    SGARAudioOutput original = (SGARAudioOutput)atomic_load_explicit(&SGAROutputAudioOriginal, memory_order_acquire);
    SGARSubmitAudio(original, session, selector, audio);
}

static void SGARCopyAudioWork(SGARObserverBlock *destination, const SGARObserverBlock *source) {
    SGARCopyAudioWorkOriginal(destination, source);
    const SGARAudioSubmission *submission = SGARSubmittingAudio;
    if (!submission || !submission->audio || source->descriptor != SGARAudioDispatch.descriptor ||
        source->session != submission->session || source->payload != submission->audio ||
        destination->descriptor != source->descriptor || destination->session != source->session ||
        destination->payload != source->payload) return;

    SGMode mode = SGARMicrophoneMode();
    if (mode == SGModeNative) return;
    id protectedAudio = mode == SGModeSpoof ? SGARMutedAudio(submission->audio) : nil;
    if (protectedAudio == submission->audio) return;
    // The verified descriptor declares two strong captures. Replace only the
    // copied payload after the native helper has taken ownership of that slot.
    *(__strong id *)(void *)&destination->payload = protectedAudio ?: SGARDiscardedAudio;
}

static void SGARDeliverAudio(const SGARObserverBlock *event) {
    if (event->descriptor != SGARAudioDispatch.descriptor) {
        SGARAudioDispatch.original(event);
        return;
    }
    if (SGARDiscardedAudio && event->payload == SGARDiscardedAudio) return;
    SGMode mode = SGARMicrophoneMode();
    if (mode == SGModeNative) {
        SGARAudioDispatch.original(event);
    } else if (mode == SGModeSpoof) {
        __attribute__((objc_precise_lifetime)) id muted = SGARMutedAudio(event->payload);
        if (muted && SGARMicrophoneMode() == SGModeSpoof) {
            SGARObserverBlock filtered = *event;
            filtered.payload = muted;
            SGARAudioDispatch.original(&filtered);
        }
    }
}

static BOOL SGARConnectAudioSubmission(const struct mach_header_64 *image) {
    const SGARObserverBlockDescriptor *descriptor = SGARAudioDispatch.descriptor;
    const void *functions[] = {descriptor->copy, descriptor->dispose};
    SGFunctionRange ranges[2];
    for (NSUInteger i = 0; i < sizeof(functions) / sizeof(*functions); i++) {
#if __has_feature(ptrauth_calls)
        functions[i] = ptrauth_strip(functions[i], ptrauth_key_function_pointer);
#endif
        Dl_info owner;
        if (!functions[i] || !dladdr(functions[i], &owner) || owner.dli_fbase != image) return NO;
    }
    if (functions[0] == functions[1] || !SGResolveFunctionRanges(image, functions, ranges, 2) ||
        ranges[0].begin != (uintptr_t)functions[0] || ranges[1].begin != (uintptr_t)functions[1]) return NO;
    SGARDiscardedAudio = [NSObject new];
    void *copy = (void *)functions[0];
#if __has_feature(ptrauth_calls)
    copy = ptrauth_sign_unauthenticated(copy, ptrauth_key_function_pointer, 0);
#endif
    MSHookFunction(copy, (void *)SGARCopyAudioWork, (void **)&SGARCopyAudioWorkOriginal);
    return SGARCopyAudioWorkOriginal != NULL;
}

#if __has_feature(ptrauth_calls)
static struct {
    const struct mach_header_64 *image;
    intptr_t slide;
    SGFunctionRange producer;
    const void *stackClass;
    const void *heapClass;
} SGARAudioImport;
static _Atomic(const SGARObserverBlockDescriptor *) SGARAudioQualifiedDescriptor;
static const void *SGARAudioQualifiedInvoke;
static uintptr_t SGARAudioQualifiedCaller;
static atomic_flag SGARAudioImportReportedFailure = ATOMIC_FLAG_INIT;
static os_unfair_lock SGARAudioOutputLock = OS_UNFAIR_LOCK_INIT;
static SGARAudioOutput SGARImportedOutputOriginal;
static BOOL SGARImportedOutputQualified;

static BOOL SGARChangeAudioImport(uintptr_t *slot, uintptr_t expected, uintptr_t replacement) {
    vm_address_t address = (uintptr_t)slot;
    vm_size_t length = 0;
    vm_region_basic_info_data_64_t region = {0};
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    kern_return_t result = vm_region_64(mach_task_self(), &address, &length, VM_REGION_BASIC_INFO_64,
                                       (vm_region_info_t)&region, &count, &object);
    if (MACH_PORT_VALID(object)) mach_port_deallocate(mach_task_self(), object);
    if (result != KERN_SUCCESS || address > (uintptr_t)slot || length < sizeof(*slot) ||
        (uintptr_t)slot - address > length - sizeof(*slot) ||
        region.protection != VM_PROT_READ || region.max_protection != (VM_PROT_READ | VM_PROT_WRITE) ||
        region.shared) return NO;
    vm_size_t pageSize = vm_page_size;
    vm_address_t page = (uintptr_t)slot & ~(pageSize - 1);
    if (vm_protect(mach_task_self(), page, pageSize, FALSE, VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) return NO;
    BOOL changed = __atomic_compare_exchange_n(slot, &expected, replacement, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
    if (vm_protect(mach_task_self(), page, pageSize, FALSE, VM_PROT_READ) == KERN_SUCCESS) return changed;
    if (changed) __atomic_compare_exchange_n(slot, &replacement, expected, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
    vm_protect(mach_task_self(), page, pageSize, FALSE, VM_PROT_READ);
    return NO;
}

static uintptr_t SGARMappedSegmentEnd(const struct mach_header_64 *image, intptr_t slide, uintptr_t address,
    vm_prot_t protections) {
    const uint8_t *cursor = (const uint8_t *)(image + 1);
    for (uint32_t i = 0; i < image->ncmds; i++) {
        const struct load_command *command = (const struct load_command *)cursor;
        if (command->cmd == LC_SEGMENT_64 && command->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *segment = (const struct segment_command_64 *)cursor;
            uintptr_t start = segment->vmaddr + slide;
            if (address >= start && address - start < segment->vmsize &&
                (segment->initprot & protections) == protections)
                return start + segment->vmsize;
        }
        cursor += command->cmdsize;
    }
    return address;
}

static BOOL SGARAudioWorkMatches(const SGARObserverBlock *work, const SGARAudioSubmission *submission, uintptr_t caller) {
    const uint32_t required = (1u << 25) | (1u << 30) | (1u << 31);
    const uint32_t excluded = (1u << 22) | (1u << 23) | (1u << 24) | (1u << 26) | (1u << 28) | (1u << 29);
    if (!work || ptrauth_strip(work->isa, ptrauth_key_asda) != SGARAudioImport.stackClass ||
        (work->flags & required) != required || (work->flags & excluded)) return NO;

    const SGARObserverBlockDescriptor *descriptor = ptrauth_strip(work->descriptor, ptrauth_key_asda);
    const void *invoke = ptrauth_strip(work->invoke, ptrauth_key_block_function);
    if (atomic_load_explicit(&SGARAudioQualifiedDescriptor, memory_order_acquire) == descriptor && descriptor)
        return invoke == SGARAudioQualifiedInvoke && work->session == submission->session && work->payload == submission->audio;

    const struct mach_header_64 *image = SGARAudioImport.image;
    intptr_t slide = SGARAudioImport.slide;
    uintptr_t address = (uintptr_t)descriptor;
    if (SGARMappedSegmentEnd(image, slide, address, VM_PROT_READ) - address < sizeof(*descriptor) ||
        descriptor->reserved || descriptor->size != sizeof(*work) || descriptor->layout != 0x200 ||
        work->session != submission->session || work->payload != submission->audio) return NO;
    const char signature[] = "v8@?0";
    const char *actual = ptrauth_strip(descriptor->signature, ptrauth_key_asda);
    uintptr_t signatureAddress = (uintptr_t)actual;
    if (SGARMappedSegmentEnd(image, slide, signatureAddress, VM_PROT_READ) - signatureAddress < sizeof(signature) ||
        memcmp(actual, signature, sizeof(signature))) return NO;
    const void *copy = ptrauth_strip(descriptor->copy, ptrauth_key_block_function);
    const void *dispose = ptrauth_strip(descriptor->dispose, ptrauth_key_block_function);
    const void *functions[] = {invoke, copy, dispose};
    SGFunctionRange ranges[3];
    if (invoke == copy || invoke == dispose || copy == dispose ||
        !SGResolveFunctionRanges(image, functions, ranges, 3)) return NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SGARAudioQualifiedInvoke = invoke;
        SGARAudioQualifiedCaller = caller;
        atomic_store_explicit(&SGARAudioQualifiedDescriptor, descriptor, memory_order_release);
    });
    return YES;
}

static void SGARReportAudioImportFailure(void) {
    if (atomic_flag_test_and_set_explicit(&SGARAudioImportReportedFailure, memory_order_relaxed)) return;
    SGRegisterModule(@"arMicrophone", @"partial",
        @[@"Protected ARKit observer; encountered an unsupported native audio submission"]);
}

__attribute__((noinline, disable_tail_calls))
static void SGARDispatchImportedAudio(dispatch_queue_t queue, const void *work) {
    typedef void (*DispatchBorrowedBlock)(dispatch_queue_t, const void *);
    DispatchBorrowedBlock native = (DispatchBorrowedBlock)dispatch_async;
    const SGARAudioSubmission *submission = SGARSubmittingAudio;
    uintptr_t caller = (uintptr_t)ptrauth_strip(__builtin_return_address(0), ptrauth_key_return_address);
    if (!submission || !submission->audio || caller <= SGARAudioImport.producer.begin ||
        caller > SGARAudioImport.producer.end) {
        native(queue, work);
        return;
    }

    const SGARObserverBlock *borrowed = work;
    if (!SGARAudioWorkMatches(borrowed, submission, caller)) {
        SGARReportAudioImportFailure();
        if (atomic_load_explicit(&SGARAudioQualifiedDescriptor, memory_order_acquire) &&
            SGARAudioQualifiedCaller == caller && SGARMicrophoneMode() != SGModeNative)
            dispatch_async(queue, ^{});
        else native(queue, work);
        return;
    }
    dispatch_block_t owned = (__bridge_transfer dispatch_block_t)_Block_copy(work);
    SGARObserverBlock *copied = (__bridge void *)owned;
    if (!copied || copied == borrowed || ptrauth_strip(copied->isa, ptrauth_key_asda) != SGARAudioImport.heapClass ||
        ptrauth_strip(copied->descriptor, ptrauth_key_asda) != ptrauth_strip(borrowed->descriptor, ptrauth_key_asda) ||
        copied->session != borrowed->session || copied->payload != borrowed->payload ||
        ptrauth_strip(copied->invoke, ptrauth_key_block_function) !=
            ptrauth_strip(borrowed->invoke, ptrauth_key_block_function)) {
        SGARReportAudioImportFailure();
        if (SGARMicrophoneMode() == SGModeNative) native(queue, work);
        else dispatch_async(queue, ^{});
        return;
    }

    SGMode mode = SGARMicrophoneMode();
    if (mode != SGModeNative)
        *(__strong id *)(void *)&copied->payload = mode == SGModeSpoof ? SGARMutedAudio(copied->payload) : nil;
    dispatch_async(queue, ^{
        SGARObserverBlock *event = (__bridge void *)owned;
        if (!event->payload) return;
        SGMode current = SGARMicrophoneMode();
        if (current == SGModeNative) owned();
        else if (current == SGModeSpoof) {
            id muted = SGARMutedAudio(event->payload);
            if (muted && SGARMicrophoneMode() == SGModeSpoof) {
                *(__strong id *)(void *)&event->payload = muted;
                owned();
            }
        }
    });
}

static void SGAROutputImportedAudio(id session, SEL selector, id audio) {
    os_unfair_lock_lock(&SGARAudioOutputLock);
    SGARAudioOutput original = SGARImportedOutputOriginal;
    BOOL qualified = SGARImportedOutputQualified;
    os_unfair_lock_unlock(&SGARAudioOutputLock);
    if (qualified) SGARSubmitAudio(original, session, selector, audio);
    else original(session, selector, audio);
}

typedef struct {
    IMP predecessor;
    SGFunctionRange producer;
    uintptr_t *slot;
    uintptr_t native;
    BOOL direct;
} SGARAudioBinding;

static SGARAudioBinding SGARResolveAudioBinding(Method method, const struct mach_header_64 *image, intptr_t slide) {
    SGARAudioBinding binding = {.predecessor = method_getImplementation(method)};
    const void *entry = ptrauth_strip((const void *)binding.predecessor, ptrauth_key_function_pointer);
    const void *native = ptrauth_strip((const void *)dispatch_async, ptrauth_key_function_pointer);
    Dl_info owner = {0};
    if (!dladdr(native, &owner) || !owner.dli_fname ||
        strcmp(owner.dli_fname, "/usr/lib/system/libdispatch.dylib") ||
        ptrauth_strip(dlsym(RTLD_DEFAULT, "dispatch_async"), ptrauth_key_function_pointer) != native ||
        !SGResolveFunctionRanges(image, &entry, &binding.producer, 1)) return (SGARAudioBinding){0};
    SGARObserverImport origin = SGARObserverDispatchImport(image, slide, binding.producer);
    if (!origin.slot) return binding;
    uintptr_t signedNative = (uintptr_t)ptrauth_sign_unauthenticated(native, ptrauth_key_asia, (uintptr_t)origin.slot);
    if (__atomic_load_n(origin.slot, __ATOMIC_ACQUIRE) != signedNative) return binding;
    binding.slot = origin.slot;
    binding.native = signedNative;
    binding.direct = origin.call != 0;
    return binding;
}

static BOOL SGARConnectAudioImport(Method method, const struct mach_header_64 *image, intptr_t slide,
                                  const SGARAudioBinding *binding) {
    uintptr_t *slot = binding->slot;
    if (!slot || method_getImplementation(method) != binding->predecessor) return NO;

    const void *stackClass = dlsym(RTLD_DEFAULT, "_NSConcreteStackBlock");
    const void *heapClass = dlsym(RTLD_DEFAULT, "_NSConcreteMallocBlock");
    Dl_info stackOwner = {0}, heapOwner = {0};
    if (!stackClass || !heapClass || stackClass == heapClass ||
        !dladdr(stackClass, &stackOwner) || !stackOwner.dli_fname ||
        strcmp(stackOwner.dli_fname, "/usr/lib/system/libsystem_blocks.dylib") ||
        !dladdr(heapClass, &heapOwner) || heapOwner.dli_fbase != stackOwner.dli_fbase) return NO;
    SGARAudioImport.image = image;
    SGARAudioImport.slide = slide;
    SGARAudioImport.producer = binding->producer;
    SGARAudioImport.stackClass = stackClass;
    SGARAudioImport.heapClass = heapClass;
    uintptr_t saved = binding->native;
    const void *wrapper = ptrauth_strip((const void *)SGARDispatchImportedAudio, ptrauth_key_function_pointer);
    uintptr_t replacement = (uintptr_t)ptrauth_sign_unauthenticated(wrapper, ptrauth_key_asia, (uintptr_t)slot);
    if (!SGARChangeAudioImport(slot, saved, replacement)) return NO;

    SGRegisterModule(@"arMicrophone", @"partial", @[@"Protected ARKit observer and qualified audio submissions"]);
    // The slot can already forward without globals. A scoped submission starts
    // only after the producer's exact predecessor is available to its wrapper.
    os_unfair_lock_lock(&SGARAudioOutputLock);
    if (method_getImplementation(method) == binding->predecessor) {
        IMP predecessor = method_setImplementation(method, (IMP)SGAROutputImportedAudio);
        SGARImportedOutputOriginal = (SGARAudioOutput)predecessor;
        SGARImportedOutputQualified = predecessor == binding->predecessor;
    }
    BOOL installed = SGARImportedOutputQualified;
    os_unfair_lock_unlock(&SGARAudioOutputLock);
    if (!installed) SGARChangeAudioImport(slot, replacement, saved);
    return installed;
}
#endif

static void SGARConnectAudio(Class session) {
    SEL output = sel_registerName("_sessionDidOutputAudioData:");
    Method method = class_getInstanceMethod(session, output);
    const struct mach_header_64 *image = SGARSystemMethodImage(method);
    intptr_t slide;
    const char *objectArgument[] = {@encode(id)};
    Class audio = NSClassFromString(@"ARAudioData");
    SEL sample = sel_registerName("sampleBuffer");
    SEL initializer = sel_registerName("initWithSampleBuffer:");
    Method getter = class_getInstanceMethod(audio, sample);
    Method init = class_getInstanceMethod(audio, initializer);
    const char *bufferArgument[] = {@encode(CMSampleBufferRef)};
    if (!image || !SGARImageSlide(image, &slide) || !SGARMethodMatches(method, @encode(void), 1, objectArgument) ||
        !SGARSystemImagePath(class_getImageName(session)) || !SGARSystemImagePath(class_getImageName(audio)) ||
        method == class_getInstanceMethod(class_getSuperclass(session), output) ||
        SGARSystemMethodImage(getter) != image || SGARSystemMethodImage(init) != image ||
        !SGARMethodMatches(getter, @encode(CMSampleBufferRef), 0, NULL) ||
        !SGARMethodMatches(init, @encode(id), 1, bufferArgument)) {
        SGRegisterModule(@"arMicrophone", @"unavailable", @[@"Unverified ARKit audio delivery or sample format interface"]);
        return;
    }
    SGARAudioDataClass = audio;
    SGARAudioSample = (CMSampleBufferRef (*)(id, SEL))method_getImplementation(getter);
    SGARInitializeAudio = (SGARAudioInitializer)method_getImplementation(init);
#if __has_feature(ptrauth_calls)
    SGARAudioBinding binding = SGARResolveAudioBinding(method, image, slide);
    // Prefer the import path when the native producer itself calls that binding.
    if (binding.direct && SGARConnectAudioImport(method, image, slide, &binding)) return;
#endif
    SGARAudioDispatch = SGARResolveObserverDispatch(method, image, slide,
        sel_registerName("session:didOutputAudioSampleBuffer:"));
    if (!SGARAudioDispatch.address) {
#if __has_feature(ptrauth_calls)
        if (!binding.direct && SGARConnectAudioImport(method, image, slide, &binding)) return;
#endif
        SGRegisterModule(@"arMicrophone", @"unavailable", @[@"Unverified ARKit audio delivery block or submission binding"]);
        return;
    }
    void *address = (void *)SGARAudioDispatch.address;
#if __has_feature(ptrauth_calls)
    address = ptrauth_sign_unauthenticated(address, ptrauth_key_function_pointer, 0);
#endif
    MSHookFunction(address, (void *)SGARDeliverAudio, (void **)&SGARAudioDispatch.original);
    BOOL queued = SGARAudioDispatch.original != NULL;
    BOOL observers = queued && SGARInstallPublishedMethod(session, method, (IMP)SGAROutputAudio, &SGAROutputAudioOriginal);
    BOOL submission = observers && SGARConnectAudioSubmission(image);
    SGRegisterModule(@"arMicrophone", queued ? @"partial" : @"unavailable",
        submission ? @[@"Protected ARKit observer, delegate submission, and delegate delivery"] :
        observers ? @[@"Protected ARKit observer and session delegate audio delivery"] :
        queued ? @[@"Protected ARKit session delegate audio delivery only"] : @[@"ARKit audio delivery hook unavailable"]);
}

static Class SGARFixedCameraClass;
static Class SGARTransformReadClass;
static char SGARRaycastSourceKey;
static Class SGARRayFrameClass, SGARRayQueryClass, SGARRayCameraClass;
static BOOL SGARRayOriginInstalled, SGARRayDirectionInstalled;
static ARCamera *(*SGARFrameRayCamera)(id, SEL);
static simd_float4x4 (*SGARFrameRayCameraTransform)(id, SEL);
static char SGARFrameRayOriginKey;
static _Thread_local const simd_float4x4 *SGARScopedCameraPose;
static _Thread_local BOOL SGARComputingNativeFrameRay;
static _Thread_local __unsafe_unretained id SGARNativeCameraGeometryReceiver;
typedef simd_float4x4 (*SGARTransformRead)(id, SEL);
// Fallbacks depend on which pose methods were actually connected. The
// predecessor is already callable while installation is still in progress.
typedef struct {
    _Atomic(IMP) predecessor;
    BOOL installed;
} SGARPoseHook;
#define SG_AR_DECLARE_POSE(cls, selector, encoding, name) static SGARPoseHook name##Hook;
SG_AR_POSE_HOOKS(SG_AR_DECLARE_POSE)
#undef SG_AR_DECLARE_POSE

static BOOL SGARInstallPoseMethod(Class cls, SEL selector, IMP replacement, SGARPoseHook *hook) {
    Method method = class_getInstanceMethod(cls, selector);
    hook->installed = SGARInstallPublishedMethod(cls, method, replacement, &hook->predecessor);
    return hook->installed;
}

static _Atomic(IMP) SGARTransformReadOriginal;
static IMP SGARCameraViewImplementation;
static Class SGARCopyCameraClass;
static SGARCameraCopyLayout SGARCameraCopyFields;
static void (*SGARCameraSetTransform)(id, SEL, simd_float4x4);
static void (*SGARCameraSetExposureDuration)(id, SEL, NSTimeInterval);
static void (*SGARCameraSetExposureOffset)(id, SEL, float);
typedef id (*SGARCameraCopyImplementation)(id, SEL, NSZone *) __attribute__((ns_returns_retained));
typedef BOOL (*SGARCameraEqualImplementation)(id, SEL, id);
static _Atomic(SGARCameraEqualImplementation) SGARCameraEqualPredecessor;
static atomic_bool SGARCameraComparisonReady;
typedef id (*SGARRaycastFactory)(id, SEL, CGPoint, NSInteger, NSInteger);
typedef simd_float3 (*SGARRaycastVectorReader)(id, SEL);
static _Atomic(IMP) SGARFrameRaycastPredecessor, SGARRaycastOriginPredecessor, SGARRaycastDirectionPredecessor;

@interface SGARRaycastSource : NSObject
@property (nonatomic) simd_float3 localDirection;
@end

@implementation SGARRaycastSource
@end

static simd_float4x4 SGARFixedCameraPose(void) {
    if (SGARScopedCameraPose) return *SGARScopedCameraPose;
    NSDictionary *motion = SGRule(@"motion");
    double pitch = [motion[@"pitch"] doubleValue] * (M_PI / 180.0);
    double yaw = [motion[@"yaw"] doubleValue] * (M_PI / 180.0);
    double roll = [motion[@"roll"] doubleValue] * (M_PI / 180.0);
    float cp = cos(pitch), sp = sin(pitch), cy = cos(yaw), sy = sin(yaw), cr = cos(roll), sr = sin(roll);
    simd_float4x4 x = {{{1, 0, 0, 0}, {0, cp, sp, 0}, {0, -sp, cp, 0}, {0, 0, 0, 1}}};
    simd_float4x4 y = {{{cy, 0, -sy, 0}, {0, 1, 0, 0}, {sy, 0, cy, 0}, {0, 0, 0, 1}}};
    simd_float4x4 z = {{{cr, sr, 0, 0}, {-sr, cr, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}};
    // ARKit applies roll, pitch and yaw in that order in its camera coordinates.
    return simd_mul(y, simd_mul(x, z));
}

static BOOL SGARUsesNativeCameraGeometry(id camera) {
    return SGARComputingNativeFrameRay || SGARNativeCameraGeometryReceiver == camera;
}

static simd_float4x4 SGARReadCameraTransform(id camera, SEL selector, Class owner, SGARTransformRead original) {
    if (SGARUsesNativeCameraGeometry(camera) || object_getClass(camera) != owner) return original(camera, selector);
    if (SGARScopedCameraPose || SGCurrentMode(@"camera") != SGModeNative) return SGARFixedCameraPose();
    simd_float4x4 pose = original(camera, selector);
    return SGCurrentMode(@"camera") == SGModeNative ? pose : SGARFixedCameraPose();
}

static simd_float4x4 SGARCameraTransform(id camera, SEL selector) {
    SGARTransformRead original = (SGARTransformRead)atomic_load_explicit(&SGARCameraTransformHook.predecessor, memory_order_acquire);
    return SGARReadCameraTransform(camera, selector, SGARTransformReadClass, original);
}

static simd_float4x4 SGARPublicCameraTransform(id camera, SEL selector) {
    SGARTransformRead original = (SGARTransformRead)atomic_load_explicit(&SGARTransformReadOriginal, memory_order_acquire);
    return SGARReadCameraTransform(camera, selector, SGARTransformReadClass, original);
}

// These original methods dynamically read transform. Keep all their reads on
// one fixed pose, and discard a native result if protection took effect in flight.
#define SG_AR_POSE_READ(type, name, parameters, arguments) \
    static type name parameters { \
        type (*original) parameters = (void *)atomic_load_explicit(&name##Hook.predecessor, memory_order_acquire); \
        if (object_getClass(receiver) != SGARTransformReadClass || SGARScopedCameraPose || SGARUsesNativeCameraGeometry(receiver)) \
            return original arguments; \
        if (SGCurrentMode(@"camera") == SGModeNative) { \
            type result = original arguments; \
            if (SGCurrentMode(@"camera") == SGModeNative) return result; \
        } \
        simd_float4x4 pose = SGARFixedCameraPose(); \
        SGARScopedCameraPose = &pose; \
        @try { return original arguments; } \
        @finally { SGARScopedCameraPose = NULL; } \
    }
SG_AR_POSE_READ(simd_float3, SGARCameraEuler, (id receiver, SEL selector), (receiver, selector))
SG_AR_POSE_READ(simd_float4x4, SGARCameraView, (id receiver, SEL selector, NSInteger orientation),
    (receiver, selector, orientation))
SG_AR_POSE_READ(CGPoint, SGARCameraProject,
    (id receiver, SEL selector, simd_float3 point, NSInteger orientation, CGSize viewport),
    (receiver, selector, point, orientation, viewport))
SG_AR_POSE_READ(simd_float3, SGARCameraUnproject,
    (id receiver, SEL selector, CGPoint point, simd_float4x4 plane, NSInteger orientation, CGSize viewport),
    (receiver, selector, point, plane, orientation, viewport))
#undef SG_AR_POSE_READ

static id SGARFrameRaycastInPose(SGARRaycastFactory original, id frame, SEL selector,
    CGPoint point, NSInteger target, NSInteger alignment, const simd_float4x4 *pose) {
    SGARScopedCameraPose = pose;
    @try { return original(frame, selector, point, target, alignment); }
    @finally { SGARScopedCameraPose = NULL; }
}

static id SGARLegacyFrameRaycastQuery(id frame, SEL selector, CGPoint point, NSInteger target, NSInteger alignment) {
    SGARRaycastFactory original = (SGARRaycastFactory)atomic_load_explicit(&SGARFrameRaycastPredecessor, memory_order_acquire);
    if (SGARScopedCameraPose || object_getClass(frame) != SGARRayFrameClass)
        return original(frame, selector, point, target, alignment);

    SGARRaycastSource *source = nil;
    if (SGARRayDirectionInstalled &&
        object_getClass([(ARFrame *)frame camera]) == SGARFixedCameraClass) {
        // The native calculation gives the local ray for this exact image
        // point. Keep the vector only, so the query does not pin a camera frame.
        const simd_float4x4 identity = matrix_identity_float4x4;
        id local = SGARFrameRaycastInPose(original, frame, selector, point, target, alignment, &identity);
        if (object_getClass(local) == SGARRayQueryClass) {
            SGARRaycastVectorReader readDirection = (SGARRaycastVectorReader)
                atomic_load_explicit(&SGARRaycastDirectionPredecessor, memory_order_acquire);
            source = [SGARRaycastSource new];
            source.localDirection = readDirection(local, @selector(direction));
        }
    }

    id query;
    BOOL native = SGCurrentMode(@"camera") == SGModeNative;
    if (native) {
        query = original(frame, selector, point, target, alignment);
        native = SGCurrentMode(@"camera") == SGModeNative;
    }
    if (!native) {
        const simd_float4x4 pose = SGARFixedCameraPose();
        query = SGARFrameRaycastInPose(original, frame, selector, point, target, alignment, &pose);
    }
    if (SGARRayOriginInstalled && object_getClass(query) == SGARRayQueryClass) {
        // Origin needs frame provenance even when this query has no local direction.
        objc_setAssociatedObject(query, &SGARFrameRayOriginKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (source)
            objc_setAssociatedObject(query, &SGARRaycastSourceKey, source, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return query;
}

static id SGARFrameRaycastQueryForReads(id frame, SEL selector, CGPoint point, NSInteger target, NSInteger alignment) {
    SGARRaycastFactory original = (SGARRaycastFactory)atomic_load_explicit(&SGARFrameRaycastPredecessor, memory_order_acquire);
    if (SGARScopedCameraPose || object_getClass(frame) != SGARRayFrameClass)
        return original(frame, selector, point, target, alignment);
    // The direction below must come from the same native coordinate system as the saved camera transform.
    BOOL previous = SGARComputingNativeFrameRay;
    SGARComputingNativeFrameRay = YES;
    id query;
    @try { query = original(frame, selector, point, target, alignment); }
    @finally { SGARComputingNativeFrameRay = previous; }
    if (object_getClass(query) != SGARRayQueryClass) return query;
    if (SGARRayCameraClass) {
        ARCamera *camera = SGARFrameRayCamera(frame, @selector(camera));
        if (object_getClass(camera) == SGARRayCameraClass) {
            // ARFrame is a snapshot. Its camera-to-world transform is rigid;
            // transpose the rotation to express this native world ray in camera space.
            simd_float4x4 pose = SGARFrameRayCameraTransform(camera, @selector(transform));
            SGARRaycastVectorReader readDirection = (SGARRaycastVectorReader)
                atomic_load_explicit(&SGARRaycastDirectionPredecessor, memory_order_acquire);
            simd_float3 world = readDirection(query, @selector(direction));
            SGARRaycastSource *source = [SGARRaycastSource new];
            source.localDirection = simd_mul(simd_transpose(pose), (simd_float4){world.x, world.y, world.z, 0}).xyz;
            objc_setAssociatedObject(query, &SGARRaycastSourceKey, source, OBJC_ASSOCIATION_RETAIN);
        }
    }
    objc_setAssociatedObject(query, &SGARFrameRayOriginKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return query;
}

static simd_float3 SGARRaycastOrigin(id query, SEL selector) {
    SGARRaycastVectorReader original = (SGARRaycastVectorReader)
        atomic_load_explicit(&SGARRaycastOriginPredecessor, memory_order_acquire);
    if (!objc_getAssociatedObject(query, &SGARFrameRayOriginKey)) return original(query, selector);
    const simd_float3 origin = {0, 0, 0};
    if (SGARScopedCameraPose || SGCurrentMode(@"camera") != SGModeNative) return origin;
    simd_float3 native = original(query, selector);
    return SGCurrentMode(@"camera") == SGModeNative ? native : origin;
}

static simd_float3 SGARRaycastDirection(id query, SEL selector) {
    SGARRaycastVectorReader original = (SGARRaycastVectorReader)
        atomic_load_explicit(&SGARRaycastDirectionPredecessor, memory_order_acquire);
    SGARRaycastSource *source = objc_getAssociatedObject(query, &SGARRaycastSourceKey);
    if (!source) return original(query, selector);
    if (!SGARScopedCameraPose && SGCurrentMode(@"camera") == SGModeNative) {
        simd_float3 native = original(query, selector);
        if (SGCurrentMode(@"camera") == SGModeNative) return native;
    }
    simd_float3 local = source.localDirection;
    return simd_normalize(simd_mul(SGARFixedCameraPose(), (simd_float4){local.x, local.y, local.z, 0}).xyz);
}

static BOOL SGARCanWriteCameraCopy(id camera, id copy) {
    Class copyClass = object_getClass(copy);
    return copyClass && copy != camera && (copyClass == SGARCopyCameraClass || copyClass == object_getClass(camera));
}

typedef NS_OPTIONS(unsigned, SGARCameraCopyFieldsMask) {
    SGARCameraCopyPose = 1 << 0,
    SGARCameraCopyDuration = 1 << 1,
    SGARCameraCopyOffset = 1 << 2,
    SGARCameraCopyAll = SGARCameraCopyPose | SGARCameraCopyDuration | SGARCameraCopyOffset,
};

static SGARCameraCopyFieldsMask SGARCameraComparisonFields(Class cls);

static void SGARProtectCameraCopy(id copy, simd_float4x4 pose, SGARCameraCopyFieldsMask fields) {
    if (SGARCameraCopyFields.transform) {
        // The native copy owns these inline values. Leave the copied object graph to ARKit.
        uint8_t *storage = (__bridge void *)copy;
        const NSTimeInterval duration = 0;
        const float offset = 0;
        if (fields & SGARCameraCopyPose) memcpy(storage + SGARCameraCopyFields.transform, &pose, sizeof(pose));
        if (fields & SGARCameraCopyDuration) memcpy(storage + SGARCameraCopyFields.exposureDuration, &duration, sizeof(duration));
        if (fields & SGARCameraCopyOffset) memcpy(storage + SGARCameraCopyFields.exposureOffset, &offset, sizeof(offset));
        return;
    }
    if (fields & SGARCameraCopyPose) SGARCameraSetTransform(copy, sel_registerName("setTransform:"), pose);
    // The inspected archive and description read exposure from the copy's storage.
    if ((fields & SGARCameraCopyDuration) && SGARCameraSetExposureDuration)
        SGARCameraSetExposureDuration(copy, sel_registerName("setExposureDuration:"), 0.0);
    if ((fields & SGARCameraCopyOffset) && SGARCameraSetExposureOffset)
        SGARCameraSetExposureOffset(copy, sel_registerName("setExposureOffset:"), 0.0f);
}

static __attribute__((ns_returns_retained)) id SGARCopyNativeCamera(id camera, SEL selector, NSZone *zone) {
    SGARCameraCopyImplementation original = (SGARCameraCopyImplementation)
        atomic_load_explicit(&SGARCameraCopyHook.predecessor, memory_order_acquire);
    return original(camera, selector, zone);
}

static __attribute__((ns_returns_retained)) id SGARCameraCopy(id camera, SEL selector, NSZone *zone) {
    id copy = SGARCopyNativeCamera(camera, selector, zone);
    Class cls = object_getClass(camera);
    BOOL exact = cls == SGARCopyCameraClass;
    if (!exact && !atomic_load_explicit(&SGARCameraComparisonReady, memory_order_acquire)) return copy;
    if (!(exact && SGARScopedCameraPose) && SGCurrentMode(@"camera") == SGModeNative) return copy;

    // Dictionary keys use this same native copy. Keep their protected fields
    // consistent with what the source exposes when Foundation calls it.
    SGARCameraCopyFieldsMask fields = exact ? SGARCameraCopyAll : SGARCameraComparisonFields(cls);
    if (!fields) return copy;
    if (!SGARCanWriteCameraCopy(camera, copy)) return nil;
    SGARProtectCameraCopy(copy, SGARFixedCameraPose(), fields);
    return copy;
}

static id SGARCameraCopyForRead(id camera, SGARCameraCopyFieldsMask fields) {
    // On the verified implementation the original copy creates a fresh camera
    // with the native optical and tracking fields, including its full backing.
    id copy = SGARCopyNativeCamera(camera, @selector(copyWithZone:), NULL);
    if (!SGARCanWriteCameraCopy(camera, copy)) return nil;
    SGARProtectCameraCopy(copy, SGARFixedCameraPose(), fields);
    return copy;
}

static BOOL SGARCameraUsesImplementation(Class cls, SEL selector, IMP implementation) {
    Method method = class_getInstanceMethod(cls, selector);
    return method && method_getImplementation(method) == implementation;
}

static SGARCameraCopyFieldsMask SGARCameraComparisonFields(Class cls) {
    Class camera = SGARCopyCameraClass;
    if (cls != camera) {
        Class parent = class_getSuperclass(cls);
        while (parent && parent != camera) parent = class_getSuperclass(parent);
        if (!parent) return 0;

        SEL initializer = sel_registerName("initWithIntrinsics:imageResolution:");
        Method nativeInit = class_getInstanceMethod(camera, initializer);
        if (!SGARCameraUsesImplementation(cls, @selector(copyWithZone:), (IMP)SGARCameraCopy) ||
            !nativeInit || class_getInstanceMethod(cls, initializer) != nativeInit ||
            class_getInstanceMethod(cls, @selector(class)) != class_getInstanceMethod(camera, @selector(class)) ||
            class_getClassMethod(cls, @selector(allocWithZone:)) != class_getClassMethod(camera, @selector(allocWithZone:)))
            return 0;
    }

    SGARCameraCopyFieldsMask fields = 0;
    if (cls == SGARTransformReadClass &&
        (SGARCameraUsesImplementation(cls, @selector(transform), (IMP)SGARCameraTransform) ||
         SGARCameraUsesImplementation(cls, @selector(transform), (IMP)SGARPublicCameraTransform))) fields |= SGARCameraCopyPose;
    if (SGARCameraUsesImplementation(cls, @selector(exposureDuration), (IMP)SGARExposureDuration)) fields |= SGARCameraCopyDuration;
    if (SGARCameraUsesImplementation(cls, @selector(exposureOffset), (IMP)SGARExposureOffset)) fields |= SGARCameraCopyOffset;
    return fields;
}

static id SGARCameraComparisonCopy(id camera, id other, simd_float4x4 pose, SGARCameraCopyFieldsMask fields) {
    if (!fields) return camera;
    id copy = SGARCopyNativeCamera(camera, @selector(copyWithZone:), NULL);
    if (!SGARCanWriteCameraCopy(camera, copy) || copy == other) return nil;
    SGARProtectCameraCopy(copy, pose, fields);
    return copy;
}

static BOOL SGARCameraEqual(id camera, SEL selector, id other) {
    SGARCameraEqualImplementation equal = atomic_load_explicit(&SGARCameraEqualPredecessor, memory_order_acquire);
    if (!atomic_load_explicit(&SGARCameraComparisonReady, memory_order_acquire) ||
        !other) return equal(camera, selector, other);
    if (SGCurrentMode(@"camera") == SGModeNative) {
        BOOL result = equal(camera, selector, other);
        if (SGCurrentMode(@"camera") == SGModeNative) return result;
    }
    if (camera == other) return YES;
    SGARCameraCopyFieldsMask leftFields = SGARCameraComparisonFields(object_getClass(camera));
    SGARCameraCopyFieldsMask rightFields = SGARCameraComparisonFields(object_getClass(other));
    if (!(leftFields | rightFields)) return equal(camera, selector, other);

    // ARKit can compare a subclass to an exact ARCamera in either order.
    // A subclass can inherit zero exposure while retaining its native pose.
    simd_float4x4 pose = SGARFixedCameraPose();
    id left = SGARCameraComparisonCopy(camera, other, pose, leftFields);
    id right = SGARCameraComparisonCopy(other, camera, pose, rightFields);
    return left && right && left != right && equal(left, selector, right);
}

static NSUInteger SGARCameraHash(id camera, SEL selector) {
    // Values that become equal after a rule change must already share a hash.
    return 1;
}

static BOOL SGARConnectCameraComparison(void) {
    Class camera = SGARCopyCameraClass;
    if (!camera || !SGARCameraCopyHook.installed || !SGARCameraComparisonFields(camera) ||
        (!SGARCameraCopyFields.transform && !(SGARCameraSetTransform &&
            SGARCameraSetExposureDuration && SGARCameraSetExposureOffset))) return NO;
    SEL equal = @selector(isEqual:);
    IMP implementation = SGAROwnSystemImplementation(camera, equal, "B24@0:8@16");
    SEL hash = @selector(hash);
    Method hashMethod = class_getInstanceMethod(camera, hash);
    if (!implementation || !hashMethod || hashMethod != class_getInstanceMethod(NSObject.class, hash) ||
        strcmp(method_getTypeEncoding(hashMethod), "Q16@0:8")) return NO;

    // Before the hash is installed the comparison wrapper only forwards.
    atomic_store_explicit(&SGARCameraEqualPredecessor, (SGARCameraEqualImplementation)implementation, memory_order_release);
    IMP predecessor = NULL;
    if (!SGInstallInstanceHook(camera, equal, (IMP)SGARCameraEqual, &predecessor)) return NO;
    atomic_store_explicit(&SGARCameraEqualPredecessor, (SGARCameraEqualImplementation)predecessor, memory_order_release);
    if (!class_addMethod(camera, hash, (IMP)SGARCameraHash, method_getTypeEncoding(hashMethod))) return NO;
    atomic_store_explicit(&SGARCameraComparisonReady, true, memory_order_release);
    return YES;
}

static void SGARCameraEncode(id camera, SEL selector, NSCoder *coder) {
    if (object_getClass(camera) == SGARCopyCameraClass && SGCurrentMode(@"camera") != SGModeNative) {
        camera = SGARCameraCopyForRead(camera, SGARCameraCopyAll);
        if (!camera) {
            [coder failWithError:[NSError errorWithDomain:NSCocoaErrorDomain code:NSCoderInvalidValueError userInfo:nil]];
            return;
        }
    }
    void (*original)(id, SEL, NSCoder *) = (void *)atomic_load_explicit(&SGARCameraEncodeHook.predecessor, memory_order_acquire);
    original(camera, selector, coder);
}

static NSString *SGARCameraDescribe(id camera, SEL selector, BOOL multiline) {
    NSString *(*original)(id, SEL, BOOL) = (void *)atomic_load_explicit(&SGARCameraDescribeHook.predecessor, memory_order_acquire);
    if (object_getClass(camera) != SGARCopyCameraClass) return original(camera, selector, multiline);
    if (SGCurrentMode(@"camera") == SGModeNative) {
        NSString *description = original(camera, selector, multiline);
        if (SGCurrentMode(@"camera") == SGModeNative) return description;
    }
    id copy = SGARCameraCopyForRead(camera, SGARCameraCopyAll);
    return copy ? original(copy, selector, multiline) : @"<ARCamera>";
}

static void SGARConnectCameraCopy(void) {
    if (SGARCameraCopyHook.installed) return;
    Class camera = objc_lookUpClass("ARCamera");
    SEL copy = @selector(copyWithZone:);
    if (!SGARCameraCopyFields.transform)
        SGARCameraCopyFields = SGARReadCameraCopyLayout(camera, class_getInstanceMethod);
    if (!SGARCameraCopyFields.transform) return;
    SGARCopyCameraClass = camera;
    if (!SGARInstallPoseMethod(camera, copy, (IMP)SGARCameraCopy, &SGARCameraCopyHook)) return;

    SEL describe = sel_registerName("_description:");
    BOOL description = !SGARCameraDescribeHook.installed && SGAROwnSystemImplementation(camera, @selector(description), "@16@0:8") &&
        SGAROwnSystemImplementation(camera, describe, "@20@0:8B16") &&
        SGARInstallPoseMethod(camera, describe, (IMP)SGARCameraDescribe, &SGARCameraDescribeHook);
    @synchronized (SGARStatusLock) { SGARInstalledCount += description ? 2 : 1; }
}

typedef struct {
    __unsafe_unretained NSCoder *coder;
    simd_float4x4 pose;
} SGARCameraArchive;

static Class SGARArchiveCameraClass;
static SGFunctionRange SGARCameraArchiveRange;
static _Thread_local const SGARCameraArchive *SGARCurrentCameraArchive;
static _Atomic(IMP) SGARArchiveCameraPredecessor, SGARArchiveMatrixPredecessor;
static _Atomic(IMP) SGARArchiveDoublePredecessor, SGARArchiveFloatPredecessor;

static BOOL SGARArchiveField(NSCoder *coder, NSString *key, NSString *expectedKey, const void *caller) {
    if (!SGARCurrentCameraArchive || SGARCurrentCameraArchive->coder != coder) return NO;
#if __has_feature(ptrauth_calls)
    caller = ptrauth_strip(caller, ptrauth_key_return_address);
#endif
    uintptr_t address = (uintptr_t)caller - 1;
    return address >= SGARCameraArchiveRange.begin && address < SGARCameraArchiveRange.end &&
        [key isEqualToString:expectedKey];
}

static void SGARArchiveMatrix(NSCoder *coder, SEL selector, simd_float4x4 value, NSString *key) {
    if (SGARArchiveField(coder, key, @"transform", __builtin_return_address(0)))
        value = SGARCurrentCameraArchive->pose;
    void (*original)(NSCoder *, SEL, simd_float4x4, NSString *) =
        (void *)atomic_load_explicit(&SGARArchiveMatrixPredecessor, memory_order_acquire);
    original(coder, selector, value, key);
}

static void SGARArchiveDouble(NSCoder *coder, SEL selector, double value, NSString *key) {
    if (SGARArchiveField(coder, key, @"exposureDuration", __builtin_return_address(0))) value = 0;
    void (*original)(NSCoder *, SEL, double, NSString *) =
        (void *)atomic_load_explicit(&SGARArchiveDoublePredecessor, memory_order_acquire);
    original(coder, selector, value, key);
}

static void SGARArchiveFloat(NSCoder *coder, SEL selector, float value, NSString *key) {
    if (SGARArchiveField(coder, key, @"exposureOffset", __builtin_return_address(0))) value = 0;
    void (*original)(NSCoder *, SEL, float, NSString *) =
        (void *)atomic_load_explicit(&SGARArchiveFloatPredecessor, memory_order_acquire);
    original(coder, selector, value, key);
}

static BOOL SGARArchiveUsesNativeWriters(NSCoder *coder) {
    Class cls = object_getClass(coder), archiver = NSKeyedArchiver.class;
    if (cls == archiver) return YES;
    for (Class parent = class_getSuperclass(cls); parent; parent = class_getSuperclass(parent)) {
        if (parent != archiver) continue;
        // All three writes must reach the installed replacements before the
        // original encoder can hand protected values to a subclass.
        return class_getMethodImplementation(cls, sel_registerName("ar_encodeMatrix4x4:forKey:")) == (IMP)SGARArchiveMatrix &&
            class_getMethodImplementation(cls, @selector(encodeDouble:forKey:)) == (IMP)SGARArchiveDouble &&
            class_getMethodImplementation(cls, @selector(encodeFloat:forKey:)) == (IMP)SGARArchiveFloat;
    }
    return NO;
}

static void SGARArchiveCamera(id camera, SEL selector, NSCoder *coder) {
    void (*original)(id, SEL, NSCoder *) =
        (void *)atomic_load_explicit(&SGARArchiveCameraPredecessor, memory_order_acquire);
    // Keep nested writes out of the outer archive, including writes made while copying.
    SGARCameraArchive archive = {.coder = coder};
    const SGARCameraArchive *previous = SGARCurrentCameraArchive;
    SGARCurrentCameraArchive = NULL;
    @try {
        if (object_getClass(camera) == SGARArchiveCameraClass && SGCurrentMode(@"camera") != SGModeNative) {
            if (SGARArchiveUsesNativeWriters(coder)) {
                archive.pose = SGARFixedCameraPose();
                SGARCurrentCameraArchive = &archive;
            } else if (SGARCopyCameraClass == SGARArchiveCameraClass && SGARCameraCopyHook.installed &&
                       SGARCameraCopyFields.transform) {
                // A custom writer receives the values before any call to its superclass.
                camera = SGARCameraCopyForRead(camera, SGARCameraCopyAll);
                if (!camera) {
                    [coder failWithError:[NSError errorWithDomain:NSCocoaErrorDomain
                        code:NSCoderInvalidValueError userInfo:nil]];
                    return;
                }
            }
        }
        original(camera, selector, coder);
    } @finally { SGARCurrentCameraArchive = previous; }
}

static BOOL SGARConnectCameraArchive(void) {
    // A partially installed full pose hook may already own the encoder.
    if (SGARCameraEncodeHook.installed) return NO;
    Class camera = objc_lookUpClass("ARCamera"), archiver = NSKeyedArchiver.class;
    SEL encode = @selector(encodeWithCoder:), decode = @selector(initWithCoder:);
    IMP encoder = SGAROwnSystemImplementation(camera, encode, "v24@0:8@16");
    if (!encoder || !SGAROwnSystemImplementation(camera, decode, "@24@0:8@16") ||
        !class_conformsToProtocol(camera, @protocol(NSSecureCoding))) return NO;

    const void *image = SGARSystemMethodImage(class_getInstanceMethod(camera, encode));
    if (!image || SGARSystemMethodImage(class_getInstanceMethod(camera, decode)) != image) return NO;
    const void *start = (const void *)encoder;
#if __has_feature(ptrauth_calls)
    start = ptrauth_strip(start, ptrauth_key_function_pointer);
#endif
    SGFunctionRange range;
    if (!SGResolveFunctionRanges(image, &start, &range, 1)) return NO;

    SEL matrix = sel_registerName("ar_encodeMatrix4x4:forKey:");
    Method matrixEncoder = class_getInstanceMethod(NSCoder.class, matrix);
    if (!matrixEncoder || matrixEncoder != class_getInstanceMethod(archiver, matrix) ||
        SGARSystemMethodImage(matrixEncoder) != image ||
        strcmp(method_getTypeEncoding(matrixEncoder), "v88@0:8{?=[4]}16@80")) return NO;
    const struct { SEL selector; const char *encoding; IMP replacement; _Atomic(IMP) *predecessor; } scalars[] = {
        {@selector(encodeDouble:forKey:), "v32@0:8d16@24", (IMP)SGARArchiveDouble, &SGARArchiveDoublePredecessor},
        {@selector(encodeFloat:forKey:), "v28@0:8f16@20", (IMP)SGARArchiveFloat, &SGARArchiveFloatPredecessor},
    };
    for (NSUInteger i = 0; i < sizeof(scalars) / sizeof(*scalars); i++) {
        Method method = class_getInstanceMethod(archiver, scalars[i].selector);
        Dl_info source = {0};
        if (!SGARMethodImage(method, &source) || !source.dli_fname ||
            strcmp(source.dli_fname, "/System/Library/Frameworks/Foundation.framework/Foundation") ||
            strcmp(method_getTypeEncoding(method), scalars[i].encoding)) return NO;
    }
    for (NSUInteger i = 0; i < sizeof(scalars) / sizeof(*scalars); i++) {
        Method writer = class_getInstanceMethod(archiver, scalars[i].selector);
        if (!SGARInstallPublishedMethod(archiver, writer, scalars[i].replacement, scalars[i].predecessor)) return NO;
    }
    if (!SGARInstallPublishedMethod(archiver, matrixEncoder, (IMP)SGARArchiveMatrix, &SGARArchiveMatrixPredecessor)) return NO;
    SGARCameraArchiveRange = range;
    SGARArchiveCameraClass = camera;
    const char *arguments[] = {@encode(id)};
    return SGARConnectPublished(camera, encode, @encode(void), 1, arguments,
        (IMP)SGARArchiveCamera, &SGARArchiveCameraPredecessor);
}

static IMP SGARPoseMethodInImage(Class cls, SEL selector, const char *encoding, const void *image) {
    Method method = class_getInstanceMethod(cls, selector);
    const char *actual = method ? method_getTypeEncoding(method) : NULL;
    return actual && !strcmp(actual, encoding) && SGARSystemMethodImage(method) == image &&
        method != class_getInstanceMethod(class_getSuperclass(cls), selector) ? method_getImplementation(method) : NULL;
}

static const void *SGARConnectFixedPose(Class frame, BOOL *cameraArchive) {
    Class camera = NSClassFromString(@"ARCamera");
    SGARFixedPoseMethods methods;
    if (SGARFixedPoseCapability(frame, camera, class_getInstanceMethod, &methods) != SGCapabilityPresent) return NULL;
    const void *image = methods.image;
    SGARCameraCopyFields = methods.copyLayout;

    const struct {
        Class cls;
        SEL selector;
        IMP replacement;
        SGARPoseHook *hook;
    } hooks[] = {
#define SG_AR_INSTALL_HOOK(cls, selector, encoding, replacement) {cls, sel_registerName(selector), (IMP)replacement, &replacement##Hook},
        SG_AR_POSE_HOOKS(SG_AR_INSTALL_HOOK)
#undef SG_AR_INSTALL_HOOK
    };
    const NSUInteger count = sizeof(hooks) / sizeof(hooks[0]);
    SGARCameraViewImplementation = class_getMethodImplementation(camera, @selector(viewMatrixForOrientation:));
    if (methods.transformSetter) {
        SGARCameraSetTransform = (void (*)(id, SEL, simd_float4x4))method_getImplementation(methods.transformSetter);
        SGARCameraSetExposureDuration = (void (*)(id, SEL, NSTimeInterval))
            SGARPoseMethodInImage(camera, sel_registerName("setExposureDuration:"), "v24@0:8d16", image);
        SGARCameraSetExposureOffset = (void (*)(id, SEL, float))
            SGARPoseMethodInImage(camera, sel_registerName("setExposureOffset:"), "v20@0:8f16", image);
    }
    NSUInteger installed = 0;
    for (NSUInteger i = 0; i < count; i++) {
        // Keep the scoped archiver when its native matrix writer is available.
        // Its encoder is counted by SGARConnectPublished, not by this loop.
        if (hooks[i].selector == @selector(encodeWithCoder:) && SGARCameraCopyFields.transform) {
            *cameraArchive = SGARConnectCameraArchive();
            if (*cameraArchive) continue;
        }
        if (hooks[i].selector == @selector(transform)) SGARTransformReadClass = camera;
        if (hooks[i].selector == @selector(copyWithZone:)) SGARCopyCameraClass = camera;
        if (!SGARInstallPoseMethod(hooks[i].cls, hooks[i].selector, hooks[i].replacement, hooks[i].hook)) {
            // Both the encoder and the description use the installed copier independently.
            if (hooks[i].selector == @selector(encodeWithCoder:)) continue;
            break;
        }
        installed++;
    }
    @synchronized (SGARStatusLock) { SGARInstalledCount += installed; }
    if (installed + *cameraArchive != count) return NULL;
    SGARFixedCameraClass = camera;
    return image;
}

@interface SGARScenePose : NSObject
@property (nonatomic, weak) id node;
@property (nonatomic) simd_float4x4 originalTransform;
@property (nonatomic) simd_float4x4 appliedTransform;
@end

@implementation SGARScenePose
@end

@interface SGARSceneNodeSource : NSObject
@property (nonatomic, weak) id view;
@end

@implementation SGARSceneNodeSource
@end

static char SGARScenePoseKey;
static char SGARSceneNodeSourceKey;
static Ivar SGARSceneCameraNode;
static ptrdiff_t SGARSceneOrientationOffset;
static Class SGARSceneNodeClass;
static atomic_bool SGARSceneModelReadsConnected;
static id (*SGARScenePointOfView)(id, SEL);
static _Atomic(IMP) SGARScenePointOfViewOriginal;
static NSInteger (*SGARSceneRotationState)(id, SEL);
static NSInteger (*SGARSceneDisplayRotation)(NSInteger);
static simd_float4x4 (*SGARSceneNodeTransform)(id, SEL);
static _Atomic(IMP) SGARSceneSIMDTransformOriginal;
static _Atomic(IMP) SGARSceneTransformOriginal;
static _Atomic(IMP) SGARSceneSIMDPositionOriginal;
static _Atomic(IMP) SGARScenePositionOriginal;
static void (*SGARSceneSetNodeTransform)(id, SEL, simd_float4x4);
static void (*SGARSceneForceUpdateCamera)(id, SEL);
static _Atomic(IMP) SGARSceneRendererUpdateOriginal;

static simd_float4x4 SGARSceneFixedTransform(id view) {
    NSInteger orientation;
    const uint8_t *storage = (__bridge const void *)view;
    memcpy(&orientation, storage + SGARSceneOrientationOffset, sizeof(orientation));
    float radians = SGARSceneDisplayRotation(orientation) * (float)(M_PI / 180.0);
    float c = cosf(radians), s = sinf(radians);
    const simd_float4x4 display = {{{c, s, 0, 0}, {-s, c, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}};
    return simd_mul(SGARFixedCameraPose(), display);
}

static void SGARMarkSceneCameraNode(id view, id node) {
    if (!SGARSceneModelReadsConnected || object_getClass(node) != SGARSceneNodeClass ||
        object_getIvar(view, SGARSceneCameraNode) != node) return;
    SGARSceneNodeSource *source = objc_getAssociatedObject(node, &SGARSceneNodeSourceKey);
    if (source.view == view) return;
    source = [SGARSceneNodeSource new];
    source.view = view;
    objc_setAssociatedObject(node, &SGARSceneNodeSourceKey, source, OBJC_ASSOCIATION_RETAIN);
}

static id SGARReadScenePointOfView(id view, SEL selector) {
    id (*read)(id, SEL) = (void *)atomic_load_explicit(&SGARScenePointOfViewOriginal, memory_order_acquire);
    id node = read(view, selector);
    SGARMarkSceneCameraNode(view, node);
    return node;
}

static id SGARProtectedSceneNodeOwner(id node) {
    if (object_getClass(node) != SGARSceneNodeClass) return nil;
    SGARSceneNodeSource *source = objc_getAssociatedObject(node, &SGARSceneNodeSourceKey);
    id view = source.view;
    return view && object_getIvar(view, SGARSceneCameraNode) == node && SGCurrentMode(@"camera") != SGModeNative ? view : nil;
}

static simd_float4x4 SGARReadSceneSIMDTransform(id node, SEL selector) {
    simd_float4x4 (*read)(id, SEL) = (void *)atomic_load_explicit(&SGARSceneSIMDTransformOriginal, memory_order_acquire);
    simd_float4x4 original = read(node, selector);
    id view = SGARProtectedSceneNodeOwner(node);
    return view ? SGARSceneFixedTransform(view) : original;
}

static SCNMatrix4 SGARReadSceneTransform(id node, SEL selector) {
    SCNMatrix4 (*read)(id, SEL) = (void *)atomic_load_explicit(&SGARSceneTransformOriginal, memory_order_acquire);
    SCNMatrix4 original = read(node, selector);
    id view = SGARProtectedSceneNodeOwner(node);
    return view ? SCNMatrix4FromMat4(SGARSceneFixedTransform(view)) : original;
}

static simd_float3 SGARReadSceneSIMDPosition(id node, SEL selector) {
    simd_float3 (*read)(id, SEL) = (void *)atomic_load_explicit(&SGARSceneSIMDPositionOriginal, memory_order_acquire);
    simd_float3 original = read(node, selector);
    return SGARProtectedSceneNodeOwner(node) ? (simd_float3){0, 0, 0} : original;
}

static SCNVector3 SGARReadScenePosition(id node, SEL selector) {
    SCNVector3 (*read)(id, SEL) = (void *)atomic_load_explicit(&SGARScenePositionOriginal, memory_order_acquire);
    SCNVector3 original = read(node, selector);
    return SGARProtectedSceneNodeOwner(node) ? SCNVector3Make(0, 0, 0) : original;
}

static void SGARRefreshScenePose(id view) {
    SGARScenePose *state = objc_getAssociatedObject(view, &SGARScenePoseKey);
    BOOL protected = SGCurrentMode(@"camera") != SGModeNative;
    if ((!protected && !state) || SGARSceneRotationState(view, sel_registerName("rotationSnapshotState")) == 1) return;

    SEL getTransform = sel_registerName("simdTransform"), setTransform = sel_registerName("setSimdTransform:");
    if (!protected) {
        id savedNode = state.node;
        if (savedNode) {
            simd_float4x4 current = SGARSceneNodeTransform(savedNode, getTransform);
            simd_float4x4 applied = state.appliedTransform;
            if (!memcmp(&current, &applied, sizeof(current))) {
                SGARSceneSetNodeTransform(savedNode, setTransform, state.originalTransform);
                if (SGARScenePointOfView(view, @selector(pointOfView)) == savedNode &&
                    object_getIvar(view, SGARSceneCameraNode) == savedNode && SGCurrentMode(@"camera") == SGModeNative)
                    SGARSceneForceUpdateCamera(view, sel_registerName("_forceUpdateCamera"));
            }
        }
        objc_setAssociatedObject(view, &SGARScenePoseKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }

    id node = object_getIvar(view, SGARSceneCameraNode);
    if (object_getClass(node) != SGARSceneNodeClass || SGARScenePointOfView(view, @selector(pointOfView)) != node) return;
    simd_float4x4 fixed = SGARSceneFixedTransform(view);
    simd_float4x4 current = SGARSceneNodeTransform(node, getTransform);
    if (state.node != node) {
        state = [SGARScenePose new];
        state.node = node;
        state.originalTransform = current;
        objc_setAssociatedObject(view, &SGARScenePoseKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (memcmp(&current, &fixed, sizeof(fixed))) {
        SGARSceneSetNodeTransform(node, setTransform, fixed);
        current = SGARSceneNodeTransform(node, getTransform);
    }
    state.appliedTransform = current;
}

static void SGARSceneRendererUpdate(id view, SEL selector, id renderer, NSTimeInterval time) {
    void (*original)(id, SEL, id, NSTimeInterval) = (void *)atomic_load_explicit(&SGARSceneRendererUpdateOriginal, memory_order_acquire);
    if (SGARSceneModelReadsConnected)
        SGARMarkSceneCameraNode(view, object_getIvar(view, SGARSceneCameraNode));
    SGARRefreshScenePose(view);
    original(view, selector, renderer, time);
}

// SCNNode declares the SIMD types omitted from its Objective-C encodings.
// Use those encodings only for the public selectors named in SGARConnectScenePose.
static const void *SGARSceneModelMethodImage(Class owner, Method method, const char *encoding) {
    if (!owner || !method || strcmp(method_getTypeEncoding(method), encoding)) return NULL;
    SEL selector = method_getName(method);
    if (method != class_getInstanceMethod(owner, selector) ||
        method == class_getInstanceMethod(class_getSuperclass(owner), selector)) return NULL;

    Dl_info classImage = {0}, implementation = {0};
    if (!dladdr((__bridge const void *)owner, &classImage) || !classImage.dli_fname ||
        strcmp(classImage.dli_fname, "/System/Library/Frameworks/SceneKit.framework/SceneKit") ||
        !SGARMethodImage(method, &implementation) || implementation.dli_fbase != classImage.dli_fbase) return NULL;
    return implementation.dli_fbase;
}

static void *SGARCameraGeometrySymbol(IMP implementation, const char *name);

static Method SGARSceneViewMethod(Class view, SEL selector, const char *encoding) {
    Method method = class_getInstanceMethod(view, selector);
    Dl_info implementation = {0};
    return method && method != class_getInstanceMethod(class_getSuperclass(view), selector) &&
        !strcmp(method_getTypeEncoding(method), encoding) && SGARMethodImage(method, &implementation) &&
        implementation.dli_fname && !strcmp(implementation.dli_fname, class_getImageName(view)) ? method : NULL;
}

static BOOL SGARPrepareSceneMatrixReads(Class view) {
    // ARSCNView's native camera update uses the current interface orientation
    // for its camera node, including when the release renderer is in ARKitUI.
    Class parent = class_getSuperclass(view);
    if (!SGARSceneViewMethod(view, sel_registerName("_updateCamera:"), "v24@0:8@16")) return NO;

    Ivar interface = class_getInstanceVariable(view, "_interfaceOrientation");
    if (!interface || interface == class_getInstanceVariable(parent, "_interfaceOrientation") ||
        strcmp(ivar_getTypeEncoding(interface), @encode(NSInteger))) return NO;
    ptrdiff_t offset = ivar_getOffset(interface);
    size_t instanceSize = class_getInstanceSize(view);
    if (offset < 0 || (size_t)offset < class_getInstanceSize(parent) || (size_t)offset % _Alignof(NSInteger) ||
        (size_t)offset > instanceSize || sizeof(NSInteger) > instanceSize - (size_t)offset) return NO;

    IMP cameraView = SGARCameraViewImplementation ?: SGAROwnSystemImplementation(objc_lookUpClass("ARCamera"),
        @selector(viewMatrixForOrientation:), "{?=[4]}24@0:8q16");
    NSInteger (*displayRotation)(NSInteger) = SGARCameraGeometrySymbol(cameraView, "ARCameraToDisplayRotation");
    if (!displayRotation) return NO;

    SGARSceneOrientationOffset = offset;
    SGARSceneDisplayRotation = displayRotation;
    return YES;
}

static void SGARConnectSceneRendererPose(Class view, Class node, Class frame, const void *sceneImage) {
    SEL render = sel_registerName("_renderer:updateAtTime:");
    SEL force = sel_registerName("_forceUpdateCamera"), rotation = sel_registerName("rotationSnapshotState");
    Method forceCamera = SGARSceneViewMethod(view, force, "v16@0:8");
    Method rotationState = SGARSceneViewMethod(view, rotation, "q16@0:8");
    // Native rendering and forced restoration both update the model from the current render frame.
    if (!forceCamera || !rotationState || !SGARSceneViewMethod(view, render, "v32@0:8@16d24") ||
        !SGARSceneViewMethod(view, sel_registerName("currentRenderFrame"), "@16@0:8") ||
        !SGAROwnSystemImplementation(frame, @selector(camera), "@16@0:8")) return;

    Method getTransform = class_getInstanceMethod(node, sel_registerName("simdTransform"));
    Method setTransform = class_getInstanceMethod(node, sel_registerName("setSimdTransform:"));
    if (SGARSceneModelMethodImage(node, getTransform, "{?=[4]}16@0:8") != sceneImage ||
        SGARSceneModelMethodImage(node, setTransform, "v80@0:8{?=[4]}16") != sceneImage) return;

    SGARSceneRotationState = (NSInteger (*)(id, SEL))method_getImplementation(rotationState);
    SGARSceneNodeTransform = (simd_float4x4 (*)(id, SEL))method_getImplementation(getTransform);
    SGARSceneSetNodeTransform = (void (*)(id, SEL, simd_float4x4))method_getImplementation(setTransform);
    SGARSceneForceUpdateCamera = (void (*)(id, SEL))method_getImplementation(forceCamera);
    const char *renderArguments[] = {@encode(id), @encode(NSTimeInterval)};
    SGARConnectPublished(view, render, @encode(void), 2, renderArguments,
        (IMP)SGARSceneRendererUpdate, &SGARSceneRendererUpdateOriginal);
}

static void SGARConnectScenePose(Class view, Class frame, BOOL cameraTransformReady) {
    Class node = NSClassFromString(@"SCNNode");
    Class sceneView = NSClassFromString(@"SCNView");
    if (!node || !sceneView || !SGARViewImagePath(class_getImageName(view)) || class_getSuperclass(view) != sceneView) return;
    Ivar cameraNode = class_getInstanceVariable(view, "_cameraNode");
    if (!cameraNode || cameraNode == class_getInstanceVariable(sceneView, "_cameraNode") ||
        strcmp(ivar_getTypeEncoding(cameraNode), "@\"SCNNode\"")) return;

    SEL viewpoint = @selector(pointOfView);
    Method pointOfView = class_getInstanceMethod(view, viewpoint);
    const void *sceneImage = SGARSceneModelMethodImage(sceneView, pointOfView, "@16@0:8");
    if (!sceneImage) return;

    SGARSceneCameraNode = cameraNode;
    SGARSceneNodeClass = node;
    SGARScenePointOfView = (id (*)(id, SEL))method_getImplementation(pointOfView);
    BOOL matrixReads = SGARPrepareSceneMatrixReads(view);
    if (matrixReads && cameraTransformReady) SGARConnectSceneRendererPose(view, node, frame, sceneImage);

    // The real AR viewpoint is enough to identify the node for position reads.
    // The renderer still uses the original getters when comparing model storage.
    if (!SGARInstallPublishedMethod(view, pointOfView, (IMP)SGARReadScenePointOfView, &SGARScenePointOfViewOriginal)) return;
    const struct { const char *name; const char *encoding; IMP replacement; _Atomic(IMP) *original; BOOL needsOrientation; } reads[] = {
        {"simdTransform", "{?=[4]}16@0:8", (IMP)SGARReadSceneSIMDTransform, &SGARSceneSIMDTransformOriginal, YES},
        {"transform", "{SCNMatrix4=ffffffffffffffff}16@0:8", (IMP)SGARReadSceneTransform, &SGARSceneTransformOriginal, YES},
        {"simdPosition", "16@0:8", (IMP)SGARReadSceneSIMDPosition, &SGARSceneSIMDPositionOriginal},
        {"position", "{SCNVector3=fff}16@0:8", (IMP)SGARReadScenePosition, &SGARScenePositionOriginal},
    };
    for (NSUInteger i = 0; i < sizeof(reads) / sizeof(*reads); i++) {
        if (reads[i].needsOrientation && !matrixReads) continue;
        SEL selector = sel_registerName(reads[i].name);
        Method method = class_getInstanceMethod(node, selector);
        if (SGARSceneModelMethodImage(node, method, reads[i].encoding) != sceneImage ||
            !SGARInstallPublishedMethod(node, method, reads[i].replacement, reads[i].original)) continue;
        SGARSceneModelReadsConnected = YES;
        @synchronized (SGARStatusLock) {
            [SGARHookEntries addObject:[NSString stringWithFormat:@"SCNNode %s for the AR camera model", reads[i].name]];
            SGARInstalledCount++;
        }
    }
}

static BOOL SGARConnectFrameRayReads(Class frame, const void *poseImage, BOOL sessionRaycasts) {
    Class query = NSClassFromString(@"ARRaycastQuery");
    SEL create = @selector(raycastQueryFromPoint:allowingTarget:alignment:);
    SEL origin = @selector(origin), direction = @selector(direction);
    Method factory = class_getInstanceMethod(frame, create);
    if (!SGAROwnSystemImplementation(frame, create, "@48@0:8{CGPoint=dd}16q32q40")) return NO;
    BOOL readsFixedPose = poseImage && SGARSystemMethodImage(factory) == poseImage;
    // The public origin property returns simd_float3. Its ObjC encoding omits the vector.
    SGARRayOriginInstalled = SGAROwnSystemImplementation(query, origin, "16@0:8") &&
        SGARInstallPublishedMethod(query, class_getInstanceMethod(query, origin), (IMP)SGARRaycastOrigin,
            &SGARRaycastOriginPredecessor);
    if (!SGARRayOriginInstalled && !readsFixedPose) return NO;

    Class camera = NSClassFromString(@"ARCamera");
    IMP readCamera = SGAROwnSystemImplementation(frame, @selector(camera), "@16@0:8");
    SGARTransformRead readTransform = SGARTransformReadClass == camera && SGARCameraTransformHook.installed ?
        (SGARTransformRead)atomic_load_explicit(&SGARCameraTransformHook.predecessor, memory_order_acquire) : NULL;
    if (!readTransform)
        readTransform = (SGARTransformRead)SGAROwnSystemImplementation(camera, @selector(transform), "{?=[4]}16@0:8");
    BOOL haveCamera = readCamera && readTransform;
    SGARRayDirectionInstalled = SGARRayOriginInstalled && (readsFixedPose || haveCamera) &&
        SGAROwnSystemImplementation(query, direction, "16@0:8") &&
        SGARInstallPublishedMethod(query, class_getInstanceMethod(query, direction), (IMP)SGARRaycastDirection,
            &SGARRaycastDirectionPredecessor);
    SGARRayFrameClass = frame;
    SGARRayQueryClass = query;
    if (SGARRayDirectionInstalled && haveCamera) {
        SGARFrameRayCamera = (ARCamera *(*)(id, SEL))readCamera;
        SGARFrameRayCameraTransform = readTransform;
        SGARRayCameraClass = camera;
    }

    // Keep materializing the fixed pose in the native factory if a public
    // read or a native surface submission could still use the stored vectors.
    BOOL fixedFactory = readsFixedPose && !(SGARRayCameraClass && sessionRaycasts);
    BOOL installed = SGARInstallPublishedMethod(frame, factory,
        fixedFactory ? (IMP)SGARLegacyFrameRaycastQuery : (IMP)SGARFrameRaycastQueryForReads,
        &SGARFrameRaycastPredecessor);
    @synchronized (SGARStatusLock) {
        SGARInstalledCount += SGARRayOriginInstalled + SGARRayDirectionInstalled + installed;
    }
    return installed;
}

static BOOL SGARConnectCameraTransformRead(void) {
    Class camera = NSClassFromString(@"ARCamera");
    SEL transform = @selector(transform);
    // ARCamera declares simd_float4x4; the runtime encoding omits the vector element type.
    if (SGARCameraTransformHook.installed) return YES;
    if (!SGAROwnSystemImplementation(camera, transform, "{?=[4]}16@0:8")) return NO;
    SGARTransformReadClass = camera;
    if (!SGARInstallPublishedMethod(camera, class_getInstanceMethod(camera, transform),
        (IMP)SGARPublicCameraTransform, &SGARTransformReadOriginal)) return NO;
    @synchronized (SGARStatusLock) { SGARInstalledCount++; }
    return YES;
}

static simd_float3 (*SGAREulerFromMatrix)(simd_float4x4);
static _Atomic(IMP) SGARPublicCameraEulerOriginal;
static NSInteger (*SGARCameraDisplayRotation)(NSInteger);
static _Atomic(IMP) SGARPublicCameraViewOriginal;
static simd_float4x4 (*SGARCameraOpticalProjection)(id, SEL, NSInteger, CGSize, CGFloat, CGFloat);
static _Atomic(IMP) SGARPublicCameraProjectOriginal;
static _Atomic(IMP) SGARPublicCameraUnprojectOriginal;

static simd_float3 SGARPublicCameraEuler(id camera, SEL selector) {
    simd_float3 (*original)(id, SEL) =
        (void *)atomic_load_explicit(&SGARPublicCameraEulerOriginal, memory_order_acquire);
    if (object_getClass(camera) != SGARTransformReadClass || SGARUsesNativeCameraGeometry(camera))
        return original(camera, selector);
    if (!SGARScopedCameraPose && SGCurrentMode(@"camera") == SGModeNative) {
        simd_float3 angles = original(camera, selector);
        if (SGCurrentMode(@"camera") == SGModeNative) return angles;
    }
    return SGAREulerFromMatrix(SGARFixedCameraPose());
}

static simd_float4x4 SGARCameraToWorldForOrientation(simd_float4x4 pose, NSInteger orientation) {
    // ARKit composes the display quaternion on the right of the camera pose.
    float radians = (float)((double)SGARCameraDisplayRotation(orientation) * M_PI / 180.0);
    simd_quatf display = simd_quaternion(radians, (simd_float3){0, 0, 1});
    return simd_mul(pose, simd_matrix4x4(display));
}

static simd_float4x4 SGARFixedCameraView(NSInteger orientation) {
    return simd_inverse(SGARCameraToWorldForOrientation(SGARFixedCameraPose(), orientation));
}

static simd_float4x4 SGARPublicCameraView(id camera, SEL selector, NSInteger orientation) {
    simd_float4x4 (*original)(id, SEL, NSInteger) =
        (void *)atomic_load_explicit(&SGARPublicCameraViewOriginal, memory_order_acquire);
    if (object_getClass(camera) != SGARTransformReadClass || SGARUsesNativeCameraGeometry(camera))
        return original(camera, selector, orientation);
    if (!SGARScopedCameraPose && SGCurrentMode(@"camera") == SGModeNative) {
        simd_float4x4 view = original(camera, selector, orientation);
        if (SGCurrentMode(@"camera") == SGModeNative) return view;
    }
    return SGARFixedCameraView(orientation);
}

static CGPoint SGARPublicCameraProject(id camera, SEL selector, simd_float3 point, NSInteger orientation, CGSize viewport) {
    CGPoint (*original)(id, SEL, simd_float3, NSInteger, CGSize) =
        (void *)atomic_load_explicit(&SGARPublicCameraProjectOriginal, memory_order_acquire);
    if (object_getClass(camera) != SGARTransformReadClass || SGARUsesNativeCameraGeometry(camera))
        return original(camera, selector, point, orientation, viewport);
    if (!SGARScopedCameraPose && SGCurrentMode(@"camera") == SGModeNative) {
        CGPoint projected = original(camera, selector, point, orientation, viewport);
        if (SGCurrentMode(@"camera") == SGModeNative) return projected;
    }

    simd_float4x4 view = SGARFixedCameraView(orientation);
    // The native point method requests a float-promoted near plane and an infinite far plane.
    simd_float4x4 optics = SGARCameraOpticalProjection(camera,
        @selector(projectionMatrixForOrientation:viewportSize:zNear:zFar:), orientation, viewport, 1.0e-7f, 0.0);
    simd_float4 eye = view.columns[0] * point.x;
    eye = fma(view.columns[1], (simd_float4)point.y, eye);
    eye = fma(view.columns[2], (simd_float4)point.z, eye) + view.columns[3];
    simd_float4 clip = optics.columns[0] * eye.x;
    clip = fma(optics.columns[1], (simd_float4)eye.y, clip);
    clip = fma(optics.columns[2], (simd_float4)eye.z, clip);
    clip = fma(optics.columns[3], (simd_float4)eye.w, clip);
    // Match ARKit's depth divisor and float viewport normalization before scaling as CGFloat.
    float x = (clip.x / clip.z) + 1.0f;
    float y = 1.0f - (clip.y / clip.z);
    return CGPointMake(viewport.width * x * 0.5, viewport.height * y * 0.5);
}

static simd_float3 SGARPublicCameraUnproject(id camera, SEL selector, CGPoint point, simd_float4x4 plane,
                                           NSInteger orientation, CGSize viewport) {
    simd_float3 (*original)(id, SEL, CGPoint, simd_float4x4, NSInteger, CGSize) =
        (void *)atomic_load_explicit(&SGARPublicCameraUnprojectOriginal, memory_order_acquire);
    if (object_getClass(camera) != SGARTransformReadClass || SGARUsesNativeCameraGeometry(camera))
        return original(camera, selector, point, plane, orientation, viewport);
    if (!SGARScopedCameraPose && SGCurrentMode(@"camera") == SGModeNative) {
        simd_float3 result = original(camera, selector, point, plane, orientation, viewport);
        if (SGCurrentMode(@"camera") == SGModeNative) return result;
    }

    simd_float4x4 pose = SGARFixedCameraPose();
    simd_float4x4 optics = SGARCameraOpticalProjection(camera,
        @selector(projectionMatrixForOrientation:viewportSize:zNear:zFar:), orientation, viewport, 0.1, 0.0);
    simd_float4x4 inverse = simd_inverse(optics);
    float x = 2.0f * (float)(point.x / viewport.width);
    float y = 2.0f * (float)(point.y / viewport.height);
    x -= 1.0f;
    y = 1.0f - y;
    simd_float4 eye = inverse.columns[0] * x;
    eye = fma(inverse.columns[1], (simd_float4)y, eye);
    eye = fma(inverse.columns[2], (simd_float4)0.0f, eye) + inverse.columns[3];
    simd_float4 rayPoint = simd_mul(SGARCameraToWorldForOrientation(pose, orientation), eye / eye.w);
    simd_float3 origin = pose.columns[3].xyz;
    simd_float3 direction = simd_precise_normalize(rayPoint.xyz - origin);

    simd_float3 normal = plane.columns[1].xyz;
    float denominator = simd_dot(normal, direction);
    if (denominator > -FLT_EPSILON && denominator < FLT_EPSILON) return (simd_float3){NAN, NAN, NAN};
    // Preserve the native sign comparison, including zero at the ray origin and unordered operands.
    float numerator = simd_dot(normal, plane.columns[3].xyz - origin);
    int numeratorSign = (numerator > 0.0f) - (numerator < 0.0f);
    int denominatorSign = (denominator > 0.0f) - (denominator < 0.0f);
    if (numeratorSign != denominatorSign) return (simd_float3){NAN, NAN, NAN};
    simd_float3 offset = direction * (numerator / denominator);
    return origin + offset;
}

static void *SGARCameraGeometrySymbol(IMP implementation, const char *name) {
    if (!implementation) return NULL;
    const void *entry = (const void *)implementation;
#if __has_feature(ptrauth_calls)
    entry = ptrauth_strip(entry, ptrauth_key_function_pointer);
#endif
    Dl_info method = {0}, helper = {0};
    if (!dladdr(entry, &method) || !method.dli_fbase || !SGARSystemImagePath(method.dli_fname)) return NULL;
    void *handle = dlopen(method.dli_fname, RTLD_NOLOAD | RTLD_LAZY | RTLD_LOCAL | RTLD_FIRST);
    if (!handle) return NULL;
    void *symbol = dlsym(handle, name);
    const void *address = symbol;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    BOOL sameImage = address && dladdr(address, &helper) && helper.dli_fbase == method.dli_fbase;
    dlclose(handle);
    return sameImage ? symbol : NULL;
}

static BOOL SGARConnectCameraEulerRead(void) {
    if (SGARCameraEulerHook.installed) return NO;
    SEL selector = @selector(eulerAngles);
    // The published getter supplies the vector type missing from its ObjC encoding.
    // The native implementation passes a simd_float4x4 to the named SIMD helper.
    IMP implementation = SGAROwnSystemImplementation(SGARTransformReadClass, selector, "16@0:8");
    SGAREulerFromMatrix = SGARCameraGeometrySymbol(implementation, "AREulerAnglesFromMatrix");
    if (!SGAREulerFromMatrix ||
        !SGARInstallPublishedMethod(SGARTransformReadClass, class_getInstanceMethod(SGARTransformReadClass, selector),
            (IMP)SGARPublicCameraEuler, &SGARPublicCameraEulerOriginal)) return NO;
    @synchronized (SGARStatusLock) { SGARInstalledCount++; }
    return YES;
}

static void SGARConnectCameraViewRead(void) {
    SEL selector = @selector(viewMatrixForOrientation:);
    // ARKit declares the full matrix return. The native helper maps NSInteger orientation to degrees.
    IMP implementation = SGARCameraViewHook.installed ? SGARCameraViewImplementation :
        SGAROwnSystemImplementation(SGARTransformReadClass, selector, "{?=[4]}24@0:8q16");
    SGARCameraDisplayRotation = SGARCameraGeometrySymbol(implementation, "ARCameraToDisplayRotation");
    if (!SGARCameraDisplayRotation || SGARCameraViewHook.installed ||
        !SGARInstallPublishedMethod(SGARTransformReadClass, class_getInstanceMethod(SGARTransformReadClass, selector),
            (IMP)SGARPublicCameraView, &SGARPublicCameraViewOriginal)) return;
    @synchronized (SGARStatusLock) { SGARInstalledCount++; }
}

static void SGARConnectCameraProjectionReads(void) {
    Class camera = SGARTransformReadClass;
    SEL point = @selector(projectPoint:orientation:viewportSize:);
    SEL plane = @selector(unprojectPoint:ontoPlaneWithTransform:orientation:viewportSize:);
    if (!SGARCameraOpticalProjection) return;
    NSUInteger installed = 0;
    if (!SGARCameraProjectHook.installed && SGAROwnSystemImplementation(camera, point, "{CGPoint=dd}56@0:816q32{CGSize=dd}40") &&
        SGARInstallPublishedMethod(camera, class_getInstanceMethod(camera, point),
            (IMP)SGARPublicCameraProject, &SGARPublicCameraProjectOriginal)) installed++;
    if (!SGARCameraUnprojectHook.installed && SGAROwnSystemImplementation(camera, plane, "120@0:8{CGPoint=dd}16{?=[4]}32q96{CGSize=dd}104") &&
        SGARInstallPublishedMethod(camera, class_getInstanceMethod(camera, plane),
            (IMP)SGARPublicCameraUnproject, &SGARPublicCameraUnprojectOriginal)) installed++;
    @synchronized (SGARStatusLock) { SGARInstalledCount += installed; }
}

static simd_float4x4 SGARInvalidCameraView(void) {
    const simd_float4 invalid = {NAN, NAN, NAN, NAN};
    return (simd_float4x4){{invalid, invalid, invalid, invalid}};
}

static BOOL SGARCameraCopyPreservesOptics(id camera, id copy, NSInteger orientation, CGSize viewport) {
    SEL projection = @selector(projectionMatrixForOrientation:viewportSize:zNear:zFar:);
    id previous = SGARNativeCameraGeometryReceiver;
    @try {
        // Compare native optical output at the requested orientation and viewport.
        // Both cameras use the same clipping planes for this comparison only.
        SGARNativeCameraGeometryReceiver = camera;
        simd_float4x4 source = SGARCameraOpticalProjection(camera, projection, orientation, viewport, 0.1, 100.0);
        SGARNativeCameraGeometryReceiver = copy;
        simd_float4x4 fixed = SGARCameraOpticalProjection(copy, projection, orientation, viewport, 0.1, 100.0);
        return memcmp(&source, &fixed, sizeof(source)) == 0;
    } @finally { SGARNativeCameraGeometryReceiver = previous; }
}

// Let ARKit calculate using the copied pose, optics and original call arguments.
#define SG_AR_COPY_GEOMETRY_READ(type, name, parameters, arguments, fields, copyMatches, unavailable) \
    static _Atomic(IMP) name##Predecessor; \
    static type name parameters { \
        type (*original) parameters = (void *)atomic_load_explicit(&name##Predecessor, memory_order_acquire); \
        if (object_getClass(camera) != SGARCopyCameraClass || SGARUsesNativeCameraGeometry(camera)) \
            return original arguments; \
        if (!SGARScopedCameraPose && SGCurrentMode(@"camera") == SGModeNative) { \
            type result = original arguments; \
            if (SGCurrentMode(@"camera") == SGModeNative) return result; \
        } \
        __attribute__((objc_precise_lifetime)) id copy = SGARCameraCopyForRead(camera, fields); \
        if (!copy || !(copyMatches)) return unavailable; \
        id previous = SGARNativeCameraGeometryReceiver; \
        SGARNativeCameraGeometryReceiver = copy; \
        camera = copy; \
        @try { return original arguments; } \
        @finally { SGARNativeCameraGeometryReceiver = previous; } \
    }

SG_AR_COPY_GEOMETRY_READ(simd_float3, SGARCameraEulerOnCopy,
    (id camera, SEL selector), (camera, selector), SGARCameraCopyPose, YES, ((simd_float3){NAN, NAN, NAN}))
SG_AR_COPY_GEOMETRY_READ(simd_float4x4, SGARCameraViewOnCopy,
    (id camera, SEL selector, NSInteger orientation), (camera, selector, orientation), SGARCameraCopyPose, YES,
    SGARInvalidCameraView())
SG_AR_COPY_GEOMETRY_READ(CGPoint, SGARCameraProjectOnCopy,
    (id camera, SEL selector, simd_float3 point, NSInteger orientation, CGSize viewport),
    (camera, selector, point, orientation, viewport), SGARCameraCopyPose,
    SGARCameraCopyPreservesOptics(camera, copy, orientation, viewport), CGPointMake(NAN, NAN))
SG_AR_COPY_GEOMETRY_READ(simd_float3, SGARCameraUnprojectOnCopy,
    (id camera, SEL selector, CGPoint point, simd_float4x4 plane, NSInteger orientation, CGSize viewport),
    (camera, selector, point, plane, orientation, viewport), SGARCameraCopyPose,
    SGARCameraCopyPreservesOptics(camera, copy, orientation, viewport), ((simd_float3){NAN, NAN, NAN}))
SG_AR_COPY_GEOMETRY_READ(simd_float4x4, SGARCameraViewForRotationAngle,
    (id camera, SEL selector, CGFloat angle), (camera, selector, angle), SGARCameraCopyAll, YES, SGARInvalidCameraView())
SG_AR_COPY_GEOMETRY_READ(CGPoint, SGARCameraProjectForRotationAngle,
    (id camera, SEL selector, simd_float3 point, CGFloat angle, CGSize viewport),
    (camera, selector, point, angle, viewport), SGARCameraCopyAll, YES, CGPointMake(NAN, NAN))
SG_AR_COPY_GEOMETRY_READ(simd_float3, SGARCameraUnprojectForRotationAngle,
    (id camera, SEL selector, CGPoint point, simd_float4x4 plane, CGFloat angle, CGSize viewport),
    (camera, selector, point, plane, angle, viewport), SGARCameraCopyAll, YES, ((simd_float3){NAN, NAN, NAN}))
#undef SG_AR_COPY_GEOMETRY_READ

static void SGARConnectCameraCopyGeometryReads(void) {
    Class camera = SGARCopyCameraClass;
    if (!SGARCameraCopyHook.installed || (!SGARCameraCopyFields.transform && !SGARCameraSetTransform)) return;
    // The published ObjC declarations supply the vector element types that
    // the encoded signatures omit. Already hooked methods fail the provider check.
    const struct { const char *name; const char *encoding; IMP replacement; _Atomic(IMP) *slot; BOOL needsOptics; } methods[] = {
        {"eulerAngles", "16@0:8", (IMP)SGARCameraEulerOnCopy, &SGARCameraEulerOnCopyPredecessor, NO},
        {"viewMatrixForOrientation:", "{?=[4]}24@0:8q16", (IMP)SGARCameraViewOnCopy, &SGARCameraViewOnCopyPredecessor, NO},
        {"projectPoint:orientation:viewportSize:", "{CGPoint=dd}56@0:816q32{CGSize=dd}40",
            (IMP)SGARCameraProjectOnCopy, &SGARCameraProjectOnCopyPredecessor, YES},
        {"unprojectPoint:ontoPlaneWithTransform:orientation:viewportSize:", "120@0:8{CGPoint=dd}16{?=[4]}32q96{CGSize=dd}104",
            (IMP)SGARCameraUnprojectOnCopy, &SGARCameraUnprojectOnCopyPredecessor, YES},
        {"viewMatrixForViewRotationAngle:", "{?=[4]}24@0:8d16", (IMP)SGARCameraViewForRotationAngle,
            &SGARCameraViewForRotationAnglePredecessor, NO},
        {"projectPoint:viewRotationAngle:viewportSize:", "{CGPoint=dd}56@0:816d32{CGSize=dd}40",
            (IMP)SGARCameraProjectForRotationAngle, &SGARCameraProjectForRotationAnglePredecessor, NO},
        {"unprojectPoint:ontoPlaneWithTransform:viewRotationAngle:viewportSize:", "120@0:8{CGPoint=dd}16{?=[4]}32d96{CGSize=dd}104",
            (IMP)SGARCameraUnprojectForRotationAngle, &SGARCameraUnprojectForRotationAnglePredecessor, NO},
    };
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(*methods); i++) {
        if (methods[i].needsOptics && !SGARCameraOpticalProjection) continue;
        SEL selector = sel_registerName(methods[i].name);
        IMP current = SGAROwnSystemImplementation(camera, selector, methods[i].encoding);
        if (!current) continue;
        atomic_store_explicit(methods[i].slot, current, memory_order_release);
        IMP original = NULL;
        if (!SGInstallInstanceHook(camera, selector, methods[i].replacement, &original)) continue;
        atomic_store_explicit(methods[i].slot, original, memory_order_release);
        @synchronized (SGARStatusLock) {
            [SGARHookEntries addObject:[NSString stringWithFormat:@"ARCamera %s uses the fixed camera pose", methods[i].name]];
            SGARInstalledCount++;
        }
    }
}

static void SGARConnectCameraExposure(void) {
    Class camera = NSClassFromString(@"ARCamera");
    const struct {
        SEL selector;
        const char *encoding;
        const char *result;
        IMP replacement;
        _Atomic(IMP) *original;
    } getters[] = {
        {@selector(exposureDuration), "d16@0:8", @encode(NSTimeInterval), (IMP)SGARExposureDuration, &SGARExposureDurationOriginal},
        {@selector(exposureOffset), "f16@0:8", @encode(float), (IMP)SGARExposureOffset, &SGARExposureOffsetOriginal},
    };
    for (NSUInteger i = 0; i < sizeof(getters) / sizeof(getters[0]); i++) {
        SEL selector = getters[i].selector;
        if (SGAROwnSystemImplementation(camera, selector, getters[i].encoding))
            SGARConnectPublished(camera, selector, getters[i].result, 0, NULL, getters[i].replacement, getters[i].original);
    }
}

static void SGARConnectEnvironmentProbe(void) {
    Class probe = objc_lookUpClass("AREnvironmentProbeAnchor");
    if (!SGARSystemImagePath(class_getImageName(probe))) return;
    Class parent = class_getSuperclass(probe);
    SEL texture = sel_registerName("environmentTexture");
    if (SGARSystemMethodImage(class_getInstanceMethod(probe, texture)))
        SGARConnectPublished(probe, texture, @encode(id), 0, NULL, (IMP)SGAREnvironmentTexture, &SGAREnvironmentTextureOriginal);
    if (parent != objc_lookUpClass("ARAnchor")) return;

    const struct {
        const char *name, *propertyType, *encoding, *result;
        IMP replacement;
        _Atomic(IMP) *original;
    } getters[] = {
        {"colorHistogram", "@\"NSData\"", "@16@0:8", @encode(id), (IMP)SGARProbeHistogram, &SGARProbeHistogramOriginal},
        {"opaquePixelPercentage", "f", "f16@0:8", @encode(float), (IMP)SGARProbeOpacity, &SGARProbeOpacityOriginal},
    };
    for (NSUInteger i = 0; i < sizeof(getters) / sizeof(getters[0]); i++) {
        const char *name = getters[i].name;
        objc_property_t property = class_getProperty(probe, name);
        SEL selector = sel_registerName(name);
        if (!property || property == class_getProperty(parent, name) ||
            !SGAROwnSystemImplementation(probe, selector, getters[i].encoding)) continue;
        char *type = property_copyAttributeValue(property, "T");
        char *getter = property_copyAttributeValue(property, "G");
        BOOL matches = type && !strcmp(type, getters[i].propertyType) && (!getter || !strcmp(getter, name));
        free(getter);
        free(type);
        if (matches) SGARConnectPublished(probe, selector, getters[i].result, 0, NULL, getters[i].replacement, getters[i].original);
    }
}

void SGInstallARHooksWithResolvedInstaller(SGResolvedFunctionHook install) {
    SGARStatusLock = [NSObject new];
    SGARHookEntries = [NSMutableArray array];
    Class frame = NSClassFromString(@"ARFrame");
    if (!frame || !NSClassFromString(@"ARSCNView") || !NSClassFromString(@"ARSKView")) {
        // Loading ARKitCore alone need not load the public framework's view classes.
        SGARFrameworkHandle = dlopen("/System/Library/Frameworks/ARKit.framework/ARKit", RTLD_NOW | RTLD_LOCAL);
        frame = NSClassFromString(@"ARFrame");
    }
    Class depth = NSClassFromString(@"ARDepthData");
    SGARConnectAudio(NSClassFromString(@"ARSession"));
    BOOL worldMap = SGARConnectWorldMap();
    SGARConnectReferenceObject();
    BOOL sessionRaycasts = SGARConnectSurfaceQueries(frame);
    SGARConnectSpriteBackdrop(install);
    if (!frame) { SGARPublishStatus(); return; }
    NSArray<NSString *> *detectionAnchors = SGARResolveDetectionAnchors();
    SGARConnectFrameAnchors(frame, detectionAnchors);
    NSUInteger anchorDeliveries = SGARConnectAnchorDelivery();
    SGARConnectViewAnchors(NSClassFromString(@"ARSCNView"), YES);
    SGARConnectViewAnchors(NSClassFromString(@"ARSKView"), NO);
    SGARConnectSceneBackdrop(NSClassFromString(@"ARSCNView"));
    BOOL cameraArchive = NO;
    const void *poseImage = SGARConnectFixedPose(frame, &cameraArchive);
    BOOL fixedPose = poseImage != NULL;
    if (!fixedPose) {
        SGARConnectCameraCopy();
        if (!cameraArchive) cameraArchive = SGARConnectCameraArchive();
    }
    SGARConnectCameraExposure();
    BOOL frameRayReads = SGARConnectFrameRayReads(frame, poseImage, sessionRaycasts);
    BOOL cameraTransformRead = !fixedPose && SGARConnectCameraTransformRead();
    SGARConnectScenePose(NSClassFromString(@"ARSCNView"), frame, fixedPose || cameraTransformRead);
    if (cameraTransformRead || SGARCopyCameraClass) {
        IMP projection = SGAROwnSystemImplementation(SGARCopyCameraClass ?: SGARTransformReadClass,
            @selector(projectionMatrixForOrientation:viewportSize:zNear:zFar:), "{?=[4]}56@0:8q16{CGSize=dd}24d40d48");
        SGARCameraOpticalProjection = (simd_float4x4 (*)(id, SEL, NSInteger, CGSize, CGFloat, CGFloat))projection;
    }
    if (cameraTransformRead) {
        SGARConnectCameraEulerRead();
        SGARConnectCameraViewRead();
        if (SGARCameraDisplayRotation) SGARConnectCameraProjectionReads();
    }
    SGARConnectCameraCopyGeometryReads();
    BOOL cameraComparison = SGARConnectCameraComparison();
    SEL mappingStatus = @selector(worldMappingStatus);
    if (SGARSystemMethodImage(class_getInstanceMethod(frame, mappingStatus))) {
        SGARConnectPublished(frame, mappingStatus, @encode(ARWorldMappingStatus), 0, NULL,
            (IMP)SGARWorldMappingStatus, &SGARWorldMappingStatusOriginal);
    }
    BOOL retainedLight = SGARConnectRetainedLight(frame);
    BOOL frameLight = SGARConnectPublished(frame, @selector(lightEstimate), @encode(id), 0, NULL,
        (IMP)SGARLightEstimate, &SGARLightEstimateOriginal);
    BOOL sceneDepthSource = SGAROwnSystemImplementation(frame, @selector(sceneDepth), "@16@0:8") != NULL;
    BOOL smoothedSceneDepthSource = SGAROwnSystemImplementation(frame, @selector(smoothedSceneDepth), "@16@0:8") != NULL;
    SGARSceneDepthKeys depthKeys = SGARResolveSceneDepthKeys(frame);
    // A direct KVC read can also hand out the native depth object before protection changes.
    BOOL retainedSceneDepth = (sceneDepthSource || smoothedSceneDepthSource || depthKeys.scene || depthKeys.smoothed) &&
        SGARConnectRetainedSceneDepth(frame, depth);
    SGARSceneDepthSourceVerified = retainedSceneDepth && sceneDepthSource;
    SGARSmoothedSceneDepthSourceVerified = retainedSceneDepth && smoothedSceneDepthSource;
    BOOL capturedImage = SGARConnectPublished(frame, sel_registerName("capturedImage"), @encode(CVPixelBufferRef),
        0, NULL, (IMP)SGARCapturedImage, &SGARCapturedImagePredecessor);
    BOOL capturedDepth = NO, depthTimestamp = NO, grainIntensity = NO;
    BOOL sceneDepthRead = NO, smoothedDepthRead = NO;
    const struct {
        const char *name;
        const char *result;
        IMP replacement;
        _Atomic(IMP) *original;
        BOOL *installed;
    } getters[] = {
        {"capturedDepthData", @encode(id), (IMP)SGARCapturedDepth, &SGARCapturedDepthOriginal, &capturedDepth},
        {"capturedDepthDataTimestamp", @encode(NSTimeInterval), (IMP)SGARCapturedDepthTimestamp, &SGARCapturedDepthTimestampOriginal, &depthTimestamp},
        {"cameraGrainTexture", @encode(id), (IMP)SGARGrainTexture, &SGARGrainTextureOriginal, NULL},
        {"cameraGrainIntensity", @encode(float), (IMP)SGARGrainIntensity, &SGARGrainIntensityOriginal, &grainIntensity},
        {"rawFeaturePoints", @encode(id), (IMP)SGARRawFeaturePoints, &SGARRawFeaturePointsOriginal, NULL},
        {"detectedBody", @encode(id), (IMP)SGARDetectedBody, &SGARDetectedBodyOriginal, NULL},
        {"sceneDepth", @encode(id), (IMP)SGARSceneDepth, &SGARSceneDepthOriginal, &sceneDepthRead},
        {"smoothedSceneDepth", @encode(id), (IMP)SGARSmoothedSceneDepth, &SGARSmoothedSceneDepthOriginal, &smoothedDepthRead},
        {"exifData", @encode(id), (IMP)SGARExifData, &SGARExifDataOriginal, NULL},
        {"segmentationBuffer", @encode(CVPixelBufferRef), (IMP)SGARSegmentation, &SGARSegmentationOriginal, NULL},
        {"estimatedDepthData", @encode(CVPixelBufferRef), (IMP)SGAREstimatedDepth, &SGAREstimatedDepthOriginal, NULL}
    };
    for (NSUInteger i = 0; i < sizeof(getters) / sizeof(getters[0]); i++) {
        BOOL installed = SGARConnectPublished(frame, sel_registerName(getters[i].name), getters[i].result,
            0, NULL, getters[i].replacement, getters[i].original);
        if (getters[i].installed) *getters[i].installed = installed;
    }
    atomic_store_explicit(&SGARSpriteProducerReady, SGARSpriteProducerInstalled && capturedImage,
                          memory_order_release);
    BOOL trackingFrames = fixedPose && frameRayReads && capturedImage && SGARConnectCaptureSession();

    SGARConnectEnvironmentProbe();
    // Returning nil for a verified frame key needs no retained depth map or fallback buffer.
    // Cover subclass accessors when both native frame fields and their map delivery are qualified.
    BOOL depthKeysInstalled = SGARConnectSceneDepthKeys(frame, depthKeys,
        depthKeys.scene && depthKeys.smoothed && SGARSceneDepthSourceVerified && SGARSmoothedSceneDepthSourceVerified);
    @synchronized (SGARStatusLock) {
        if (grainIntensity && capturedDepth && depthTimestamp)
            [SGARHookEntries addObject:@"Protected frames have zero grain intensity and no captured depth or depth timestamp"];
        [SGARHookEntries addObject:retainedLight && frameLight ? @"Saved basic light estimates read as neutral under protection" :
            @"Saved light estimates are unavailable on this runtime"];
        if (worldMap) [SGARHookEntries addObject:@"World maps requested or completed while camera protection is on are withheld"];
        if (fixedPose) [SGARHookEntries addObject:@"Camera pose and derived frame reads use a fixed position and the configured rotation"];
        else if (cameraTransformRead) [SGARHookEntries addObject:@"Direct ARCamera transform reads use a fixed position and the configured rotation"];
        else [SGARHookEntries addObject:@"Fixed camera pose is unavailable on this runtime"];
        BOOL copyExposure = SGARCameraCopyFields.transform || (SGARCameraSetExposureDuration && SGARCameraSetExposureOffset);
        if (SGARCameraCopyHook.installed && copyExposure)
            [SGARHookEntries addObject:@"Camera copies use the fixed pose and zero exposure"];
        if (SGARCameraDescribeHook.installed && copyExposure)
            [SGARHookEntries addObject:@"Camera descriptions use the fixed pose and zero exposure"];
        if (cameraArchive)
            [SGARHookEntries addObject:SGARCameraCopyHook.installed && SGARCameraCopyFields.transform ?
                @"Camera archives use the fixed pose and zero exposure" :
                @"Standard camera archives use the fixed pose and zero exposure"];
        else if (SGARCameraEncodeHook.installed && copyExposure)
            [SGARHookEntries addObject:@"Camera archives use the fixed pose and zero exposure"];
        if (cameraComparison) [SGARHookEntries addObject:@"Camera comparison uses visible readings and a stable hash"];
        if (frameRayReads && SGARRayOriginInstalled) [SGARHookEntries addObject:SGARRayDirectionInstalled ?
            @"Direct origin and direction reads on saved frame rays use the fixed camera pose" :
            @"Direct origin reads on saved frame rays return zero under protection"];
        if ((retainedSceneDepth && depthKeysInstalled) || (SGARSceneDepthSourceVerified && sceneDepthRead) ||
            (SGARSmoothedSceneDepthSourceVerified && smoothedDepthRead))
            [SGARHookEntries addObject:@"Saved scene depth maps have no valid pixels or confidence under protection"];
        [SGARHookEntries addObject:anchorDeliveries == 3 ? @"Camera protection filters detected anchors on the session delegate queue" :
            atomic_load_explicit(&SGARTypedAnchorEvents, memory_order_acquire) ?
                @"Anchor filtering requires a matching native delegate read and an existing callback method" :
            @"Some session anchor callbacks could not be connected"];
        [SGARHookEntries addObject:@"Camera tracking state, color frame timing and geometry on individual anchors are unchanged"];
        [SGARHookEntries addObject:@"Base implementations only; overriding subclasses and previously delivered visual data are not intercepted"];
        [SGARHookEntries addObject:trackingFrames ? @"Supported AR sessions receive blank frames with the camera input disconnected" :
            @"ARKit's internal video session could not be identified on this runtime"];
    }
    SGARPublishStatus();
}

void SGInstallARHooks(void) {
    SGInstallARHooksWithResolvedInstaller(NULL);
}
