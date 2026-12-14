#import "SGRuntime.h"
#import "SGFusionAccess.h"
#import "SGFusionSample.h"
#import "SGMotionSample.h"
#import <objc/runtime.h>
#include <string.h>

@interface SGFusionReadClock : NSObject
@property(nonatomic) BOOL hasTimestamp;
@property(nonatomic) NSTimeInterval timestamp;
@end
@implementation SGFusionReadClock
@end

// A native motion and its native attitude share one virtual sample. Copies
// share only the source clock: their mutable attitudes remain independent.
@interface SGFusionReadState : NSObject
@property(nonatomic, strong) SGFusionReadClock *clock;
@property(nonatomic) CMAttitudeReferenceFrame frame;
@property(nonatomic, copy) NSDictionary *rule;
@property(nonatomic, strong) CMDeviceMotion *sample;
@end
@implementation SGFusionReadState
@end

static char SGFusionReadStateKey;
static Class SGFusionReadClasses[2];
static IMP SGFusionReadCopyOriginals[2];
static IMP SGFusionReadOriginalAttitude;
static _Thread_local unsigned SGFusionReadInternalDepth;

static SGFusionReadState *SGFusionReadSource(id object, NSUInteger kind) {
    if (SGFusionReadInternalDepth || !SGFusionReadClasses[kind] ||
        object_getClass(object) != SGFusionReadClasses[kind]) return nil;
    return objc_getAssociatedObject(object, &SGFusionReadStateKey);
}

static id SGFusionNativeAttitude(id motion) {
    return ((id (*)(id, SEL))SGFusionReadOriginalAttitude)(motion, @selector(attitude));
}

static void SGFusionAttachMotion(id motion, SGFusionReadState *state) {
    objc_setAssociatedObject(motion, &SGFusionReadStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    id attitude = SGFusionNativeAttitude(motion);
    if (object_getClass(attitude) == SGFusionReadClasses[1])
        objc_setAssociatedObject(attitude, &SGFusionReadStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void SGFusionMarkNativeObject(id object, CMAttitudeReferenceFrame frame) {
    if (!SGFusionReadClasses[0] || object_getClass(object) != SGFusionReadClasses[0]) return;
    @synchronized (object) {
        if (objc_getAssociatedObject(object, &SGFusionReadStateKey)) return;
        SGFusionReadState *state = [SGFusionReadState new];
        state.clock = [SGFusionReadClock new]; state.frame = frame;
        SGFusionAttachMotion(object, state);
    }
}

static id SGFusionReadReceiver(id object, SGFusionReadState *state, NSDictionary *rule, NSUInteger kind) {
    if (!state || SGModeForRule(rule) == SGModeNative) return object;
    @synchronized (state) {
        @synchronized (state.clock) {
            if (!state.clock.hasTimestamp) {
                state.clock.timestamp = NSProcessInfo.processInfo.systemUptime;
                state.clock.hasTimestamp = YES;
            }
        }
        // A changed fixed setting starts again at the configured attitude,
        // including for an attitude that was retained separately or modified.
        if (!state.sample || ![state.rule isEqual:rule]) {
            state.sample = SGCreateFusionSample(rule, state.frame, state.clock.timestamp);
            state.rule = rule;
        }
        return kind ? SGFusionNativeAttitude(state.sample) : state.sample;
    }
}

typedef id (*SGFusionReadCopier)(id, SEL, NSZone *) __attribute__((ns_returns_retained));

static SGFusionReadState *SGFusionCopyState(SGFusionReadState *state) {
    SGFusionReadState *copy = [SGFusionReadState new];
    @synchronized (state) {
        copy.clock = state.clock; copy.frame = state.frame; copy.rule = state.rule;
        // These are unmarked factory objects, but suppress nested public copy
        // hooks as well when the native motion copies its attitude.
        SGFusionReadInternalDepth++;
        @try { copy.sample = [state.sample copy]; }
        @finally { SGFusionReadInternalDepth--; }
    }
    return copy;
}

static id SGFusionReadCopy(id object, SEL selector, NSZone *zone, NSUInteger kind) __attribute__((ns_returns_retained));
static id SGFusionReadCopy(id object, SEL selector, NSZone *zone, NSUInteger kind) {
    SGFusionReadState *state = SGFusionReadSource(object, kind);
    id result;
    SGFusionReadInternalDepth++;
    @try { result = ((SGFusionReadCopier)SGFusionReadCopyOriginals[kind])(object, selector, zone); }
    @finally { SGFusionReadInternalDepth--; }
    if (state && object_getClass(result) == SGFusionReadClasses[kind]) {
        SGFusionReadState *copy = SGFusionCopyState(state);
        if (kind) objc_setAssociatedObject(result, &SGFusionReadStateKey, copy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        else SGFusionAttachMotion(result, copy);
    }
    return result;
}

static id SGFusionMotionCopy(id object, SEL selector, NSZone *zone) __attribute__((ns_returns_retained));
static id SGFusionMotionCopy(id object, SEL selector, NSZone *zone) { return SGFusionReadCopy(object, selector, zone, 0); }
static id SGFusionAttitudeCopy(id object, SEL selector, NSZone *zone) __attribute__((ns_returns_retained));
static id SGFusionAttitudeCopy(id object, SEL selector, NSZone *zone) { return SGFusionReadCopy(object, selector, zone, 1); }

typedef NS_ENUM(NSUInteger, SGFusionReadKind) {
    SGFusionReadDouble, SGFusionReadAxes, SGFusionReadField, SGFusionReadQuaternion, SGFusionReadMatrix,
    SGFusionReadInteger, SGFusionReadInt, SGFusionReadBool, SGFusionReadAttitude,
    SGFusionReadDescription, SGFusionReadDebugDescription, SGFusionReadEncoder,
    SGFusionReadEqual, SGFusionReadRelative,
};
typedef struct {
    const char *name;
    SGFusionReadKind kind;
    unsigned classes;
    IMP originals[2];
} SGFusionReadEntry;

static BOOL SGFusionReadMethodMatches(Method method, const char *result, const char *argument) {
    if (!method) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (signature.numberOfArguments != (argument ? 3 : 2) || strcmp(signature.methodReturnType, result) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    return !argument || !strcmp([signature getArgumentTypeAtIndex:2], argument);
}

#define SG_FUSION_VALUE_REPLACEMENT(type) \
    imp_implementationWithBlock(^type(id object) { \
        SGFusionReadState *state = SGFusionReadSource(object, kind); \
        if (!state) return ((type (*)(id, SEL))*original)(object, selector); \
        id receiver = SGFusionReadReceiver(object, state, SGRule(@"motion"), kind); \
        type value = ((type (*)(id, SEL))*original)(receiver, selector); \
        if (receiver == object) { \
            receiver = SGFusionReadReceiver(object, state, SGRule(@"motion"), kind); \
            if (receiver != object) value = ((type (*)(id, SEL))*original)(receiver, selector); \
        } \
        return value; \
    })

static IMP SGFusionReadReplacement(SGFusionReadEntry *entry, NSUInteger kind, SEL selector) {
    IMP *original = &entry->originals[kind];
    switch (entry->kind) {
        case SGFusionReadDouble: return SG_FUSION_VALUE_REPLACEMENT(double);
        case SGFusionReadAxes: return SG_FUSION_VALUE_REPLACEMENT(CMAcceleration);
        case SGFusionReadField: return SG_FUSION_VALUE_REPLACEMENT(CMCalibratedMagneticField);
        case SGFusionReadQuaternion: return SG_FUSION_VALUE_REPLACEMENT(CMQuaternion);
        case SGFusionReadMatrix: return SG_FUSION_VALUE_REPLACEMENT(CMRotationMatrix);
        case SGFusionReadInteger: return SG_FUSION_VALUE_REPLACEMENT(NSInteger);
        case SGFusionReadInt: return SG_FUSION_VALUE_REPLACEMENT(int);
        case SGFusionReadBool: return SG_FUSION_VALUE_REPLACEMENT(BOOL);
        default: break;
    }
    if (entry->kind == SGFusionReadAttitude) return imp_implementationWithBlock(^id(id object) {
        // Preserve the native child identity. Its read hooks use the same
        // virtual state as the parent, even if retained before protection.
        return ((id (*)(id, SEL))*original)(object, selector);
    });
    if (entry->kind == SGFusionReadEncoder) return imp_implementationWithBlock(^(id object, NSCoder *coder) {
        SGFusionReadState *state = SGFusionReadSource(object, kind);
        id receiver = SGFusionReadReceiver(object, state, SGRule(@"motion"), kind);
        ((void (*)(id, SEL, id))*original)(receiver, selector, coder);
    });
    if (entry->kind == SGFusionReadEqual) return imp_implementationWithBlock(^BOOL(id object, id other) {
        // Synthetic subclasses compare their own values. The native method
        // must not attempt to unpack a synthetic operand as a sample backing.
        if (SGMotionHasSyntheticFusionBacking(other)) return object == other;
        SGFusionReadState *first = SGFusionReadSource(object, kind), *second = SGFusionReadSource(other, kind);
        if (!first && !second) return ((BOOL (*)(id, SEL, id))*original)(object, selector, other);
        NSDictionary *rule = SGRule(@"motion");
        id receiver = SGFusionReadReceiver(object, first, rule, kind), argument = SGFusionReadReceiver(other, second, rule, kind);
        BOOL value = ((BOOL (*)(id, SEL, id))*original)(receiver, selector, argument);
        if ((first && receiver == object) || (second && argument == other)) {
            rule = SGRule(@"motion");
            if (SGModeForRule(rule) != SGModeNative) {
                receiver = SGFusionReadReceiver(object, first, rule, kind); argument = SGFusionReadReceiver(other, second, rule, kind);
                value = ((BOOL (*)(id, SEL, id))*original)(receiver, selector, argument);
            }
        }
        return value;
    });
    if (entry->kind == SGFusionReadRelative) return imp_implementationWithBlock(^(id object, id other) {
        SGFusionReadState *first = SGFusionReadSource(object, 1), *second = SGFusionReadSource(other, 1);
        NSDictionary *rule = SGRule(@"motion");
        id receiver = SGFusionReadReceiver(object, first, rule, 1), argument = SGFusionReadReceiver(other, second, rule, 1);
        // Native multiplication accesses both backings directly. A synthetic
        // subclass owns its quaternion instead; give that operand real backing.
        // Our own previously delivered fixed attitudes need this in native
        // mode too, when an app mixes an old fixed operand with a native one.
        BOOL protected = (first || second) && SGModeForRule(rule) != SGModeNative;
        BOOL synthetic = SGMotionHasSyntheticFusionBacking(argument);
        if ((synthetic || protected) && object_getClass(argument) != SGFusionReadClasses[1] && [argument isKindOfClass:SGFusionReadClasses[1]] &&
            SGFusionReadMethodMatches(class_getInstanceMethod(object_getClass(argument), @selector(quaternion)), @encode(CMQuaternion), NULL))
            argument = SGCreateNativeAttitude([(CMAttitude *)argument quaternion]);
        if (first) {
            @synchronized (first) { ((void (*)(id, SEL, id))*original)(receiver, selector, argument); }
        } else ((void (*)(id, SEL, id))*original)(receiver, selector, argument);
    });
    BOOL debug = entry->kind == SGFusionReadDebugDescription;
    return imp_implementationWithBlock(^id(id object) {
        SGFusionReadState *state = SGFusionReadSource(object, kind);
        if (!state) return ((id (*)(id, SEL))*original)(object, selector);
        id receiver = SGFusionReadReceiver(object, state, SGRule(@"motion"), kind);
        id value = debug && receiver != object ? [receiver description] : ((id (*)(id, SEL))*original)(receiver, selector);
        if (receiver == object) {
            receiver = SGFusionReadReceiver(object, state, SGRule(@"motion"), kind);
            if (receiver != object) value = debug ? [receiver description] : ((id (*)(id, SEL))*original)(receiver, selector);
        }
        return value;
    });
}
#undef SG_FUSION_VALUE_REPLACEMENT

void SGInstallFusionReadHooks(void) {
    NSMutableArray<NSString *> *entries = [NSMutableArray array];
    if (!SGPrepareFusionSampleFactory()) {
        SGRegisterModule(@"fusionRead", @"unavailable", @[@"Retained native fusion and attitude reads are not connected: inspected native factory unavailable"]);
        return;
    }
    Class classes[] = {objc_getClass("CMDeviceMotion"), objc_getClass("CMAttitude")};
    SGFusionReadOriginalAttitude = class_getMethodImplementation(classes[0], @selector(attitude));
    static SGFusionReadEntry methods[] = {
        {"attitude", SGFusionReadAttitude, 1, {NULL}},
        {"gravity", SGFusionReadAxes, 1, {NULL}},
        {"userAcceleration", SGFusionReadAxes, 1, {NULL}},
        {"rotationRate", SGFusionReadAxes, 1, {NULL}},
        {"magneticField", SGFusionReadField, 1, {NULL}},
        {"heading", SGFusionReadDouble, 1, {NULL}},
        {"headingAccuracy", SGFusionReadDouble, 1, {NULL}},
        {"sensorLocation", SGFusionReadInteger, 1, {NULL}},
        {"magneticFieldCalibrationLevel", SGFusionReadInt, 1, {NULL}},
        {"doingYawCorrection", SGFusionReadBool, 1, {NULL}},
        {"doingBiasEstimation", SGFusionReadBool, 1, {NULL}},
        {"fusedWithVision", SGFusionReadBool, 1, {NULL}},
        {"usingVisionCorrections", SGFusionReadBool, 1, {NULL}},
        {"timestamp", SGFusionReadDouble, 1, {NULL}},
        {"roll", SGFusionReadDouble, 2, {NULL}},
        {"pitch", SGFusionReadDouble, 2, {NULL}},
        {"yaw", SGFusionReadDouble, 2, {NULL}},
        {"quaternion", SGFusionReadQuaternion, 2, {NULL}},
        {"rotationMatrix", SGFusionReadMatrix, 2, {NULL}},
        {"description", SGFusionReadDescription, 3, {NULL}},
        {"debugDescription", SGFusionReadDebugDescription, 3, {NULL}},
        {"encodeWithCoder:", SGFusionReadEncoder, 3, {NULL}},
        {"isEqual:", SGFusionReadEqual, 3, {NULL}},
        {"multiplyByInverseOfAttitude:", SGFusionReadRelative, 2, {NULL}},
    };
    NSUInteger installed = 0;
    for (NSUInteger kind = 0; kind < 2; kind++) {
        BOOL copied = SGFusionReadMethodMatches(class_getInstanceMethod(classes[kind], @selector(copyWithZone:)), @encode(id), @encode(NSZone *)) &&
            SGInstallInstanceHook(classes[kind], @selector(copyWithZone:), kind ? (IMP)SGFusionAttitudeCopy : (IMP)SGFusionMotionCopy, &SGFusionReadCopyOriginals[kind]);
        [entries addObject:[NSString stringWithFormat:@"%s copyWithZone:%@", class_getName(classes[kind]), copied ? @" (independent virtual state)" : @": not installed (ABI or hook unavailable)"]];
        if (copied) installed++;
        for (NSUInteger i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
            SGFusionReadEntry *entry = &methods[i];
            if (!(entry->classes & (1u << kind))) continue;
            const char *result = @encode(id), *argument = NULL;
            switch (entry->kind) {
                case SGFusionReadDouble: result = @encode(double); break;
                case SGFusionReadAxes: result = @encode(CMAcceleration); break;
                case SGFusionReadField: result = @encode(CMCalibratedMagneticField); break;
                case SGFusionReadQuaternion: result = @encode(CMQuaternion); break;
                case SGFusionReadMatrix: result = @encode(CMRotationMatrix); break;
                case SGFusionReadInteger: result = @encode(NSInteger); break;
                case SGFusionReadInt: result = @encode(int); break;
                case SGFusionReadBool: result = @encode(BOOL); break;
                case SGFusionReadEqual: result = @encode(BOOL); argument = @encode(id); break;
                case SGFusionReadEncoder: case SGFusionReadRelative: result = @encode(void); argument = @encode(id); break;
                default: break;
            }
            SEL selector = sel_registerName(entry->name);
            Method method = class_getInstanceMethod(classes[kind], selector);
            if (!method) continue;
            BOOL ready = SGFusionReadMethodMatches(method, result, argument);
            IMP replacement = ready ? SGFusionReadReplacement(entry, kind, selector) : NULL;
            ready = replacement && SGInstallInstanceHook(classes[kind], selector, replacement, &entry->originals[kind]);
            if (!ready && replacement) imp_removeBlock(replacement);
            [entries addObject:[NSString stringWithFormat:@"%s %s%@", class_getName(classes[kind]), entry->name, ready ? @"" : @": not installed (ABI or hook unavailable)"]];
            if (ready) installed++;
        }
    }
    SGFusionReadClasses[0] = classes[0]; SGFusionReadClasses[1] = classes[1];
    [entries addObject:@"Only exact native CMMotionManager fusion samples at intercepted delivery boundaries, their native attitudes and tracked copies; the actual native reference frame must be readable"];
    [entries addObject:@"Parent and attitude share virtual state; each copy is independent, with a shared stable source timestamp. Changed fixed settings reset relative calculations"];
    [entries addObject:@"Native storage is unchanged. Native mode uses native state; calculations under protection stay in virtual state"];
    [entries addObject:@"Other sources, directly synthetic samples, decoded objects, overriding subclasses and previously extracted values, text or archives remain outside this protection"];
    [entries addObject:@"Encoding selects its receiver on entry; already-started native encoding and mutations cannot be withdrawn"];
    SGRegisterModule(@"fusionRead", installed ? @"partial" : @"unavailable", entries);
}
