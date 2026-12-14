#import "SGHeadingSample.h"
#import "SGLocationAccess.h"
#import <dlfcn.h>
#import <objc/runtime.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

typedef struct {
    double x, y, z;
    double magneticHeading, trueHeading, accuracy, timestamp;
    double temperature, magnitude, inclination;
    int32_t calibration;
} SGHeadingSampleValues;

_Static_assert(sizeof(SGHeadingSampleValues) == 88, "CLHeading sample size differs");
_Static_assert(__alignof__(SGHeadingSampleValues) == 8, "CLHeading sample alignment differs");

typedef CLHeading *(*SGHeadingSampleInitializer)(id __attribute__((ns_consumed)), SEL,
    SGHeadingSampleValues) __attribute__((ns_returns_retained));

static Class SGHeadingSampleClass;
static SEL SGHeadingSampleSelector;
static SGHeadingSampleInitializer SGHeadingSampleInitialize;

static const void *SGHeadingNativeImage(IMP implementation) {
    const void *address = (const void *)implementation;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    if (!address || !dladdr(address, &image) || !image.dli_fname ||
        strcmp(image.dli_fname, "/System/Library/Frameworks/CoreLocation.framework/CoreLocation")) return NULL;
    return image.dli_fbase;
}

static BOOL SGHeadingSampleABIMatches(Method method, const char *result, const char *argument) {
    if (!method) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (signature.numberOfArguments != (argument ? 3 : 2) || strcmp(signature.methodReturnType, result) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    return !argument || !strcmp([signature getArgumentTypeAtIndex:2], argument);
}

static BOOL SGHeadingSampleLayoutMatches(Class cls, size_t size, const char *name, const char *type) {
    const char *path = class_getImageName(cls);
    if (!path || strcmp(path, "/System/Library/Frameworks/CoreLocation.framework/CoreLocation") ||
        class_getSuperclass(cls) != NSObject.class || class_getInstanceSize(cls) != size) return NO;
    unsigned int count = 0;
    Ivar *ivars = class_copyIvarList(cls, &count);
    BOOL matches = count == 1 && !strcmp(ivar_getName(ivars[0]), name) &&
        !strcmp(ivar_getTypeEncoding(ivars[0]), type) && ivar_getOffset(ivars[0]) == 8;
    free(ivars);
    return matches && !class_getInstanceMethod(cls, NSSelectorFromString(@".cxx_construct")) &&
        !class_getInstanceMethod(cls, NSSelectorFromString(@".cxx_destruct"));
}

BOOL SGPrepareHeadingSampleFactory(void) {
    if (SGHeadingSampleInitialize) return YES;
    Class heading = NSClassFromString(@"CLHeading"), internal = NSClassFromString(@"CLHeadingInternal");
    const char *valuesType = "{?=\"x\"d\"y\"d\"z\"d\"magneticHeading\"d\"trueHeading\"d\"accuracy\"d"
        "\"timestamp\"d\"temperature\"d\"magnitude\"d\"inclination\"d\"calibration\"i}";
    if (!heading || !internal || !SGHeadingSampleLayoutMatches(heading, 16, "_internal", @encode(id)) ||
        !SGHeadingSampleLayoutMatches(internal, 96, "fHeading", valuesType)) return NO;

    Method objectInit = class_getInstanceMethod(NSObject.class, @selector(init));
    Method objectDealloc = class_getInstanceMethod(NSObject.class, NSSelectorFromString(@"dealloc"));
    for (Class cls in @[heading, internal]) {
        Method init = class_getInstanceMethod(cls, @selector(init));
        if (!SGHeadingSampleABIMatches(init, @encode(id), NULL) ||
            method_getImplementation(init) != method_getImplementation(objectInit)) return NO;
    }
    Method internalDealloc = class_getInstanceMethod(internal, NSSelectorFromString(@"dealloc"));
    if (!SGHeadingSampleABIMatches(internalDealloc, @encode(void), NULL) ||
        method_getImplementation(internalDealloc) != method_getImplementation(objectDealloc)) return NO;

    SEL initializer = NSSelectorFromString(@"initWithClientHeading:");
    Method initialize = class_getInstanceMethod(heading, initializer);
    Method internalInitialize = class_getInstanceMethod(internal, initializer);
    if (!SGHeadingSampleABIMatches(initialize, @encode(id), @encode(SGHeadingSampleValues)) ||
        !SGHeadingSampleABIMatches(internalInitialize, @encode(id), @encode(SGHeadingSampleValues))) return NO;
    const void *image = SGHeadingNativeImage(method_getImplementation(initialize));
    if (!image || SGHeadingNativeImage(method_getImplementation(internalInitialize)) != image) return NO;

    // Prepare before read hooks replace these methods. The inspected constructor
    // copies all 88 scalar bytes into a separately owned native backing object.
    const struct { const char *name, *result, *argument; } methods[] = {
        {"dealloc", @encode(void), NULL}, {"copyWithZone:", @encode(id), @encode(NSZone *)},
        {"initWithCoder:", @encode(id), @encode(id)}, {"encodeWithCoder:", @encode(void), @encode(id)},
        {"description", @encode(id), NULL}, {"shortDescription", @encode(id), NULL},
        {"timestamp", @encode(id), NULL}, {"magneticHeading", @encode(double), NULL},
        {"trueHeading", @encode(double), NULL}, {"headingAccuracy", @encode(double), NULL},
        {"x", @encode(double), NULL}, {"y", @encode(double), NULL}, {"z", @encode(double), NULL}
    };
    for (size_t i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
        Method method = class_getInstanceMethod(heading, sel_registerName(methods[i].name));
        if (!SGHeadingSampleABIMatches(method, methods[i].result, methods[i].argument) ||
            SGHeadingNativeImage(method_getImplementation(method)) != image) return NO;
    }
    Method internalCopy = class_getInstanceMethod(internal, @selector(copyWithZone:));
    if (!SGHeadingSampleABIMatches(internalCopy, @encode(id), @encode(NSZone *)) ||
        SGHeadingNativeImage(method_getImplementation(internalCopy)) != image) return NO;

    SGHeadingSampleClass = heading;
    SGHeadingSampleSelector = initializer;
    SGHeadingSampleInitialize = (SGHeadingSampleInitializer)method_getImplementation(initialize);
    return YES;
}

CLHeading *SGCreateHeadingSample(NSDictionary *rule, NSDate *timestamp) {
    if (!SGHeadingSampleInitialize) return nil;
    SGHeadingSampleValues values;
    memset(&values, 0, sizeof(values));
    if ([rule[@"mode"] isEqual:@"unavailable"]) {
        values.trueHeading = -1;
        values.accuracy = -1;
    } else {
        double direction = [rule[@"heading"] doubleValue], radians = direction * M_PI / 180;
        values.x = -50 * sin(radians);
        values.y = 50 * cos(radians);
        values.magneticHeading = direction;
        values.trueHeading = direction;
        values.accuracy = 1;
    }
    values.timestamp = [timestamp timeIntervalSinceReferenceDate];
    return SGHeadingSampleInitialize([SGHeadingSampleClass alloc], SGHeadingSampleSelector, values);
}
