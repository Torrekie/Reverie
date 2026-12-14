#import "SGRuntime.h"
#import "SGLocationAccess.h"
#import "SGHeadingSample.h"
#import <dlfcn.h>
#import <objc/runtime.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

typedef NS_ENUM(NSUInteger, SGLocationReadClass) {
    SGLocationReadLocationClass,
    SGLocationReadHeadingClass,
    SGLocationReadVisitClass,
    SGLocationReadFloorClass,
    SGLocationReadSourceInformationClass,
    SGLocationReadClassCount,
};

enum {
    SGLocationReadFloorMethods = 1u << SGLocationReadFloorClass,
    SGLocationReadSourceInformationMethods = 1u << SGLocationReadSourceInformationClass,
};

@interface SGLocationReadState : NSObject
@property(nonatomic) SGLocationReadClass kind;
@property(atomic, strong) SGLocationAuthorization *authorization;
@property(nonatomic, copy) NSDate *timestamp;
@property(nonatomic, copy) NSDictionary *rule;
@property(nonatomic, strong) id sample;
@end

@implementation SGLocationReadState
@end

@implementation SGLocationAuthorization {
    BOOL _observedNativeAuthorization;
}
- (void)observeNativeLocationDenied:(BOOL)denied onlyIfUnobserved:(BOOL)onlyIfUnobserved {
    @synchronized (self) {
        if (onlyIfUnobserved && _observedNativeAuthorization) return;
        self.nativeLocationDenied = denied;
        _observedNativeAuthorization = YES;
    }
}
@end

static char SGLocationReadStateKey;
static Class SGLocationReadClasses[SGLocationReadClassCount];
static id SGLocationUnavailableSamples[SGLocationReadClassCount];
static IMP SGLocationReadCopyOriginals[SGLocationReadClassCount];
static CLLocation *(*SGLocationUpdateOriginal)(id, SEL);
static BOOL SGLocationUpdateFactoryReady;
static BOOL (*SGLocationUpdateIsStationaryOriginal)(id, SEL);
static BOOL (*SGLocationUpdateStationaryOriginal)(id, SEL);
static BOOL (*SGLocationUpdateUnavailableOriginal)(id, SEL);
typedef id (*SGLocationUpdaterDefaultOriginal)(id, SEL, dispatch_queue_t, void (^)(id));
typedef id (*SGLocationUpdaterConfigurationOriginal)(id, SEL, NSInteger, dispatch_queue_t, void (^)(id));
static SGLocationUpdaterDefaultOriginal SGLocationUpdaterDefaultOriginalCall;
static SGLocationUpdaterConfigurationOriginal SGLocationUpdaterConfigurationOriginalCall;
static _Thread_local const void *SGLocationReadCopySource;

static SGLocationReadState *SGLocationReadSource(id object, NSUInteger classIndex) {
    if (!SGLocationReadClasses[classIndex] || object_getClass(object) != SGLocationReadClasses[classIndex]) return nil;
    if ((__bridge const void *)object == SGLocationReadCopySource) return nil;
    return objc_getAssociatedObject(object, &SGLocationReadStateKey);
}

void SGLocationMarkNativeObject(id object) {
    SGLocationMarkNativeObjectWithAuthorization(object, nil);
}

void SGLocationMarkNativeObjectWithAuthorization(id object, SGLocationAuthorization *authorization) {
    Class cls = object_getClass(object);
    if (!cls) return;
    NSUInteger kind = 0;
    while (kind < SGLocationReadClassCount && cls != SGLocationReadClasses[kind]) kind++;
    if (kind == SGLocationReadClassCount) return;
    @synchronized (object) {
        SGLocationReadState *known = objc_getAssociatedObject(object, &SGLocationReadStateKey);
        if (known) {
            if (authorization && !known.authorization) known.authorization = authorization;
            return;
        }
        SGLocationReadState *state = [SGLocationReadState new];
        state.kind = kind;
        state.authorization = authorization;
        objc_setAssociatedObject(object, &SGLocationReadStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

BOOL SGLocationAuthorizationBlocksNativeLocation(SGLocationAuthorization *authorization, NSDictionary *rule) {
    return authorization.nativeLocationDenied && [rule[@"checkNativeLocationAuthorization"] boolValue];
}

static id SGLocationFixedSampleLocked(SGLocationReadState *state, NSDictionary *rule) {
    if (!state.timestamp) state.timestamp = NSDate.date;
    if (!state.sample || ![state.rule isEqual:rule]) {
        state.sample = state.kind == SGLocationReadHeadingClass ? SGCreateHeadingSample(rule, state.timestamp) :
            SGLocationCreateFixedLocation(rule, state.timestamp);
        state.rule = rule;
    }
    return state.sample;
}

static id SGLocationReadReceiver(id object, SGLocationReadState *state, NSDictionary *snapshot) {
    if (!state) return object;
    NSDictionary *rule = snapshot ?: SGRule(@"location");
    SGMode mode = SGModeForRule(rule);
    id unavailable = SGLocationUnavailableSamples[state.kind];
    if (mode == SGModeSpoof && state.kind < SGLocationReadFloorClass) {
        @synchronized (state) {
            // Distance uses one explicit snapshot for both endpoints. Other reads
            // can take the current rule after the cache owner releases the lock.
            if (!snapshot) {
                rule = SGRule(@"location");
                mode = SGModeForRule(rule);
            }
            if (mode == SGModeSpoof) {
                if (state.kind == SGLocationReadVisitClass) {
                    // A saved visit is a single arrival, even after the fixed place changes.
                    if (!state.sample) state.sample = SGLocationCreateFixedVisit(rule, NSDate.date);
                    return state.sample ?: unavailable;
                }
                return SGLocationFixedSampleLocked(state, rule) ?: unavailable;
            }
        }
    }
    return mode == SGModeNative && !SGLocationAuthorizationBlocksNativeLocation(state.authorization, rule) ? object : unavailable;
}

static CLLocation *SGLocationUpdateLocation(id object, SEL selector) {
    NSDictionary *rule = SGRule(@"location");
    SGLocationReadState *state = nil;
    CLLocation *nativeLocation = nil;
    BOOL readNative = NO, markedNative = NO;
    for (;;) {
        SGMode mode = SGModeForRule(rule);
        if (mode == SGModeUnavailable) return nil;
        if (mode == SGModeNative) {
            // A switch to fixed and back may reuse the result, including nil.
            if (!readNative) {
                nativeLocation = SGLocationUpdateOriginal(object, selector);
                readNative = YES;
            } else if (!markedNative) {
                SGLocationMarkNativeObject(nativeLocation);
                markedNative = YES;
            } else return nativeLocation;
            rule = SGRule(@"location");
            continue;
        }
        if (!SGLocationUpdateFactoryReady) return nil;
        if (!state) {
            @synchronized (object) {
                state = objc_getAssociatedObject(object, &SGLocationReadStateKey);
                if (!state) {
                    state = [SGLocationReadState new];
                    objc_setAssociatedObject(object, &SGLocationReadStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
            }
        }
        @synchronized (state) {
            // The rule can change while waiting for either the update or its cache.
            rule = SGRule(@"location");
            if (SGModeForRule(rule) == SGModeSpoof)
                return SGLocationFixedSampleLocked(state, rule) ?: SGLocationUnavailableSamples[SGLocationReadLocationClass];
        }
    }
}

static BOOL SGLocationUpdateWithholdsLocation(void) {
    SGMode mode = SGCurrentMode(@"location");
    return mode == SGModeUnavailable ||
        (mode == SGModeSpoof && (!SGLocationUpdateOriginal || !SGLocationUpdateFactoryReady));
}

static BOOL SGLocationUpdateStationary(id update, SEL selector) {
    if (SGLocationUpdateWithholdsLocation()) return NO;
    BOOL (*original)(id, SEL) = selector == sel_registerName("stationary") ?
        SGLocationUpdateStationaryOriginal : SGLocationUpdateIsStationaryOriginal;
    BOOL stationary = original(update, selector);
    return !SGLocationUpdateWithholdsLocation() && stationary;
}

static BOOL SGLocationUpdateUnavailable(id update, SEL selector) {
    if (SGLocationUpdateWithholdsLocation()) return YES;
    BOOL unavailable = SGLocationUpdateUnavailableOriginal(update, selector);
    return SGLocationUpdateWithholdsLocation() || unavailable;
}

static void (^SGLocationUpdaterProtectedHandler(void (^handler)(id)))(id) {
    if (!handler) return nil;
    return ^(id update) {
        // A live update can cross a configuration change between acquisition
        // and callback delivery. Recheck the rule at the delivery boundary so
        // the Swift AsyncSequence wrapper cannot receive a native update after
        // protection became active. Fixed updates continue through CLUpdate's
        // getter hook, while unavailable mode uses the documented nullable
        // handler value.
        if (SGLocationUpdateWithholdsLocation()) {
            handler(nil);
            return;
        }
        handler(update);
    };
}

static id SGLocationUpdaterDefault(id cls, SEL selector, dispatch_queue_t queue, void (^handler)(id)) {
    return SGLocationUpdaterDefaultOriginalCall(cls, selector, queue, SGLocationUpdaterProtectedHandler(handler));
}

static id SGLocationUpdaterConfiguration(id cls, SEL selector, NSInteger configuration,
                                         dispatch_queue_t queue, void (^handler)(id)) {
    return SGLocationUpdaterConfigurationOriginalCall(cls, selector, configuration, queue,
        SGLocationUpdaterProtectedHandler(handler));
}

typedef id (*SGLocationReadCopier)(id, SEL, NSZone *) __attribute__((ns_returns_retained));

static id SGLocationCopyBacking(id object, NSUInteger classIndex, NSZone *zone) __attribute__((ns_returns_retained));
static id SGLocationCopyBacking(id object, NSUInteger classIndex, NSZone *zone) {
    // Copies must retain original backing even when a native copier uses getters.
    const void *previous = SGLocationReadCopySource;
    SGLocationReadCopySource = (__bridge const void *)object;
    @try {
        return ((SGLocationReadCopier)SGLocationReadCopyOriginals[classIndex])(object, @selector(copyWithZone:), zone);
    } @finally {
        SGLocationReadCopySource = previous;
    }
}

static id SGLocationReadCopy(id object, SEL selector, NSZone *zone, NSUInteger classIndex) __attribute__((ns_returns_retained));
static id SGLocationReadCopy(id object, SEL selector, NSZone *zone, NSUInteger classIndex) {
    SGLocationReadState *state = SGLocationReadSource(object, classIndex);
    id result = state && classIndex >= SGLocationReadVisitClass ? SGLocationCopyBacking(object, classIndex, zone) :
        ((SGLocationReadCopier)SGLocationReadCopyOriginals[classIndex])(object, selector, zone);
    if (state && object_getClass(result) == SGLocationReadClasses[classIndex])
        objc_setAssociatedObject(result, &SGLocationReadStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return result;
}

static id SGLocationReadLocationCopy(id object, SEL selector, NSZone *zone) __attribute__((ns_returns_retained));
static id SGLocationReadLocationCopy(id object, SEL selector, NSZone *zone) {
    return SGLocationReadCopy(object, selector, zone, 0);
}

static id SGLocationReadHeadingCopy(id object, SEL selector, NSZone *zone) __attribute__((ns_returns_retained));
static id SGLocationReadHeadingCopy(id object, SEL selector, NSZone *zone) {
    return SGLocationReadCopy(object, selector, zone, 1);
}

static id SGLocationReadVisitCopy(id object, SEL selector, NSZone *zone) __attribute__((ns_returns_retained));
static id SGLocationReadVisitCopy(id object, SEL selector, NSZone *zone) {
    return SGLocationReadCopy(object, selector, zone, SGLocationReadVisitClass);
}

static id SGLocationReadFloorCopy(id object, SEL selector, NSZone *zone) __attribute__((ns_returns_retained));
static id SGLocationReadFloorCopy(id object, SEL selector, NSZone *zone) {
    return SGLocationReadCopy(object, selector, zone, SGLocationReadFloorClass);
}

static id SGLocationReadSourceInformationCopy(id object, SEL selector, NSZone *zone) __attribute__((ns_returns_retained));
static id SGLocationReadSourceInformationCopy(id object, SEL selector, NSZone *zone) {
    return SGLocationReadCopy(object, selector, zone, SGLocationReadSourceInformationClass);
}

typedef NS_ENUM(NSUInteger, SGLocationReadKind) {
    SGLocationReadDouble,
    SGLocationReadInteger,
    SGLocationReadCoordinate,
    SGLocationReadObject,
    SGLocationReadLocationMetadata,
    SGLocationReadBool,
    SGLocationReadDebugDescription,
    SGLocationReadEncoder,
    SGLocationReadDistance,
    SGLocationReadDerivedLocation,
    SGLocationReadClientRecord,
};

// The indirect result must include the record's own padding, but not the
// alignment gap before the backing object's next ivar.
typedef struct { uint32_t words[36]; } SGLocationClientRecord144;
typedef struct { uint32_t words[38]; } SGLocationClientRecord152;
typedef struct { uint32_t words[39]; } SGLocationClientRecord156;
typedef struct { uint32_t words[40]; } SGLocationClientRecord160;
typedef struct { uint32_t words[41]; } SGLocationClientRecord164;
typedef struct { uint32_t words[43]; } SGLocationClientRecord172;
_Static_assert(sizeof(SGLocationClientRecord144) == 144 && _Alignof(SGLocationClientRecord144) == 4, "clientLocation ABI");
_Static_assert(sizeof(SGLocationClientRecord152) == 152 && _Alignof(SGLocationClientRecord152) == 4, "clientLocation ABI");
_Static_assert(sizeof(SGLocationClientRecord156) == 156 && _Alignof(SGLocationClientRecord156) == 4, "clientLocation ABI");
_Static_assert(sizeof(SGLocationClientRecord160) == 160 && _Alignof(SGLocationClientRecord160) == 4, "clientLocation ABI");
_Static_assert(sizeof(SGLocationClientRecord164) == 164 && _Alignof(SGLocationClientRecord164) == 4, "clientLocation ABI");
_Static_assert(sizeof(SGLocationClientRecord172) == 172 && _Alignof(SGLocationClientRecord172) == 4, "clientLocation ABI");

static const char *const SGLocationReadResultTypes[] = {
    [SGLocationReadDouble] = @encode(double),
    [SGLocationReadInteger] = @encode(NSInteger),
    [SGLocationReadCoordinate] = @encode(CLLocationCoordinate2D),
    [SGLocationReadObject] = @encode(id),
    [SGLocationReadLocationMetadata] = @encode(id),
    [SGLocationReadBool] = @encode(BOOL),
    [SGLocationReadDebugDescription] = @encode(id),
    [SGLocationReadEncoder] = @encode(void),
    [SGLocationReadDistance] = @encode(double),
    [SGLocationReadDerivedLocation] = @encode(id),
    [SGLocationReadClientRecord] = NULL,
};

typedef struct {
    const char *name;
    SGLocationReadKind kind;
    unsigned classes;
    IMP originals[SGLocationReadClassCount];
    BOOL ownLocationMethod;
} SGLocationReadEntry;

static BOOL SGLocationReadMethodMatches(Method method, const char *result, NSUInteger count, const char **arguments) {
    if (!method) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (signature.numberOfArguments != count + 2 || strcmp(signature.methodReturnType, result) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    for (NSUInteger i = 0; i < count; i++)
        if (strcmp([signature getArgumentTypeAtIndex:i + 2], arguments[i])) return NO;
    return YES;
}

static BOOL SGLocationOwnSystemMethod(Class cls, Method method) {
    if (!cls || !method || method == class_getInstanceMethod(class_getSuperclass(cls), method_getName(method))) return NO;
    const char *owner = class_getImageName(cls);
    if (!SGLocationSampleImageMatches(owner)) return NO;
    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    return dladdr(address, &image) && image.dli_fname && !strcmp(image.dli_fname, owner);
}

static BOOL SGLocationDerivationMatches(Class cls, Method method, SEL selector, CLLocation *unavailable) {
    if (!SGLocationUpdateFactoryMatches(cls, class_getInstanceMethod)) return NO;
    // The private method's object encoding does not identify CLLocation.
    // Qualify its result with an input we own and the exact unavailable copy.
    @try {
        CLLocation *sample = SGLocationCreateFixedLocation(@{@"latitude": @10.125, @"longitude": @20.125,
            @"altitude": @15, @"accuracy": @5}, [NSDate dateWithTimeIntervalSinceReferenceDate:1000]);
        if (object_getClass(sample) != cls) return NO;
        double argument = selector == sel_registerName("snapToResolution:") ? 1000 : 10;
        CLLocation *derived = ((id (*)(id, SEL, double))method_getImplementation(method))(sample, selector, argument);
        if (derived == sample || object_getClass(derived) != cls || !CLLocationCoordinate2DIsValid(derived.coordinate)) return NO;
        CLLocation *missing = [unavailable copy];
        return missing != unavailable && object_getClass(missing) == cls &&
            !CLLocationCoordinate2DIsValid(missing.coordinate) && [missing.timestamp isEqual:unavailable.timestamp];
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

static BOOL SGLocationVisitMethodImageMatches(Method method, const void *expectedImage) {
    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    return dladdr(address, &image) && image.dli_fbase == expectedImage;
}

static BOOL SGLocationOwnSystemClassMethod(Class cls, SEL selector, const char *result,
                                           NSUInteger count, const char **arguments) {
    if (!cls) return NO;
    Method method = class_getClassMethod(cls, selector);
    return SGLocationOwnSystemMethod(object_getClass(cls), method) &&
        SGLocationReadMethodMatches(method, result, count, arguments);
}

#define SG_LOCATION_CLIENT_RECORD_FIELDS "{?=i{?=dd}ddddddddidi{?=dd}diIiii"
#define SG_LOCATION_PADDED_RECORD_FIELDS "{?=ii{?=dd}ddddddddddidi{?=dd}diIii"

static BOOL SGLocationClientRecordStorageMatches(const char *storage, const char *record) {
    // Only the ivar encoding carries field names. The record has no object fields.
    while (*record) {
        if (*storage == '"') {
            const char *end = strchr(storage + 1, '"');
            if (!end) return NO;
            storage = end + 1;
        }
        if (*storage++ != *record++) return NO;
    }
    return !*storage;
}

static size_t SGLocationClientRecordSize(Class cls, Method getter) {
    if (class_getSuperclass(cls) != NSObject.class || !SGLocationOwnSystemMethod(cls, getter)) return 0;
    SEL init = sel_registerName("initWithClientLocation:");
    Method initialize = class_getInstanceMethod(cls, init);
    if (!initialize || initialize == class_getInstanceMethod(NSObject.class, init)) return 0;

    Class backing = objc_lookUpClass("CLLocationInternal");
    const char *backingImage = backing ? class_getImageName(backing) : NULL;
    if (!backingImage || strcmp(backingImage, class_getImageName(cls)) || class_getSuperclass(backing) != NSObject.class)
        return 0;
    Ivar internal = class_getInstanceVariable(cls, "_internal");
    Ivar record = class_getInstanceVariable(backing, "fLocation");
    Ivar match = class_getInstanceVariable(backing, "fMatchInfo");
    if (!internal || strcmp(ivar_getTypeEncoding(internal), "@") ||
        !record || !match || strcmp(ivar_getTypeEncoding(match), "@\"CLLocationMatchInfo\"")) return 0;

    static const char withTimestamp[] = "initWithClientLocation:matchInfo:trustedTimestamp:";
    static const char withAltitude[] = "initWithClientLocation:matchInfo:trustedTimestamp:groundAltitude:";
    static const struct {
        const char *record;
        const char *getter;
        const char *initialize;
        const char *extendedSelector;
        const char *initializeExtended;
        size_t width;
    } representations[] = {
        {SG_LOCATION_CLIENT_RECORD_FIELDS "}", SG_LOCATION_CLIENT_RECORD_FIELDS "}16@0:8",
            "@160@0:8" SG_LOCATION_CLIENT_RECORD_FIELDS "}16", withAltitude,
            "@184@0:8" SG_LOCATION_CLIENT_RECORD_FIELDS "}16@160d168@176", sizeof(SGLocationClientRecord144)},
        {SG_LOCATION_CLIENT_RECORD_FIELDS "d}", SG_LOCATION_CLIENT_RECORD_FIELDS "d}16@0:8",
            "@168@0:8" SG_LOCATION_CLIENT_RECORD_FIELDS "d}16", withAltitude,
            "@192@0:8" SG_LOCATION_CLIENT_RECORD_FIELDS "d}16@168d176@184", sizeof(SGLocationClientRecord152)},
        {SG_LOCATION_CLIENT_RECORD_FIELDS "dB}", SG_LOCATION_CLIENT_RECORD_FIELDS "dB}16@0:8",
            "@172@0:8" SG_LOCATION_CLIENT_RECORD_FIELDS "dB}16", withAltitude,
            "@196@0:8" SG_LOCATION_CLIENT_RECORD_FIELDS "dB}16@172d180@188", sizeof(SGLocationClientRecord156)},
        {SG_LOCATION_PADDED_RECORD_FIELDS "}", SG_LOCATION_PADDED_RECORD_FIELDS "}16@0:8",
            "@176@0:8" SG_LOCATION_PADDED_RECORD_FIELDS "}16", withTimestamp,
            "@192@0:8" SG_LOCATION_PADDED_RECORD_FIELDS "}16@176d184", sizeof(SGLocationClientRecord160)},
        {SG_LOCATION_PADDED_RECORD_FIELDS "i}", SG_LOCATION_PADDED_RECORD_FIELDS "i}16@0:8",
            "@180@0:8" SG_LOCATION_PADDED_RECORD_FIELDS "i}16", withAltitude,
            "@204@0:8" SG_LOCATION_PADDED_RECORD_FIELDS "i}16@180d188@196", sizeof(SGLocationClientRecord164)},
        {SG_LOCATION_PADDED_RECORD_FIELDS "id}", SG_LOCATION_PADDED_RECORD_FIELDS "id}16@0:8",
            "@188@0:8" SG_LOCATION_PADDED_RECORD_FIELDS "id}16", withAltitude,
            "@212@0:8" SG_LOCATION_PADDED_RECORD_FIELDS "id}16@188d196@204", sizeof(SGLocationClientRecord172)},
    };
    for (NSUInteger i = 0; i < sizeof(representations) / sizeof(*representations); i++) {
        if (strcmp(method_getTypeEncoding(getter), representations[i].getter) ||
            strcmp(method_getTypeEncoding(initialize), representations[i].initialize) ||
            !SGLocationClientRecordStorageMatches(ivar_getTypeEncoding(record), representations[i].record)) continue;
        SEL extended = sel_registerName(representations[i].extendedSelector);
        Method initializeExtended = class_getInstanceMethod(cls, extended);
        if (!initializeExtended || initializeExtended == class_getInstanceMethod(NSObject.class, extended) ||
            strcmp(method_getTypeEncoding(initializeExtended), representations[i].initializeExtended)) return 0;
        size_t width = representations[i].width;
        // The initializer encodings establish the unpadded record width. The
        // read hook calls only the original getter, so it can use those declarations
        // even when another hook replaces an initializer IMP.
        // The next object slot aligns to eight bytes while the record itself aligns to four.
        size_t padded = (width + sizeof(id) - 1) & ~(sizeof(id) - 1);
        if (ivar_getOffset(match) - ivar_getOffset(record) == (ptrdiff_t)padded) return width;
    }
    return 0;
}

#undef SG_LOCATION_CLIENT_RECORD_FIELDS
#undef SG_LOCATION_PADDED_RECORD_FIELDS

#define SG_LOCATION_READ_TYPED_VALUE(type, qualifier) \
    imp_implementationWithBlock(^type(id object) { \
        SGLocationReadState *state = SGLocationReadSource(object, classIndex); \
        if (!state) return ((type (*)(id, SEL))*original)(object, selector); \
        id receiver = SGLocationReadReceiver(object, state, nil); \
        qualifier type value = ((type (*)(id, SEL))*original)(receiver, selector); \
        if (receiver == object) { \
            receiver = SGLocationReadReceiver(object, state, nil); \
            if (receiver != object) value = ((type (*)(id, SEL))*original)(receiver, selector); \
        } \
        return value; \
    })

#define SG_LOCATION_READ_VALUE(type) SG_LOCATION_READ_TYPED_VALUE(type, )
// Stage the native record locally until the receiver is confirmed after the read.
#define SG_LOCATION_READ_RECORD(type) SG_LOCATION_READ_TYPED_VALUE(type, volatile)

static IMP SGLocationReadReplacement(SGLocationReadEntry *entry, NSUInteger classIndex, SEL selector, size_t clientRecordSize) {
    IMP *original = &entry->originals[classIndex];
    if (entry->kind == SGLocationReadDouble) return SG_LOCATION_READ_VALUE(double);
    if (entry->kind == SGLocationReadInteger) return SG_LOCATION_READ_VALUE(NSInteger);
    if (entry->kind == SGLocationReadCoordinate) return SG_LOCATION_READ_VALUE(CLLocationCoordinate2D);
    if (entry->kind == SGLocationReadBool) return SG_LOCATION_READ_VALUE(BOOL);
    if (entry->kind == SGLocationReadClientRecord) {
        if (clientRecordSize == sizeof(SGLocationClientRecord144)) return SG_LOCATION_READ_RECORD(SGLocationClientRecord144);
        if (clientRecordSize == sizeof(SGLocationClientRecord152)) return SG_LOCATION_READ_RECORD(SGLocationClientRecord152);
        if (clientRecordSize == sizeof(SGLocationClientRecord156)) return SG_LOCATION_READ_RECORD(SGLocationClientRecord156);
        if (clientRecordSize == sizeof(SGLocationClientRecord160)) return SG_LOCATION_READ_RECORD(SGLocationClientRecord160);
        if (clientRecordSize == sizeof(SGLocationClientRecord164)) return SG_LOCATION_READ_RECORD(SGLocationClientRecord164);
        if (clientRecordSize == sizeof(SGLocationClientRecord172)) return SG_LOCATION_READ_RECORD(SGLocationClientRecord172);
        return NULL;
    }
    if (entry->kind == SGLocationReadEncoder) return imp_implementationWithBlock(^(id object, NSCoder *coder) {
        SGLocationReadState *state = SGLocationReadSource(object, classIndex);
        id receiver = SGLocationReadReceiver(object, state, nil);
        if (state && classIndex == SGLocationReadVisitClass && receiver == object) {
            // The visit encoder reads several properties and calls the app's coder.
            // Select one backing before any writes so a rule change cannot mix fields.
            id native = SGLocationCopyBacking(object, classIndex, NULL);
            receiver = SGLocationReadReceiver(object, state, nil);
            if (receiver == object) receiver = native;
        }
        // Encoding writes to caller-owned state. It cannot be undone after a
        // native encoder has started, unlike a scalar or object getter result.
        ((void (*)(id, SEL, id))*original)(receiver, selector, coder);
    });
    if (entry->kind == SGLocationReadDistance) return imp_implementationWithBlock(^double(id object, id other) {
        SGLocationReadState *first = SGLocationReadSource(object, 0), *second = SGLocationReadSource(other, 0);
        if (!first && !second) return ((double (*)(id, SEL, id))*original)(object, selector, other);
        NSDictionary *rule = SGRule(@"location");
        id receiver = SGLocationReadReceiver(object, first, rule), argument = SGLocationReadReceiver(other, second, rule);
        // The inspected implementation returns -1 when an endpoint is absent.
        id unavailable = SGLocationUnavailableSamples[SGLocationReadLocationClass];
        if (receiver == unavailable || argument == unavailable) return -1;
        double value = ((double (*)(id, SEL, id))*original)(receiver, selector, argument);
        if ((first && receiver == object) || (second && argument == other)) {
            rule = SGRule(@"location");
            id currentReceiver = SGLocationReadReceiver(object, first, rule), currentArgument = SGLocationReadReceiver(other, second, rule);
            if (currentReceiver == unavailable || currentArgument == unavailable) return -1;
            if (currentReceiver != receiver || currentArgument != argument)
                value = ((double (*)(id, SEL, id))*original)(currentReceiver, selector, currentArgument);
        }
        return value;
    });
    if (entry->kind == SGLocationReadDerivedLocation) return imp_implementationWithBlock(^id(id object, double argument) {
        id (*derive)(id, SEL, double) = (id (*)(id, SEL, double))*original;
        SGLocationReadState *state = SGLocationReadSource(object, classIndex);
        if (!state) return derive(object, selector, argument);
        id receiver = SGLocationReadReceiver(object, state, nil);
        if (receiver == object) {
            id value = derive(object, selector, argument);
            receiver = SGLocationReadReceiver(object, state, nil);
            if (receiver == object) {
                SGLocationMarkNativeObjectWithAuthorization(value, state.authorization);
                receiver = SGLocationReadReceiver(object, state, nil);
                if (receiver == object) return value;
            }
        }
        // The native transforms expect a fix, so avoid using the invalid fix
        // in their location math. Return an independent unavailable reading.
        if (receiver == SGLocationUnavailableSamples[classIndex]) return [receiver copy];
        return derive(receiver, selector, argument);
    });
    BOOL debug = entry->kind == SGLocationReadDebugDescription;
    return imp_implementationWithBlock(^id(id object) {
        SGLocationReadState *state = SGLocationReadSource(object, classIndex);
        if (!state) return ((id (*)(id, SEL))*original)(object, selector);
        id receiver = SGLocationReadReceiver(object, state, nil);
        id value = debug && receiver != object ? [receiver description] : ((id (*)(id, SEL))*original)(receiver, selector);
        if (receiver == object) {
            receiver = SGLocationReadReceiver(object, state, nil);
            if (receiver == object && entry->kind == SGLocationReadLocationMetadata) {
                SGLocationMarkNativeObjectWithAuthorization(value, state.authorization);
                receiver = SGLocationReadReceiver(object, state, nil);
            }
            if (receiver != object) value = debug ? [receiver description] : ((id (*)(id, SEL))*original)(receiver, selector);
        }
        return value;
    });
}
#undef SG_LOCATION_READ_VALUE

static id SGLocationCreateUnavailableReadSample(SGLocationReadClass kind) {
    if (kind == SGLocationReadVisitClass) return SGLocationCreateUnavailableVisit();
    if (kind == SGLocationReadHeadingClass)
        return SGCreateHeadingSample(@{@"mode": @"unavailable"}, NSDate.distantPast);
    return [[CLLocation alloc] initWithCoordinate:kCLLocationCoordinate2DInvalid altitude:0
        horizontalAccuracy:-1 verticalAccuracy:-1 course:-1 speed:-1 timestamp:NSDate.distantPast];
}

typedef id (*SGLocationFloorInitializer)(id __attribute__((ns_consumed)), SEL, NSInteger) __attribute__((ns_returns_retained));
typedef id (*SGLocationSourceInformationInitializer)(id __attribute__((ns_consumed)), SEL, BOOL, BOOL) __attribute__((ns_returns_retained));

static id SGLocationCreateNeutralFloor(Class floor) {
    SEL selector = sel_registerName("initWithLevel:");
    Method method = SGLocationInspectFloorInitializer(floor, class_getInstanceMethod);
    return method ? ((SGLocationFloorInitializer)method_getImplementation(method))([floor alloc], selector, 0) : nil;
}

static id SGLocationCreateNeutralSourceInformation(Class info) {
    SEL selector = sel_registerName("initWithSoftwareSimulationState:andExternalAccessoryState:");
    const char *arguments[] = {@encode(BOOL), @encode(BOOL)};
    Method method = class_getInstanceMethod(info, selector);
    if (!SGLocationReadMethodMatches(method, @encode(id), 2, arguments) || !SGLocationOwnSystemMethod(info, method)) return nil;
    return ((SGLocationSourceInformationInitializer)method_getImplementation(method))([info alloc], selector, NO, NO);
}

static BOOL SGLocationMetadataUsesNSObjectIdentity(Class cls) {
    // The inspected children expose their data via the measured getters and
    // coding. A new instance implementation may add another data path.
    return class_getSuperclass(cls) == NSObject.class &&
        class_getInstanceMethod(cls, @selector(description)) == class_getInstanceMethod(NSObject.class, @selector(description)) &&
        class_getInstanceMethod(cls, @selector(debugDescription)) == class_getInstanceMethod(NSObject.class, @selector(debugDescription)) &&
        class_getInstanceMethod(cls, @selector(hash)) == class_getInstanceMethod(NSObject.class, @selector(hash)) &&
        class_getInstanceMethod(cls, @selector(isEqual:)) == class_getInstanceMethod(NSObject.class, @selector(isEqual:));
}

void SGInstallLocationReadHooks(const void *visitImage) {
    // Preparing the native factory reads the original method identities and
    // must precede every CLHeading read hook.
    BOOL headingFactory = SGPrepareHeadingSampleFactory();
    Class classes[] = {NSClassFromString(@"CLLocation"), NSClassFromString(@"CLHeading"), NSClassFromString(@"CLVisit"),
        NSClassFromString(@"CLFloor"), NSClassFromString(@"CLLocationSourceInformation")};
    BOOL locationFactory = SGLocationUpdateFactoryMatches(classes[0], class_getInstanceMethod);
    Class updateClass = NSClassFromString(@"CLUpdate");
    Method updateLocation = class_getInstanceMethod(updateClass, @selector(location));
    SGLocationUpdateFactoryReady = locationFactory;
    BOOL updateInstalled = SGLocationOwnSystemMethod(updateClass, updateLocation) &&
        SGLocationReadMethodMatches(updateLocation, @encode(id), 0, NULL) &&
        SGInstallInstanceHook(updateClass, @selector(location), (IMP)SGLocationUpdateLocation, (IMP *)&SGLocationUpdateOriginal);
    Class updaterClass = NSClassFromString(@"CLLocationUpdater");
    const char *updaterDefaultArguments[] = {@encode(dispatch_queue_t), "@?"};
    const char *updaterConfigurationArguments[] = {@encode(NSInteger), @encode(dispatch_queue_t), "@?"};
    SEL updaterDefaultSelector = sel_registerName("liveUpdaterWithQueue:handler:");
    SEL updaterConfigurationSelector = sel_registerName("liveUpdaterWithConfiguration:queue:handler:");
    BOOL updaterDefaultInstalled = SGLocationOwnSystemClassMethod(updaterClass, updaterDefaultSelector,
        @encode(id), 2, updaterDefaultArguments) &&
        SGInstallClassHook(updaterClass, updaterDefaultSelector, (IMP)SGLocationUpdaterDefault,
            (IMP *)&SGLocationUpdaterDefaultOriginalCall);
    BOOL updaterConfigurationInstalled = SGLocationOwnSystemClassMethod(updaterClass, updaterConfigurationSelector,
        @encode(id), 3, updaterConfigurationArguments) &&
        SGInstallClassHook(updaterClass, updaterConfigurationSelector, (IMP)SGLocationUpdaterConfiguration,
            (IMP *)&SGLocationUpdaterConfigurationOriginalCall);
    BOOL updaterInstalled = updaterDefaultInstalled || updaterConfigurationInstalled;
    NSMutableArray *updateEntries = [NSMutableArray array];
    if (updateInstalled) {
        [updateEntries addObject:SGLocationUpdateFactoryReady ?
            @"CLUpdate location: fixed or absent readings; an update keeps the time of its first fixed read" :
            @"CLUpdate location: absent while protected; the fixed location constructor could not be verified"];
        [updateEntries addObject:@"Original locations are checked against the rule again before delivery"];
    } else {
        [updateEntries addObject:@"CLUpdate location not installed: class, getter ABI or hook unavailable"];
    }
    if (updaterDefaultInstalled)
        [updateEntries addObject:@"CLLocationUpdater liveUpdaterWithQueue:handler: rechecks the location rule before delivery"];
    if (updaterConfigurationInstalled)
        [updateEntries addObject:@"CLLocationUpdater configured live updater rechecks the location rule before delivery"];
    if (!updaterInstalled)
        [updateEntries addObject:@"CLLocationUpdater handler hooks not installed: class, implementation or block ABI unavailable"];
    const struct { const char *name; IMP replacement; IMP *original; BOOL unavailableValue; } stateGetters[] = {
        {"isStationary", (IMP)SGLocationUpdateStationary, (IMP *)&SGLocationUpdateIsStationaryOriginal, NO},
        {"stationary", (IMP)SGLocationUpdateStationary, (IMP *)&SGLocationUpdateStationaryOriginal, NO},
        {"locationUnavailable", (IMP)SGLocationUpdateUnavailable, (IMP *)&SGLocationUpdateUnavailableOriginal, YES},
    };
    BOOL updateStateInstalled = NO;
    for (NSUInteger i = 0; i < sizeof(stateGetters) / sizeof(*stateGetters); i++) {
        const char *name = stateGetters[i].name;
        SEL selector = sel_registerName(name);
        Method method = class_getInstanceMethod(updateClass, selector);
        if (SGLocationReadMethodMatches(method, @encode(BOOL), 0, NULL) &&
            SGLocationOwnSystemMethod(updateClass, method) &&
            SGInstallInstanceHook(updateClass, selector, stateGetters[i].replacement, stateGetters[i].original)) {
            updateStateInstalled = YES;
            [updateEntries addObject:[NSString stringWithFormat:@"CLUpdate %s: %s when location readings are unavailable",
                name, stateGetters[i].unavailableValue ? "YES" : "NO"]];
        }
    }
    if (!updateStateInstalled)
        [updateEntries addObject:@"CLUpdate stationary and availability states not installed: class, system implementation, getter ABI or hook unavailable"];
    NSString *updateStatus = updateInstalled ? (SGLocationUpdateFactoryReady ? @"partial" : @"fixedDataUnavailable") :
        ((updateStateInstalled || updaterInstalled) ? @"partial" : @"unavailable");
    SGRegisterModule(@"locationUpdates", updateStatus, updateEntries);
    static SGLocationReadEntry methods[] = {
        {"coordinate", SGLocationReadCoordinate, 5, {NULL}},
        {"altitude", SGLocationReadDouble, 1, {NULL}},
        {"ellipsoidalAltitude", SGLocationReadDouble, 1, {NULL}},
        {"horizontalAccuracy", SGLocationReadDouble, 5, {NULL}},
        {"verticalAccuracy", SGLocationReadDouble, 1, {NULL}},
        {"course", SGLocationReadDouble, 1, {NULL}},
        {"courseAccuracy", SGLocationReadDouble, 1, {NULL}},
        {"speed", SGLocationReadDouble, 1, {NULL}},
        {"speedAccuracy", SGLocationReadDouble, 1, {NULL}},
        {"floor", SGLocationReadLocationMetadata, 1, {NULL}},
        {"sourceInformation", SGLocationReadLocationMetadata, 1, {NULL}},
        {"level", SGLocationReadInteger, SGLocationReadFloorMethods, {NULL}},
        {"isSimulatedBySoftware", SGLocationReadBool, SGLocationReadSourceInformationMethods, {NULL}},
        {"isProducedByAccessory", SGLocationReadBool, SGLocationReadSourceInformationMethods, {NULL}},
        {"magneticHeading", SGLocationReadDouble, 2, {NULL}},
        {"trueHeading", SGLocationReadDouble, 2, {NULL}},
        {"headingAccuracy", SGLocationReadDouble, 2, {NULL}},
        {"x", SGLocationReadDouble, 2, {NULL}},
        {"y", SGLocationReadDouble, 2, {NULL}},
        {"z", SGLocationReadDouble, 2, {NULL}},
        {"arrivalDate", SGLocationReadObject, 4, {NULL}},
        {"departureDate", SGLocationReadObject, 4, {NULL}},
        {"detectionDate", SGLocationReadObject, 4, {NULL}},
        {"_placeInference", SGLocationReadObject, 4, {NULL}},
        {"hasArrivalDate", SGLocationReadBool, 4, {NULL}},
        {"hasDepartureDate", SGLocationReadBool, 4, {NULL}},
        {"timestamp", SGLocationReadObject, 3, {NULL}},
        {"description", SGLocationReadObject, 7, {NULL}},
        {"debugDescription", SGLocationReadDebugDescription, 3, {NULL}},
        {"shortDescription", SGLocationReadObject, 3, {NULL}},
        {"encodeWithCoder:", SGLocationReadEncoder, 7 | SGLocationReadFloorMethods | SGLocationReadSourceInformationMethods, {NULL}},
        {"distanceFromLocation:", SGLocationReadDistance, 1, {NULL}},
        {"getDistanceFrom:", SGLocationReadDistance, 1, {NULL}},
        {"snapToResolution:", SGLocationReadDerivedLocation, 1, {NULL}},
        {"propagateLocationToTime:", SGLocationReadDerivedLocation, 1, {NULL}},
        {"clientLocation", SGLocationReadClientRecord, 1, {NULL}},
        {"rawCoordinate", SGLocationReadCoordinate, 1, {NULL}, YES},
        {"rawHorizontalAccuracy", SGLocationReadDouble, 1, {NULL}, YES},
        {"rawCourse", SGLocationReadDouble, 1, {NULL}, YES},
        {"rawCourseAccuracy", SGLocationReadDouble, 1, {NULL}, YES},
        {"altitudeWgs84", SGLocationReadDouble, 1, {NULL}, YES},
        {"isAltitudeWgs84Available", SGLocationReadBool, 1, {NULL}, YES},
        {"jsonObject", SGLocationReadObject, 1, {NULL}, YES},
        {"iso6709Notation", SGLocationReadObject, 1, {NULL}, YES},
    };
    NSString *modules[] = {@"locationRead", @"headingRead", @"locationVisitRead", @"locationFloorRead", @"locationSourceRead"};
    IMP copyHooks[] = {(IMP)SGLocationReadLocationCopy, (IMP)SGLocationReadHeadingCopy, (IMP)SGLocationReadVisitCopy,
        (IMP)SGLocationReadFloorCopy, (IMP)SGLocationReadSourceInformationCopy};
    BOOL floorGetter = NO, sourceGetter = NO;
    for (NSUInteger c = 0; c < SGLocationReadClassCount; c++) {
        NSMutableArray<NSString *> *entries = [NSMutableArray array];
        NSUInteger installed = 0;
        BOOL visit = c == SGLocationReadVisitClass;
        BOOL floor = c == SGLocationReadFloorClass, source = c == SGLocationReadSourceInformationClass;
        BOOL metadata = floor || source;
        BOOL factory;
        if (metadata) factory = floor ? floorGetter : sourceGetter && SGLocationMetadataUsesNSObjectIdentity(classes[c]);
        else factory = visit ? visitImage != NULL : (c == SGLocationReadHeadingClass ? headingFactory : locationFactory);
        if (!classes[c] || !factory) {
            [entries addObject:metadata ? @"The original location field or saved object methods could not be verified" :
                @"The runtime constructor for saved readings could not be verified"];
            SGRegisterModule(modules[c], @"unavailable", entries);
            continue;
        }
        id unavailable = floor ? SGLocationCreateNeutralFloor(classes[c]) :
            (source ? SGLocationCreateNeutralSourceInformation(classes[c]) : SGLocationCreateUnavailableReadSample(c));
        if (object_getClass(unavailable) != classes[c]) {
            [entries addObject:@"A complete native unavailable reading could not be created"];
            SGRegisterModule(modules[c], @"unavailable", entries);
            continue;
        }
        SGLocationUnavailableSamples[c] = unavailable;
        const char *copyArguments[] = {@encode(NSZone *)};
        Method copy = class_getInstanceMethod(classes[c], @selector(copyWithZone:));
        BOOL copied = SGLocationReadMethodMatches(copy, @encode(id), 1, copyArguments) &&
            (!visit || SGLocationVisitMethodImageMatches(copy, visitImage)) &&
            (!metadata || SGLocationOwnSystemMethod(classes[c], copy)) &&
            SGInstallInstanceHook(classes[c], @selector(copyWithZone:), copyHooks[c], &SGLocationReadCopyOriginals[c]);
        [entries addObject:copied ? @"copyWithZone: (source tracking)" : @"copyWithZone: not installed (ABI or hook unavailable)"];
        if (copied) installed++;
        if ((visit || metadata) && !copied) {
            SGRegisterModule(modules[c], @"unavailable", entries);
            continue;
        }
        for (NSUInteger i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
            SGLocationReadEntry *entry = &methods[i];
            if (!(entry->classes & (1u << c))) continue;
            SEL selector = sel_registerName(entry->name);
            Method method = class_getInstanceMethod(classes[c], selector);
            if (!method) continue;
            const char *result = SGLocationReadResultTypes[entry->kind];
            BOOL derivation = entry->kind == SGLocationReadDerivedLocation;
            BOOL clientRecord = entry->kind == SGLocationReadClientRecord;
            size_t recordSize = clientRecord ? SGLocationClientRecordSize(classes[c], method) : 0;
            NSUInteger count = derivation || entry->kind == SGLocationReadEncoder || entry->kind == SGLocationReadDistance ? 1 : 0;
            const char *arguments[] = {derivation ? @encode(double) : @encode(id)};
            BOOL ready = clientRecord ? recordSize != 0 :
                SGLocationReadMethodMatches(method, result, count, arguments);
            if (ready && visit) ready = SGLocationVisitMethodImageMatches(method, visitImage);
            if (ready && (metadata || derivation || entry->ownLocationMethod ||
                          entry->kind == SGLocationReadLocationMetadata))
                ready = SGLocationOwnSystemMethod(classes[c], method);
            if (ready && derivation)
                ready = SGLocationDerivationMatches(classes[c], method, selector, unavailable);
            IMP replacement = ready ? SGLocationReadReplacement(entry, c, selector, recordSize) : NULL;
            ready = replacement && SGInstallInstanceHook(classes[c], selector, replacement, &entry->originals[c]);
            if (!ready && replacement) imp_removeBlock(replacement);
            [entries addObject:[NSString stringWithFormat:@"%s%@", entry->name,
                ready ? @"" : @": not installed (image, ABI or hook unavailable)"]];
            if (ready) {
                installed++;
                if (entry->kind == SGLocationReadLocationMetadata) {
                    if (selector == @selector(floor)) floorGetter = YES;
                    else sourceGetter = YES;
                }
            }
        }
        if (metadata) {
            BOOL complete = installed == (floor ? 3u : 4u);
            if (complete) SGLocationReadClasses[c] = classes[c];
            [entries addObject:complete ? (floor ? @"Saved native floors and their copies read and encode as ground level while protected" :
                @"Saved native location source flags and their copies read and encode as false while protected") :
                @"Source tracking requires the complete set of saved reading and coding hooks"];
            SGRegisterModule(modules[c], complete ? @"partial" : @"unavailable", entries);
            continue;
        }
        if (installed) SGLocationReadClasses[c] = classes[c];
        [entries addObject:@"Only exact native objects at intercepted delivery boundaries and their tracked copies are protected; App-created objects are unchanged"];
        [entries addObject:visit ? @"The first fixed read saves one arrival with no departure, which subsequent fixed reads and copies share" :
            @"Fixed reads use a native surrogate and a stable synthetic time; source backing is not rewritten"];
        [entries addObject:@"Unavailable reads use a separate native record with invalid measurements and neutral dates"];
        [entries addObject:@"Encoding selects its receiver at entry; native encoding already in progress and previously exported values cannot be withdrawn"];
        [entries addObject:@"Decoded objects, overriding subclasses, equality, hashing and other reading paths are not replaced"];
        SGRegisterModule(modules[c], installed ? @"partial" : @"unavailable", entries);
    }
}
