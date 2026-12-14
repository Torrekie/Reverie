#import "SGAxisSample.h"
#import "SGMotionSample.h"
#import <dlfcn.h>
#import <objc/runtime.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

typedef struct { float x, y, z; } SGAxisSampleValues;

_Static_assert(sizeof(SGAxisSampleValues) == 12, "Core Motion axis sample size differs");
_Static_assert(__alignof__(SGAxisSampleValues) == 4, "Core Motion axis sample alignment differs");

typedef id (*SGAxisSampleInitializer)(id __attribute__((ns_consumed)), SEL,
    SGAxisSampleValues, NSTimeInterval) __attribute__((ns_returns_retained));

static Class SGAxisSampleClasses[3];
static SEL SGAxisSampleSelectors[3];
static SGAxisSampleInitializer SGAxisSampleInitializers[3];
static const char SGAxisSampleImagePath[] = "/System/Library/Frameworks/CoreMotion.framework/CoreMotion";

static const struct {
    const char *name, *internalName, *getter, *initializer;
    const char *internalInitializer, *setter, *ivar;
} SGAxisSampleKinds[] = {
    {"CMAccelerometerData", "CMAccelerometerDataInternal", "acceleration", "initWithAcceleration:andTimestamp:",
        "initWithAcceleration:", "setAcceleration:", "fAcceleration"},
    {"CMGyroData", "CMGyroDataInternal", "rotationRate", "initWithRotationRate:andTimestamp:",
        "initWithRotationRate:", "setRotationRate:", "fRotationRate"},
    {"CMMagnetometerData", "CMMagnetometerDataInternal", "magneticField", "initWithMagneticField:andTimestamp:",
        "initWithMagneticField:", "setMagneticField:", "fMagneticField"}
};

static const void *SGAxisSampleImage(IMP implementation) {
    const void *address = (const void *)implementation;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    return dladdr(address, &image) && image.dli_fname && !strcmp(image.dli_fname, SGAxisSampleImagePath) ?
        image.dli_fbase : NULL;
}

static BOOL SGAxisSampleABIMatches(Method method, const char *result, NSUInteger count, const char **arguments) {
    if (!method) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (signature.numberOfArguments != count + 2 || strcmp(signature.methodReturnType, result) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    for (NSUInteger i = 0; i < count; i++)
        if (strcmp([signature getArgumentTypeAtIndex:i + 2], arguments[i])) return NO;
    return YES;
}

static BOOL SGAxisSampleLayoutMatches(Class cls, Class superclass, size_t size,
    const char *name, const char *type, ptrdiff_t offset) {
    if (!cls || class_getSuperclass(cls) != superclass || class_getInstanceSize(cls) != size) return NO;
    unsigned int count = 0;
    Ivar *ivars = class_copyIvarList(cls, &count);
    BOOL matches = count == 1 && !strcmp(ivar_getName(ivars[0]), name) &&
        !strcmp(ivar_getTypeEncoding(ivars[0]), type) && ivar_getOffset(ivars[0]) == offset;
    free(ivars);
    return matches && !class_getInstanceMethod(cls, NSSelectorFromString(@".cxx_construct")) &&
        !class_getInstanceMethod(cls, NSSelectorFromString(@".cxx_destruct"));
}

BOOL SGPrepareAxisSampleFactory(NSUInteger kind) {
    if (kind >= 3) return NO;
    if (SGAxisSampleInitializers[kind]) return YES;
    Class sample = objc_getClass(SGAxisSampleKinds[kind].name);
    Class internal = objc_getClass(SGAxisSampleKinds[kind].internalName);
    Class logItem = NSClassFromString(@"CMLogItem"), logInternal = NSClassFromString(@"CMLogItemInternal");
    const char *axesType = "{?=\"x\"f\"y\"f\"z\"f}";
    // The internal classes' metadata size is 20; class_getInstanceSize rounds
    // it to a machine word, so the runtime layout check expects 24 on arm64.
    if (!SGAxisSampleLayoutMatches(sample, logItem, 24, "_internal", @encode(id), 16) ||
        !SGAxisSampleLayoutMatches(logItem, NSObject.class, 16, "_internalLogItem", @encode(id), 8) ||
        !SGAxisSampleLayoutMatches(internal, NSObject.class, 24, SGAxisSampleKinds[kind].ivar, axesType, 8) ||
        !SGAxisSampleLayoutMatches(logInternal, NSObject.class, 16, "fTimestamp", @encode(double), 8)) return NO;

    Method objectInit = class_getInstanceMethod(NSObject.class, @selector(init));
    Method objectDealloc = class_getInstanceMethod(NSObject.class, NSSelectorFromString(@"dealloc"));
    SEL selector = sel_registerName(SGAxisSampleKinds[kind].initializer);
    Method initializer = class_getInstanceMethod(sample, selector);
    if (!initializer) return NO;
    const void *image = SGAxisSampleImage(method_getImplementation(initializer));
    if (!image) return NO;
    for (Class cls in @[sample, internal, logItem, logInternal]) {
        const char *path = class_getImageName(cls);
        if (!path || strcmp(path, SGAxisSampleImagePath)) return NO;
        Method init = class_getInstanceMethod(cls, @selector(init));
        if (!SGAxisSampleABIMatches(init, @encode(id), 0, NULL) ||
            method_getImplementation(init) != method_getImplementation(objectInit)) return NO;
        Method dealloc = class_getInstanceMethod(cls, NSSelectorFromString(@"dealloc"));
        if (!SGAxisSampleABIMatches(dealloc, @encode(void), 0, NULL)) return NO;
        if (cls == internal || cls == logInternal) {
            if (method_getImplementation(dealloc) != method_getImplementation(objectDealloc)) return NO;
        } else if (SGAxisSampleImage(method_getImplementation(dealloc)) != image) return NO;
    }

    // Native init/copy/coder/dealloc manage the complete backing. The encoder
    // and description must not run on the older synthetic subclasses.
    const char *objectArguments[] = {@encode(id)}, *zoneArguments[] = {@encode(NSZone *)};
    const char *timeArguments[] = {@encode(NSTimeInterval)};
    const char *axisArguments[] = {@encode(SGAxisSampleValues)};
    const char *initializerArguments[] = {@encode(SGAxisSampleValues), @encode(NSTimeInterval)};
    const struct { Class cls; const char *name, *result; NSUInteger count; const char **arguments; } methods[] = {
        {sample, SGAxisSampleKinds[kind].initializer, @encode(id), 2, initializerArguments},
        {sample, SGAxisSampleKinds[kind].getter, @encode(CMAcceleration), 0, NULL},
        {sample, "timestamp", @encode(NSTimeInterval), 0, NULL},
        {sample, "copyWithZone:", @encode(id), 1, zoneArguments},
        {sample, "initWithCoder:", @encode(id), 1, objectArguments},
        {sample, "encodeWithCoder:", @encode(void), 1, objectArguments},
        {sample, "description", @encode(id), 0, NULL},
        {internal, SGAxisSampleKinds[kind].internalInitializer, @encode(id), 1, axisArguments},
        {internal, SGAxisSampleKinds[kind].setter, @encode(void), 1, axisArguments},
        {internal, "copyWithZone:", @encode(id), 1, zoneArguments},
        {logItem, "initWithTimestamp:", @encode(id), 1, timeArguments},
        {logItem, "timestamp", @encode(NSTimeInterval), 0, NULL},
        {logItem, "copyWithZone:", @encode(id), 1, zoneArguments},
        {logItem, "initWithCoder:", @encode(id), 1, objectArguments},
        {logItem, "encodeWithCoder:", @encode(void), 1, objectArguments},
        {logInternal, "initWithTimestamp:", @encode(id), 1, timeArguments}
    };
    for (size_t i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
        Method method = class_getInstanceMethod(methods[i].cls, sel_registerName(methods[i].name));
        if (!SGAxisSampleABIMatches(method, methods[i].result, methods[i].count, methods[i].arguments) ||
            SGAxisSampleImage(method_getImplementation(method)) != image) return NO;
    }

    SGAxisSampleClasses[kind] = sample;
    SGAxisSampleSelectors[kind] = selector;
    SGAxisSampleInitializers[kind] = (SGAxisSampleInitializer)method_getImplementation(initializer);
    return YES;
}

id SGCreateAxisSample(NSUInteger kind, NSDictionary *rule, NSTimeInterval timestamp) {
    if (kind >= 3 || !SGAxisSampleInitializers[kind]) return nil;
    SGAxisSampleValues values = {0, 0, 0};
    if (kind != 1) {
        CMDeviceMotion *motion = SGMotionCreateMotion(rule, CMAttitudeReferenceFrameXArbitraryZVertical);
        if (kind == 0) {
            CMAcceleration acceleration = motion.gravity;
            values = (SGAxisSampleValues){(float)acceleration.x, (float)acceleration.y, (float)acceleration.z};
        } else {
            CMMagneticField field = motion.magneticField.field;
            values = (SGAxisSampleValues){(float)field.x, (float)field.y, (float)field.z};
        }
    }
    // The inspected gyro stores degrees per second internally. Its fixed zero
    // rate needs no unit conversion; the other axes use their native units.
    return SGAxisSampleInitializers[kind]([SGAxisSampleClasses[kind] alloc], SGAxisSampleSelectors[kind], values, timestamp);
}
