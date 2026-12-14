#import "SGSensorHistorySupport.h"
#import "SGFunctionRange.h"
#import <CoreMotion/CMAccelerometer.h>
#import <dlfcn.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

typedef Method (*SGRecorderHistoryMethodLookup)(Class, SEL);

static Method SGRecorderHistoryDispatchedMethod(Class cls, SEL selector, SGRecorderHistoryMethodLookup lookup) {
    return lookup(cls, selector) ? class_getInstanceMethod(cls, selector) : NULL;
}

typedef struct {
    const char *name;
    const char *result;
    NSUInteger count;
    const char *arguments[3];
} SGRecorderHistoryMethod;

static const SGRecorderHistoryMethod sampleMethods[] = {
    {"acceleration", @encode(CMAcceleration), 0, {NULL}},
    {"timestamp", @encode(NSTimeInterval), 0, {NULL}},
    {"startDate", @encode(id), 0, {NULL}},
    {"startTime", @encode(double), 0, {NULL}},
    {"identifier", @encode(uint64_t), 0, {NULL}},
    {"copyWithZone:", @encode(id), 1, {@encode(NSZone *)}},
    {"initWithCoder:", @encode(id), 1, {@encode(id)}},
    {"encodeWithCoder:", @encode(void), 1, {@encode(id)}},
    {"description", @encode(id), 0, {NULL}},
};

static BOOL SGRecorderHistoryMethodHasABI(Method method, const char *result, NSUInteger count,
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

static BOOL SGRecorderHistoryRecordHasABI(Method method) {
    const char *arguments[] = {@encode(NSTimeInterval)};
    return SGRecorderHistoryMethodHasABI(method, @encode(void), 1, arguments);
}

static BOOL SGRecorderHistoryQueryHasABI(Method method) {
    const char *arguments[] = {@encode(id), @encode(id)};
    return SGRecorderHistoryMethodHasABI(method, @encode(id), 2, arguments);
}

static const char SGRecorderHistoryCoreMotionPath[] = "/System/Library/Frameworks/CoreMotion.framework/CoreMotion";

static const void *SGRecorderHistoryCoreMotionImage(Method method) {
    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image;
    return dladdr(address, &image) && image.dli_fname && !strcmp(image.dli_fname, SGRecorderHistoryCoreMotionPath)
        ? image.dli_fbase : NULL;
}

static SGCapability SGRecorderHistoryFactoryMethod(Method method, const char *result, NSUInteger count,
                                                   const char *const *arguments, const void **image) {
    if (!method) return SGCapabilityIncompatible;
    const void *owner = SGRecorderHistoryCoreMotionImage(method);
    if (!owner) return SGCapabilityUnconfirmed;
    if ((*image && owner != *image) || !SGRecorderHistoryMethodHasABI(method, result, count, arguments))
        return SGCapabilityIncompatible;
    *image = owner;
    return SGCapabilityPresent;
}

static SGCapability SGRecorderHistoryLifetimeMethod(Method method, const char *result, const void *image) {
    if (!method) return SGCapabilityIncompatible;
    const void *actual = SGRecorderHistoryCoreMotionImage(method);
    if (!actual) return SGCapabilityUnconfirmed;
    if (actual != image) return SGCapabilityIncompatible;
    return SGRecorderHistoryMethodHasABI(method, result, 0, NULL) ? SGCapabilityPresent : SGCapabilityIncompatible;
}

#if defined(__arm64__)
// alloc has already zeroed the storage. The leaf constructor may group stores
// across adjacent unpackers, but it must not write through any other pointer.
typedef struct {
    char *data;
    uint32_t bitsLeft;
    uint8_t partial;
    uint64_t timestamp;
    int64_t delta;
} SGHistoryUnpackerHeader;

typedef struct {
    size_t begin;
    size_t end;
    uint64_t cleared;
} SGHistoryUnpacker;

static BOOL SGHistoryUnpackerLayout(Class list, SGHistoryUnpacker fields[3]) {
#define SG_UNPACKER(type, count) \
    { "f" #type, "{" #type "=\"fData\"*\"fBitsLeft\"I\"fPartial\"C\"fTimestampLast\"Q" \
      "\"fTimestampLastDelta\"q\"fSampleLast\"[" #count "i]}", \
      sizeof(struct { SGHistoryUnpackerHeader header; int32_t samples[count]; }) }
    static const struct { const char *name, *encoding; size_t length; } declarations[] = {
        SG_UNPACKER(AccelUnpacker, 3), SG_UNPACKER(GyroUnpacker, 4), SG_UNPACKER(PressureUnpacker, 2)
    };
#undef SG_UNPACKER
    size_t base = class_getInstanceSize(class_getSuperclass(list)), size = class_getInstanceSize(list);
    for (unsigned i = 0; i < 3; i++) {
        Ivar field = class_getInstanceVariable(list, declarations[i].name);
        const char *type = field ? ivar_getTypeEncoding(field) : NULL;
        if (!type || strcmp(type, declarations[i].encoding)) return NO;
        size_t begin = ivar_getOffset(field);
        if (begin < base || begin > size || begin % _Alignof(SGHistoryUnpackerHeader) ||
            declarations[i].length > size - begin) return NO;
        fields[i] = (SGHistoryUnpacker){begin, begin + declarations[i].length, 0};
        for (unsigned j = 0; j < i; j++)
            if (begin < fields[j].end && fields[j].begin < fields[i].end) return NO;
    }
    return YES;
}

static BOOL SGHistoryMarkCleared(SGHistoryUnpacker fields[3], size_t offset, size_t width) {
    for (size_t byte = offset; byte < offset + width; byte++) {
        unsigned i = 0;
        while (i < 3 && (byte < fields[i].begin || byte >= fields[i].end)) i++;
        if (i == 3) return NO;
        fields[i].cleared |= UINT64_C(1) << (byte - fields[i].begin);
    }
    return YES;
}

// Interpret only a straight-line A64 leaf. No accepted operation changes x0,
// the link register, SP or a callee-saved register, loads data, or calls out.
static BOOL SGHistoryConstructorEffects(const uint32_t *code, size_t count, SGHistoryUnpacker fields[3]) {
    uint32_t zeroVectors = 0;
    for (size_t i = 0; i < count; i++) {
        uint32_t word = code[i];
        unsigned rt = word & 31, rn = (word >> 5) & 31;
        if ((word & 0xfffffc1f) == 0xd65f0000 && rn == 30) { // RET LR
            // Partial and sample bytes may remain untouched in zero-filled storage.
            uint64_t dataAndBits = (UINT64_C(1) << offsetof(SGHistoryUnpackerHeader, partial)) - 1;
            uint64_t timestamps = (UINT64_C(1) << sizeof(SGHistoryUnpackerHeader)) -
                                  (UINT64_C(1) << offsetof(SGHistoryUnpackerHeader, timestamp));
            uint64_t required = dataAndBits | timestamps;
            for (unsigned j = 0; j < 3; j++)
                if ((fields[j].cleared & required) != required) return NO;
            return YES;
        }

        if ((word & 0x9ff80c00) == 0x0f000400) { // Advanced SIMD modified immediate
            unsigned op = (word >> 29) & 1, mode = (word >> 12) & 15;
            unsigned immediate = (((word >> 16) & 7) << 5) | rn;
            // MOVI with no inserted ones. Other modes can preserve old bits.
            if (immediate || (mode != 14 && (op || mode > 10 || (mode & 1))) ||
                (rt >= 8 && rt <= 15)) return NO;
            zeroVectors |= 1u << rt;
            continue;
        }

        // Stores without writeback, relative to the original receiver only.
        unsigned size = word >> 30, opc = (word >> 22) & 3;
        BOOL vector = (word >> 26) & 1;
        uint32_t zeros = vector ? zeroVectors : (1u << 31); // XZR/WZR
        if (rn || !(zeros & (1u << rt))) return NO;
        size_t offset, width;
        if ((word & 0x3bc00000) == 0x29000000) { // STP, signed scaled offset
            unsigned second = (word >> 10) & 31, imm7 = (word >> 15) & 127;
            if (!(zeros & (1u << second)) || imm7 >= 64 || size == 3 || (!vector && size == 1)) return NO;
            size_t element = 4u << (vector ? size : size / 2);
            offset = imm7 * element;
            width = 2 * element;
        } else {
            if (opc && !(vector && opc == 2 && size == 0)) return NO;
            width = opc ? 16 : 1u << size;
            if ((word & 0x3b000000) == 0x39000000) { // STR, unsigned scaled offset
                offset = ((word >> 10) & 4095) * width;
            } else if ((word & 0x3b200c00) == 0x38000000) { // STUR, signed byte offset
                offset = (word >> 12) & 511;
                if (offset >= 256) return NO;
            } else return NO;
        }
        if (!SGHistoryMarkCleared(fields, offset, width)) return NO;
    }
    return NO;
}

static BOOL SGHistoryListConstructorIsLocal(Class list, Method construct, const void *image) {
    SGHistoryUnpacker fields[3];
    if (!SGHistoryUnpackerLayout(list, fields)) return NO;
    const void *entry = (const void *)method_getImplementation(construct);
#if __has_feature(ptrauth_calls)
    entry = ptrauth_strip(entry, ptrauth_key_function_pointer);
#endif
    SGFunctionRange range;
    if (!SGResolveFunctionRanges(image, &entry, &range, 1) || (range.begin | range.end) % sizeof(uint32_t))
        return NO;
    size_t count = (range.end - range.begin) / sizeof(uint32_t);
    return SGHistoryConstructorEffects(entry, MIN(count, 64), fields);
}
#endif

static SGCapability SGRecorderHistoryLifetimeCapability(Class cls, Class base, BOOL list, const void *image,
                                                        SGRecorderHistoryMethodLookup lookup) {
    SEL initSelector = @selector(init);
    Method init = SGRecorderHistoryDispatchedMethod(cls, initSelector, lookup);
    Method baseInit = SGRecorderHistoryDispatchedMethod(base, initSelector, lookup);
    if (!init || !baseInit) return SGCapabilityIncompatible;
    if (method_getImplementation(init) != method_getImplementation(baseInit))
        return SGRecorderHistoryCoreMotionImage(init) ? SGCapabilityIncompatible : SGCapabilityUnconfirmed;

    // The synthetic subclasses allocate through the original NSObject class methods.
    Class metaclass = object_getClass(cls), baseMetaclass = object_getClass(base);
    const SEL allocation[] = {@selector(new), @selector(alloc), @selector(allocWithZone:), @selector(initialize)};
    for (NSUInteger i = 0; i < sizeof(allocation) / sizeof(*allocation); i++) {
        Method actual = SGRecorderHistoryDispatchedMethod(metaclass, allocation[i], lookup);
        Method expected = SGRecorderHistoryDispatchedMethod(baseMetaclass, allocation[i], lookup);
        if (actual != expected)
            return actual && SGRecorderHistoryCoreMotionImage(actual) ?
                SGCapabilityIncompatible : SGCapabilityUnconfirmed;
    }

    SEL deallocSelector = sel_registerName("dealloc");
    SEL constructSelector = sel_registerName(".cxx_construct");
    SEL destructSelector = sel_registerName(".cxx_destruct");
    BOOL hasDealloc = NO, hasConstruct = NO;
    SEL unexpected = NULL;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    for (unsigned int i = 0; i < count; i++) {
        SEL selector = method_getName(methods[i]);
        if (selector == initSelector || selector == destructSelector) unexpected = selector;
        if (selector == constructSelector) hasConstruct = YES;
        if (selector == deallocSelector) hasDealloc = YES;
    }
    free(methods);
    if (unexpected || (!list && hasConstruct)) {
        Method actual = class_getInstanceMethod(cls, unexpected ?: constructSelector);
        return actual && SGRecorderHistoryCoreMotionImage(actual) ?
            SGCapabilityIncompatible : SGCapabilityUnconfirmed;
    }
    // A category may shadow a declaration. Validate the method the runtime dispatches.
    Method dealloc = hasDealloc ? class_getInstanceMethod(cls, deallocSelector) : NULL;
    SGCapability release = SGRecorderHistoryLifetimeMethod(dealloc, @encode(void), image);
    if (release != SGCapabilityPresent || !list) return release;
    Method construct = hasConstruct ? class_getInstanceMethod(cls, constructSelector) : NULL;
    SGCapability construction = SGRecorderHistoryLifetimeMethod(construct, @encode(id), image);
    if (construction != SGCapabilityPresent) return construction;
#if defined(__arm64__)
    if (SGHistoryListConstructorIsLocal(cls, construct, image)) return SGCapabilityPresent;
#endif
    return SGCapabilityIncompatible;
}

static Method SGRecorderHistorySampleInitializer(Class sample, const void *image, SGRecorderHistoryMethodLookup lookup) {
    SEL initializer = sel_registerName("initWithData:timestamp:walltime:identifier:");
    SEL reset = sel_registerName("resetWithData:timestamp:walltime:identifier:");
    Method initMethod = SGRecorderHistoryDispatchedMethod(sample, initializer, lookup);
    Method resetMethod = SGRecorderHistoryDispatchedMethod(sample, reset, lookup);
    Class parent = class_getSuperclass(sample);
    // Both methods take a pointer. Only the neutral record crosses this boundary.
    if (!initMethod || !resetMethod || initMethod == SGRecorderHistoryDispatchedMethod(parent, initializer, lookup) ||
        resetMethod == SGRecorderHistoryDispatchedMethod(parent, reset, lookup) ||
        SGRecorderHistoryCoreMotionImage(initMethod) != image || SGRecorderHistoryCoreMotionImage(resetMethod) != image ||
        strcmp(method_getTypeEncoding(initMethod), "@48@0:8^{CMAccel100=fffQ}16Q24d32Q40") ||
        strcmp(method_getTypeEncoding(resetMethod), "v48@0:8^{CMAccel100=fffQ}16Q24d32Q40")) return NULL;
    return initMethod;
}

static SGCapability SGRecorderHistoryListCapability(Class list, SGRecorderHistoryMethodLookup lookup,
                                                    const void **image) {
    Class base = objc_lookUpClass("NSObject");
    if (!list || class_getSuperclass(list) != base) return SGCapabilityIncompatible;
    const char *path = class_getImageName(list);
    if (!path || strcmp(path, SGRecorderHistoryCoreMotionPath)) return SGCapabilityUnconfirmed;
    const char *enumerationArguments[] = {@encode(NSFastEnumerationState *),
        @encode(id __unsafe_unretained *), @encode(NSUInteger)};
    SEL enumerate = @selector(countByEnumeratingWithState:objects:count:);
    Method enumeration = SGRecorderHistoryDispatchedMethod(list, enumerate, lookup);
    if (enumeration == SGRecorderHistoryDispatchedMethod(base, enumerate, lookup)) return SGCapabilityIncompatible;
    SGCapability capability = SGRecorderHistoryFactoryMethod(enumeration,
        @encode(NSUInteger), 3, enumerationArguments, image);
    if (capability != SGCapabilityPresent) return capability;
    return SGRecorderHistoryLifetimeCapability(list, base, YES, *image, lookup);
}

static SGCapability SGRecorderHistorySampleCapability(Class sample, const void *image,
                                                      SGRecorderHistoryMethodLookup lookup) {
    Class base = objc_lookUpClass("NSObject");
    Class acceleration = objc_lookUpClass("CMAccelerometerData"), logItem = objc_lookUpClass("CMLogItem");
    if (!sample || !acceleration || !logItem || class_getSuperclass(sample) != acceleration ||
        class_getSuperclass(acceleration) != logItem || class_getSuperclass(logItem) != base)
        return SGCapabilityIncompatible;

    Class requiredClasses[] = {sample, acceleration, logItem};
    for (NSUInteger i = 0; i < sizeof(requiredClasses) / sizeof(*requiredClasses); i++) {
        const char *path = class_getImageName(requiredClasses[i]);
        if (!path || strcmp(path, SGRecorderHistoryCoreMotionPath)) return SGCapabilityUnconfirmed;
        SGCapability capability = SGRecorderHistoryLifetimeCapability(requiredClasses[i], base, NO, image, lookup);
        if (capability != SGCapabilityPresent) return capability;
    }
    for (NSUInteger i = 0; i < sizeof(sampleMethods) / sizeof(*sampleMethods); i++) {
        const SGRecorderHistoryMethod *requirement = &sampleMethods[i];
        Method method = SGRecorderHistoryDispatchedMethod(sample, sel_registerName(requirement->name), lookup);
        SGCapability capability = SGRecorderHistoryFactoryMethod(method,
            requirement->result, requirement->count, requirement->arguments, &image);
        if (capability != SGCapabilityPresent) return capability;
    }
    Method secure = SGRecorderHistoryDispatchedMethod(object_getClass(sample), @selector(supportsSecureCoding), lookup);
    return SGRecorderHistoryFactoryMethod(secure, @encode(BOOL), 0, NULL, &image);
}

NSArray<NSString *> *SGRecorderHistorySampleMethodNames(void) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSUInteger i = 0; i < sizeof(sampleMethods) / sizeof(*sampleMethods); i++) [names addObject:@(sampleMethods[i].name)];
    return names;
}

static SGCapability SGRecorderHistoryEntrypoint(Class recorder, SEL selector, SGRecorderHistoryMethodLookup lookup,
                                               BOOL (*hasABI)(Method)) {
    if (!lookup(recorder, selector)) return SGCapabilityAbsent;
    Method method = class_getInstanceMethod(recorder, selector);
    Class parent = class_getSuperclass(recorder);
    if (!method || (lookup(parent, selector) && method == class_getInstanceMethod(parent, selector)))
        return SGCapabilityIncompatible;
    const char *path = class_getImageName(recorder);
    if (!path || strcmp(path, SGRecorderHistoryCoreMotionPath) || !SGRecorderHistoryCoreMotionImage(method))
        return SGCapabilityUnconfirmed;
    return hasABI(method) ? SGCapabilityPresent : SGCapabilityIncompatible;
}

SGRecorderHistoryCapabilities SGInspectRecorderHistory(Class recorder, SGRecorderHistoryMethodLookup lookup,
                                                       SGRecorderHistoryClasses *classes) {
    SGRecorderHistoryCapabilities capabilities = {
        .record = SGRecorderHistoryEntrypoint(recorder, sel_registerName("recordAccelerometerForDuration:"),
            lookup, SGRecorderHistoryRecordHasABI),
        .query = SGRecorderHistoryEntrypoint(recorder, sel_registerName("accelerometerDataFromDate:toDate:"),
            lookup, SGRecorderHistoryQueryHasABI)
    };
    SGRecorderHistoryClasses resolved = {0};
    Class list = objc_lookUpClass("CMSensorDataList");
    const void *image = NULL;
    capabilities.list = SGRecorderHistoryListCapability(list, lookup, &image);
    capabilities.factory = capabilities.list;
    if (capabilities.list == SGCapabilityPresent) {
        resolved.list = list;
        Class sample = objc_lookUpClass("CMRecordedAccelerometerData");
        capabilities.factory = SGRecorderHistorySampleCapability(sample, image, lookup);
        if (capabilities.factory == SGCapabilityPresent && classes) {
            resolved.sample = sample;
            resolved.sampleInitializer = SGRecorderHistorySampleInitializer(sample, image, lookup);
        }
    }
    if (classes) *classes = resolved;
    return capabilities;
}
