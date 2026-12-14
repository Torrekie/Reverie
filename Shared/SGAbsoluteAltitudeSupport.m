#import "SGAbsoluteAltitudeSupport.h"
#import "SGMethodArguments.h"
#import <dlfcn.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

const SGAbsoluteAltitudeMethodRequirement SGAbsoluteAltitudeSampleMethods[] = {
    {"altitude", @encode(double)},
    {"accuracy", @encode(double)},
    {"precision", @encode(double)},
    {"timestamp", @encode(NSTimeInterval)},
    {"absoluteAltitude", @encode(id)},
    {"absoluteAltitudeAccuracy", @encode(double)},
    {"absoluteAltitudePrecision", @encode(double)},
    {"copyWithZone:", @encode(id), @encode(NSZone *)},
    {"initWithCoder:", @encode(id), @encode(id)},
    {"encodeWithCoder:", @encode(void), @encode(id)},
    {"description", @encode(id)},
    {NULL}
};

const char *const SGAbsoluteAltitudeTimeAccessors[] = {
    "internalLogItem", "_internalLogItem", "setInternalLogItem:", "set_internalLogItem:", NULL
};

static BOOL SGAbsoluteAltitudeMethodMatches(Method method, const char *result, NSUInteger count,
                                             const char *const *arguments) {
    if (!method) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (signature.numberOfArguments != count + 2 || strcmp(signature.methodReturnType, result) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    for (NSUInteger i = 0; i < count; i++)
        if (strcmp([signature getArgumentTypeAtIndex:i + 2], arguments[i])) return NO;
    return YES;
}

static const void *SGAbsoluteAltitudeSystemImage(const void *address) {
    Dl_info image = {0};
    return dladdr(address, &image) && image.dli_fname &&
        !strcmp(image.dli_fname, "/System/Library/Frameworks/CoreMotion.framework/CoreMotion") ? image.dli_fbase : NULL;
}

static const void *SGAbsoluteAltitudeAddress(IMP implementation) {
    const void *address = (const void *)implementation;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    return address;
}

static SGCapability SGAbsoluteAltitudeNativeMethod(Method method, const char *result, NSUInteger count,
                                                   const char *const *arguments, const void *image, IMP *matched) {
    if (!method) return SGCapabilityIncompatible;
    IMP implementation = method_getImplementation(method);
    const void *owner = SGAbsoluteAltitudeSystemImage(SGAbsoluteAltitudeAddress(implementation));
    // A Settings-only hook can obscure the system method's implementation.
    if (!owner) return SGCapabilityUnconfirmed;
    if (owner != image || !SGAbsoluteAltitudeMethodMatches(method, result, count, arguments))
        return SGCapabilityIncompatible;
    if (matched) *matched = implementation;
    return SGCapabilityPresent;
}

BOOL SGDerivedDirectKeyMatches(Class sample, NSString *key, Ivar expected, Method (*lookup)(Class, SEL)) {
    NSString *capitalized = [[[key substringToIndex:1] uppercaseString] stringByAppendingString:[key substringFromIndex:1]];
    NSString *underscored = [@"_" stringByAppendingString:key];
    NSString *isKey = [@"is" stringByAppendingString:capitalized];
    // Foundation also tries its compatibility accessors before direct ivar access.
    SEL accessors[] = {
        NSSelectorFromString([@"get" stringByAppendingString:capitalized]), NSSelectorFromString(key),
        NSSelectorFromString(isKey), NSSelectorFromString([@"_get" stringByAppendingString:capitalized]),
        NSSelectorFromString(underscored),
        NSSelectorFromString([@"countOf" stringByAppendingString:capitalized])
    };
    for (NSUInteger i = 0; i < sizeof(accessors) / sizeof(*accessors); i++)
        if (lookup(sample, accessors[i])) return NO;

    NSString *fields[] = {underscored, [@"_" stringByAppendingString:isKey], key, isKey};
    for (NSUInteger i = 0; i < sizeof(fields) / sizeof(*fields); i++) {
        Ivar field = class_getInstanceVariable(sample, fields[i].UTF8String);
        if (field) return field == expected;
    }
    return NO;
}

static Method SGAbsoluteAltitudeMethod(Class cls, SEL selector, Method (*lookup)(Class, SEL)) {
    // Settings inspects declarations first to avoid resolving absent methods.
    return lookup(cls, selector) ? class_getInstanceMethod(cls, selector) : NULL;
}

static SGCapability SGAbsoluteAltitudeNativeConstruction(Class sample, Class logItem,
    Ivar backing, const void *image, Method (*lookup)(Class, SEL), SGAbsoluteAltitudeConstruction *construction) {
    Class timeClass = objc_lookUpClass("CMLogItemInternal");
    if (!timeClass || class_getSuperclass(timeClass) != NSObject.class ||
        SGAbsoluteAltitudeSystemImage((__bridge const void *)timeClass) != image) return SGCapabilityIncompatible;
    Ivar timestamp = class_getInstanceVariable(timeClass, "fTimestamp");
    if (!timestamp || timestamp == class_getInstanceVariable(NSObject.class, "fTimestamp") ||
        backing == class_getInstanceVariable(NSObject.class, "_internalLogItem") ||
        strcmp(ivar_getTypeEncoding(timestamp), @encode(NSTimeInterval)))
        return SGCapabilityIncompatible;

    // Both aliases must still resolve to the parent's field, without a setter
    // whose side effects would be lost when we separate KVC from native storage.
    if (!SGDerivedDirectKeyMatches(sample, @"internalLogItem", backing, lookup) ||
        !SGDerivedDirectKeyMatches(sample, @"_internalLogItem", backing, lookup)) return SGCapabilityIncompatible;
    const char *setters[] = {"setInternalLogItem:", "set_internalLogItem:", "_setInternalLogItem:", "_set_internalLogItem:"};
    for (NSUInteger i = 0; i < sizeof(setters) / sizeof(*setters); i++)
        if (lookup(sample, sel_registerName(setters[i]))) return SGCapabilityIncompatible;

    const SEL inherited[] = {@selector(valueForKey:), @selector(setValue:forKey:),
        @selector(classForCoder), @selector(classForKeyedArchiver), @selector(replacementObjectForCoder:),
        @selector(replacementObjectForArchiver:), @selector(replacementObjectForKeyedArchiver:)};
    for (NSUInteger i = 0; i < sizeof(inherited) / sizeof(*inherited); i++)
        if (class_getInstanceMethod(sample, inherited[i]) != class_getInstanceMethod(NSObject.class, inherited[i]))
            return SGCapabilityIncompatible;
    SEL direct = @selector(accessInstanceVariablesDirectly);
    if (class_getClassMethod(sample, direct) != class_getClassMethod(NSObject.class, direct))
        return SGCapabilityIncompatible;

    const char *timeArguments[] = {@encode(NSTimeInterval)};
    const char *arguments[] = {@encode(double), @encode(double), @encode(double), @encode(NSInteger),
        @encode(NSTimeInterval)};
    SEL time = sel_registerName("initWithTimestamp:");
    SEL initialize = sel_registerName("initWithAltitude:accuracy:precision:status:timestamp:");
    const struct { Class owner; SEL selector; NSUInteger count; const char **arguments; } methods[] = {
        {logItem, time, 1, timeArguments},
        {timeClass, time, 1, timeArguments},
        {sample, initialize, 5, arguments}
    };
    IMP initializer = NULL;
    SGCapability capability = SGCapabilityPresent;
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(*methods); i++) {
        Class owner = methods[i].owner;
        SEL selector = methods[i].selector;
        Method method = SGAbsoluteAltitudeMethod(owner, selector, lookup);
        if (!method || method == SGAbsoluteAltitudeMethod(class_getSuperclass(owner), selector, lookup))
            return SGCapabilityIncompatible;
        SGCapability state = SGAbsoluteAltitudeNativeMethod(method, @encode(id), methods[i].count,
            methods[i].arguments, image, selector == initialize ? &initializer : NULL);
        capability = MIN(capability, state);
    }
    if (capability == SGCapabilityPresent)
        *construction = (SGAbsoluteAltitudeConstruction){initializer, backing, timeClass};
    return capability;
}

// Plain init leaves the time field nil. Only allow the log item's release
// of that field and each class's own super dealloc on the original receiver.
static BOOL SGAbsoluteAltitudeEmptyCleanup(Class cls, const struct mach_header_64 *image,
                                            SGFunctionRange range, Ivar field) {
#if defined(__arm64__)
    if (!range.begin || (range.end - range.begin) % 4 || range.end - range.begin > 256) return NO;
    SGMethodArguments args = {0};
    SGMethodValue *x = args.x;
    x[0] = (SGMethodValue){SGValueInput, 0};
    for (unsigned i = 18; i <= 30; i++) x[i] = (SGMethodValue){SGValueInput, i};
    BOOL released = NO, calledParent = NO;
    for (uintptr_t pc = range.begin; pc < range.end; pc += sizeof(uint32_t)) {
        uint32_t op = *(const uint32_t *)pc;
        if (SGMethodMoveArgument(&args, image, pc, op)) continue;
        if ((op & 0xffc00000) == 0xf9400000) {
            unsigned dest = op & 31, base = (op >> 5) & 31;
            if (!field || released || calledParent || dest == 31 ||
                x[base].kind != SGValueInput || x[base].value != 0 ||
                ((op >> 10) & 4095) * 8 != ivar_getOffset(field)) return NO;
            x[dest] = (SGMethodValue){SGValueInput, 1};
            continue;
        }
        if (op == 0xd65f03c0 || op == 0xd65f0bff || op == 0xd65f0fff) {
            if (!calledParent || args.frameSize) return NO;
            for (unsigned i = 18; i <= 30; i++)
                if (x[i].kind != SGValueInput || x[i].value != i) return NO;
            return YES;
        }

        const char *callee = SGMethodRuntimeCall(pc, op);
        if (!callee || calledParent) return NO;
        if (!strcmp(callee, "objc_release")) {
            if (!field || released || x[0].kind != SGValueInput || x[0].value != 1) return NO;
            released = YES;
        } else if (!strcmp(callee, "objc_msgSendSuper2")) {
            if (released != (field != NULL) || x[0].kind != SGValueFrame || x[0].value % 8 ||
                args.frameSize < 16 || x[0].value > args.frameSize - 16 ||
                x[1].kind != SGValueNumber || (SEL)x[1].value != sel_registerName("dealloc")) return NO;
            SGMethodValue *pair = args.stack + x[0].value / 8;
            if (pair[0].kind != SGValueInput || pair[0].value != 0 ||
                pair[1].kind != SGValueSuperClass || pair[1].value != (uintptr_t)(__bridge void *)cls) return NO;
            calledParent = YES;
        } else return NO;
        SGMethodClearVolatileArguments(&args);
    }
#endif
    return NO;
}

SGCapability SGAbsoluteAltitudeSampleCapability(Class sample, Class logItem, Method (*lookup)(Class, SEL),
                                                SGAbsoluteAltitudeConstruction *construction) {
    if (construction) *construction = (SGAbsoluteAltitudeConstruction){0};
    if (!sample || !logItem || class_getSuperclass(sample) != logItem ||
        class_getSuperclass(logItem) != NSObject.class) return SGCapabilityIncompatible;
    const void *image = SGAbsoluteAltitudeSystemImage((__bridge const void *)sample);
    if (!image || SGAbsoluteAltitudeSystemImage((__bridge const void *)logItem) != image) return SGCapabilityIncompatible;
    Ivar backing = class_getInstanceVariable(logItem, "_internalLogItem");
    const char *type = backing ? ivar_getTypeEncoding(backing) : NULL;
    if (!type || type[0] != '@' || type[1] == '?') return SGCapabilityIncompatible;

    SGAbsoluteAltitudeConstruction native = {0};
    SGCapability nativeState = SGAbsoluteAltitudeNativeConstruction(sample, logItem, backing, image, lookup, &native);
    SGCapability capability = SGCapabilityPresent;
    SEL init = @selector(init), dealloc = sel_registerName("dealloc");
    IMP defaultInit = method_getImplementation(class_getInstanceMethod(NSObject.class, init));
    IMP sampleCleanup = NULL, logCleanup = NULL;
    // Leave inherited plain init in place for manually allocated instances.
    for (Class cls in @[sample, logItem]) {
        Method initializer = class_getInstanceMethod(cls, init);
        if (!SGAbsoluteAltitudeMethodMatches(initializer, @encode(id), 0, NULL) ||
            method_getImplementation(initializer) != defaultInit) return SGCapabilityIncompatible;

        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        BOOL lifetimeMatches = YES;
        BOOL hasDealloc = NO;
        for (unsigned int i = 0; i < count; i++) {
            SEL selector = method_getName(methods[i]);
            const char *name = sel_getName(selector);
            if (selector == init || !strcmp(name, ".cxx_construct") || !strcmp(name, ".cxx_destruct"))
                lifetimeMatches = NO;
            if (selector == dealloc) hasDealloc = YES;
        }
        free(methods);
        if (!lifetimeMatches) return SGCapabilityIncompatible;
        // A category can shadow a declared destructor. Validate the current dispatch.
        Method cleanup = hasDealloc ? class_getInstanceMethod(cls, dealloc) : NULL;
        SGCapability state = SGAbsoluteAltitudeNativeMethod(cleanup, @encode(void), 0, NULL, image,
            cls == sample ? &sampleCleanup : &logCleanup);
        capability = MIN(capability, state);
    }
    if (nativeState != SGCapabilityPresent && capability == SGCapabilityPresent) {
        const void *starts[] = {SGAbsoluteAltitudeAddress(sampleCleanup), SGAbsoluteAltitudeAddress(logCleanup)};
        SGFunctionRange ranges[2];
        ptrdiff_t offset = ivar_getOffset(backing);
        if (offset < (ptrdiff_t)class_getInstanceSize(NSObject.class) ||
            (size_t)offset + sizeof(id) > class_getInstanceSize(logItem) ||
            !SGResolveFunctionRanges(image, starts, ranges, 2) ||
            !SGAbsoluteAltitudeEmptyCleanup(sample, image, ranges[0], NULL) ||
            !SGAbsoluteAltitudeEmptyCleanup(logItem, image, ranges[1], backing)) capability = nativeState;
    }
    for (const SGAbsoluteAltitudeMethodRequirement *entry = SGAbsoluteAltitudeSampleMethods; entry->name; entry++) {
        Method method = SGAbsoluteAltitudeMethod(sample, sel_registerName(entry->name), lookup);
        SGCapability state = SGAbsoluteAltitudeNativeMethod(method, entry->result, entry->argument ? 1 : 0,
            &entry->argument, image, NULL);
        capability = MIN(capability, state);
    }
    Method secureCoding = SGAbsoluteAltitudeMethod(object_getClass(sample), @selector(supportsSecureCoding), lookup);
    SGCapability coding = SGAbsoluteAltitudeNativeMethod(secureCoding, @encode(BOOL), 0, NULL, image, NULL);
    capability = MIN(capability, coding);
    if (capability == SGCapabilityPresent && construction) *construction = native;
    return capability;
}
