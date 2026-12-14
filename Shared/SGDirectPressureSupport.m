#import "SGDirectPressureSupport.h"
#import <dlfcn.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static const char SGPressureFrameworkPath[] = "/System/Library/Frameworks/CoreMotion.framework/CoreMotion";

static Method SGPressureDispatchedMethod(Class cls, SEL selector, SGPressureMethodLookup lookup) {
    return lookup(cls, selector) ? class_getInstanceMethod(cls, selector) : NULL;
}

static Method SGPressureOwnMethod(Class cls, SEL selector, SGPressureMethodLookup lookup) {
    Method method = SGPressureDispatchedMethod(cls, selector, lookup);
    return method && method != SGPressureDispatchedMethod(class_getSuperclass(cls), selector, lookup) ? method : NULL;
}

static const void *SGPressureCoreMotionImage(IMP implementation) {
    const void *address = (const void *)implementation;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info info = {0};
    return dladdr(address, &info) && info.dli_fname &&
        !strcmp(info.dli_fname, SGPressureFrameworkPath) ? info.dli_fbase : NULL;
}

static SGCapability SGPressureMethodCapability(Method method, const char *result, NSUInteger count,
                                               const char *const *arguments, const void **image) {
    if (!method) return SGCapabilityAbsent;
    const void *owner = SGPressureCoreMotionImage(method_getImplementation(method));
    if (!owner) return SGCapabilityUnconfirmed;
    if ((*image && owner != *image) || method_getNumberOfArguments(method) != count + 2)
        return SGCapabilityIncompatible;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (strcmp(signature.methodReturnType, result) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return SGCapabilityIncompatible;
    for (NSUInteger i = 0; i < count; i++)
        if (strcmp([signature getArgumentTypeAtIndex:i + 2], arguments[i])) return SGCapabilityIncompatible;
    *image = owner;
    return SGCapabilityPresent;
}

static SGCapability SGPressureStreamCapability(Class manager, BOOL compensated, SGPressureMethodLookup lookup,
                                               IMP *interval, SEL *intervalSelector, Method *registrationOut) {
    if (!manager) return SGCapabilityAbsent;
    const char *path = class_getImageName(manager);
    if (!path || strcmp(path, SGPressureFrameworkPath))
        return SGCapabilityUnconfirmed;
    const char *handlerArguments[] = {@encode(id), "@?"};
    const char *intervalArguments[] = {@encode(NSTimeInterval)};
    const struct {
        const char *names[2];
        const char *result;
        NSUInteger count;
        const char *const *arguments;
        BOOL primary;
    } methods[] = {
        {{SG_DIRECT_PRESSURE_START_NAMES}, @encode(void), 0, NULL, YES},
        {{SG_DIRECT_PRESSURE_STOP_NAMES}, @encode(void), 0, NULL, NO},
        {{SG_DIRECT_PRESSURE_DATA_NAMES}, @encode(id), 0, NULL, YES},
        {{SG_DIRECT_PRESSURE_ACTIVE_NAMES}, @encode(BOOL), 0, NULL, NO},
        {{SG_DIRECT_PRESSURE_SET_INTERVAL_NAMES}, @encode(void), 1, intervalArguments, NO},
    };
    const char *handlerNames[] = {SG_DIRECT_PRESSURE_HANDLER_NAMES};
    Method handler = SGPressureOwnMethod(manager, sel_registerName(handlerNames[compensated ? 1 : 0]), lookup);
    const void *image = NULL;
    SGCapability handlerCapability = SGPressureMethodCapability(handler, @encode(void), 2, handlerArguments, &image);
    SGCapability missing = handlerCapability == SGCapabilityPresent ? SGCapabilityAbsent : handlerCapability;
    BOOL hasPrimary = handler != NULL, complete = handlerCapability == SGCapabilityPresent;
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
        Method method = SGPressureOwnMethod(manager, sel_registerName(methods[i].names[compensated ? 1 : 0]), lookup);
        if (methods[i].primary && method) hasPrimary = YES;
        SGCapability capability = SGPressureMethodCapability(method, methods[i].result, methods[i].count,
                                                              methods[i].arguments, &image);
        if (capability != SGCapabilityPresent) {
            complete = NO;
            missing = MAX(missing, capability);
        }
    }
    if (!hasPrimary) return SGCapabilityAbsent;
    SEL intervalName = sel_registerName(compensated ? "compensatedAmbientPressureUpdateInterval" :
                                                        "ambientPressureUpdateInterval");
    Method getter = SGPressureOwnMethod(manager, intervalName, lookup);
    SGCapability getterCapability = SGPressureMethodCapability(getter, @encode(NSTimeInterval), 0, NULL, &image);
    if (!complete || getterCapability != SGCapabilityPresent) {
        if (getterCapability != SGCapabilityPresent) missing = MAX(missing, getterCapability);
        return MAX(SGCapabilityIncompatible, missing);
    }
    const char *names[] = {SG_DIRECT_PRESSURE_REGISTRATION_NAMES};
    Method registration = SGPressureOwnMethod(manager, sel_registerName(names[compensated ? 1 : 0]), lookup);
    SGCapability registrationCapability = SGPressureMethodCapability(registration, @encode(void),
        2, handlerArguments, &image);
    if (registrationCapability != SGCapabilityPresent)
        return MAX(SGCapabilityIncompatible, registrationCapability);
    if (strcmp(method_getTypeEncoding(registration), "v32@0:8@16@?24"))
        return SGCapabilityIncompatible;
    if (registrationOut) *registrationOut = registration;
    if (interval) *interval = method_getImplementation(getter);
    if (intervalSelector) *intervalSelector = intervalName;
    return SGCapabilityPresent;
}

static SGCapability SGPressureMeasurementCapability(Class sample, SEL selector, SGPressureMethodLookup lookup,
                                                   const void *image) {
    const char *name = sel_getName(selector);
    objc_property_t property = class_getProperty(sample, name);
    if (!property || property == class_getProperty(class_getSuperclass(sample), name)) return SGCapabilityAbsent;
    char *type = property_copyAttributeValue(property, "T");
    char *getter = property_copyAttributeValue(property, "G");
    BOOL matches = type && !strcmp(type, "@\"NSMeasurement\"") && (!getter || !strcmp(getter, name));
    free(type);
    free(getter);
    if (!matches) return SGCapabilityIncompatible;
    return SGPressureMethodCapability(SGPressureOwnMethod(sample, selector, lookup), @encode(id), 0, NULL, &image);
}

static SGCapability SGPressureSampleCapability(SGPressureMethodLookup lookup, SGDirectPressureSample *resolved) {
    Class sample = objc_getClass("CMAmbientPressureData");
    Class logItem = objc_getClass("CMLogItem");
    if (!sample || !logItem || class_getSuperclass(sample) != logItem) return SGCapabilityIncompatible;
    for (Class cls in @[sample, logItem]) {
        const char *path = class_getImageName(cls);
        if (!path || strcmp(path, SGPressureFrameworkPath))
            return SGCapabilityUnconfirmed;
    }
    SEL initializer = sel_registerName("initWithPressure:andTimestamp:");
    Method constructor = SGPressureDispatchedMethod(sample, initializer, lookup);
    Method reading = SGPressureDispatchedMethod(sample, sel_registerName("ambientPressure"), lookup);
    Method timestamp = SGPressureDispatchedMethod(sample, sel_registerName("timestamp"), lookup);
    const char *arguments[] = {@encode(SGMotionPressureStorage), @encode(NSTimeInterval)};
    const void *image = NULL;
    SGCapability constructorCapability = SGPressureMethodCapability(constructor, @encode(id), 2, arguments, &image);
    if (resolved && constructorCapability == SGCapabilityPresent)
        *resolved = (SGDirectPressureSample){.sampleClass = sample, .initializer = initializer,
            .constructor = method_getImplementation(constructor), .image = image};
    SGCapability readingCapability = SGPressureMethodCapability(reading, @encode(SGMotionPressureReading), 0, NULL, &image);
    SGCapability timestampCapability = SGPressureMethodCapability(timestamp, @encode(NSTimeInterval), 0, NULL, &image);
    if (constructorCapability == SGCapabilityUnconfirmed || readingCapability == SGCapabilityUnconfirmed ||
        timestampCapability == SGCapabilityUnconfirmed) return SGCapabilityUnconfirmed;
    if (constructorCapability != SGCapabilityPresent || timestampCapability != SGCapabilityPresent ||
        (reading && readingCapability != SGCapabilityPresent)) return SGCapabilityIncompatible;

    // Some samples expose only the two measurements. Never treat a conflicting
    // aggregate ABI as an absent method or accept a single measurement alone.
    SEL pressure = sel_registerName("pressure"), temperature = sel_registerName("temperature");
    SGCapability air = SGPressureMeasurementCapability(sample, pressure, lookup, image);
    SGCapability heat = SGPressureMeasurementCapability(sample, temperature, lookup, image);
    if (!reading && (air != SGCapabilityPresent || heat != SGCapabilityPresent))
        return air == SGCapabilityUnconfirmed || heat == SGCapabilityUnconfirmed ?
            SGCapabilityUnconfirmed : SGCapabilityIncompatible;
    if (resolved) {
        if (reading) resolved->aggregate = method_getName(reading);
        if (air == SGCapabilityPresent) resolved->pressure = pressure;
        if (heat == SGCapabilityPresent) resolved->temperature = temperature;
    }
    return SGCapabilityPresent;
}

BOOL SGResolveDirectPressureStream(Class manager, BOOL compensated, IMP *interval, SEL *intervalSelector,
                                   Method *registration) {
    return SGPressureStreamCapability(manager, compensated, class_getInstanceMethod,
        interval, intervalSelector, registration) == SGCapabilityPresent;
}

BOOL SGResolveDirectPressureSample(SGDirectPressureSample *sample) {
    if (sample) *sample = (SGDirectPressureSample){0};
    return SGPressureSampleCapability(class_getInstanceMethod, sample) == SGCapabilityPresent;
}

BOOL SGDirectPressureGetterMatches(Class manager, SEL getter, const void *image, SGPressureMethodLookup lookup) {
    const char *path = class_getImageName(manager);
    if (!path || strcmp(path, SGPressureFrameworkPath)) return NO;
    Method method = SGPressureOwnMethod(manager, getter, lookup);
    return SGPressureMethodCapability(method, @encode(id), 0, NULL, &image) == SGCapabilityPresent;
}

BOOL SGDirectPressureRetainedReadsMatch(const SGDirectPressureSample *sample, SGPressureMethodLookup lookup) {
    Class cls = sample->sampleClass;
    const void *image = sample->image;
    const char *object[] = {@encode(id)}, *zone[] = {@encode(NSZone *)};
    return SGPressureMethodCapability(SGPressureDispatchedMethod(cls, @selector(copyWithZone:), lookup),
                                      @encode(id), 1, zone, &image) == SGCapabilityPresent &&
        SGPressureMethodCapability(SGPressureDispatchedMethod(cls, @selector(description), lookup),
                                   @encode(id), 0, NULL, &image) == SGCapabilityPresent &&
        SGPressureMethodCapability(SGPressureDispatchedMethod(cls, @selector(encodeWithCoder:), lookup),
                                   @encode(void), 1, object, &image) == SGCapabilityPresent;
}

SGCapability SGDirectPressureCapability(SGPressureMethodLookup lookup) {
    Class manager = objc_lookUpClass("CMMotionManager");
    SGCapability raw = SGPressureStreamCapability(manager, NO, lookup, NULL, NULL, NULL);
    SGCapability compensated = SGPressureStreamCapability(manager, YES, lookup, NULL, NULL, NULL);
    SGCapability streams = MAX(raw, compensated);
    if (streams == SGCapabilityPresent) return SGPressureSampleCapability(lookup, NULL);
    if (streams == SGCapabilityAbsent) return streams;

    // A missing start or interval method does not prevent an App from reading
    // and retaining a real sample through the manager's own data getter.
    SGDirectPressureSample sample;
    if (SGPressureSampleCapability(lookup, &sample) != SGCapabilityPresent ||
        !SGDirectPressureRetainedReadsMatch(&sample, lookup)) return streams;
    const char *names[] = {SG_DIRECT_PRESSURE_DATA_NAMES};
    for (NSUInteger i = 0; i < sizeof(names) / sizeof(*names); i++)
        if (SGDirectPressureGetterMatches(manager, sel_registerName(names[i]), sample.image, lookup))
            return SGCapabilityPresent;
    return streams;
}
