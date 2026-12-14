#import "SGRuntime.h"
#import "SGMotionAccess.h"
#import "SGAxisSample.h"
#import <CoreMotion/CoreMotion.h>
#import <objc/runtime.h>
#include <string.h>

@interface SGMotionReadState : NSObject
@property(nonatomic) NSUInteger kind;
@property(nonatomic) BOOL hasTimestamp;
@property(nonatomic) NSTimeInterval timestamp;
@property(nonatomic, copy) NSDictionary *rule;
@property(nonatomic, strong) id sample;
@end

@implementation SGMotionReadState
@end

static char SGMotionReadStateKey;
static Class SGMotionReadClasses[3];
static IMP SGMotionReadCopyOriginals[3];
static _Thread_local __unsafe_unretained id SGMotionCopyTimestampSource;

static SGMotionReadState *SGMotionReadSource(id object, NSUInteger kind) {
    if (!SGMotionReadClasses[kind] || object_getClass(object) != SGMotionReadClasses[kind]) return nil;
    return objc_getAssociatedObject(object, &SGMotionReadStateKey);
}

void SGMotionMarkNativeObject(id object) {
    Class cls = object_getClass(object);
    if (!cls) return;
    for (NSUInteger kind = 0; kind < 3; kind++) {
        if (cls != SGMotionReadClasses[kind]) continue;
        @synchronized (object) {
            if (objc_getAssociatedObject(object, &SGMotionReadStateKey)) return;
            SGMotionReadState *state = [SGMotionReadState new];
            state.kind = kind;
            objc_setAssociatedObject(object, &SGMotionReadStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return;
    }
}

static id SGMotionReadReceiver(id object, SGMotionReadState *state, NSDictionary *rule) {
    if (!state || SGModeForRule(rule) == SGModeNative) return object;
    @synchronized (state) {
        if (!state.hasTimestamp) {
            state.timestamp = NSProcessInfo.processInfo.systemUptime;
            state.hasTimestamp = YES;
        }
        if (!state.sample || ![state.rule isEqual:rule]) {
            state.sample = SGCreateAxisSample(state.kind, rule, state.timestamp);
            state.rule = rule;
        }
        return state.sample;
    }
}

typedef id (*SGMotionReadCopier)(id, SEL, NSZone *) __attribute__((ns_returns_retained));

static id SGMotionReadCopy(id object, SEL selector, NSZone *zone, NSUInteger kind) __attribute__((ns_returns_retained));
static id SGMotionReadCopy(id object, SEL selector, NSZone *zone, NSUInteger kind) {
    SGMotionReadState *state = SGMotionReadSource(object, kind);
    SGMotionReadCopier original = (SGMotionReadCopier)SGMotionReadCopyOriginals[kind];
    if (!state) return original(object, selector, zone);
    // CMLogItem's native copy uses a timestamp message on its source to
    // initialize the new backing before the copy receives the source state.
    id previousSource = SGMotionCopyTimestampSource;
    SGMotionCopyTimestampSource = object;
    id result;
    @try { result = original(object, selector, zone); }
    @finally { SGMotionCopyTimestampSource = previousSource; }
    if (object_getClass(result) == SGMotionReadClasses[kind])
        objc_setAssociatedObject(result, &SGMotionReadStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return result;
}

#define SG_MOTION_READ_COPY(name, kind) \
    static id name(id object, SEL selector, NSZone *zone) __attribute__((ns_returns_retained)); \
    static id name(id object, SEL selector, NSZone *zone) { return SGMotionReadCopy(object, selector, zone, kind); }
SG_MOTION_READ_COPY(SGMotionReadAccelerationCopy, 0)
SG_MOTION_READ_COPY(SGMotionReadGyroCopy, 1)
SG_MOTION_READ_COPY(SGMotionReadMagneticCopy, 2)
#undef SG_MOTION_READ_COPY

typedef NS_ENUM(NSUInteger, SGMotionReadKind) {
    SGMotionReadVector,
    SGMotionReadTimestamp,
    SGMotionReadDescription,
    SGMotionReadDebugDescription,
    SGMotionReadEncoder,
};

typedef struct {
    const char *name;
    SGMotionReadKind kind;
    IMP originals[3];
} SGMotionReadEntry;

static BOOL SGMotionReadMethodMatches(Method method, const char *result, const char *argument) {
    if (!method) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (signature.numberOfArguments != (argument ? 3 : 2) || strcmp(signature.methodReturnType, result) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    return !argument || !strcmp([signature getArgumentTypeAtIndex:2], argument);
}

// The public vector types are three doubles. Use their SDK types for the
// replacement's calling convention, independently of the float constructor.
#define SG_MOTION_VECTOR_REPLACEMENT(type) \
    imp_implementationWithBlock(^type(id object) { \
        SGMotionReadState *state = SGMotionReadSource(object, kind); \
        if (!state) return ((type (*)(id, SEL))*original)(object, selector); \
        id receiver = SGMotionReadReceiver(object, state, SGRule(@"motion")); \
        type value = ((type (*)(id, SEL))*original)(receiver, selector); \
        if (receiver == object) { \
            receiver = SGMotionReadReceiver(object, state, SGRule(@"motion")); \
            if (receiver != object) value = ((type (*)(id, SEL))*original)(receiver, selector); \
        } \
        return value; \
    })

static IMP SGMotionReadReplacement(SGMotionReadEntry *entry, NSUInteger kind, SEL selector) {
    IMP *original = &entry->originals[kind];
    if (entry->kind == SGMotionReadVector) {
        if (kind == 0) return SG_MOTION_VECTOR_REPLACEMENT(CMAcceleration);
        if (kind == 1) return SG_MOTION_VECTOR_REPLACEMENT(CMRotationRate);
        return SG_MOTION_VECTOR_REPLACEMENT(CMMagneticField);
    }
    if (entry->kind == SGMotionReadTimestamp) return imp_implementationWithBlock(^NSTimeInterval(id object) {
        if (object == SGMotionCopyTimestampSource) return ((NSTimeInterval (*)(id, SEL))*original)(object, selector);
        SGMotionReadState *state = SGMotionReadSource(object, kind);
        if (!state) return ((NSTimeInterval (*)(id, SEL))*original)(object, selector);
        id receiver = SGMotionReadReceiver(object, state, SGRule(@"motion"));
        NSTimeInterval value = ((NSTimeInterval (*)(id, SEL))*original)(receiver, selector);
        if (receiver == object) {
            receiver = SGMotionReadReceiver(object, state, SGRule(@"motion"));
            if (receiver != object) value = ((NSTimeInterval (*)(id, SEL))*original)(receiver, selector);
        }
        return value;
    });
    if (entry->kind == SGMotionReadEncoder) return imp_implementationWithBlock(^(id object, NSCoder *coder) {
        SGMotionReadState *state = SGMotionReadSource(object, kind);
        id receiver = state ? SGMotionReadReceiver(object, state, SGRule(@"motion")) : object;
        // Once the original encoder starts writing, its caller-owned output
        // cannot be withdrawn if the settings change during that operation.
        ((void (*)(id, SEL, id))*original)(receiver, selector, coder);
    });
    BOOL debug = entry->kind == SGMotionReadDebugDescription;
    return imp_implementationWithBlock(^id(id object) {
        SGMotionReadState *state = SGMotionReadSource(object, kind);
        if (!state) return ((id (*)(id, SEL))*original)(object, selector);
        id receiver = SGMotionReadReceiver(object, state, SGRule(@"motion"));
        id value = debug && receiver != object ? [receiver description] : ((id (*)(id, SEL))*original)(receiver, selector);
        if (receiver == object) {
            receiver = SGMotionReadReceiver(object, state, SGRule(@"motion"));
            if (receiver != object) value = debug ? [receiver description] : ((id (*)(id, SEL))*original)(receiver, selector);
        }
        return value;
    });
}
#undef SG_MOTION_VECTOR_REPLACEMENT

void SGInstallMotionReadHooks(void) {
    // Factories inspect original method identities, including inherited ones.
    // Prepare all three before installing any read hooks.
    BOOL factories[3];
    for (NSUInteger kind = 0; kind < 3; kind++) factories[kind] = SGPrepareAxisSampleFactory(kind);
    const char *classes[] = {"CMAccelerometerData", "CMGyroData", "CMMagnetometerData"};
    const char *vectors[] = {"acceleration", "rotationRate", "magneticField"};
    const char *vectorTypes[] = {@encode(CMAcceleration), @encode(CMRotationRate), @encode(CMMagneticField)};
    IMP copiers[] = {(IMP)SGMotionReadAccelerationCopy, (IMP)SGMotionReadGyroCopy, (IMP)SGMotionReadMagneticCopy};
    static SGMotionReadEntry methods[] = {
        {NULL, SGMotionReadVector, {NULL}},
        {"timestamp", SGMotionReadTimestamp, {NULL}},
        {"description", SGMotionReadDescription, {NULL}},
        {"debugDescription", SGMotionReadDebugDescription, {NULL}},
        {"encodeWithCoder:", SGMotionReadEncoder, {NULL}},
    };
    NSMutableArray<NSString *> *entries = [NSMutableArray array];
    NSUInteger installed = 0;
    for (NSUInteger kind = 0; kind < 3; kind++) {
        Class cls = objc_getClass(classes[kind]);
        if (!factories[kind]) {
            [entries addObject:[NSString stringWithFormat:@"%s retained reads are not connected: inspected native factory unavailable", classes[kind]]];
            continue;
        }
        BOOL copied = SGMotionReadMethodMatches(class_getInstanceMethod(cls, @selector(copyWithZone:)), @encode(id), @encode(NSZone *)) &&
            SGInstallInstanceHook(cls, @selector(copyWithZone:), copiers[kind], &SGMotionReadCopyOriginals[kind]);
        [entries addObject:[NSString stringWithFormat:@"%s copyWithZone:%@", classes[kind],
            copied ? @" (source tracking)" : @" not installed (ABI or hook unavailable)"]];
        if (copied) installed++;
        for (NSUInteger i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
            SGMotionReadEntry *entry = &methods[i];
            const char *name = entry->kind == SGMotionReadVector ? vectors[kind] : entry->name;
            SEL selector = sel_registerName(name);
            const char *result = entry->kind == SGMotionReadVector ? vectorTypes[kind] :
                (entry->kind == SGMotionReadTimestamp ? @encode(NSTimeInterval) :
                 (entry->kind == SGMotionReadEncoder ? @encode(void) : @encode(id)));
            const char *argument = entry->kind == SGMotionReadEncoder ? @encode(id) : NULL;
            BOOL ready = SGMotionReadMethodMatches(class_getInstanceMethod(cls, selector), result, argument);
            IMP replacement = ready ? SGMotionReadReplacement(entry, kind, selector) : NULL;
            ready = replacement && SGInstallInstanceHook(cls, selector, replacement, &entry->originals[kind]);
            if (!ready && replacement) imp_removeBlock(replacement);
            [entries addObject:[NSString stringWithFormat:@"%s %s%@", classes[kind], name,
                ready ? @"" : @": not installed (ABI or hook unavailable)"]];
            if (ready) installed++;
        }
        SGMotionReadClasses[kind] = cls;
    }
    [entries addObject:@"Only exact native samples at intercepted CMMotionManager delivery boundaries and their tracked copies; App-created and directly synthetic samples are unchanged"];
    [entries addObject:@"Original storage is unchanged; fixed rereads use current motion values and a stable synthetic timestamp per source"];
    [entries addObject:@"Fusion samples and their attitudes use the separate fusionRead module; decoded objects, overriding subclasses and earlier extracted values, text or archives remain outside this protection"];
    [entries addObject:@"Encoding selects the receiver on entry; an already-started native encoding cannot be withdrawn"];
    SGRegisterModule(@"motionRead", installed ? @"partial" : @"unavailable", entries);
}
