#import "SGARWorldTrackingSupport.h"
#import "SGMethodArguments.h"
#import <CoreMedia/CMSampleBuffer.h>
#import <CoreVideo/CVPixelBuffer.h>
#import <ARKit/ARCamera.h>
#import <ARKit/ARFrame.h>
#import <simd/simd.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

BOOL SGARMethodMatches(Method method, const char *result, NSUInteger count, const char **arguments) {
    if (!method) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (signature.numberOfArguments != count + 2 || strcmp(signature.methodReturnType, result) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    for (NSUInteger i = 0; i < count; i++) {
        if (strcmp([signature getArgumentTypeAtIndex:i + 2], arguments[i])) return NO;
    }
    return YES;
}

BOOL SGARMethodImage(Method method, Dl_info *info) {
    if (!method) return NO;
    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    return dladdr(address, info) && info->dli_fbase;
}

BOOL SGARSystemImagePath(const char *path) {
    return path && (!strcmp(path, "/System/Library/Frameworks/ARKit.framework/ARKit") ||
        !strcmp(path, "/System/Library/PrivateFrameworks/ARKitCore.framework/ARKitCore") ||
        !strcmp(path, "/System/Library/SubFrameworks/ARKitCore.framework/ARKitCore"));
}

const void *SGARSystemMethodImage(Method method) {
    Dl_info info = {0};
    return SGARMethodImage(method, &info) && SGARSystemImagePath(info.dli_fname) ? info.dli_fbase : NULL;
}

static SGCapability SGARWorldTrackingMethod(Method method, Dl_info *info) {
    if (!method) return SGCapabilityAbsent;
    // Another plugin may have replaced the method in Settings only.
    if (!SGARMethodImage(method, info) || !SGARSystemImagePath(info->dli_fname)) return SGCapabilityUnconfirmed;
    return SGCapabilityPresent;
}

static Method SGARDispatchedMethod(Class cls, SEL selector, SGARMethodLookup lookup) {
    return lookup(cls, selector) ? class_getInstanceMethod(cls, selector) : NULL;
}

static BOOL SGAROwnMethod(Class cls, SEL selector, const char *encoding, SGARMethodLookup lookup) {
    Method method = SGARDispatchedMethod(cls, selector, lookup);
    Dl_info image = {0};
    return method && method != SGARDispatchedMethod(class_getSuperclass(cls), selector, lookup) &&
        !strcmp(method_getTypeEncoding(method), encoding) && SGARMethodImage(method, &image) &&
        image.dli_fname && !strcmp(class_getImageName(cls), image.dli_fname);
}

static Ivar SGARBackingField(Class cls, SEL getter, const char *methodType, const char *propertyType,
                               const char *fieldType, size_t size, size_t alignment, SGARMethodLookup lookup) {
    if (!SGAROwnMethod(cls, getter, methodType, lookup)) return NULL;
    const char *name = sel_getName(getter);
    Class parent = class_getSuperclass(cls);
    objc_property_t property = class_getProperty(cls, name);
    if (!property || property == class_getProperty(parent, name)) return NULL;
    char *backing = property_copyAttributeValue(property, "V");
    char *type = property_copyAttributeValue(property, "T");
    Ivar field = backing ? class_getInstanceVariable(cls, backing) : NULL;
    BOOL matches = type && !strcmp(type, propertyType) && field &&
        field != class_getInstanceVariable(parent, backing) && !strcmp(ivar_getTypeEncoding(field), fieldType);
    free(backing);
    free(type);
    if (!matches) return NULL;

    ptrdiff_t offset = ivar_getOffset(field);
    size_t instanceSize = class_getInstanceSize(cls);
    if (offset < 0 || (size_t)offset < class_getInstanceSize(parent) || (size_t)offset % alignment ||
        (size_t)offset > instanceSize || size > instanceSize - (size_t)offset) return NULL;
    // The public matrix declaration supplies the element type omitted from its ObjC encoding.
    // Its full storage must fit before the next native ivar.
    unsigned int count = 0;
    Ivar *ivars = class_copyIvarList(cls, &count);
    for (unsigned int i = 0; i < count; ++i) {
        ptrdiff_t other = ivar_getOffset(ivars[i]);
        if (ivars[i] != field && other >= offset && (size_t)(other - offset) < size) {
            offset = 0;
            break;
        }
    }
    free(ivars);
    return offset ? field : NULL;
}

SGARCameraCopyLayout SGARReadCameraCopyLayout(Class camera, SGARMethodLookup lookup) {
    if (!camera || !SGARSystemImagePath(class_getImageName(camera)) || class_getSuperclass(camera) != NSObject.class ||
        !class_conformsToProtocol(camera, @protocol(NSCopying)) ||
        !SGAROwnMethod(camera, @selector(copyWithZone:), "@24@0:8^{_NSZone=}16", lookup))
        return (SGARCameraCopyLayout){0};
    Ivar transform = SGARBackingField(camera, @selector(transform), "{?=[4]}16@0:8", "{?=[4]}", "{?=\"columns\"[4]}",
        sizeof(simd_float4x4), _Alignof(simd_float4x4), lookup);
    Ivar duration = SGARBackingField(camera, @selector(exposureDuration), "d16@0:8", @encode(NSTimeInterval),
        @encode(NSTimeInterval), sizeof(NSTimeInterval), _Alignof(NSTimeInterval), lookup);
    Ivar offset = SGARBackingField(camera, @selector(exposureOffset), "f16@0:8", @encode(float),
        @encode(float), sizeof(float), _Alignof(float), lookup);
    if (!transform || !duration || !offset) return (SGARCameraCopyLayout){0};
    return (SGARCameraCopyLayout){ivar_getOffset(transform), ivar_getOffset(duration), ivar_getOffset(offset)};
}

static SGCapability SGARFixedPoseMethod(Class cls, SEL selector, const char *encoding, const void *image,
                                       SGARMethodLookup lookup, Method *matchedMethod) {
    Method method = SGARDispatchedMethod(cls, selector, lookup);
    Dl_info implementation = {0};
    SGCapability capability = SGARWorldTrackingMethod(method, &implementation);
    if (capability != SGCapabilityPresent) return capability;
    const char *actual = method_getTypeEncoding(method);
    if (implementation.dli_fbase != image || method == SGARDispatchedMethod(class_getSuperclass(cls), selector, lookup) ||
        !actual || strcmp(actual, encoding)) return SGCapabilityIncompatible;
    if (matchedMethod) *matchedMethod = method;
    return SGCapabilityPresent;
}

#if defined(__arm64__)
// The native calculations must ask this camera for its pose. For a frame
// query the receiver of transform must come from the same frame's camera.
static BOOL SGARReadsPose(const struct mach_header_64 *image, SGFunctionRange code, SEL read, BOOL fromFrame) {
    SGMethodArguments state = {0};
    SGMethodEnterFrame(&state);
    state.x[0] = (SGMethodValue){SGValueInput, 0};
    for (uintptr_t pc = code.begin; pc < code.end; pc += 4) {
        uint32_t op = *(const uint32_t *)pc;
        if ((op & 0xfc000000) == 0x94000000) {
            const char *call = SGMethodRuntimeCall(pc, op);
            SGMethodValue receiver = state.x[0], selector = state.x[1];
            SGMethodClearVolatileArguments(&state);
            if (!call) continue;
            if (!strcmp(call, "objc_msgSend") && selector.kind == SGValueNumber) {
                BOOL onSelf = receiver.kind == SGValueInput && receiver.value == 0;
                if ((SEL)selector.value == read && (fromFrame ? receiver.kind == SGValueReturn : onSelf))
                    return YES;
                if (fromFrame && onSelf && (SEL)selector.value == @selector(camera))
                    state.x[0] = (SGMethodValue){SGValueReturn, pc};
            } else if (!strcmp(call, "objc_retainAutoreleasedReturnValue") || !strcmp(call, "objc_retain")) {
                state.x[0] = receiver;
            }
        } else if ((op & 0x0e000000) == 0x0e000000) {
            // FP/SIMD conversions may write a general-purpose destination.
            if ((op & 31) != 31) state.x[op & 31] = (SGMethodValue){0};
        } else if ((op & 0x3f000000) == 0x3d000000 || (op & 0x3f800000) == 0x2d000000) {
            // Vector transfers without writeback leave the base unchanged.
            if (!(op & (1u << 22))) memset(state.stack, 0, sizeof(state.stack));
        } else if (!SGMethodMoveInFrame(&state, image, pc, op)) {
            return NO;
        }
    }
    return NO;
}
#endif

static BOOL SGARPoseDependencies(Class frame, Class camera, const void *image, SGARMethodLookup lookup) {
#if defined(__arm64__)
    const struct { Class owner; SEL selector, read; } uses[] = {
        {camera, @selector(eulerAngles), @selector(transform)},
        {camera, @selector(viewMatrixForOrientation:), @selector(transform)},
        {camera, @selector(projectPoint:orientation:viewportSize:), @selector(viewMatrixForOrientation:)},
        {camera, @selector(unprojectPoint:ontoPlaneWithTransform:orientation:viewportSize:), @selector(transform)},
        {frame, @selector(raycastQueryFromPoint:allowingTarget:alignment:), @selector(transform)},
    };
    enum { count = sizeof(uses) / sizeof(*uses) };
    const void *starts[count];
    SGFunctionRange ranges[count];
    for (NSUInteger i = 0; i < count; ++i) {
        Method method = SGARDispatchedMethod(uses[i].owner, uses[i].selector, lookup);
        if (SGARSystemMethodImage(method) != image) return NO;
        starts[i] = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
        starts[i] = ptrauth_strip(starts[i], ptrauth_key_function_pointer);
#endif
    }
    if (!SGResolveFunctionRanges(image, starts, ranges, count)) return NO;
    for (NSUInteger i = 0; i < count; ++i) {
        if (!SGARReadsPose(image, ranges[i], uses[i].read, uses[i].owner == frame)) return NO;
    }
    return YES;
#else
    return NO;
#endif
}

SGCapability SGARFixedPoseCapability(Class frame, Class camera, SGARMethodLookup lookup, SGARFixedPoseMethods *resolved) {
    if (!frame || !camera) return SGCapabilityAbsent;
    if (camera != objc_lookUpClass("ARCamera") || frame != objc_lookUpClass("ARFrame") ||
        !SGARSystemImagePath(class_getImageName(camera)) || !SGARSystemImagePath(class_getImageName(frame)))
        return SGCapabilityUnconfirmed;

    Method transformMethod = SGARDispatchedMethod(camera, @selector(transform), lookup);
    if (!transformMethod) return SGCapabilityAbsent;
    Dl_info transform = {0};
    if (!SGARMethodImage(transformMethod, &transform) || !transform.dli_fname ||
        strcmp(class_getImageName(camera), transform.dli_fname) || strcmp(class_getImageName(frame), transform.dli_fname))
        return SGCapabilityUnconfirmed;
    const void *image = transform.dli_fbase;

    const struct { Class cls; const char *selector; const char *encoding; } methods[] = {
        {frame, "camera", "@16@0:8"},
        {camera, "initWithIntrinsics:imageResolution:", "@80@0:8{?=[3]}16{CGSize=dd}64"},
#define SG_AR_POSE_REQUIREMENT(cls, selector, encoding, replacement) {cls, selector, encoding},
        SG_AR_POSE_HOOKS(SG_AR_POSE_REQUIREMENT)
#undef SG_AR_POSE_REQUIREMENT
        {frame, "raycastQueryFromPoint:allowingTarget:alignment:", "@48@0:8{CGPoint=dd}16q32q40"},
    };
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(*methods); i++) {
        SGCapability capability = SGARFixedPoseMethod(methods[i].cls, sel_registerName(methods[i].selector),
            methods[i].encoding, image, lookup, NULL);
        if (capability != SGCapabilityPresent) return capability;
    }
    if (!SGARPoseDependencies(frame, camera, image, lookup)) return SGCapabilityIncompatible;
    SGARCameraCopyLayout layout = SGARReadCameraCopyLayout(camera, lookup);
    Method setter = NULL;
    if (!layout.transform) {
        SGCapability capability = SGARFixedPoseMethod(camera, sel_registerName("setTransform:"), "v80@0:8{?=[4]}16",
            image, lookup, &setter);
        if (capability != SGCapabilityPresent) return capability;
    }
    if (resolved) *resolved = (SGARFixedPoseMethods){image, layout, setter};
    return SGCapabilityPresent;
}

SGCapability SGARCaptureSessionCapability(Class owner, Class receiver, SGARMethodLookup lookup, SGARCaptureMethods *resolved) {
    SEL start = sel_registerName("start");
    SEL captureSession = sel_registerName("captureSession");
    SEL captureOutputs = sel_registerName("outputsForSynchronizer");
    SEL sample = sel_registerName("captureOutput:didOutputSampleBuffer:fromConnection:");
    SEL synchronized = sel_registerName("dataOutputSynchronizer:didOutputSynchronizedDataCollection:");
    Dl_info ownerStart = {0};
    SGCapability capability = SGARWorldTrackingMethod(lookup(owner, start), &ownerStart);
    if (capability != SGCapabilityPresent) return capability;
    if (!receiver) return SGCapabilityAbsent;
    if (owner != objc_lookUpClass("ARParentImageSensor") || receiver != objc_lookUpClass("ARImageSensor") ||
        class_getSuperclass(owner) != NSObject.class || class_getSuperclass(receiver) != NSObject.class ||
        !SGARSystemImagePath(class_getImageName(owner)) || !SGARSystemImagePath(class_getImageName(receiver)) ||
        strcmp(class_getImageName(owner), ownerStart.dli_fname) || strcmp(class_getImageName(receiver), ownerStart.dli_fname))
        return SGCapabilityIncompatible;

    const char *sampleArguments[] = {@encode(id), @encode(CMSampleBufferRef), @encode(id)};
    const char *synchronizedArguments[] = {@encode(id), @encode(id)};
    const struct { Class cls; SEL selector; const char *result; NSUInteger count; const char **arguments; } methods[] = {
        {owner, start, @encode(void), 0, NULL},
        {owner, sel_registerName("stop"), @encode(void), 0, NULL},
        {receiver, sel_registerName("stop"), @encode(void), 0, NULL},
        {receiver, captureOutputs, @encode(id), 0, NULL},
        {receiver, sample, @encode(void), 3, sampleArguments},
        {receiver, synchronized, @encode(void), 2, synchronizedArguments},
    };
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(*methods); i++) {
        Class cls = methods[i].cls;
        SEL selector = methods[i].selector;
        Method method = lookup(cls, selector);
        Dl_info implementation = {0};
        capability = SGARWorldTrackingMethod(method, &implementation);
        if (capability != SGCapabilityPresent) return capability;
        if (lookup(class_getSuperclass(cls), selector) == method || implementation.dli_fbase != ownerStart.dli_fbase ||
            !SGARMethodMatches(method, methods[i].result, methods[i].count, methods[i].arguments)) return SGCapabilityIncompatible;
    }
    SGARCaptureMethods access = {.receiverClass = receiver};
    const struct { Class cls; SEL selector; const char *type; Ivar *field; } fields[] = {
        {owner, captureSession, "@\"AVCaptureSession\"", &access.ownerSession},
        {receiver, captureSession, "@\"AVCaptureSession\"", &access.receiverSession},
        {owner, sel_registerName("sensors"), "@\"NSMutableArray\"", &access.sensors},
        {receiver, sel_registerName("captureDevice"), "@\"AVCaptureDevice\"", &access.device},
        {receiver, sel_registerName("videoOutput"), "@\"AVCaptureVideoDataOutput\"", &access.video},
        {receiver, sel_registerName("calibrationOutput"), "@\"AVCaptureCameraCalibrationDataOutput\"", &access.calibration},
        {receiver, sel_registerName("outputSynchronizer"), "@\"AVCaptureDataOutputSynchronizer\"", &access.synchronizer},
    };
    for (NSUInteger i = 0; i < sizeof(fields) / sizeof(*fields); ++i) {
        Ivar field = SGARBackingField(fields[i].cls, fields[i].selector, "@16@0:8", fields[i].type,
            fields[i].type, sizeof(id), _Alignof(id), lookup);
        if (!field) return SGCapabilityIncompatible;
        *fields[i].field = field;
    }
    if (resolved) {
        access.ownerCaptureSession = (void *)class_getMethodImplementation(owner, captureSession);
        access.receiverCaptureSession = (void *)class_getMethodImplementation(receiver, captureSession);
        access.receiverOutputs = (void *)class_getMethodImplementation(receiver, captureOutputs);
        *resolved = access;
    }
    return SGCapabilityPresent;
}

SGCapability SGARFrameImageCapability(Class frame, SGARMethodLookup lookup) {
    Method method = lookup(frame, sel_registerName("capturedImage"));
    Dl_info implementation = {0};
    SGCapability capability = SGARWorldTrackingMethod(method, &implementation);
    if (capability != SGCapabilityPresent) return capability;
    return SGARMethodMatches(method, @encode(CVPixelBufferRef), 0, NULL) ? SGCapabilityPresent : SGCapabilityIncompatible;
}
