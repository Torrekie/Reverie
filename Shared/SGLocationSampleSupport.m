#import "SGLocationSampleSupport.h"
#import <CoreLocation/CoreLocation.h>
#import <TargetConditionals.h>
#import <dlfcn.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

BOOL SGLocationSampleImageMatches(const char *path) {
    static const char installName[] = "/System/Library/Frameworks/CoreLocation.framework/CoreLocation";
    if (!path) return NO;
    if (!strcmp(path, installName)) return YES;
#if TARGET_OS_SIMULATOR
    NSString *root = NSProcessInfo.processInfo.environment[@"SIMULATOR_ROOT"];
    if (!root.isAbsolutePath) return NO;
    NSString *expected = [root stringByAppendingPathComponent:@(installName)];
    return [expected.stringByResolvingSymlinksInPath isEqualToString:@(path).stringByResolvingSymlinksInPath];
#else
    return NO;
#endif
}

static Dl_info SGLocationSampleImplementation(IMP implementation) {
    const void *address = (const void *)implementation;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    if (address) dladdr(address, &image);
    return image;
}

static BOOL SGLocationSampleMethodMatches(Method method, const char *result, NSUInteger count,
                                         const char *const *arguments, BOOL allowTypedObjects) {
    if (!method) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (signature.numberOfArguments != count + 2 || strcmp(signature.methodReturnType, result) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    for (NSUInteger i = 0; i < count; i++) {
        const char *actual = [signature getArgumentTypeAtIndex:i + 2];
        if (allowTypedObjects && arguments[i][0] == '@' && actual[0] == '@' && actual[1] != '?') continue;
        if (strcmp(actual, arguments[i])) return NO;
    }
    return YES;
}

static Method SGLocationSampleDispatchedMethod(Class cls, SEL selector, Method (*lookup)(Class, SEL)) {
    return lookup(cls, selector) ? class_getInstanceMethod(cls, selector) : NULL;
}

BOOL SGLocationUpdateFactoryMatches(Class location, Method (*lookup)(Class, SEL)) {
    const char *path = location ? class_getImageName(location) : NULL;
    if (!SGLocationSampleImageMatches(path)) return NO;
    SEL selector = @selector(initWithCoordinate:altitude:horizontalAccuracy:verticalAccuracy:course:speed:timestamp:);
    Method initializer = SGLocationSampleDispatchedMethod(location, selector, lookup);
    const char *arguments[] = {@encode(CLLocationCoordinate2D), @encode(double), @encode(double),
        @encode(double), @encode(double), @encode(double), @encode(id)};
    if (!SGLocationSampleMethodMatches(initializer, @encode(id), 7, arguments, NO) ||
        initializer == SGLocationSampleDispatchedMethod(class_getSuperclass(location), selector, lookup)) return NO;
    Dl_info image = SGLocationSampleImplementation(method_getImplementation(initializer));
    return image.dli_fname && !strcmp(image.dli_fname, path);
}

Method SGLocationInspectFloorInitializer(Class floor, Method (*lookup)(Class, SEL)) {
    const char *path = floor ? class_getImageName(floor) : NULL;
    if (!SGLocationSampleImageMatches(path) || class_getSuperclass(floor) != NSObject.class) return NULL;
    const SEL identity[] = {@selector(description), @selector(debugDescription), @selector(hash), @selector(isEqual:)};
    for (NSUInteger i = 0; i < sizeof(identity) / sizeof(*identity); i++)
        if (lookup(floor, identity[i]) != lookup(NSObject.class, identity[i])) return NULL;

    const struct {
        const char *name;
        const char *result;
        const char *argument;
        BOOL classMethod;
    } methods[] = {
        {"initWithLevel:", @encode(id), @encode(NSInteger), NO},
        {"level", @encode(NSInteger), NULL, NO},
        {"copyWithZone:", @encode(id), @encode(NSZone *), NO},
        {"encodeWithCoder:", @encode(void), @encode(id), NO},
        {"initWithCoder:", @encode(id), @encode(id), NO},
        {"supportsSecureCoding", @encode(BOOL), NULL, YES},
    };
    Method initializer = NULL;
    const void *owner = NULL;
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(*methods); i++) {
        Class cls = methods[i].classMethod ? object_getClass(floor) : floor;
        SEL selector = sel_registerName(methods[i].name);
        Method method = lookup(cls, selector);
        const char *arguments[] = {methods[i].argument};
        if (!SGLocationSampleMethodMatches(method, methods[i].result, methods[i].argument ? 1 : 0, arguments, NO) ||
            method == lookup(class_getSuperclass(cls), selector)) return NULL;
        Dl_info image = SGLocationSampleImplementation(method_getImplementation(method));
        if (!image.dli_fname || strcmp(image.dli_fname, path) || (owner && image.dli_fbase != owner)) return NULL;
        if (!initializer) {
            initializer = method;
            owner = image.dli_fbase;
        }
    }
    return initializer;
}

Method SGLocationInspectVisitInitializer(Class visit, Method (*lookup)(Class, SEL), const void **image) {
    const char *path = visit ? class_getImageName(visit) : NULL;
    if (!SGLocationSampleImageMatches(path) || class_getSuperclass(visit) != NSObject.class) return NULL;
    const SEL identity[] = {@selector(debugDescription), @selector(hash), @selector(isEqual:)};
    for (NSUInteger i = 0; i < sizeof(identity) / sizeof(*identity); i++)
        if (SGLocationSampleDispatchedMethod(visit, identity[i], lookup) !=
            SGLocationSampleDispatchedMethod(NSObject.class, identity[i], lookup)) return NULL;

    SEL selector = sel_registerName("initWithCoordinate:horizontalAccuracy:arrivalDate:departureDate:detectionDate:");
    const char *arguments[] = {@encode(CLLocationCoordinate2D), @encode(CLLocationAccuracy),
        @encode(id), @encode(id), @encode(id), @encode(id)};
    Method initializer = SGLocationSampleDispatchedMethod(visit, selector, lookup);
    if (!SGLocationSampleMethodMatches(initializer, @encode(id), 5, arguments, YES) ||
        initializer == SGLocationSampleDispatchedMethod(NSObject.class, selector, lookup)) return NULL;
    Dl_info owner = SGLocationSampleImplementation(method_getImplementation(initializer));
    if (!owner.dli_fbase || !owner.dli_fname || strcmp(owner.dli_fname, path)) return NULL;
    const void *sampleImage = owner.dli_fbase;
    // The five-argument initializer also exists on visits with no place
    // inference. Only that shape can omit the extended initializer.
    const char *extended = "initWithCoordinate:horizontalAccuracy:arrivalDate:departureDate:detectionDate:placeInference:";
    BOOL hasExtended = lookup(visit, sel_registerName(extended)) != NULL;
    if (!hasExtended && lookup(visit, sel_registerName("_placeInference"))) return NULL;

    // Native init/copy/coder/dealloc own the date and inference fields.
    const struct {
        const char *name;
        const char *result;
        NSUInteger count;
    } methods[] = {
        {hasExtended ? extended : "detectionDate", @encode(id), hasExtended ? 6u : 0u},
        {"dealloc", @encode(void), 0},
        {"coordinate", @encode(CLLocationCoordinate2D), 0},
        {"horizontalAccuracy", @encode(CLLocationAccuracy), 0},
        {"arrivalDate", @encode(id), 0},
        {"departureDate", @encode(id), 0},
    };
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(*methods); i++) {
        Method method = SGLocationSampleDispatchedMethod(visit, sel_registerName(methods[i].name), lookup);
        if (!SGLocationSampleMethodMatches(method, methods[i].result, methods[i].count, arguments, YES) ||
            SGLocationSampleImplementation(method_getImplementation(method)).dli_fbase != sampleImage) return NULL;
    }
    if (image) *image = sampleImage;
    return initializer;
}
