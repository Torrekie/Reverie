#import "SGFusionSample.h"
#import "SGMotionSample.h"
#import <dlfcn.h>
#import <objc/runtime.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

// The inspected initializers take scalar-first quaternions. The public
// CMQuaternion getter instead returns x, y, z, w.
typedef struct { double w, x, y, z; } SGFusionQuaternion;
typedef struct { float x, y, z; } SGFusionAxes;
typedef struct {
    SGFusionQuaternion quaternion;
    SGFusionAxes userAcceleration;
    SGFusionAxes rotationRate;
    SGFusionAxes magneticField;
    int calibrationLevel;
    bool doingYawCorrection;
    bool doingBiasEstimation;
    bool unused;
    float heading;
    bool fusedWithVision;
    bool usingVisionCorrections;
    int sensorLocation;
} SGFusionValues;
typedef struct {
    SGFusionQuaternion quaternion;
    SGFusionAxes userAcceleration;
    SGFusionAxes rotationRate;
    SGFusionAxes magneticField;
    int calibrationLevel;
    bool doingYawCorrection;
    bool doingBiasEstimation;
    bool unused;
    float heading;
    int sensorLocation;
} SGFusionValues2420;
typedef struct { float headingAccuracy; } SGFusionInternalValues;

_Static_assert(sizeof(SGFusionQuaternion) == 32, "Core Motion quaternion size differs");
_Static_assert(sizeof(SGFusionAxes) == 12, "Core Motion fusion axis size differs");
_Static_assert(sizeof(SGFusionValues) == 88, "Core Motion fusion sample size differs");
_Static_assert(__alignof__(SGFusionValues) == 8, "Core Motion fusion sample alignment differs");
_Static_assert(offsetof(SGFusionValues, userAcceleration) == 32, "Core Motion fusion acceleration offset differs");
_Static_assert(offsetof(SGFusionValues, rotationRate) == 44, "Core Motion fusion rotation offset differs");
_Static_assert(offsetof(SGFusionValues, magneticField) == 56, "Core Motion fusion field offset differs");
_Static_assert(offsetof(SGFusionValues, calibrationLevel) == 68, "Core Motion fusion calibration offset differs");
_Static_assert(offsetof(SGFusionValues, doingYawCorrection) == 72, "Core Motion fusion correction offset differs");
_Static_assert(offsetof(SGFusionValues, doingBiasEstimation) == 73, "Core Motion fusion estimation offset differs");
_Static_assert(offsetof(SGFusionValues, unused) == 74, "Core Motion fusion reserved field differs");
_Static_assert(offsetof(SGFusionValues, heading) == 76, "Core Motion fusion heading offset differs");
_Static_assert(offsetof(SGFusionValues, fusedWithVision) == 80, "Core Motion fusion vision offset differs");
_Static_assert(offsetof(SGFusionValues, usingVisionCorrections) == 81, "Core Motion fusion vision correction offset differs");
_Static_assert(offsetof(SGFusionValues, sensorLocation) == 84, "Core Motion fusion source offset differs");
_Static_assert(sizeof(SGFusionValues2420) == 88, "Core Motion 2420 fusion sample size differs");
_Static_assert(__alignof__(SGFusionValues2420) == 8, "Core Motion 2420 fusion sample alignment differs");
_Static_assert(offsetof(SGFusionValues2420, heading) == 76, "Core Motion 2420 fusion heading offset differs");
_Static_assert(offsetof(SGFusionValues2420, sensorLocation) == 80, "Core Motion 2420 fusion source offset differs");
_Static_assert(sizeof(SGFusionInternalValues) == 4, "Core Motion fusion internal sample size differs");

// An 88-byte structure is still a by-value parameter. On the inspected arm64e
// ABI its compiler-owned argument copy travels in x2, followed by s0 and d1.
typedef id (*SGFusionInitializer)(id __attribute__((ns_consumed)), SEL,
    SGFusionValues, SGFusionInternalValues, NSTimeInterval) __attribute__((ns_returns_retained));
typedef id (*SGFusionInitializer2420)(id __attribute__((ns_consumed)), SEL,
    SGFusionValues2420, SGFusionInternalValues, NSTimeInterval) __attribute__((ns_returns_retained));
typedef id (*SGFusionAttitudeInitializer)(id __attribute__((ns_consumed)), SEL,
    SGFusionQuaternion) __attribute__((ns_returns_retained));

static Class SGFusionClass;
static Class SGFusionAttitudeClass;
static SEL SGFusionSelector;
static SEL SGFusionAttitudeSelector;
static SGFusionInitializer SGFusionInit;
static SGFusionInitializer2420 SGFusionInit2420;
static SGFusionAttitudeInitializer SGFusionAttitudeInit;

static const void *SGFusionNativeImage(IMP implementation) {
    const void *address = (const void *)implementation;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    if (!address || !dladdr(address, &image) || !image.dli_fname ||
        strcmp(image.dli_fname, "/System/Library/Frameworks/CoreMotion.framework/CoreMotion")) return NULL;
    return image.dli_fbase;
}

static BOOL SGFusionSampleABIMatches(Method method, const char *result, NSUInteger count, const char **arguments) {
    if (!method) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (signature.numberOfArguments != count + 2 || strcmp(signature.methodReturnType, result) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    for (NSUInteger i = 0; i < count; i++)
        if (strcmp([signature getArgumentTypeAtIndex:i + 2], arguments[i])) return NO;
    return YES;
}

typedef struct {
    const char *name, *type;
    ptrdiff_t offset;
} SGFusionIvar;

static BOOL SGFusionSampleLayoutMatches(Class cls, Class superclass, size_t size,
    const SGFusionIvar *expected, unsigned int expectedCount) {
    if (!cls || class_getSuperclass(cls) != superclass || class_getInstanceSize(cls) != size) return NO;
    unsigned int count = 0;
    Ivar *ivars = class_copyIvarList(cls, &count);
    BOOL matches = count == expectedCount;
    for (unsigned int i = 0; matches && i < count; i++)
        matches = !strcmp(ivar_getName(ivars[i]), expected[i].name) &&
            !strcmp(ivar_getTypeEncoding(ivars[i]), expected[i].type) &&
            ivar_getOffset(ivars[i]) == expected[i].offset;
    free(ivars);
    return matches && !class_getInstanceMethod(cls, NSSelectorFromString(@".cxx_construct")) &&
        !class_getInstanceMethod(cls, NSSelectorFromString(@".cxx_destruct"));
}

static BOOL SGFusionLayoutMatches(Class internal, Method constructor, BOOL layout2420) {
    const char *valuesType = layout2420 ? @encode(SGFusionValues2420) : @encode(SGFusionValues);
    const char *fusion[] = {valuesType, @encode(SGFusionInternalValues)};
    const char *fusionTime[] = {valuesType, @encode(SGFusionInternalValues), @encode(NSTimeInterval)};
    if (!SGFusionSampleABIMatches(constructor, @encode(id), 3, fusionTime) ||
        !SGFusionSampleABIMatches(class_getInstanceMethod(internal, sel_registerName("initWithDeviceMotion:internal:")),
            @encode(id), 2, fusion) ||
        !SGFusionSampleABIMatches(class_getInstanceMethod(internal, sel_registerName("setDeviceMotion:internal:")),
            @encode(void), 2, fusion)) return NO;
    const char *axesType = "{?=\"x\"d\"y\"d\"z\"d}";
    SGFusionIvar internalIvars[] = {
        {"fGravity", axesType, 8}, {"fUserAcceleration", axesType, 32}, {"fRotationRate", axesType, 56},
        {"fAttitude", "@\"CMAttitude\"", 80}, {"fMagneticField", axesType, 88},
        {"fMagneticFieldCalibrationLevel", @encode(int), 112},
        {"fDoingYawCorrection", @encode(bool), 116}, {"fDoingBiasEstimation", @encode(bool), 117},
        {"fHeading", @encode(float), 120}, {"fHeadingAccuracy", @encode(float), 124},
        {"fFusedWithVision", @encode(bool), 128}, {"fUsingVisionCorrections", @encode(bool), 129},
        {"fSensorLocation", @encode(NSInteger), 136}
    };
    if (layout2420) internalIvars[10] = (SGFusionIvar){"fSensorLocation", @encode(NSInteger), 128};
    return SGFusionSampleLayoutMatches(internal, NSObject.class, layout2420 ? 136 : 144,
        internalIvars, layout2420 ? 11 : 13);
}

BOOL SGPrepareFusionSampleFactory(void) {
    if (SGFusionInit || SGFusionInit2420) return YES;
    Class sample = objc_getClass("CMDeviceMotion"), internal = objc_getClass("CMDeviceMotionInternal");
    Class attitude = objc_getClass("CMAttitude"), attitudeInternal = objc_getClass("CMAttitudeInternal");
    Class logItem = objc_getClass("CMLogItem"), logInternal = objc_getClass("CMLogItemInternal");
    if (!sample || !internal || !attitude || !attitudeInternal || !logItem || !logInternal) return NO;
    for (Class cls in @[sample, internal, attitude, attitudeInternal, logItem, logInternal]) {
        const char *path = class_getImageName(cls);
        if (!path || strcmp(path, "/System/Library/Frameworks/CoreMotion.framework/CoreMotion")) return NO;
    }
    SEL initializer = sel_registerName("initWithDeviceMotion:internal:timestamp:");
    Method constructor = class_getInstanceMethod(sample, initializer);
    if (!constructor) return NO;
    IMP constructorImplementation = method_getImplementation(constructor);
    const void *image = SGFusionNativeImage(constructorImplementation);
    if (!image) return NO;
    BOOL layout2420 = SGFusionLayoutMatches(internal, constructor, YES);
    BOOL layout2664 = SGFusionLayoutMatches(internal, constructor, NO);
    if (layout2420 == layout2664) return NO;
    const SGFusionIvar sampleIvars[] = {{"_internal", @encode(id), 16}};
    const SGFusionIvar attitudeIvars[] = {{"_internal", @encode(id), 8}};
    const SGFusionIvar logIvars[] = {{"_internalLogItem", @encode(id), 8}};
    const SGFusionIvar logInternalIvars[] = {{"fTimestamp", @encode(double), 8}};
    const SGFusionIvar attitudeInternalIvars[] = {{"fQuaternion", "{?=\"w\"d\"x\"d\"y\"d\"z\"d}", 8}};
    if (!SGFusionSampleLayoutMatches(sample, logItem, 24, sampleIvars, 1) ||
        !SGFusionSampleLayoutMatches(attitude, NSObject.class, 16, attitudeIvars, 1) ||
        !SGFusionSampleLayoutMatches(attitudeInternal, NSObject.class, 40, attitudeInternalIvars, 1) ||
        !SGFusionSampleLayoutMatches(logItem, NSObject.class, 16, logIvars, 1) ||
        !SGFusionSampleLayoutMatches(logInternal, NSObject.class, 16, logInternalIvars, 1)) return NO;

    Method objectInit = class_getInstanceMethod(NSObject.class, @selector(init));
    Method objectDealloc = class_getInstanceMethod(NSObject.class, NSSelectorFromString(@"dealloc"));
    for (Class cls in @[sample, internal, attitude, attitudeInternal, logItem, logInternal]) {
        Method init = class_getInstanceMethod(cls, @selector(init));
        if (!SGFusionSampleABIMatches(init, @encode(id), 0, NULL) ||
            method_getImplementation(init) != method_getImplementation(objectInit)) return NO;
        Method dealloc = class_getInstanceMethod(cls, NSSelectorFromString(@"dealloc"));
        if (!SGFusionSampleABIMatches(dealloc, @encode(void), 0, NULL)) return NO;
        if (cls == attitudeInternal || cls == logInternal) {
            if (method_getImplementation(dealloc) != method_getImplementation(objectDealloc)) return NO;
        } else if (SGFusionNativeImage(method_getImplementation(dealloc)) != image) return NO;
    }

    const char *objects[] = {@encode(id)}, *zones[] = {@encode(NSZone *)};
    const char *times[] = {@encode(NSTimeInterval)}, *quaternions[] = {@encode(SGFusionQuaternion)};
    const char *valuesType = layout2420 ? @encode(SGFusionValues2420) : @encode(SGFusionValues);
    const char *fusion[] = {valuesType, @encode(SGFusionInternalValues)};
    const char *fusionTime[] = {valuesType, @encode(SGFusionInternalValues), @encode(NSTimeInterval)};
    const struct { Class cls; const char *name, *result; NSUInteger count; const char **arguments; } methods[] = {
        {sample, "initWithDeviceMotion:internal:timestamp:", @encode(id), 3, fusionTime},
        {sample, "attitude", @encode(id), 0, NULL},
        {sample, "gravity", @encode(CMAcceleration), 0, NULL},
        {sample, "userAcceleration", @encode(CMAcceleration), 0, NULL},
        {sample, "rotationRate", @encode(CMRotationRate), 0, NULL},
        {sample, "magneticField", @encode(CMCalibratedMagneticField), 0, NULL},
        {sample, "magneticFieldCalibrationLevel", @encode(int), 0, NULL},
        {sample, "heading", @encode(double), 0, NULL},
        {sample, "headingAccuracy", @encode(double), 0, NULL},
        {sample, "doingYawCorrection", @encode(bool), 0, NULL},
        {sample, "doingBiasEstimation", @encode(bool), 0, NULL},
        {sample, "sensorLocation", @encode(NSInteger), 0, NULL},
        {sample, "timestamp", @encode(NSTimeInterval), 0, NULL},
        {sample, "copyWithZone:", @encode(id), 1, zones},
        {sample, "initWithCoder:", @encode(id), 1, objects},
        {sample, "encodeWithCoder:", @encode(void), 1, objects},
        {sample, "description", @encode(id), 0, NULL},
        {sample, "isEqual:", @encode(bool), 1, objects},
        {internal, "initWithDeviceMotion:internal:", @encode(id), 2, fusion},
        {internal, "setDeviceMotion:internal:", @encode(void), 2, fusion},
        {internal, "copyWithZone:", @encode(id), 1, zones},
        {internal, "isEqual:", @encode(bool), 1, objects},
        {attitude, "initWithQuaternion:", @encode(id), 1, quaternions},
        {attitude, "setQuaternion:", @encode(void), 1, quaternions},
        {attitude, "quaternion", @encode(CMQuaternion), 0, NULL},
        {attitude, "rotationMatrix", @encode(CMRotationMatrix), 0, NULL},
        {attitude, "roll", @encode(double), 0, NULL},
        {attitude, "pitch", @encode(double), 0, NULL},
        {attitude, "yaw", @encode(double), 0, NULL},
        {attitude, "copyWithZone:", @encode(id), 1, zones},
        {attitude, "initWithCoder:", @encode(id), 1, objects},
        {attitude, "encodeWithCoder:", @encode(void), 1, objects},
        {attitude, "description", @encode(id), 0, NULL},
        {attitude, "isEqual:", @encode(bool), 1, objects},
        {attitude, "multiplyByInverseOfAttitude:", @encode(void), 1, objects},
        {attitudeInternal, "initWithQuaternion:", @encode(id), 1, quaternions},
        {attitudeInternal, "setQuaternion:", @encode(void), 1, quaternions},
        {attitudeInternal, "isEqual:", @encode(bool), 1, objects},
        {logItem, "initWithTimestamp:", @encode(id), 1, times},
        {logItem, "timestamp", @encode(NSTimeInterval), 0, NULL},
        {logItem, "copyWithZone:", @encode(id), 1, zones},
        {logItem, "initWithCoder:", @encode(id), 1, objects},
        {logItem, "encodeWithCoder:", @encode(void), 1, objects},
        {logInternal, "initWithTimestamp:", @encode(id), 1, times}
    };
    for (size_t i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
        Method method = class_getInstanceMethod(methods[i].cls, sel_registerName(methods[i].name));
        if (!SGFusionSampleABIMatches(method, methods[i].result, methods[i].count, methods[i].arguments) ||
            SGFusionNativeImage(method_getImplementation(method)) != image) return NO;
    }
    if (!layout2420) {
        const char *visionGetters[] = {"fusedWithVision", "usingVisionCorrections"};
        for (size_t i = 0; i < sizeof(visionGetters) / sizeof(visionGetters[0]); i++) {
            Method method = class_getInstanceMethod(sample, sel_registerName(visionGetters[i]));
            if (!SGFusionSampleABIMatches(method, @encode(bool), 0, NULL) ||
                SGFusionNativeImage(method_getImplementation(method)) != image) return NO;
        }
    }

    SGFusionClass = sample;
    SGFusionAttitudeClass = attitude;
    SGFusionSelector = initializer;
    SGFusionAttitudeSelector = sel_registerName("initWithQuaternion:");
    SGFusionAttitudeInit = (SGFusionAttitudeInitializer)class_getMethodImplementation(attitude, SGFusionAttitudeSelector);
    if (layout2420) SGFusionInit2420 = (SGFusionInitializer2420)constructorImplementation;
    else SGFusionInit = (SGFusionInitializer)constructorImplementation;
    return YES;
}

CMDeviceMotion *SGCreateFusionSample(NSDictionary *rule, CMAttitudeReferenceFrame frame, NSTimeInterval timestamp) {
    if (!SGFusionInit && !SGFusionInit2420) return nil;
    CMDeviceMotion *fixed = SGMotionCreateMotion(rule, frame);
    CMQuaternion quaternion = fixed.attitude.quaternion;
    CMAcceleration acceleration = fixed.userAcceleration;
    CMRotationRate rotation = fixed.rotationRate;
    CMMagneticField field = fixed.magneticField.field;
    double heading = fixed.heading;
    SGFusionValues values = {
        .quaternion = {quaternion.w, quaternion.x, quaternion.y, quaternion.z},
        .userAcceleration = {(float)acceleration.x, (float)acceleration.y, (float)acceleration.z},
        .rotationRate = {(float)rotation.x, (float)rotation.y, (float)rotation.z},
        .magneticField = {(float)field.x, (float)field.y, (float)field.z},
        // The inspected internal levels 5 and 6 both map to public High.
        .calibrationLevel = 5,
        .heading = (float)heading,
        .sensorLocation = 0
    };
    SGFusionInternalValues internal = {.headingAccuracy = heading < 0 ? -1 : 0};
    if (SGFusionInit2420) {
        SGFusionValues2420 values2420 = {
            .quaternion = values.quaternion, .userAcceleration = values.userAcceleration,
            .rotationRate = values.rotationRate, .magneticField = values.magneticField,
            .calibrationLevel = values.calibrationLevel, .heading = values.heading, .sensorLocation = values.sensorLocation
        };
        return SGFusionInit2420([SGFusionClass alloc], SGFusionSelector, values2420, internal, timestamp);
    }
    return SGFusionInit([SGFusionClass alloc], SGFusionSelector, values, internal, timestamp);
}

CMAttitude *SGCreateNativeAttitude(CMQuaternion quaternion) {
    if (!SGFusionAttitudeInit) return nil;
    SGFusionQuaternion values = {quaternion.w, quaternion.x, quaternion.y, quaternion.z};
    return SGFusionAttitudeInit([SGFusionAttitudeClass alloc], SGFusionAttitudeSelector, values);
}
