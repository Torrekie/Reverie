#import "SGRuntime.h"
#import <CoreMotion/CoreMotion.h>
#import <dlfcn.h>
#import "../Shared/SGAbsoluteAltitudeSupport.h"
#import "../Shared/SGFunctionRange.h"
#import <objc/message.h>
#import <objc/runtime.h>
#include <float.h>
#include <math.h>
#include <stdatomic.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static Class SGAbsoluteAltitudeSampleClass;
static char SGAbsoluteAltitudeValuesKey;
static char SGAbsoluteAltitudeTimeKey;
static SGAbsoluteAltitudeConstruction SGAbsoluteAltitudeFixedConstruction;

typedef id (*SGAbsoluteAltitudeInitializer)(id __attribute__((ns_consumed)), SEL,
    double, double, double, NSInteger, NSTimeInterval) __attribute__((ns_returns_retained));

static id SGAbsoluteAltitudeInitializeFixed(id __attribute__((ns_consumed)) object) __attribute__((ns_returns_retained));
static id SGAbsoluteAltitudeInitializeFixed(id __attribute__((ns_consumed)) object) {
    SGAbsoluteAltitudeConstruction construction = SGAbsoluteAltitudeFixedConstruction;
    if (!construction.initializer) return [object init];
    Class sampleClass = object_getClass(object);
    SEL initialize = sel_registerName("initWithAltitude:accuracy:precision:status:timestamp:");
    id sample = ((SGAbsoluteAltitudeInitializer)construction.initializer)(object, initialize, 0, 0, 0, 0, 0);
    if (!sample || sample != object || object_getClass(sample) != sampleClass ||
        object_getClass(object_getIvar(sample, construction.timeField)) != construction.timeClass)
        return nil;
    return sample;
}

// Method implementations are compiled as Objective-C so init/copy retain their
// ARC method-family conventions when installed on the runtime-only subclass.
@interface SGAbsoluteAltitudeMethods : NSObject <NSSecureCoding, NSCopying>
@end
@implementation SGAbsoluteAltitudeMethods
+ (BOOL)supportsSecureCoding { return YES; }
- (double)altitude { return [objc_getAssociatedObject(self, &SGAbsoluteAltitudeValuesKey)[@"absoluteAltitude"] doubleValue]; }
- (double)accuracy { return [objc_getAssociatedObject(self, &SGAbsoluteAltitudeValuesKey)[@"absoluteAccuracy"] doubleValue]; }
- (double)precision { return [objc_getAssociatedObject(self, &SGAbsoluteAltitudeValuesKey)[@"absolutePrecision"] doubleValue]; }
- (NSTimeInterval)timestamp { return [objc_getAssociatedObject(self, &SGAbsoluteAltitudeValuesKey)[@"timestamp"] doubleValue]; }
- (NSNumber *)absoluteAltitude { return objc_getAssociatedObject(self, &SGAbsoluteAltitudeValuesKey)[@"absoluteAltitude"]; }
- (double)absoluteAltitudeAccuracy { return [self accuracy]; }
- (double)absoluteAltitudePrecision { return [self precision]; }
- (id)internalLogItem { return objc_getAssociatedObject(self, &SGAbsoluteAltitudeTimeKey); }
- (id)_internalLogItem { return objc_getAssociatedObject(self, &SGAbsoluteAltitudeTimeKey); }
- (void)setInternalLogItem:(id)value {
    objc_setAssociatedObject(self, &SGAbsoluteAltitudeTimeKey, value, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
- (void)set_internalLogItem:(id)value {
    objc_setAssociatedObject(self, &SGAbsoluteAltitudeTimeKey, value, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
- (id)copyWithZone:(NSZone *)zone { (void)zone; return self; }
- (instancetype)initWithCoder:(NSCoder *)coder {
    // The fixed payload keeps its existing four-key archive format.
    self = SGAbsoluteAltitudeInitializeFixed(self);
    if (self) objc_setAssociatedObject(self, &SGAbsoluteAltitudeValuesKey,
        @{@"absoluteAltitude": @([coder decodeDoubleForKey:@"altitude"]),
          @"absoluteAccuracy": @([coder decodeDoubleForKey:@"accuracy"]),
          @"absolutePrecision": @([coder decodeDoubleForKey:@"precision"]),
          @"timestamp": @([coder decodeDoubleForKey:@"timestamp"])}, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return self;
}
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeDouble:[self altitude] forKey:@"altitude"];
    [coder encodeDouble:[self accuracy] forKey:@"accuracy"];
    [coder encodeDouble:[self precision] forKey:@"precision"];
    [coder encodeDouble:[self timestamp] forKey:@"timestamp"];
}
- (NSString *)description {
    return [NSString stringWithFormat:@"<%@: altitude=%g; accuracy=%g; precision=%g; timestamp=%g>",
        NSStringFromClass(object_getClass(self)), [self altitude], [self accuracy], [self precision], [self timestamp]];
}
- (NSString *)debugDescription { return [self description]; }
@end

static NSDictionary<NSString *, NSString *> *SGPedometerFixedKeys(void);

// These public subclasses own all returned values. No Core Motion ivars are used.
@interface SGFixedPedometerData : CMPedometerData
@property(nonatomic, copy) NSDictionary *sgValues;
@property(nonatomic, copy) NSDate *sgStart;
@property(nonatomic, copy) NSDate *sgEnd;
@end
@implementation SGFixedPedometerData
+ (BOOL)supportsSecureCoding { return YES; }
- (NSDate *)startDate { return _sgStart; }
- (NSDate *)endDate { return _sgEnd; }
- (NSNumber *)numberOfSteps { return _sgValues[@"steps"]; }
- (NSNumber *)distance { return _sgValues[@"distance"]; }
- (NSNumber *)floorsAscended { return _sgValues[@"floorsAscended"]; }
- (NSNumber *)floorsDescended { return _sgValues[@"floorsDescended"]; }
- (NSNumber *)currentPace { return nil; }
- (NSNumber *)currentCadence { return nil; }
- (NSNumber *)averageActivePace { return nil; }
- (id)valueForKey:(NSString *)key {
    if (key && object_getClass(self) == SGFixedPedometerData.class) {
        NSString *fixedKey = SGPedometerFixedKeys()[key];
        if (fixedKey) return fixedKey.length ? [super valueForKey:fixedKey] : nil;
    }
    return [super valueForKey:key];
}
- (NSString *)description {
    return [NSString stringWithFormat:@"<CMPedometerData: %@ to %@, steps=%@, distance=%@, floorsAscended=%@, floorsDescended=%@>",
        _sgStart, _sgEnd, self.numberOfSteps, self.distance, self.floorsAscended, self.floorsDescended];
}
- (NSString *)debugDescription { return self.description; }
- (id)copyWithZone:(NSZone *)zone { (void)zone; return self; }
- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super init];
    if (self) {
        _sgValues = [coder decodeObjectOfClasses:[NSSet setWithObjects:NSDictionary.class, NSString.class, NSNumber.class, nil] forKey:@"values"];
        _sgStart = [coder decodeObjectOfClass:NSDate.class forKey:@"start"];
        _sgEnd = [coder decodeObjectOfClass:NSDate.class forKey:@"end"];
    }
    return self;
}
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:_sgValues forKey:@"values"];
    [coder encodeObject:_sgStart forKey:@"start"]; [coder encodeObject:_sgEnd forKey:@"end"];
}
@end

@interface SGFixedAltitudeData : CMAltitudeData
@property(nonatomic, copy) NSNumber *sgAltitude;
@property(nonatomic, copy) NSNumber *sgPressure;
@property(nonatomic) NSTimeInterval sgTimestamp;
@end
@implementation SGFixedAltitudeData
+ (BOOL)supportsSecureCoding { return YES; }
- (NSNumber *)relativeAltitude { return _sgAltitude; }
- (NSNumber *)pressure { return _sgPressure; }
- (NSTimeInterval)timestamp { return _sgTimestamp; }
- (id)copyWithZone:(NSZone *)zone { (void)zone; return self; }
- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super init];
    if (self) {
        _sgAltitude = [coder decodeObjectOfClass:NSNumber.class forKey:@"altitude"];
        _sgPressure = [coder decodeObjectOfClass:NSNumber.class forKey:@"pressure"];
        _sgTimestamp = [coder decodeDoubleForKey:@"timestamp"];
    }
    return self;
}
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:_sgAltitude forKey:@"altitude"]; [coder encodeObject:_sgPressure forKey:@"pressure"];
    [coder encodeDouble:_sgTimestamp forKey:@"timestamp"];
}
// The native description reads backing storage and prints pressure in Pa.
- (NSString *)description {
    double altitude = self.relativeAltitude.doubleValue;
    double pressure = self.pressure.doubleValue * 1000;
    if (!isfinite(pressure)) return [NSString stringWithFormat:@"Altitude %@ Pressure %@ kPa @ %f",
        self.relativeAltitude, self.pressure, self.timestamp];
    // The native six-decimal format would display these nonzero readings as zero.
    if ((altitude != 0 && fabs(altitude) < 0.0000005) || (pressure > 0 && pressure < 0.0000005))
        return [NSString stringWithFormat:@"Altitude %@ Pressure %@ @ %f",
            self.relativeAltitude, @(pressure), self.timestamp];
    return [NSString stringWithFormat:@"Altitude %f Pressure %f @ %f", altitude, pressure, self.timestamp];
}
- (NSString *)debugDescription { return self.description; }
@end

static SGFixedAltitudeData *SGFixedAltitudeSample(NSNumber *altitude, NSNumber *pressure, NSTimeInterval timestamp) {
    SGFixedAltitudeData *sample = [SGFixedAltitudeData new];
    sample.sgAltitude = altitude;
    sample.sgPressure = pressure;
    sample.sgTimestamp = timestamp;
    return sample;
}

@interface SGFixedActivity : CMMotionActivity
@property(nonatomic, copy) NSDictionary *sgValues;
@property(nonatomic, copy) NSDate *sgStart;
@property(nonatomic) NSTimeInterval sgTimestamp;
@end
@implementation SGFixedActivity
+ (BOOL)supportsSecureCoding { return YES; }
- (NSDate *)startDate { return _sgStart; }
- (NSTimeInterval)timestamp { return _sgTimestamp; }
- (CMMotionActivityConfidence)confidence { return (CMMotionActivityConfidence)[_sgValues[@"confidence"] integerValue]; }
- (BOOL)unknown { return [_sgValues[@"unknown"] boolValue]; }
- (BOOL)stationary { return [_sgValues[@"stationary"] boolValue]; }
- (BOOL)walking { return [_sgValues[@"walking"] boolValue]; }
- (BOOL)running { return [_sgValues[@"running"] boolValue]; }
- (BOOL)automotive { return [_sgValues[@"automotive"] boolValue]; }
- (BOOL)cycling { return [_sgValues[@"cycling"] boolValue]; }
- (id)copyWithZone:(NSZone *)zone { (void)zone; return self; }
- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super init];
    if (self) {
        _sgValues = [coder decodeObjectOfClasses:[NSSet setWithObjects:NSDictionary.class, NSString.class, NSNumber.class, nil] forKey:@"values"];
        _sgStart = [coder decodeObjectOfClass:NSDate.class forKey:@"start"];
        _sgTimestamp = [coder decodeDoubleForKey:@"timestamp"];
    }
    return self;
}
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:_sgValues forKey:@"values"]; [coder encodeObject:_sgStart forKey:@"start"];
    [coder encodeDouble:_sgTimestamp forKey:@"timestamp"];
}
- (NSString *)description {
    return [NSString stringWithFormat:@"%@ @ %f,<startDate,%@,confidence,%ld,unknown,%d,stationary,%d,walking,%d,running,%d,automotive,%d,cycling,%d>",
        NSStringFromClass(self.class), self.timestamp, self.startDate, (long)self.confidence,
        self.unknown, self.stationary, self.walking, self.running, self.automotive, self.cycling];
}
- (NSString *)debugDescription { return self.description; }
@end

// CMStepCounter has scalar callbacks rather than a public sample object.
@interface SGStepCounterValue : NSObject
@property(nonatomic) NSInteger steps;
@property(nonatomic, copy) NSDate *timestamp;
@end
@implementation SGStepCounterValue
@end

typedef NS_ENUM(NSUInteger, SGDerivedKind) { SGSteps, SGAltitude, SGActivity, SGLegacySteps, SGAbsoluteAltitude, SGDerivedCount };
typedef void (^SGDerivedHandler)(id value, NSError *error);

@interface SGDerivedQuery : NSObject
@property(nonatomic, copy) NSDate *start;
@property(nonatomic, copy) NSDate *end;
@property(nonatomic, strong) NSOperationQueue *queue;
@property(nonatomic, copy) NSDictionary *profile;
@property(nonatomic, copy) SGDerivedHandler handler;
@property(nonatomic) BOOL startedNative;
@property(nonatomic) BOOL syntheticScheduled;
@property(nonatomic) BOOL completed;
@end
@implementation SGDerivedQuery
@end

@interface SGDerivedState : NSObject
@property(nonatomic, weak) id manager;
@property(nonatomic) SGDerivedKind kind;
@property(nonatomic) BOOL requested;
@property(nonatomic) BOOL nativeRunning;
@property(nonatomic) BOOL firstAltitude;
@property(nonatomic, weak) NSOperation *pendingDelivery;
@property(nonatomic) BOOL deliveryDeferred;
@property(nonatomic) uint64_t generation;
@property(nonatomic) uint64_t pendingGeneration;
@property(nonatomic) NSInteger stepThreshold;
@property(nonatomic) NSInteger deliveredSteps;
@property(nonatomic) SGMode appliedMode;
@property(nonatomic, copy) NSDictionary *profile;
@property(nonatomic, copy) NSDate *startDate;
@property(nonatomic, strong) NSOperationQueue *queue;
@property(nonatomic, copy) SGDerivedHandler handler;
@property(nonatomic, strong) dispatch_source_t timer;
@property(nonatomic, strong) NSMutableSet<SGDerivedQuery *> *queries;
@end
@implementation SGDerivedState
- (void)dealloc { if (_timer) dispatch_source_cancel(_timer); }
@end

// Event subscriptions are independent of step updates on the same CMPedometer.
@interface SGPedometerEventState : NSObject
@property(nonatomic, weak) id manager;
@property(nonatomic) BOOL requested;
@property(nonatomic) BOOL nativeRunning;
@property(nonatomic) uint64_t generation;
@property(nonatomic) SGMode appliedMode;
@property(nonatomic, copy) CMPedometerEventHandler handler;
@end
@implementation SGPedometerEventState
@end

static char SGDerivedStateKey;
static char SGAbsoluteAltitudeStateKey;
static NSHashTable<SGDerivedState *> *SGDerivedStates;
static dispatch_queue_t SGDerivedScheduler;
static _Thread_local unsigned SGDerivedOriginalDepth;
static _Atomic(IMP) SGDerivedOriginalStart[SGDerivedCount];
static _Atomic(IMP) SGDerivedOriginalStop[SGDerivedCount];
static _Atomic(IMP) SGDerivedOriginalQuery[SGDerivedCount];
static _Atomic(BOOL) SGDerivedStreamReady[SGDerivedCount];
static _Atomic(BOOL) SGDerivedQueryReady[SGDerivedCount];
static _Atomic(IMP) SGStepAvailability[5];
static _Atomic(IMP) SGAltitudeAvailability;
static _Atomic(IMP) SGActivityAvailability;
static _Atomic(IMP) SGLegacyStepAvailability;
static const char *SGStepAvailabilityNames[] = {"isStepCountingAvailable", "isDistanceAvailable", "isFloorCountingAvailable", "isPaceAvailable", "isCadenceAvailable"};
static char SGPedometerEventStateKey;
static NSHashTable<SGPedometerEventState *> *SGPedometerEventStates;
static _Atomic(IMP) SGPedometerEventOriginalStart;
static _Atomic(IMP) SGPedometerEventOriginalStop;
static _Atomic(BOOL) SGPedometerEventHooksReady;
static void SGPedometerMarkNativeObject(id object, NSDate *start, NSDate *end);
static BOOL SGAbsoluteAltitudePrepareNativeDelivery(id object);
static _Atomic(BOOL) SGRelativeAltitudeHooksReady;
static void SGRelativeAltitudeMarkNativeObject(id object);
static void SGActivityMarkNativeObject(id object, NSDate *requestedStart);

static NSString *SGDerivedModule(SGDerivedKind kind) {
    return @[@"pedometer", @"altimeter", @"activity", @"pedometer", @"altimeter"][kind];
}

static NSDictionary *SGDerivedProfile(SGDerivedKind kind, NSDictionary *rule) {
    if (kind == SGLegacySteps) return [rule dictionaryWithValuesForKeys:@[@"steps"]];
    if (kind == SGAbsoluteAltitude) return [rule dictionaryWithValuesForKeys:@[@"absoluteAltitude", @"absoluteAccuracy", @"absolutePrecision"]];
    NSArray *keys = kind == SGSteps ? @[@"steps", @"distance", @"floorsAscended", @"floorsDescended"] :
        (kind == SGAltitude ? @[@"relativeAltitude", @"pressure"] : @[@"unknown", @"stationary", @"walking", @"running", @"automotive", @"cycling", @"confidence"]);
    return [rule dictionaryWithValuesForKeys:keys];
}

static SGDerivedState *SGDerivedGetState(id manager, SGDerivedKind kind) {
    @synchronized (manager) {
        // The same CMAltimeter can own independent relative and absolute streams.
        const void *key = kind == SGAbsoluteAltitude ? &SGAbsoluteAltitudeStateKey : &SGDerivedStateKey;
        SGDerivedState *state = objc_getAssociatedObject(manager, key);
        if (!state) {
            state = [SGDerivedState new]; state.manager = manager; state.kind = kind;
            state.queries = [NSMutableSet set];
            // CMPedometer promises serial delivery without accepting a caller queue.
            if (kind == SGSteps) {
                state.queue = [NSOperationQueue new]; state.queue.maxConcurrentOperationCount = 1;
                state.queue.name = @"dev.torrekie.reverie.pedometer";
            }
            objc_setAssociatedObject(manager, key, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            @synchronized (SGDerivedStates) { [SGDerivedStates addObject:state]; }
        }
        return state;
    }
}

static id SGDerivedSample(SGDerivedKind kind, NSDictionary *profile, NSDate *start, NSDate *end, BOOL firstAltitude) {
    if (kind == SGAbsoluteAltitude) {
        if (!SGAbsoluteAltitudeSampleClass) return nil;
        id sample = SGAbsoluteAltitudeInitializeFixed([SGAbsoluteAltitudeSampleClass alloc]);
        if (!sample) return nil;
        NSMutableDictionary *values = [profile mutableCopy]; values[@"timestamp"] = @(NSProcessInfo.processInfo.systemUptime);
        objc_setAssociatedObject(sample, &SGAbsoluteAltitudeValuesKey, [values copy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return sample;
    }
    if (kind == SGLegacySteps) {
        SGStepCounterValue *sample = [SGStepCounterValue new]; sample.steps = [profile[@"steps"] integerValue];
        sample.timestamp = end; return sample;
    }
    if (kind == SGSteps) {
        SGFixedPedometerData *sample = [SGFixedPedometerData new];
        sample.sgValues = profile; sample.sgStart = start; sample.sgEnd = end; return sample;
    }
    if (kind == SGAltitude)
        return SGFixedAltitudeSample(firstAltitude ? @0 : profile[@"relativeAltitude"], profile[@"pressure"],
            NSProcessInfo.processInfo.systemUptime);
    SGFixedActivity *sample = [SGFixedActivity new]; sample.sgValues = profile; sample.sgStart = start;
    sample.sgTimestamp = NSProcessInfo.processInfo.systemUptime + start.timeIntervalSinceNow; return sample;
}

static void SGDerivedInvoke(SGDerivedHandler handler, id value, NSError *error) {
    unsigned depth = SGDerivedOriginalDepth; SGDerivedOriginalDepth = 0;
    handler(value, error);
    SGDerivedOriginalDepth = depth;
}

static SGPedometerEventState *SGPedometerEventGetState(id manager) {
    @synchronized (manager) {
        SGPedometerEventState *state = objc_getAssociatedObject(manager, &SGPedometerEventStateKey);
        if (!state) {
            state = [SGPedometerEventState new]; state.manager = manager;
            state.appliedMode = SGCurrentMode(@"pedometer");
            objc_setAssociatedObject(manager, &SGPedometerEventStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            @synchronized (SGPedometerEventStates) { [SGPedometerEventStates addObject:state]; }
        }
        return state;
    }
}

static void SGPedometerEventStopNative(SGPedometerEventState *state) {
    if (!state.nativeRunning) return;
    state.nativeRunning = NO; state.generation++;
    id manager = state.manager; if (!manager) return;
    SGDerivedOriginalDepth++;
    void (*original)(id, SEL) = (void (*)(id, SEL))
        atomic_load_explicit(&SGPedometerEventOriginalStop, memory_order_acquire);
    original(manager, @selector(stopPedometerEventUpdates));
    SGDerivedOriginalDepth--;
}

static void SGPedometerEventStartNative(SGPedometerEventState *state) {
    id manager = state.manager; if (!manager) return;
    // Repeated native starts retain the framework's handler replacement semantics.
    if (!state.nativeRunning) state.generation++;
    uint64_t generation = state.generation;
    state.nativeRunning = YES;
    CMPedometerEventHandler handler = state.handler;
    __weak SGPedometerEventState *weakState = state;
    CMPedometerEventHandler guarded = ^(CMPedometerEvent *event, NSError *error) {
        SGPedometerEventState *current = weakState; if (!current) return;
        @synchronized (current) {
            if (!current.manager || !current.requested || !current.nativeRunning || current.generation != generation || SGCurrentMode(@"pedometer") != SGModeNative) return;
        }
        // Keep Core Motion's serial callback queue and call app code without the state lock.
        unsigned depth = SGDerivedOriginalDepth; SGDerivedOriginalDepth = 0;
        handler(event, error);
        SGDerivedOriginalDepth = depth;
    };
    SGDerivedOriginalDepth++;
    void (*original)(id, SEL, CMPedometerEventHandler) = (void (*)(id, SEL, CMPedometerEventHandler))
        atomic_load_explicit(&SGPedometerEventOriginalStart, memory_order_acquire);
    original(manager, @selector(startPedometerEventUpdatesWithHandler:), guarded);
    SGDerivedOriginalDepth--;
}

static void SGPedometerEventStart(id manager, SEL selector, CMPedometerEventHandler handler) {
    if (!SGPedometerEventHooksReady || SGDerivedOriginalDepth) {
        void (*original)(id, SEL, CMPedometerEventHandler) = (void (*)(id, SEL, CMPedometerEventHandler))
            atomic_load_explicit(&SGPedometerEventOriginalStart, memory_order_acquire);
        original(manager, selector, handler);
        return;
    }
    SGPedometerEventState *state = SGPedometerEventGetState(manager);
    @synchronized (state) {
        SGMode mode = SGCurrentMode(@"pedometer");
        state.requested = YES; state.handler = handler;
        if (mode == SGModeSpoof && state.nativeRunning) {
            SGPedometerEventStopNative(state);
            mode = SGCurrentMode(@"pedometer");
        }
        state.appliedMode = mode;
        if (mode != SGModeSpoof) SGPedometerEventStartNative(state);
        // A fixed activity has no pause/resume transitions, including no initial Pause.
    }
}

static void SGPedometerEventStop(id manager, SEL selector) {
    BOOL ready = SGPedometerEventHooksReady;
    void (*original)(id, SEL) = (void (*)(id, SEL))
        atomic_load_explicit(&SGPedometerEventOriginalStop, memory_order_acquire);
    if (!ready || SGDerivedOriginalDepth) {
        original(manager, selector);
        return;
    }
    SGPedometerEventState *state = SGPedometerEventGetState(manager);
    @synchronized (state) {
        state.generation++; state.requested = NO; state.handler = nil;
        BOOL stopNative = state.nativeRunning || SGCurrentMode(@"pedometer") == SGModeNative;
        state.nativeRunning = NO;
        if (stopNative) {
            // A native dealloc may call stop after the state's weak manager has cleared.
            SGDerivedOriginalDepth++;
            original(manager, selector);
            SGDerivedOriginalDepth--;
        }
    }
}

static void SGDerivedCancelTimer(SGDerivedState *state) {
    if (state.timer) { dispatch_source_cancel(state.timer); state.timer = nil; }
}

static void SGDerivedEmit(SGDerivedState *state) {
    uint64_t generation = state.generation;
    NSOperation *pending = state.pendingDelivery;
    // The queue can finish a canceled operation without running its block.
    if (pending && !pending.finished && state.pendingGeneration == generation) return;
    state.deliveryDeferred = NO;
    __weak SGDerivedState *weakState = state;
    NSBlockOperation *delivery = [NSBlockOperation blockOperationWithBlock:^{
        SGDerivedState *current = weakState;
        if (!current) return;
        SGDerivedHandler handler; id sample; NSError *error = nil;
        @synchronized (current) {
            if (!current.manager || !current.requested || current.generation != generation) {
                if (current.pendingGeneration == generation) current.pendingDelivery = nil;
                return;
            }
            NSDictionary *rule = SGRule(SGDerivedModule(current.kind));
            if (SGModeForRule(rule) != SGModeSpoof || ![current.profile isEqual:SGDerivedProfile(current.kind, rule)]) {
                // The observer may still need to deliver this update if the rule changes back first.
                current.pendingDelivery = nil;
                current.deliveryDeferred = YES;
                return;
            }
            if (current.kind == SGLegacySteps) {
                NSInteger total = [current.profile[@"steps"] integerValue];
                if (total <= current.deliveredSteps || total - current.deliveredSteps < current.stepThreshold) {
                    current.pendingDelivery = nil; return;
                }
                current.deliveredSteps = total;
            }
            sample = SGDerivedSample(current.kind, current.profile, current.startDate, NSDate.date, current.firstAltitude);
            if (current.kind == SGAbsoluteAltitude && !sample)
                error = [NSError errorWithDomain:@"dev.torrekie.reverie.altitude" code:1
                    userInfo:@{NSLocalizedDescriptionKey: @"The fixed altitude reading is not available."}];
            current.firstAltitude = NO; handler = current.handler;
        }
        SGDerivedInvoke(handler, sample, error);
        @synchronized (current) { if (current.pendingGeneration == generation) current.pendingDelivery = nil; }
    }];
    state.pendingGeneration = generation;
    state.pendingDelivery = delivery;
    [state.queue addOperation:delivery];
}

static void SGDerivedStartVirtual(SGDerivedState *state) {
    SGDerivedEmit(state);
    // Activity updates are transitions, not a polling stream.
    // Fixed absolute altitude changes only at subscription or profile changes;
    // this is a synthetic delivery policy, not the hardware's event frequency.
    if (state.kind == SGActivity || state.kind == SGLegacySteps || state.kind == SGAbsoluteAltitude) return;
    NSTimeInterval interval = state.kind == SGSteps ? 1 : 3;
    state.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, SGDerivedScheduler);
    dispatch_source_set_timer(state.timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(interval * NSEC_PER_SEC)), (uint64_t)(interval * NSEC_PER_SEC), NSEC_PER_SEC / 10);
    uint64_t generation = state.generation;
    __weak SGDerivedState *weakState = state;
    dispatch_source_set_event_handler(state.timer, ^{
        SGDerivedState *current = weakState;
        if (current) @synchronized (current) { if (current.requested && current.generation == generation) SGDerivedEmit(current); }
    });
    dispatch_resume(state.timer);
}

static SEL SGDerivedStartSelector(SGDerivedKind kind) {
    if (kind == SGLegacySteps) return @selector(startStepCountingUpdatesToQueue:updateOn:withHandler:);
    if (kind == SGAbsoluteAltitude) return sel_registerName("startAbsoluteAltitudeUpdatesToQueue:withHandler:");
    return kind == SGSteps ? @selector(startPedometerUpdatesFromDate:withHandler:) :
        (kind == SGAltitude ? @selector(startRelativeAltitudeUpdatesToQueue:withHandler:) : @selector(startActivityUpdatesToQueue:withHandler:));
}
static SEL SGDerivedStopSelector(SGDerivedKind kind) {
    if (kind == SGLegacySteps) return @selector(stopStepCountingUpdates);
    if (kind == SGAbsoluteAltitude) return sel_registerName("stopAbsoluteAltitudeUpdates");
    return kind == SGSteps ? @selector(stopPedometerUpdates) :
        (kind == SGAltitude ? @selector(stopRelativeAltitudeUpdates) : @selector(stopActivityUpdates));
}

static void SGDerivedStopNative(SGDerivedState *state) {
    if (!state.nativeRunning) return;
    state.nativeRunning = NO;
    id manager = state.manager; if (!manager) return;
    SGDerivedOriginalDepth++;
    void (*original)(id, SEL) = (void (*)(id, SEL))
        atomic_load_explicit(&SGDerivedOriginalStop[state.kind], memory_order_acquire);
    original(manager, SGDerivedStopSelector(state.kind));
    SGDerivedOriginalDepth--;
}

static void SGDerivedStartNative(SGDerivedState *state) {
    id manager = state.manager; if (!manager) return;
    uint64_t generation = state.generation;
    NSString *module = SGDerivedModule(state.kind);
    BOOL capturesRequestedHandler = state.kind == SGAltitude || state.kind == SGAbsoluteAltitude;
    SGDerivedHandler requestedHandler = capturesRequestedHandler ? state.handler : nil;
    __weak SGDerivedState *weakState = state;
    SGDerivedHandler callback = ^(id value, NSError *error) {
        SGDerivedState *current = weakState; if (!current) return;
        SGDerivedHandler handler;
        @synchronized (current) {
            if (!current.requested || current.generation != generation || SGCurrentMode(module) != SGModeNative) return;
            // Core Motion can enqueue an altitude callback before replacing its handler.
            handler = capturesRequestedHandler ? requestedHandler : current.handler;
            if (current.kind == SGSteps) SGPedometerMarkNativeObject(value, current.startDate, nil);
            if (current.kind == SGAbsoluteAltitude && !SGAbsoluteAltitudePrepareNativeDelivery(value)) return;
            if (current.kind == SGAltitude) SGRelativeAltitudeMarkNativeObject(value);
            if (current.kind == SGActivity) SGActivityMarkNativeObject(value, nil);
            // Registering a native sample can overlap publication of a new rule.
            if (SGCurrentMode(module) != SGModeNative) return;
            if (current.kind == SGLegacySteps && !error) current.deliveredSteps = [(SGStepCounterValue *)value steps];
        }
        SGDerivedInvoke(handler, value, error);
    };
    id argument = state.kind == SGSteps ? state.startDate : state.queue;
    id block = callback;
    if (state.kind == SGActivity) block = ^(CMMotionActivity *activity) { callback(activity, nil); };
    state.nativeRunning = YES;
    IMP original = atomic_load_explicit(&SGDerivedOriginalStart[state.kind], memory_order_acquire);
    SGDerivedOriginalDepth++;
    if (state.kind == SGLegacySteps) {
        // Restarting the native service after a policy change creates a new native
        // count period. Its values pass through without a fabricated continuity offset.
        CMStepUpdateHandler stepCallback = ^(NSInteger steps, NSDate *timestamp, NSError *error) {
            SGStepCounterValue *value = [SGStepCounterValue new]; value.steps = steps; value.timestamp = timestamp;
            callback(value, error);
        };
        ((void (*)(id, SEL, id, NSInteger, id))original)(manager, SGDerivedStartSelector(state.kind), state.queue, state.stepThreshold, stepCallback);
    } else {
        ((void (*)(id, SEL, id, id))original)(manager, SGDerivedStartSelector(state.kind), argument, block);
    }
    SGDerivedOriginalDepth--;
}

static void SGDerivedBegin(id manager, SGDerivedKind kind, NSDate *start, NSOperationQueue *queue, SGDerivedHandler handler, NSInteger stepThreshold) {
    SGDerivedState *state = SGDerivedGetState(manager, kind);
    NSString *module = SGDerivedModule(kind);
    @synchronized (state) {
        NSDictionary *rule = SGRule(module);
        SGMode mode = SGModeForRule(rule);
        BOOL continuingNativeAltitude = (kind == SGAltitude || kind == SGAbsoluteAltitude) && state.requested && state.nativeRunning &&
            state.appliedMode == SGModeNative && mode == SGModeNative;
        if (!continuingNativeAltitude) state.generation++;
        SGDerivedCancelTimer(state);
        if (mode == SGModeSpoof && state.nativeRunning) {
            SGDerivedStopNative(state);
            // The native stop can outlast the rule at entry.
            rule = SGRule(module);
            mode = SGModeForRule(rule);
        }
        BOOL continuing = state.requested;
        state.requested = YES; state.handler = handler;
        if (kind != SGSteps) state.queue = queue;
        if (kind != SGLegacySteps || !continuing) state.startDate = start ?: NSDate.date;
        if (kind == SGLegacySteps) {
            state.stepThreshold = stepThreshold;
            if (!continuing) state.deliveredSteps = 0;
        }
        state.firstAltitude = YES;
        state.appliedMode = mode; state.profile = mode == SGModeSpoof ? SGDerivedProfile(kind, rule) : nil;
        if (mode == SGModeSpoof) SGDerivedStartVirtual(state); else SGDerivedStartNative(state);
    }
}

static void SGDerivedStop(id manager, SEL selector) {
    SGDerivedKind kind = selector == sel_registerName("stopAbsoluteAltitudeUpdates") ? SGAbsoluteAltitude :
        (selector == @selector(stopStepCountingUpdates) ? SGLegacySteps : (selector == @selector(stopPedometerUpdates) ? SGSteps :
        (selector == @selector(stopRelativeAltitudeUpdates) ? SGAltitude : SGActivity)));
    BOOL ready = SGDerivedStreamReady[kind];
    void (*original)(id, SEL) = (void (*)(id, SEL))
        atomic_load_explicit(&SGDerivedOriginalStop[kind], memory_order_acquire);
    if (!ready || SGDerivedOriginalDepth) {
        original(manager, selector); return;
    }
    SGDerivedState *state = SGDerivedGetState(manager, kind);
    @synchronized (state) {
        state.generation++; state.requested = NO; SGDerivedCancelTimer(state);
        if (state.nativeRunning) {
            // An automatic stop from dealloc still has a valid receiver after its weak references clear.
            state.nativeRunning = NO;
            SGDerivedOriginalDepth++; original(manager, selector); SGDerivedOriginalDepth--;
        } else if (SGCurrentMode(SGDerivedModule(kind)) == SGModeNative) {
            SGDerivedOriginalDepth++; original(manager, selector); SGDerivedOriginalDepth--;
        }
        state.handler = nil; state.startDate = nil;
        if (kind == SGLegacySteps) { state.deliveredSteps = 0; state.stepThreshold = 0; }
        if (kind != SGSteps) state.queue = nil;
        // Historical queries have no public cancellation API and are independent of live stop.
    }
}

static void SGStepStart(id manager, SEL selector, NSDate *start, CMPedometerHandler handler) {
    if (!SGDerivedStreamReady[SGSteps] || SGDerivedOriginalDepth) {
        void (*original)(id, SEL, id, CMPedometerHandler) = (void (*)(id, SEL, id, CMPedometerHandler))
            atomic_load_explicit(&SGDerivedOriginalStart[SGSteps], memory_order_acquire);
        original(manager, selector, start, handler);
        return;
    }
    SGDerivedBegin(manager, SGSteps, start, nil, ^(id value, NSError *error) { handler(value, error); }, 0);
}
static void SGAltitudeStart(id manager, SEL selector, NSOperationQueue *queue, CMAltitudeHandler handler) {
    if (!SGDerivedStreamReady[SGAltitude] || SGDerivedOriginalDepth) {
        void (*original)(id, SEL, NSOperationQueue *, CMAltitudeHandler) = (void (*)(id, SEL, NSOperationQueue *, CMAltitudeHandler))
            atomic_load_explicit(&SGDerivedOriginalStart[SGAltitude], memory_order_acquire);
        original(manager, selector, queue, handler);
        return;
    }
    SGDerivedBegin(manager, SGAltitude, nil, queue, ^(id value, NSError *error) { handler(value, error); }, 0);
}
static void SGAbsoluteAltitudeStart(id manager, SEL selector, NSOperationQueue *queue, SGDerivedHandler handler) {
    if (!SGDerivedStreamReady[SGAbsoluteAltitude] || SGDerivedOriginalDepth) {
        void (*original)(id, SEL, NSOperationQueue *, SGDerivedHandler) = (void (*)(id, SEL, NSOperationQueue *, SGDerivedHandler))
            atomic_load_explicit(&SGDerivedOriginalStart[SGAbsoluteAltitude], memory_order_acquire);
        original(manager, selector, queue, handler);
        return;
    }
    SGDerivedBegin(manager, SGAbsoluteAltitude, nil, queue, handler, 0);
}
static void SGActivityStart(id manager, SEL selector, NSOperationQueue *queue, CMMotionActivityHandler handler) {
    if (!SGDerivedStreamReady[SGActivity] || SGDerivedOriginalDepth) {
        void (*original)(id, SEL, NSOperationQueue *, CMMotionActivityHandler) =
            (void (*)(id, SEL, NSOperationQueue *, CMMotionActivityHandler))
                atomic_load_explicit(&SGDerivedOriginalStart[SGActivity], memory_order_acquire);
        original(manager, selector, queue, handler);
        return;
    }
    SGDerivedBegin(manager, SGActivity, nil, queue, ^(id value, NSError *error) { (void)error; handler(value); }, 0);
}

static void SGLegacyStepStart(id manager, SEL selector, NSOperationQueue *queue, NSInteger stepThreshold, CMStepUpdateHandler handler) {
    if (!SGDerivedStreamReady[SGLegacySteps] || SGDerivedOriginalDepth) {
        void (*original)(id, SEL, NSOperationQueue *, NSInteger, CMStepUpdateHandler) =
            (void (*)(id, SEL, NSOperationQueue *, NSInteger, CMStepUpdateHandler))
                atomic_load_explicit(&SGDerivedOriginalStart[SGLegacySteps], memory_order_acquire);
        original(manager, selector, queue, stepThreshold, handler);
        return;
    }
    SGDerivedBegin(manager, SGLegacySteps, nil, queue, ^(id object, NSError *error) {
        SGStepCounterValue *value = object; handler(value.steps, value.timestamp, error);
    }, stepThreshold);
}

static void SGDerivedFinishQuery(SGDerivedState *state, SGDerivedQuery *query, BOOL synthetic, id value, NSError *error);

static void SGDerivedEnqueueQuery(SGDerivedState *state, SGDerivedQuery *query) {
    [query.queue addOperationWithBlock:^{ SGDerivedFinishQuery(state, query, YES, nil, nil); }];
}

static void SGDerivedFinishQuery(SGDerivedState *state, SGDerivedQuery *query, BOOL synthetic, id value, NSError *error) {
    if (!synthetic) {
        @synchronized (query) { if (query.completed || query.syntheticScheduled) return; }
        if (state.kind == SGSteps) {
            SGPedometerMarkNativeObject(value, query.start, query.end);
        } else if (state.kind == SGActivity) {
            for (CMMotionActivity *activity in value) SGActivityMarkNativeObject(activity, query.start);
        }
    }
    SGDerivedHandler handler = nil;
    BOOL redirect = NO;
    @synchronized (state) {
        @synchronized (query) {
            // Match the configuration observer's lock order before claiming the reply.
            if (query.completed || (!synthetic && query.syntheticScheduled)) return;
            if (!synthetic) {
                NSDictionary *rule = SGRule(SGDerivedModule(state.kind));
                if (SGModeForRule(rule) == SGModeSpoof) {
                    redirect = YES;
                    query.syntheticScheduled = YES; query.profile = SGDerivedProfile(state.kind, rule);
                }
            }
            if (!redirect) {
                query.completed = YES; handler = query.handler; query.handler = nil;
                [state.queries removeObject:query];
            }
        }
    }
    if (redirect) { SGDerivedEnqueueQuery(state, query); return; }
    if (synthetic) {
        value = SGDerivedSample(state.kind, query.profile, query.start, query.end, NO);
        if (state.kind == SGActivity) value = @[value];
        error = nil;
    }
    SGDerivedInvoke(handler, value, error);
}

static void SGDerivedScheduleQuery(SGDerivedState *state, SGDerivedQuery *query, NSDictionary *profile) {
    @synchronized (query) {
        if (query.completed || query.syntheticScheduled) return;
        query.syntheticScheduled = YES; query.profile = profile;
    }
    SGDerivedEnqueueQuery(state, query);
}

static void SGDerivedQueryBegin(id manager, SGDerivedKind kind, NSDate *start, NSDate *end, NSOperationQueue *queue, SGDerivedHandler handler) {
    SGDerivedState *state = SGDerivedGetState(manager, kind);
    SGDerivedQuery *query = [SGDerivedQuery new]; query.start = start; query.end = end;
    query.handler = handler; query.queue = kind == SGSteps ? state.queue : queue;
    NSDictionary *rule;
    @synchronized (state) {
        rule = SGRule(SGDerivedModule(kind));
        query.startedNative = SGModeForRule(rule) == SGModeNative;
        [state.queries addObject:query];
    }
    if (!query.startedNative) { SGDerivedScheduleQuery(state, query, SGDerivedProfile(kind, rule)); return; }
    SGDerivedHandler callback = ^(id value, NSError *error) {
        NSDictionary *currentRule = SGRule(SGDerivedModule(kind));
        if (SGModeForRule(currentRule) == SGModeSpoof) SGDerivedScheduleQuery(state, query, SGDerivedProfile(kind, currentRule));
        else SGDerivedFinishQuery(state, query, NO, value, error);
    };
    IMP original = atomic_load_explicit(&SGDerivedOriginalQuery[kind], memory_order_acquire);
    SGDerivedOriginalDepth++;
    if (kind == SGSteps) {
        ((void (*)(id, SEL, id, id, id))original)(manager, @selector(queryPedometerDataFromDate:toDate:withHandler:), start, end, callback);
    } else if (kind == SGLegacySteps) {
        CMStepQueryHandler stepCallback = ^(NSInteger steps, NSError *error) {
            SGStepCounterValue *value = [SGStepCounterValue new]; value.steps = steps;
            callback(value, error);
        };
        ((void (*)(id, SEL, id, id, id, id))original)(manager, @selector(queryStepCountStartingFrom:to:toQueue:withHandler:), start, end, queue, stepCallback);
    } else {
        ((void (*)(id, SEL, id, id, id, id))original)(manager, @selector(queryActivityStartingFromDate:toDate:toQueue:withHandler:), start, end, queue, callback);
    }
    SGDerivedOriginalDepth--;
}

static void SGStepQuery(id manager, SEL selector, NSDate *start, NSDate *end, CMPedometerHandler handler) {
    if (!SGDerivedQueryReady[SGSteps] || SGDerivedOriginalDepth) {
        void (*original)(id, SEL, NSDate *, NSDate *, CMPedometerHandler) =
            (void (*)(id, SEL, NSDate *, NSDate *, CMPedometerHandler))
                atomic_load_explicit(&SGDerivedOriginalQuery[SGSteps], memory_order_acquire);
        original(manager, selector, start, end, handler);
        return;
    }
    SGDerivedQueryBegin(manager, SGSteps, start, end, nil, ^(id value, NSError *error) { handler(value, error); });
}
static void SGActivityQuery(id manager, SEL selector, NSDate *start, NSDate *end, NSOperationQueue *queue, CMMotionActivityQueryHandler handler) {
    if (!SGDerivedQueryReady[SGActivity] || SGDerivedOriginalDepth) {
        void (*original)(id, SEL, NSDate *, NSDate *, NSOperationQueue *, CMMotionActivityQueryHandler) =
            (void (*)(id, SEL, NSDate *, NSDate *, NSOperationQueue *, CMMotionActivityQueryHandler))
                atomic_load_explicit(&SGDerivedOriginalQuery[SGActivity], memory_order_acquire);
        original(manager, selector, start, end, queue, handler);
        return;
    }
    SGDerivedQueryBegin(manager, SGActivity, start, end, queue, ^(id value, NSError *error) { handler(value, error); });
}

static void SGLegacyStepQuery(id manager, SEL selector, NSDate *start, NSDate *end, NSOperationQueue *queue, CMStepQueryHandler handler) {
    if (!SGDerivedQueryReady[SGLegacySteps] || SGDerivedOriginalDepth) {
        void (*original)(id, SEL, NSDate *, NSDate *, NSOperationQueue *, CMStepQueryHandler) =
            (void (*)(id, SEL, NSDate *, NSDate *, NSOperationQueue *, CMStepQueryHandler))
                atomic_load_explicit(&SGDerivedOriginalQuery[SGLegacySteps], memory_order_acquire);
        original(manager, selector, start, end, queue, handler);
        return;
    }
    SGDerivedQueryBegin(manager, SGLegacySteps, start, end, queue, ^(id object, NSError *error) {
        SGStepCounterValue *value = object; handler(value.steps, error);
    });
}

static BOOL SGStepsAvailable(id cls, SEL selector) {
    NSUInteger index = 0; while (index < 5 && selector != sel_registerName(SGStepAvailabilityNames[index])) index++;
    if (!SGDerivedOriginalDepth && SGCurrentMode(@"pedometer") == SGModeSpoof) return index < 3;
    BOOL (*original)(id, SEL) = (BOOL (*)(id, SEL))atomic_load_explicit(&SGStepAvailability[index], memory_order_acquire);
    return original(cls, selector);
}
static BOOL SGAltitudeAvailable(id cls, SEL selector) {
    if (!SGDerivedOriginalDepth && SGCurrentMode(@"altimeter") == SGModeSpoof) return YES;
    BOOL (*original)(id, SEL) = (BOOL (*)(id, SEL))atomic_load_explicit(&SGAltitudeAvailability, memory_order_acquire);
    return original(cls, selector);
}
static BOOL SGActivityAvailable(id cls, SEL selector) {
    if (!SGDerivedOriginalDepth && SGCurrentMode(@"activity") == SGModeSpoof) return YES;
    BOOL (*original)(id, SEL) = (BOOL (*)(id, SEL))atomic_load_explicit(&SGActivityAvailability, memory_order_acquire);
    return original(cls, selector);
}
static BOOL SGLegacyStepsAvailable(id cls, SEL selector) {
    if (!SGDerivedOriginalDepth && SGCurrentMode(@"pedometer") == SGModeSpoof) return YES;
    BOOL (*original)(id, SEL) = (BOOL (*)(id, SEL))atomic_load_explicit(&SGLegacyStepAvailability, memory_order_acquire);
    return original(cls, selector);
}

static BOOL SGDerivedHasMethod(Class cls, SEL selector, const char *result, NSUInteger arguments) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method_getNumberOfArguments(method) != arguments + 2) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (strcmp(signature.methodReturnType, result)) return NO;
    for (NSUInteger i = 0; i < arguments; i++) if ([signature getArgumentTypeAtIndex:i + 2][0] != '@') return NO;
    return YES;
}

static BOOL SGAbsoluteAltitudePrepareSampleClass(void) {
    if (SGAbsoluteAltitudeSampleClass) return YES;
    Class sample = objc_lookUpClass("CMAbsoluteAltitudeData");
    SGAbsoluteAltitudeConstruction construction;
    if (SGAbsoluteAltitudeSampleCapability(sample, objc_lookUpClass("CMLogItem"), class_getInstanceMethod,
        &construction) != SGCapabilityPresent) return NO;
    Class subclass = objc_allocateClassPair(sample, "SGReverieAbsoluteAltitudeData", 0);
    if (!subclass) return NO;
    // Native timestamp, coder and description access backing storage directly.
    // Override the entire public value/copy/coding surface, never that storage.
    Class template = SGAbsoluteAltitudeMethods.class;
    for (const SGAbsoluteAltitudeMethodRequirement *entry = SGAbsoluteAltitudeSampleMethods; entry->name; entry++) {
        SEL selector = sel_registerName(entry->name);
        Method method = class_getInstanceMethod(template, selector);
        if (!class_addMethod(subclass, selector, method_getImplementation(method), method_getTypeEncoding(method))) {
            objc_disposeClassPair(subclass); return NO;
        }
    }
    if (construction.initializer) {
        for (const char *const *name = SGAbsoluteAltitudeTimeAccessors; *name; name++) {
            SEL selector = sel_registerName(*name);
            Method method = class_getInstanceMethod(template, selector);
            if (!class_addMethod(subclass, selector, method_getImplementation(method), method_getTypeEncoding(method))) {
                objc_disposeClassPair(subclass); return NO;
            }
        }
    }
    // NSObject's inherited debugDescription does not include the synthetic
    // altitude fields. Keep this diagnostic surface paired with description
    // without making it a requirement for the native ABI probe.
    Method debugDescription = class_getInstanceMethod(template, @selector(debugDescription));
    if (!debugDescription || !class_addMethod(subclass, @selector(debugDescription),
        method_getImplementation(debugDescription), method_getTypeEncoding(debugDescription))) {
        objc_disposeClassPair(subclass); return NO;
    }
    Method templateSecureCoding = class_getClassMethod(template, @selector(supportsSecureCoding));
    if (!class_addMethod(object_getClass(subclass), @selector(supportsSecureCoding),
        method_getImplementation(templateSecureCoding), method_getTypeEncoding(templateSecureCoding))) {
        objc_disposeClassPair(subclass); return NO;
    }
    SGAbsoluteAltitudeFixedConstruction = construction;
    objc_registerClassPair(subclass); SGAbsoluteAltitudeSampleClass = subclass;
    return YES;
}

@interface SGAbsoluteAltitudeReadState : NSObject
@property(nonatomic) BOOL hasTimestamp;
@property(nonatomic) NSTimeInterval timestamp;
@property(nonatomic, copy) NSDictionary *profile;
@property(nonatomic, strong) id sample;
@end
@implementation SGAbsoluteAltitudeReadState
@end

typedef id (*SGAbsoluteAltitudeCopier)(id, SEL, NSZone *) __attribute__((ns_returns_retained));

static Class SGAbsoluteAltitudeReadClass;
static _Atomic(BOOL) SGAbsoluteAltitudeReadReady;
static char SGAbsoluteAltitudeReadStateKey;
static SEL SGAbsoluteAltitudeInitializerSelector;
static SGAbsoluteAltitudeInitializer SGAbsoluteAltitudeNativeInitializer;
static _Atomic(IMP) SGAbsoluteAltitudeCopyOriginal;
static IMP SGAbsoluteAltitudeRawTimestamp, SGAbsoluteAltitudeRawValue;
static IMP SGAbsoluteAltitudeRawAccuracy, SGAbsoluteAltitudeRawPrecision, SGAbsoluteAltitudeRawStatus;
static _Atomic(IMP) SGAbsoluteAltitudeValueForKeyOriginal;
static Class SGAbsoluteAltitudeLogClass;
static Ivar SGAbsoluteAltitudeNativeLogField;
static struct {
    NSString *__unsafe_unretained key;
    const char *field;
    const char *type;
    BOOL fromLogItem;
    Ivar ivar;
} SGAbsoluteAltitudeBackingKeys[] = {
    {@"altitudePrivate", "_altitudePrivate", @encode(double)},
    {@"_altitudePrivate", "_altitudePrivate", @encode(double)},
    {@"_altitude", "_altitude", @encode(double)},
    {@"_accuracy", "_accuracy", @encode(double)},
    {@"_precision", "_precision", @encode(double)},
    {@"_absoluteAltitudeAccuracy", "_absoluteAltitudeAccuracy", @encode(double)},
    {@"_absoluteAltitudePrecision", "_absoluteAltitudePrecision", @encode(double)},
    {@"_absoluteAltitudeStatusInfo", "_absoluteAltitudeStatusInfo", @encode(NSInteger)},
    {@"internalLogItem", "_internalLogItem", @encode(id), YES},
    {@"_internalLogItem", "_internalLogItem", @encode(id), YES},
};

typedef NS_ENUM(NSUInteger, SGAbsoluteAltitudeReadKind) {
    SGAbsoluteAltitudeReadDouble, SGAbsoluteAltitudeReadObject, SGAbsoluteAltitudeReadInteger,
    SGAbsoluteAltitudeReadDescription, SGAbsoluteAltitudeReadDebugDescription, SGAbsoluteAltitudeReadEncoder
};
typedef struct {
    const char *name;
    SGAbsoluteAltitudeReadKind kind;
    _Atomic(IMP) original;
} SGAbsoluteAltitudeReadEntry;

static BOOL SGInstallDerivedPublishedHook(Class cls, Method method, IMP replacement, _Atomic(IMP) *slot) {
    if (!method) return NO;
    IMP current = method_getImplementation(method);
    if (!current || current == replacement) return NO;
    // The replacement can receive a read before the backend writes its predecessor.
    atomic_store_explicit(slot, current, memory_order_release);
    IMP predecessor = NULL;
    if (!SGInstallInstanceHook(cls, method_getName(method), replacement, &predecessor)) return NO;
    atomic_store_explicit(slot, predecessor, memory_order_release);
    return YES;
}

static BOOL SGDerivedMethodHasABI(Method method, const char *result, NSUInteger count, const char **arguments) {
    if (!method) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (signature.numberOfArguments != count + 2 || strcmp(signature.methodReturnType, result) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    for (NSUInteger i = 0; i < count; i++)
        if (strcmp([signature getArgumentTypeAtIndex:i + 2], arguments[i])) return NO;
    return YES;
}

static const char SGDerivedCoreMotionPath[] = "/System/Library/Frameworks/CoreMotion.framework/CoreMotion";

static const void *SGDerivedCoreMotionAddressImage(const void *address) {
    Dl_info image = {0};
    return dladdr(address, &image) && image.dli_fname && !strcmp(image.dli_fname, SGDerivedCoreMotionPath) ?
        image.dli_fbase : NULL;
}

static const void *SGDerivedMethodAddress(Method method) {
    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    return address;
}

static const void *SGDerivedCoreMotionMethodImage(Method method) {
    return SGDerivedCoreMotionAddressImage(SGDerivedMethodAddress(method));
}

static BOOL SGDerivedFoundationDirectKVC(Class sample, Method getter, Method access) {
    Dl_info getterImage = {0}, accessImage = {0};
    return SGDerivedMethodHasABI(access, @encode(BOOL), 0, NULL) &&
        dladdr(SGDerivedMethodAddress(getter), &getterImage) &&
        dladdr(SGDerivedMethodAddress(access), &accessImage) && getterImage.dli_fbase == accessImage.dli_fbase &&
        getterImage.dli_fname && !strcmp(getterImage.dli_fname, "/System/Library/Frameworks/Foundation.framework/Foundation") &&
        [sample accessInstanceVariablesDirectly];
}

static BOOL SGDerivedUsesNSObjectArchive(Class sample, Method archive) {
    Dl_info provider = {0};
    if (!dladdr(SGDerivedMethodAddress(archive), &provider) || !provider.dli_fname ||
        strcmp(provider.dli_fname, "/System/Library/Frameworks/Foundation.framework/Foundation")) return NO;

    // NSObject's keyed replacement forwards through these two methods.
    const SEL selectors[] = {@selector(replacementObjectForArchiver:), @selector(replacementObjectForCoder:)};
    const char *object[] = {@encode(id)};
    for (NSUInteger i = 0; i < sizeof(selectors) / sizeof(*selectors); i++) {
        Method method = class_getInstanceMethod(sample, selectors[i]);
        Dl_info image = {0};
        if (method != class_getInstanceMethod(NSObject.class, selectors[i]) ||
            !SGDerivedMethodHasABI(method, @encode(id), 1, object) ||
            !dladdr(SGDerivedMethodAddress(method), &image) || image.dli_fbase != provider.dli_fbase) return NO;
    }
    return YES;
}

static Ivar SGAbsoluteAltitudeOwnField(Class owner, const char *name, const char *type) {
    Ivar field = class_getInstanceVariable(owner, name);
    return field && field != class_getInstanceVariable(class_getSuperclass(owner), name) &&
        !strcmp(ivar_getTypeEncoding(field), type) ? field : NULL;
}

static BOOL SGDerivedCoreMotionOwnMethod(Class owner, SEL selector, Method method, const void *image) {
    return method && method != class_getInstanceMethod(class_getSuperclass(owner), selector) &&
        SGDerivedCoreMotionMethodImage(method) == image;
}

static const void *SGAbsoluteAltitudeReadImage(Class sample, Class logItem, Class logInternal) {
    const void *image = SGDerivedCoreMotionAddressImage((__bridge const void *)sample);
    if (!image || !logItem || !logInternal || class_getSuperclass(sample) != logItem ||
        class_getSuperclass(logItem) != NSObject.class || class_getSuperclass(logInternal) != NSObject.class ||
        SGDerivedCoreMotionAddressImage((__bridge const void *)logItem) != image ||
        SGDerivedCoreMotionAddressImage((__bridge const void *)logInternal) != image) return NULL;

    // Copy reconstruction accounts for all of the sample's scalar state and its native time object.
    Class classes[] = {sample, logItem, logInternal};
    const unsigned int fieldCounts[] = {7, 1, 1};
    for (NSUInteger i = 0; i < sizeof(classes) / sizeof(*classes); i++) {
        unsigned int count = 0;
        Ivar *fields = class_copyIvarList(classes[i], &count);
        free(fields);
        if (count != fieldCounts[i]) return NULL;
    }
    for (NSUInteger i = 0; i < sizeof(SGAbsoluteAltitudeBackingKeys) / sizeof(*SGAbsoluteAltitudeBackingKeys); i++) {
        Class owner = SGAbsoluteAltitudeBackingKeys[i].fromLogItem ? logItem : sample;
        if (!SGAbsoluteAltitudeOwnField(owner, SGAbsoluteAltitudeBackingKeys[i].field,
            SGAbsoluteAltitudeBackingKeys[i].type)) return NULL;
    }
    if (!SGAbsoluteAltitudeOwnField(logInternal, "fTimestamp", @encode(NSTimeInterval))) return NULL;

    objc_property_t altitude = class_getProperty(sample, "absoluteAltitude");
    if (!altitude || altitude == class_getProperty(logItem, "absoluteAltitude")) return NULL;
    char *type = property_copyAttributeValue(altitude, "T");
    char *readOnly = property_copyAttributeValue(altitude, "R");
    char *getter = property_copyAttributeValue(altitude, "G");
    BOOL typedAltitude = type && !strcmp(type, "@\"NSNumber\"") && readOnly &&
        (!getter || !strcmp(getter, "absoluteAltitude"));
    free(type);
    free(readOnly);
    free(getter);
    if (!typedAltitude) return NULL;

    SEL dealloc = sel_registerName("dealloc");
    Method sampleCleanup = class_getInstanceMethod(sample, dealloc), logCleanup = class_getInstanceMethod(logItem, dealloc);
    if (!SGDerivedMethodHasABI(sampleCleanup, @encode(void), 0, NULL) ||
        !SGDerivedCoreMotionOwnMethod(sample, dealloc, sampleCleanup, image) ||
        !SGDerivedMethodHasABI(logCleanup, @encode(void), 0, NULL) ||
        !SGDerivedCoreMotionOwnMethod(logItem, dealloc, logCleanup, image)) return NULL;

    SEL archive = @selector(replacementObjectForKeyedArchiver:);
    Method replacement = class_getInstanceMethod(sample, archive);
    SEL decode = @selector(initWithCoder:);
    Method decoder = class_getInstanceMethod(sample, decode);
    const char *coder[] = {@encode(id)};
    if (replacement != class_getInstanceMethod(NSObject.class, archive) ||
        !SGDerivedUsesNSObjectArchive(sample, replacement) ||
        !SGDerivedMethodHasABI(decoder, @encode(id), 1, coder) || !SGDerivedCoreMotionOwnMethod(sample, decode, decoder, image) ||
        class_getInstanceMethod(sample, @selector(classForCoder)) != class_getInstanceMethod(NSObject.class, @selector(classForCoder)) ||
        class_getInstanceMethod(sample, @selector(classForKeyedArchiver)) != class_getInstanceMethod(NSObject.class, @selector(classForKeyedArchiver)))
        return NULL;
    return image;
}

static SGAbsoluteAltitudeReadState *SGAbsoluteAltitudeReadSource(id object) {
    if (!atomic_load_explicit(&SGAbsoluteAltitudeReadReady, memory_order_acquire) ||
        object_getClass(object) != SGAbsoluteAltitudeReadClass) return nil;
    return objc_getAssociatedObject(object, &SGAbsoluteAltitudeReadStateKey);
}

static BOOL SGAbsoluteAltitudeNativeBackingReady(id object) {
    Ivar field = SGAbsoluteAltitudeNativeLogField;
    id originalBacking = object_getIvar(object, field);
    if (object_getClass(originalBacking) != SGAbsoluteAltitudeLogClass) return NO;

    // Check the separately initialized storage only when this process receives a native sample.
    static dispatch_once_t once;
    static BOOL ready;
    dispatch_once(&once, ^{
        id sample = SGAbsoluteAltitudeNativeInitializer([SGAbsoluteAltitudeReadClass alloc],
            SGAbsoluteAltitudeInitializerSelector, 42.25, 1.5, 0.75, 7, 13.5);
        if (object_getClass(sample) != SGAbsoluteAltitudeReadClass) return;
        id backing = object_getIvar(sample, field);
        if (object_getClass(backing) != SGAbsoluteAltitudeLogClass || backing == originalBacking) return;
        id altitude = ((id (*)(id, SEL))SGAbsoluteAltitudeRawValue)(sample, sel_registerName("absoluteAltitude"));
        if (![altitude isKindOfClass:NSNumber.class] || [altitude doubleValue] != 42.25 ||
            ((double (*)(id, SEL))SGAbsoluteAltitudeRawAccuracy)(sample, sel_registerName("absoluteAltitudeAccuracy")) != 1.5 ||
            ((double (*)(id, SEL))SGAbsoluteAltitudeRawPrecision)(sample, sel_registerName("absoluteAltitudePrecision")) != 0.75 ||
            ((NSInteger (*)(id, SEL))SGAbsoluteAltitudeRawStatus)(sample, sel_registerName("absoluteAltitudeStatusInfo")) != 7 ||
            ((NSTimeInterval (*)(id, SEL))SGAbsoluteAltitudeRawTimestamp)(sample, @selector(timestamp)) != 13.5) return;
        const SEL getters[] = {@selector(altitude), @selector(accuracy), @selector(precision)};
        const double expected[] = {42.25, 1.5, 0.75};
        for (NSUInteger i = 0; i < sizeof(getters) / sizeof(*getters); i++)
            if (((double (*)(id, SEL))objc_msgSend)(sample, getters[i]) != expected[i]) return;
        SGAbsoluteAltitudeCopier copyOriginal = (SGAbsoluteAltitudeCopier)
            atomic_load_explicit(&SGAbsoluteAltitudeCopyOriginal, memory_order_acquire);
        id copy = copyOriginal(sample, @selector(copyWithZone:), NULL);
        if (copy == sample || object_getClass(copy) != SGAbsoluteAltitudeReadClass) return;
        id copiedBacking = object_getIvar(copy, field);
        ready = object_getClass(copiedBacking) == SGAbsoluteAltitudeLogClass && copiedBacking != backing &&
            copiedBacking != originalBacking &&
            ((NSTimeInterval (*)(id, SEL))SGAbsoluteAltitudeRawTimestamp)(copy, @selector(timestamp)) == 13.5;
    });
    return ready;
}

static BOOL SGAbsoluteAltitudePrepareNativeDelivery(id object) {
    if (!atomic_load_explicit(&SGAbsoluteAltitudeReadReady, memory_order_acquire) ||
        object_getClass(object) != SGAbsoluteAltitudeReadClass ||
        !SGAbsoluteAltitudeNativeBackingReady(object))
        return SGCurrentMode(@"altimeter") == SGModeNative;

    @synchronized (object) {
        // The first backing check can run while a new mode is published.
        if (SGCurrentMode(@"altimeter") != SGModeNative) return NO;
        if (!objc_getAssociatedObject(object, &SGAbsoluteAltitudeReadStateKey))
            objc_setAssociatedObject(object, &SGAbsoluteAltitudeReadStateKey,
                [SGAbsoluteAltitudeReadState new], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return YES;
}

static id SGAbsoluteAltitudeReadReceiver(id object, SGAbsoluteAltitudeReadState *state) {
    if (!state) return object;
    @synchronized (state) {
        NSDictionary *rule = SGRule(@"altimeter");
        if (SGModeForRule(rule) == SGModeNative) return object;
        NSDictionary *profile = SGDerivedProfile(SGAbsoluteAltitude, rule);
        if (!state.hasTimestamp) {
            state.timestamp = NSProcessInfo.processInfo.systemUptime;
            state.hasTimestamp = YES;
        }
        if (!state.sample || ![state.profile isEqual:profile]) {
            // This exact native object has complete CMLogItem backing. The
            // separate direct-delivery subclass must never receive native IMPs.
            // Status 0 is synthetic; its hardware meaning has not been established.
            state.sample = SGAbsoluteAltitudeNativeInitializer([SGAbsoluteAltitudeReadClass alloc],
                SGAbsoluteAltitudeInitializerSelector, [profile[@"absoluteAltitude"] doubleValue],
                [profile[@"absoluteAccuracy"] doubleValue], [profile[@"absolutePrecision"] doubleValue], 0, state.timestamp);
            state.profile = profile;
        }
        return state.sample;
    }
}

static id SGAbsoluteAltitudeReadCopy(id object, SEL selector, NSZone *zone) __attribute__((ns_returns_retained));
static id SGAbsoluteAltitudeReadCopy(id object, SEL selector, NSZone *zone) {
    SGAbsoluteAltitudeReadState *state = SGAbsoluteAltitudeReadSource(object);
    if (!state) {
        SGAbsoluteAltitudeCopier original = (SGAbsoluteAltitudeCopier)
            atomic_load_explicit(&SGAbsoluteAltitudeCopyOriginal, memory_order_acquire);
        return original(object, selector, zone);
    }
    id allocated = [SGAbsoluteAltitudeReadClass allocWithZone:zone];
    // CMLogItem's copy dynamically reads source.timestamp. Calling it on a
    // protected source would mix a synthetic time with the original altitude.
    // Rebuild the same fields from cached native private aliases instead.
    NSTimeInterval timestamp = ((NSTimeInterval (*)(id, SEL))SGAbsoluteAltitudeRawTimestamp)(object, @selector(timestamp));
    NSNumber *altitude = ((id (*)(id, SEL))SGAbsoluteAltitudeRawValue)(object, sel_registerName("absoluteAltitude"));
    double accuracy = ((double (*)(id, SEL))SGAbsoluteAltitudeRawAccuracy)(object, sel_registerName("absoluteAltitudeAccuracy"));
    double precision = ((double (*)(id, SEL))SGAbsoluteAltitudeRawPrecision)(object, sel_registerName("absoluteAltitudePrecision"));
    NSInteger status = ((NSInteger (*)(id, SEL))SGAbsoluteAltitudeRawStatus)(object, sel_registerName("absoluteAltitudeStatusInfo"));
    id result = SGAbsoluteAltitudeNativeInitializer(allocated, SGAbsoluteAltitudeInitializerSelector,
        altitude.doubleValue, accuracy, precision, status, timestamp);
    if (result) objc_setAssociatedObject(result, &SGAbsoluteAltitudeReadStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return result;
}

static id SGAbsoluteAltitudeReadBacking(id object, SEL selector, NSString *key) {
    id (*original)(id, SEL, NSString *) = (id (*)(id, SEL, NSString *))
        atomic_load_explicit(&SGAbsoluteAltitudeValueForKeyOriginal, memory_order_acquire);
    SGAbsoluteAltitudeReadState *state = SGAbsoluteAltitudeReadSource(object);
    if (!state) return original(object, selector, key);

    NSUInteger count = sizeof(SGAbsoluteAltitudeBackingKeys) / sizeof(*SGAbsoluteAltitudeBackingKeys);
    NSUInteger index = 0;
    while (index < count && ![key isEqualToString:SGAbsoluteAltitudeBackingKeys[index].key]) index++;
    if (index == count || !SGAbsoluteAltitudeBackingKeys[index].ivar)
        return original(object, selector, key);

    id receiver = SGAbsoluteAltitudeReadReceiver(object, state);
    if (receiver == object) {
        id value = original(object, selector, key);
        receiver = SGAbsoluteAltitudeReadReceiver(object, state);
        if (receiver == object) return value;
    }
    if (object_getClass(receiver) != SGAbsoluteAltitudeReadClass) return nil;
    if (!SGAbsoluteAltitudeBackingKeys[index].fromLogItem)
        return original(receiver, selector, key);

    // Never expose the mutable time backing of the cached fixed sample.
    SGAbsoluteAltitudeCopier copyOriginal = (SGAbsoluteAltitudeCopier)
        atomic_load_explicit(&SGAbsoluteAltitudeCopyOriginal, memory_order_acquire);
    id copy = copyOriginal(receiver, @selector(copyWithZone:), NULL);
    if (copy == receiver || object_getClass(copy) != SGAbsoluteAltitudeReadClass) return nil;
    id backing = original(copy, selector, key);
    Ivar field = SGAbsoluteAltitudeBackingKeys[index].ivar;
    return object_getClass(backing) == SGAbsoluteAltitudeLogClass && backing == object_getIvar(copy, field) &&
        backing != object_getIvar(receiver, field) ? backing : nil;
}

static IMP SGAbsoluteAltitudeReadReplacement(SGAbsoluteAltitudeReadEntry *entry) {
    SEL selector = sel_registerName(entry->name);
    _Atomic(IMP) *slot = &entry->original;
    if (entry->kind == SGAbsoluteAltitudeReadDouble) return imp_implementationWithBlock(^double(id object) {
        double (*original)(id, SEL) = (double (*)(id, SEL))atomic_load_explicit(slot, memory_order_acquire);
        SGAbsoluteAltitudeReadState *state = SGAbsoluteAltitudeReadSource(object);
        id receiver = SGAbsoluteAltitudeReadReceiver(object, state);
        double value = original(receiver, selector);
        if (receiver == object && state) {
            receiver = SGAbsoluteAltitudeReadReceiver(object, state);
            if (receiver != object) value = original(receiver, selector);
        }
        return value;
    });
    if (entry->kind == SGAbsoluteAltitudeReadInteger) return imp_implementationWithBlock(^NSInteger(id object) {
        NSInteger (*original)(id, SEL) = (NSInteger (*)(id, SEL))atomic_load_explicit(slot, memory_order_acquire);
        SGAbsoluteAltitudeReadState *state = SGAbsoluteAltitudeReadSource(object);
        id receiver = SGAbsoluteAltitudeReadReceiver(object, state);
        NSInteger value = original(receiver, selector);
        if (receiver == object && state) {
            receiver = SGAbsoluteAltitudeReadReceiver(object, state);
            if (receiver != object) value = original(receiver, selector);
        }
        return value;
    });
    if (entry->kind == SGAbsoluteAltitudeReadEncoder) return imp_implementationWithBlock(^(id object, NSCoder *coder) {
        void (*original)(id, SEL, id) = (void (*)(id, SEL, id))atomic_load_explicit(slot, memory_order_acquire);
        SGAbsoluteAltitudeReadState *state = SGAbsoluteAltitudeReadSource(object);
        id receiver = SGAbsoluteAltitudeReadReceiver(object, state);
        // Writes already begun in a caller-owned coder cannot be withdrawn.
        original(receiver, selector, coder);
    });
    BOOL debug = entry->kind == SGAbsoluteAltitudeReadDebugDescription;
    return imp_implementationWithBlock(^id(id object) {
        id (*original)(id, SEL) = (id (*)(id, SEL))atomic_load_explicit(slot, memory_order_acquire);
        SGAbsoluteAltitudeReadState *state = SGAbsoluteAltitudeReadSource(object);
        id receiver = SGAbsoluteAltitudeReadReceiver(object, state);
        // Only the native description, not the inherited debug implementation,
        // was inspected for reading the snapshot's complete backing storage.
        id value = debug && receiver != object ? [receiver description] : original(receiver, selector);
        if (receiver == object && state) {
            receiver = SGAbsoluteAltitudeReadReceiver(object, state);
            if (receiver != object) value = debug ? [receiver description] : original(receiver, selector);
        }
        return value;
    });
}

static void SGInstallAbsoluteAltitudeReadHooks(BOOL delivery) {
    NSMutableArray<NSString *> *entries = [NSMutableArray array];
    Class sample = NSClassFromString(@"CMAbsoluteAltitudeData"), logItem = NSClassFromString(@"CMLogItem");
    Class logInternal = NSClassFromString(@"CMLogItemInternal");
    const char *time[] = {@encode(NSTimeInterval)}, *object[] = {@encode(id)}, *zone[] = {@encode(NSZone *)};
    const char *initialize[] = {@encode(double), @encode(double), @encode(double), @encode(NSInteger), @encode(NSTimeInterval)};
    const char *setValues[] = {@encode(double), @encode(double), @encode(double), @encode(NSInteger)};
    static SGAbsoluteAltitudeReadEntry methods[] = {
        {"altitude", SGAbsoluteAltitudeReadDouble}, {"accuracy", SGAbsoluteAltitudeReadDouble},
        {"precision", SGAbsoluteAltitudeReadDouble}, {"timestamp", SGAbsoluteAltitudeReadDouble},
        {"absoluteAltitude", SGAbsoluteAltitudeReadObject},
        {"absoluteAltitudeAccuracy", SGAbsoluteAltitudeReadDouble},
        {"absoluteAltitudePrecision", SGAbsoluteAltitudeReadDouble},
        {"absoluteAltitudeStatusInfo", SGAbsoluteAltitudeReadInteger},
        {"description", SGAbsoluteAltitudeReadDescription}, {"debugDescription", SGAbsoluteAltitudeReadDebugDescription},
        {"encodeWithCoder:", SGAbsoluteAltitudeReadEncoder}
    };
    SEL initializer = sel_registerName("initWithAltitude:accuracy:precision:status:timestamp:");
    const void *image = SGAbsoluteAltitudeReadImage(sample, logItem, logInternal);
    BOOL simpleLogLifetime = image &&
        !class_getInstanceMethod(logInternal, sel_registerName(".cxx_construct")) &&
        !class_getInstanceMethod(logInternal, sel_registerName(".cxx_destruct"));
    if (simpleLogLifetime) {
        Method plainInit = class_getInstanceMethod(logInternal, @selector(init));
        Method dealloc = class_getInstanceMethod(logInternal, sel_registerName("dealloc"));
        simpleLogLifetime = SGDerivedMethodHasABI(plainInit, @encode(id), 0, NULL) &&
            SGDerivedMethodHasABI(dealloc, @encode(void), 0, NULL) &&
            method_getImplementation(plainInit) == class_getMethodImplementation(NSObject.class, @selector(init)) &&
            method_getImplementation(dealloc) == class_getMethodImplementation(NSObject.class, sel_registerName("dealloc"));
    }
    if (!simpleLogLifetime) image = NULL;
    const struct { Class cls; const char *name, *result; NSUInteger count; const char **arguments; } nativeMethods[] = {
        {sample, sel_getName(initializer), @encode(id), 5, initialize},
        {sample, "setAltitudeData:accuracy:precision:status:", @encode(void), 4, setValues},
        {sample, "copyWithZone:", @encode(id), 1, zone},
        {logItem, "initWithTimestamp:", @encode(id), 1, time},
        {logItem, "encodeWithCoder:", @encode(void), 1, object},
        {logInternal, "initWithTimestamp:", @encode(id), 1, time}
    };
    for (NSUInteger i = 0; image && i < sizeof(nativeMethods) / sizeof(nativeMethods[0]); i++) {
        Class owner = nativeMethods[i].cls;
        SEL selector = sel_registerName(nativeMethods[i].name);
        Method method = class_getInstanceMethod(owner, selector);
        if (!SGDerivedMethodHasABI(method, nativeMethods[i].result, nativeMethods[i].count, nativeMethods[i].arguments) ||
            !SGDerivedCoreMotionOwnMethod(owner, selector, method, image)) image = NULL;
    }
    for (NSUInteger i = 0; image && i < sizeof(methods) / sizeof(methods[0]); i++) {
        SGAbsoluteAltitudeReadEntry *entry = &methods[i];
        const char *result = entry->kind == SGAbsoluteAltitudeReadDouble ? @encode(double) :
            (entry->kind == SGAbsoluteAltitudeReadInteger ? @encode(NSInteger) :
             (entry->kind == SGAbsoluteAltitudeReadEncoder ? @encode(void) : @encode(id)));
        BOOL encoder = entry->kind == SGAbsoluteAltitudeReadEncoder;
        SEL selector = sel_registerName(entry->name);
        Method method = class_getInstanceMethod(sample, selector);
        if (!SGDerivedMethodHasABI(method, result, encoder ? 1 : 0, encoder ? object : NULL)) {
            image = NULL;
            break;
        }
        if (entry->kind == SGAbsoluteAltitudeReadDebugDescription) continue;
        Class owner = selector == @selector(timestamp) ? logItem : sample;
        if (method != class_getInstanceMethod(owner, selector) ||
            !SGDerivedCoreMotionOwnMethod(owner, selector, method, image)) image = NULL;
    }
    if (!image) {
        SGRegisterModule(@"altimeterAbsoluteRead", @"unavailable", @[@"Retained altitude reads require the native factory and method signatures"]);
        return;
    }
    SGAbsoluteAltitudeInitializerSelector = initializer;
    SGAbsoluteAltitudeNativeInitializer = (SGAbsoluteAltitudeInitializer)class_getMethodImplementation(sample, initializer);
    SGAbsoluteAltitudeRawTimestamp = class_getMethodImplementation(sample, @selector(timestamp));
    SGAbsoluteAltitudeRawValue = class_getMethodImplementation(sample, sel_registerName("absoluteAltitude"));
    SGAbsoluteAltitudeRawAccuracy = class_getMethodImplementation(sample, sel_registerName("absoluteAltitudeAccuracy"));
    SGAbsoluteAltitudeRawPrecision = class_getMethodImplementation(sample, sel_registerName("absoluteAltitudePrecision"));
    SGAbsoluteAltitudeRawStatus = class_getMethodImplementation(sample, sel_registerName("absoluteAltitudeStatusInfo"));
    BOOL complete = SGInstallDerivedPublishedHook(sample, class_getInstanceMethod(sample, @selector(copyWithZone:)),
        (IMP)SGAbsoluteAltitudeReadCopy, &SGAbsoluteAltitudeCopyOriginal);
    NSUInteger installed = complete ? 1 : 0;
    [entries addObject:complete ? @"copyWithZone: (native backing and source tracking)" : @"copyWithZone: not installed"];
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
        SGAbsoluteAltitudeReadEntry *entry = &methods[i];
        IMP replacement = SGAbsoluteAltitudeReadReplacement(entry);
        Method method = class_getInstanceMethod(sample, sel_registerName(entry->name));
        BOOL connected = replacement && SGInstallDerivedPublishedHook(sample, method, replacement, &entry->original);
        if (!connected && replacement) imp_removeBlock(replacement);
        if (connected) installed++;
        complete = complete && connected;
        [entries addObject:[NSString stringWithFormat:@"%s%@", entry->name, connected ? @"" : @": not installed"]];
    }
    if (complete && delivery) {
        SEL valueForKey = @selector(valueForKey:), directIvars = @selector(accessInstanceVariablesDirectly);
        Method getter = class_getInstanceMethod(sample, valueForKey);
        Method access = class_getClassMethod(sample, directIvars);
        BOOL directKeys = SGDerivedMethodHasABI(getter, @encode(id), 1, object) &&
            getter == class_getInstanceMethod(NSObject.class, valueForKey) &&
            access == class_getClassMethod(NSObject.class, directIvars) &&
            SGDerivedFoundationDirectKVC(sample, getter, access);
        NSUInteger matchedKeys = 0;
        for (NSUInteger i = 0; directKeys && i < sizeof(SGAbsoluteAltitudeBackingKeys) / sizeof(*SGAbsoluteAltitudeBackingKeys); i++) {
            Class owner = SGAbsoluteAltitudeBackingKeys[i].fromLogItem ? logItem : sample;
            const char *field = SGAbsoluteAltitudeBackingKeys[i].field;
            Ivar ivar = SGAbsoluteAltitudeOwnField(owner, field, SGAbsoluteAltitudeBackingKeys[i].type);
            if (!ivar ||
                !SGDerivedDirectKeyMatches(sample, SGAbsoluteAltitudeBackingKeys[i].key, ivar, class_getInstanceMethod)) continue;
            SGAbsoluteAltitudeBackingKeys[i].ivar = ivar;
            matchedKeys++;
        }
        SGAbsoluteAltitudeLogClass = logInternal;
        BOOL directInstalled = matchedKeys && SGInstallDerivedPublishedHook(sample, getter, (IMP)SGAbsoluteAltitudeReadBacking,
            &SGAbsoluteAltitudeValueForKeyOriginal);
        if (directInstalled) {
            installed++;
            [entries addObject:@"Direct altitude and time keys use the native replacement sample"];
        }
        // A partially installed getter surface must not start tagging source objects.
        if (directInstalled && matchedKeys == sizeof(SGAbsoluteAltitudeBackingKeys) / sizeof(*SGAbsoluteAltitudeBackingKeys)) {
            SGAbsoluteAltitudeNativeLogField = class_getInstanceVariable(logItem, "_internalLogItem");
            SGAbsoluteAltitudeReadClass = sample;
            atomic_store_explicit(&SGAbsoluteAltitudeReadReady, YES, memory_order_release);
            [entries addObject:@"Retained samples require the native time object and constructor checks on first delivery"];
        }
    }
    [entries addObject:SGAbsoluteAltitudeReadClass ? @"Exact native altitude samples at intercepted CMAltimeter delivery boundaries and their copies are tracked" : @"Source tracking is inactive because the complete read and delivery surface is not connected"];
    [entries addObject:@"Fixed rereads use current altitude values and a stable synthetic timestamp shared by copies; original backing is unchanged"];
    [entries addObject:@"Direct synthetic samples, other sources, subclasses, decoded objects and previously exported values remain outside this tracking"];
    [entries addObject:@"Encoding selects the receiver on entry; already-started native encoding cannot be withdrawn"];
    SGRegisterModule(@"altimeterAbsoluteRead", installed ? @"partial" : @"unavailable", entries);
}

@interface SGRelativeAltitudeReadState : NSObject
@property(nonatomic) BOOL hasTimestamp;
@property(nonatomic) NSTimeInterval timestamp;
@property(nonatomic, copy) NSDictionary *profile;
@property(nonatomic, strong) id sample;
@end
@implementation SGRelativeAltitudeReadState
@end

typedef id (*SGRelativeAltitudeInitializer)(id __attribute__((ns_consumed)), SEL,
    NSTimeInterval, float, float) __attribute__((ns_returns_retained));
typedef id (*SGRelativeAltitudeCopier)(id, SEL, NSZone *) __attribute__((ns_returns_retained));

static Class SGRelativeAltitudeReadClass;
static char SGRelativeAltitudeReadStateKey;
static SEL SGRelativeAltitudeInitializerSelector;
static SGRelativeAltitudeInitializer SGRelativeAltitudeNativeInitializer;
static _Atomic(IMP) SGRelativeAltitudeCopyOriginal, SGRelativeAltitudeArchiveOriginal;
static _Atomic(IMP) SGRelativeAltitudeValueForKeyOriginal;
static _Thread_local const void *SGRelativeAltitudeCopySource;

static struct {
    NSString *__unsafe_unretained key;
    const char *field;
    BOOL fromLogItem;
    Ivar ivar;
} SGRelativeAltitudeBackingKeys[] = {
    {@"internal", "_internal", NO, NULL}, {@"_internal", "_internal", NO, NULL},
    {@"internalLogItem", "_internalLogItem", YES, NULL}, {@"_internalLogItem", "_internalLogItem", YES, NULL}
};

typedef NS_ENUM(NSUInteger, SGRelativeAltitudeReadKind) {
    SGRelativeAltitudeReadObject, SGRelativeAltitudeReadDouble,
    SGRelativeAltitudeReadDescription, SGRelativeAltitudeReadDebugDescription,
    SGRelativeAltitudeReadEncoder
};
typedef struct {
    const char *name;
    SGRelativeAltitudeReadKind kind;
    _Atomic(IMP) original;
} SGRelativeAltitudeReadEntry;

static SGRelativeAltitudeReadState *SGRelativeAltitudeReadSource(id object) {
    if (!SGRelativeAltitudeHooksReady || object_getClass(object) != SGRelativeAltitudeReadClass) return nil;
    if ((__bridge const void *)object == SGRelativeAltitudeCopySource) return nil;
    return objc_getAssociatedObject(object, &SGRelativeAltitudeReadStateKey);
}

static void SGRelativeAltitudeMarkNativeObject(id object) {
    if (!SGRelativeAltitudeHooksReady || object_getClass(object) != SGRelativeAltitudeReadClass) return;
    @synchronized (object) {
        if (objc_getAssociatedObject(object, &SGRelativeAltitudeReadStateKey)) return;
        SGRelativeAltitudeReadState *state = [SGRelativeAltitudeReadState new];
        objc_setAssociatedObject(object, &SGRelativeAltitudeReadStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static BOOL SGRelativeAltitudeNativeSampleMatches(CMAltitudeData *sample, NSTimeInterval timestamp,
    float altitude, float pressureKPa) {
    // The initializer's float types cannot establish the pressure units.
    if (object_getClass(sample) != SGRelativeAltitudeReadClass || sample.timestamp != timestamp) return NO;
    NSNumber *height = sample.relativeAltitude, *pressure = sample.pressure;
    return [height isKindOfClass:NSNumber.class] && height.floatValue == altitude &&
        [pressure isKindOfClass:NSNumber.class] && pressure.floatValue == pressureKPa;
}

static id SGRelativeAltitudeReadReceiver(id object, SGRelativeAltitudeReadState *state) {
    if (!state) return object;
    @synchronized (state) {
        NSDictionary *rule = SGRule(@"altimeter");
        if (SGModeForRule(rule) == SGModeNative) return object;
        NSDictionary *profile = SGDerivedProfile(SGAltitude, rule);
        if (!state.hasTimestamp) {
            state.timestamp = NSProcessInfo.processInfo.systemUptime;
            state.hasTimestamp = YES;
        }
        if (!state.sample || ![state.profile isEqual:profile]) {
            NSNumber *altitude = profile[@"relativeAltitude"], *pressure = profile[@"pressure"];
            double altitudeValue = altitude.doubleValue, pressurePa = pressure.doubleValue * 1000;
            CMAltitudeData *nativeSample = nil;
            if (fabs(altitudeValue) <= FLT_MAX && pressurePa <= FLT_MAX) {
                float nativeAltitude = (float)altitudeValue, nativePressure = (float)pressurePa;
                // The native getter converts the stored pressure back to float kPa.
                float pressureKPa = nativePressure / 1000.0f;
                if ((nativeAltitude != 0 || altitudeValue == 0) && pressureKPa > 0) {
                    nativeSample = SGRelativeAltitudeNativeInitializer([SGRelativeAltitudeReadClass alloc],
                        SGRelativeAltitudeInitializerSelector, state.timestamp, nativePressure, nativeAltitude);
                    if (!SGRelativeAltitudeNativeSampleMatches(nativeSample, state.timestamp, nativeAltitude, pressureKPa))
                        nativeSample = nil;
                }
            }
            state.sample = nativeSample ?: SGFixedAltitudeSample(altitude, pressure, state.timestamp);
            state.profile = profile;
        }
        return state.sample;
    }
}

static id SGRelativeAltitudeReadCopy(id object, SEL selector, NSZone *zone) __attribute__((ns_returns_retained));
static id SGRelativeAltitudeReadCopy(id object, SEL selector, NSZone *zone) {
    SGRelativeAltitudeCopier original = (SGRelativeAltitudeCopier)
        atomic_load_explicit(&SGRelativeAltitudeCopyOriginal, memory_order_acquire);
    SGRelativeAltitudeReadState *state = SGRelativeAltitudeReadSource(object);
    if (!state) return original(object, selector, zone);
    // CMLogItem's copier calls the timestamp getter. Keep the original time
    // and the pressure backing that Core Motion copies without converting units.
    const void *previous = SGRelativeAltitudeCopySource;
    SGRelativeAltitudeCopySource = (__bridge const void *)object;
    id copy;
    @try { copy = original(object, selector, zone); }
    @finally { SGRelativeAltitudeCopySource = previous; }
    if (object_getClass(copy) == SGRelativeAltitudeReadClass)
        objc_setAssociatedObject(copy, &SGRelativeAltitudeReadStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return copy;
}

static id SGRelativeAltitudeReadBacking(id object, SEL selector, NSString *key) {
    id (*original)(id, SEL, NSString *) = (id (*)(id, SEL, NSString *))
        atomic_load_explicit(&SGRelativeAltitudeValueForKeyOriginal, memory_order_acquire);
    SGRelativeAltitudeReadState *state = SGRelativeAltitudeReadSource(object);
    if (!state) return original(object, selector, key);

    NSUInteger keyCount = sizeof(SGRelativeAltitudeBackingKeys) / sizeof(*SGRelativeAltitudeBackingKeys);
    NSUInteger index = 0;
    while (index < keyCount && ![key isEqualToString:SGRelativeAltitudeBackingKeys[index].key]) index++;
    if (index == keyCount) return original(object, selector, key);
    Ivar backing = SGRelativeAltitudeBackingKeys[index].ivar;
    if (!backing) return original(object, selector, key);

    id receiver = SGRelativeAltitudeReadReceiver(object, state);
    if (receiver == object) {
        id value = original(object, selector, key);
        receiver = SGRelativeAltitudeReadReceiver(object, state);
        if (receiver == object) return value;
    }
    if (object_getClass(receiver) != SGRelativeAltitudeReadClass) return nil;
    SGRelativeAltitudeCopier copyOriginal = (SGRelativeAltitudeCopier)
        atomic_load_explicit(&SGRelativeAltitudeCopyOriginal, memory_order_acquire);
    id copy = copyOriginal(receiver, @selector(copyWithZone:), NULL);
    // Keep the cached replacement's backing private even if the native copier aliases it.
    if (copy == receiver || object_getClass(copy) != SGRelativeAltitudeReadClass) return nil;
    id sourceBacking = object_getIvar(receiver, backing);
    id copiedBacking = object_getIvar(copy, backing);
    if (!sourceBacking || !copiedBacking || copiedBacking == sourceBacking) return nil;
    id value = original(copy, selector, key);
    return value == copiedBacking ? value : nil;
}

static id SGRelativeAltitudeArchiveReplacement(id object, SEL selector, NSKeyedArchiver *archiver) {
    SGRelativeAltitudeReadState *state = SGRelativeAltitudeReadSource(object);
    if (state) {
        id receiver = SGRelativeAltitudeReadReceiver(object, state);
        if (object_getClass(receiver) == SGFixedAltitudeData.class) return receiver;
    }
    id (*original)(id, SEL, NSKeyedArchiver *) = (id (*)(id, SEL, NSKeyedArchiver *))
        atomic_load_explicit(&SGRelativeAltitudeArchiveOriginal, memory_order_acquire);
    return original(object, selector, archiver);
}

static IMP SGRelativeAltitudeReadReplacement(SGRelativeAltitudeReadEntry *entry) {
    SEL selector = sel_registerName(entry->name);
    _Atomic(IMP) *slot = &entry->original;
    if (entry->kind == SGRelativeAltitudeReadDouble) return imp_implementationWithBlock(^double(id object) {
        double (*original)(id, SEL) = (double (*)(id, SEL))atomic_load_explicit(slot, memory_order_acquire);
        SGRelativeAltitudeReadState *state = SGRelativeAltitudeReadSource(object);
        if (!state) return original(object, selector);
        id receiver = SGRelativeAltitudeReadReceiver(object, state);
        if (receiver == object) {
            double value = original(object, selector);
            receiver = SGRelativeAltitudeReadReceiver(object, state);
            if (receiver == object) return value;
        }
        return object_getClass(receiver) == SGFixedAltitudeData.class ? ((double (*)(id, SEL))objc_msgSend)(receiver, selector) :
            original(receiver, selector);
    });
    if (entry->kind == SGRelativeAltitudeReadEncoder) return imp_implementationWithBlock(^(id object, NSCoder *coder) {
        void (*original)(id, SEL, id) = (void (*)(id, SEL, id))atomic_load_explicit(slot, memory_order_acquire);
        SGRelativeAltitudeReadState *state = SGRelativeAltitudeReadSource(object);
        id receiver = SGRelativeAltitudeReadReceiver(object, state);
        if (object_getClass(receiver) == SGFixedAltitudeData.class) {
            // This encoder already selected the native class envelope. Keyed
            // archiving can select the fixed subclass before choosing its format.
            [coder failWithError:[NSError errorWithDomain:NSCocoaErrorDomain code:NSCoderInvalidValueError
                userInfo:@{NSLocalizedDescriptionKey: @"This height reading cannot be saved in its original format."}]];
            return;
        }
        original(receiver, selector, coder);
    });
    BOOL debug = entry->kind == SGRelativeAltitudeReadDebugDescription;
    return imp_implementationWithBlock(^id(id object) {
        id (*original)(id, SEL) = (id (*)(id, SEL))atomic_load_explicit(slot, memory_order_acquire);
        SGRelativeAltitudeReadState *state = SGRelativeAltitudeReadSource(object);
        if (!state) return original(object, selector);
        id receiver = SGRelativeAltitudeReadReceiver(object, state);
        if (receiver == object) {
            id value = original(object, selector);
            receiver = SGRelativeAltitudeReadReceiver(object, state);
            if (receiver == object) return value;
        }
        if (debug) return [receiver description];
        return object_getClass(receiver) == SGFixedAltitudeData.class ? ((id (*)(id, SEL))objc_msgSend)(receiver, selector) :
            original(receiver, selector);
    });
}

static void SGInstallRelativeAltitudeReadHooks(BOOL delivery) {
    NSMutableArray<NSString *> *entries = [NSMutableArray array];
    Class sample = NSClassFromString(@"CMAltitudeData"), logItem = NSClassFromString(@"CMLogItem");
    const char *object[] = {@encode(id)}, *zone[] = {@encode(NSZone *)};
    static SGRelativeAltitudeReadEntry methods[] = {
        {"relativeAltitude", SGRelativeAltitudeReadObject},
        {"pressure", SGRelativeAltitudeReadObject},
        {"timestamp", SGRelativeAltitudeReadDouble},
        {"description", SGRelativeAltitudeReadDescription},
        {"debugDescription", SGRelativeAltitudeReadDebugDescription},
        {"encodeWithCoder:", SGRelativeAltitudeReadEncoder}
    };
    SEL initializer = sel_registerName("initWithTimestamp:pressure:relativeAltitude:");
    Method constructor = class_getInstanceMethod(sample, initializer);
    const void *classImage = SGDerivedCoreMotionAddressImage((__bridge const void *)sample);
    BOOL ready = delivery && classImage && logItem &&
        class_getSuperclass(sample) == logItem && class_getSuperclass(logItem) == NSObject.class &&
        SGDerivedCoreMotionAddressImage((__bridge const void *)logItem) == classImage &&
        SGDerivedCoreMotionOwnMethod(sample, initializer, constructor, classImage) &&
        !strcmp(method_getTypeEncoding(constructor), "@32@0:8d16f24f28");
    SEL archiveSelector = @selector(replacementObjectForKeyedArchiver:);
    Method archive = class_getInstanceMethod(sample, archiveSelector);
    ready = ready &&
        SGDerivedMethodHasABI(archive, @encode(id), 1, object) &&
        archive == class_getInstanceMethod(NSObject.class, archiveSelector) &&
        SGDerivedUsesNSObjectArchive(sample, archive) &&
        class_getMethodImplementation(SGFixedAltitudeData.class, @selector(classForKeyedArchiver)) ==
            class_getMethodImplementation(NSObject.class, @selector(classForKeyedArchiver)) &&
        class_getMethodImplementation(SGFixedAltitudeData.class, @selector(classForCoder)) ==
            class_getMethodImplementation(NSObject.class, @selector(classForCoder));
    const struct { Class owner; const char *name; const char *result; NSUInteger count; const char **arguments; } nativeMethods[] = {
        {sample, "relativeAltitude", @encode(id), 0, NULL}, {sample, "pressure", @encode(id), 0, NULL},
        {logItem, "timestamp", @encode(NSTimeInterval), 0, NULL}, {sample, "description", @encode(id), 0, NULL},
        {NSObject.class, "debugDescription", @encode(id), 0, NULL}, {sample, "encodeWithCoder:", @encode(void), 1, object},
        {sample, "copyWithZone:", @encode(id), 1, zone}
    };
    for (NSUInteger i = 0; ready && i < sizeof(nativeMethods) / sizeof(nativeMethods[0]); i++) {
        SEL selector = sel_registerName(nativeMethods[i].name);
        Method method = class_getInstanceMethod(sample, selector);
        Class owner = nativeMethods[i].owner;
        ready = SGDerivedMethodHasABI(method, nativeMethods[i].result, nativeMethods[i].count, nativeMethods[i].arguments) &&
            method == class_getInstanceMethod(owner, selector) &&
            (owner == NSObject.class || SGDerivedCoreMotionOwnMethod(owner, selector, method, classImage));
    }
    if (!ready) {
        SGRegisterModule(@"altimeterRelativeRead", @"unavailable", @[@"Retained relative-altitude reads require the delivery hooks and native sample methods"]);
        return;
    }
    SGRelativeAltitudeInitializerSelector = initializer;
    SGRelativeAltitudeNativeInitializer = (SGRelativeAltitudeInitializer)class_getMethodImplementation(sample, initializer);
    BOOL complete = SGInstallDerivedPublishedHook(sample, class_getInstanceMethod(sample, @selector(copyWithZone:)),
        (IMP)SGRelativeAltitudeReadCopy, &SGRelativeAltitudeCopyOriginal);
    NSUInteger installed = complete ? 1 : 0;
    [entries addObject:complete ? @"copyWithZone: (native backing and source tracking)" : @"copyWithZone: not installed"];
    // If the archive replacement cannot attach, the native-format encoder
    // still refuses fixed values it cannot represent.
    BOOL archiveInstalled = SGInstallDerivedPublishedHook(sample, archive,
        (IMP)SGRelativeAltitudeArchiveReplacement, &SGRelativeAltitudeArchiveOriginal);
    if (archiveInstalled) installed++;
    [entries addObject:archiveInstalled ? @"Keyed archiving preserves fixed values outside the native format" : @"Keyed archive replacement not installed"];
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
        SGRelativeAltitudeReadEntry *entry = &methods[i];
        IMP replacement = SGRelativeAltitudeReadReplacement(entry);
        Method method = class_getInstanceMethod(sample, sel_registerName(entry->name));
        BOOL connected = replacement && SGInstallDerivedPublishedHook(sample, method, replacement, &entry->original);
        if (!connected && replacement) imp_removeBlock(replacement);
        if (connected) installed++;
        complete = complete && connected;
        [entries addObject:[NSString stringWithFormat:@"%s%@", entry->name, connected ? @"" : @": not installed"]];
    }
    SEL valueForKey = @selector(valueForKey:), directIvars = @selector(accessInstanceVariablesDirectly);
    Method valueMethod = class_getInstanceMethod(sample, valueForKey);
    Method accessMethod = class_getClassMethod(sample, directIvars);
    BOOL inheritedKVC = complete && SGDerivedMethodHasABI(valueMethod, @encode(id), 1, object) &&
        valueMethod == class_getInstanceMethod(NSObject.class, valueForKey) &&
        accessMethod == class_getClassMethod(NSObject.class, directIvars);
    BOOL structuralKeys = NO;
    if (inheritedKVC && SGDerivedFoundationDirectKVC(sample, valueMethod, accessMethod)) {
        for (NSUInteger i = 0; i < sizeof(SGRelativeAltitudeBackingKeys) / sizeof(*SGRelativeAltitudeBackingKeys); i++) {
            const char *field = SGRelativeAltitudeBackingKeys[i].field;
            Class owner = SGRelativeAltitudeBackingKeys[i].fromLogItem ? logItem : sample;
            Ivar ivar = class_getInstanceVariable(owner, field);
            const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
            if (!type || type[0] != '@' || (type[1] && type[1] != '"') ||
                ivar == class_getInstanceVariable(class_getSuperclass(owner), field) ||
                !SGDerivedDirectKeyMatches(sample, SGRelativeAltitudeBackingKeys[i].key, ivar, class_getInstanceMethod)) continue;
            SGRelativeAltitudeBackingKeys[i].ivar = ivar;
            structuralKeys = YES;
        }
    }
    BOOL backingInstalled = structuralKeys &&
        SGInstallDerivedPublishedHook(sample, valueMethod, (IMP)SGRelativeAltitudeReadBacking,
            &SGRelativeAltitudeValueForKeyOriginal);
    if (backingInstalled) installed++;
    if (complete) SGRelativeAltitudeReadClass = sample;
    SGRelativeAltitudeHooksReady = complete;
    [entries addObject:backingInstalled ? @"Additional saved height, pressure and time readings follow the current fixed values" :
        @"Additional saved height readings unavailable"];
    if (complete) [entries addObject:@"Retained samples use the Core Motion class and native method contract"];
    [entries addObject:SGRelativeAltitudeHooksReady ? @"Exact native relative-altitude samples at intercepted CMAltimeter delivery boundaries and their copies are tracked" : @"Source tracking is inactive because the complete read and delivery surface is not connected"];
    [entries addObject:@"Fixed rereads use current height and pressure values with a stable synthetic timestamp shared by copies; original backing is unchanged"];
    [entries addObject:@"Direct synthetic samples, other sources, subclasses, decoded objects and previously exported values remain outside this tracking"];
    SGRegisterModule(@"altimeterRelativeRead", installed ? @"partial" : @"unavailable", entries);
}

@interface SGPedometerReadState : NSObject
@property(nonatomic, copy) NSDate *start;
@property(nonatomic, copy) NSDate *end;
@property(nonatomic, copy) NSDictionary *profile;
@property(nonatomic, strong) CMPedometerData *fixed;
@end
@implementation SGPedometerReadState
@end

static Class SGPedometerReadClass;
static atomic_bool SGPedometerReadReady;
static char SGPedometerReadStateKey;
static _Atomic(IMP) SGPedometerReadCopyPredecessor, SGPedometerReadEncodePredecessor, SGPedometerReadArchivePredecessor;
static _Thread_local const void *SGPedometerReadCopySource;
static SGFunctionRange SGPedometerCopyRange;
static BOOL SGPedometerIsNativeCopyRead(id object, const void *caller);

static SGPedometerReadState *SGPedometerReadSource(id object) {
    if (!atomic_load_explicit(&SGPedometerReadReady, memory_order_acquire) ||
        object_getClass(object) != SGPedometerReadClass) return nil;
    return objc_getAssociatedObject(object, &SGPedometerReadStateKey);
}

static void SGPedometerMarkNativeObject(id object, NSDate *start, NSDate *end) {
    if (!atomic_load_explicit(&SGPedometerReadReady, memory_order_acquire) ||
        object_getClass(object) != SGPedometerReadClass) return;
    @synchronized (object) {
        if (SGPedometerReadSource(object)) return;
        SGPedometerReadState *state = [SGPedometerReadState new];
        state.start = start;
        // Use the requested dates or the callback time, as in the fixed stream.
        state.end = end ?: NSDate.date;
        objc_setAssociatedObject(object, &SGPedometerReadStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static CMPedometerData *SGPedometerFixedReading(SGPedometerReadState *state) {
    if (!state) return nil;
    @synchronized (state) {
        // Copies share this cache and may wait while a new rule is published.
        NSDictionary *rule = SGRule(@"pedometer");
        if (SGModeForRule(rule) != SGModeSpoof) return nil;
        NSDictionary *profile = SGDerivedProfile(SGSteps, rule);
        if (!state.fixed || ![state.profile isEqual:profile]) {
            state.fixed = SGDerivedSample(SGSteps, profile, state.start, state.end, NO);
            state.profile = profile;
        }
        return state.fixed;
    }
}

typedef id (*SGPedometerNativeCopier)(id, SEL, NSZone *) __attribute__((ns_returns_retained));
static id SGPedometerReadCopy(id object, SEL selector, NSZone *zone) __attribute__((ns_returns_retained));
static id SGPedometerReadCopy(id object, SEL selector, NSZone *zone) {
    IMP predecessor = atomic_load_explicit(&SGPedometerReadCopyPredecessor, memory_order_acquire);
    SGPedometerNativeCopier original = (SGPedometerNativeCopier)predecessor;
    SGPedometerReadState *state = SGPedometerReadSource(object);
    if (!state) return original(object, selector, zone);
    // If the native copy reads through a getter, keep its backing independent
    // of the current fixed rule so that the copy can still restore its own values.
    const void *previous = SGPedometerReadCopySource;
    SGPedometerReadCopySource = (__bridge const void *)object;
    id copy;
    @try { copy = original(object, selector, zone); }
    @finally { SGPedometerReadCopySource = previous; }
    if (object_getClass(copy) == SGPedometerReadClass)
        objc_setAssociatedObject(copy, &SGPedometerReadStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return copy;
}

typedef struct {
    const char *name;
    SEL selector;
    _Atomic(IMP) predecessor;
} SGPedometerPublicRead;

static SGPedometerPublicRead SGPedometerPublicReads[] = {
    {"startDate"}, {"endDate"}, {"numberOfSteps"}, {"distance"}, {"floorsAscended"}, {"floorsDescended"},
    {"currentPace"}, {"currentCadence"}, {"averageActivePace"}, {"description"}, {"debugDescription"},
};

static id SGPedometerReadPublic(id object, SEL selector) {
    SGPedometerPublicRead *entry = SGPedometerPublicReads;
    while (entry->selector != selector) entry++;
    IMP predecessor = atomic_load_explicit(&entry->predecessor, memory_order_acquire);
    id (*original)(id, SEL) = (id (*)(id, SEL))predecessor;
    if (SGPedometerIsNativeCopyRead(object, __builtin_return_address(0))) return original(object, selector);
    SGPedometerReadState *state = SGPedometerReadSource(object);
    CMPedometerData *fixed = SGPedometerFixedReading(state);
    if (fixed) return ((id (*)(id, SEL))[fixed methodForSelector:selector])(fixed, selector);
    id value = original(object, selector);
    fixed = SGPedometerFixedReading(state);
    return fixed ? ((id (*)(id, SEL))[fixed methodForSelector:selector])(fixed, selector) : value;
}

static id SGPedometerArchiveReplacement(id object, SEL selector, NSKeyedArchiver *archiver) {
    SGPedometerReadState *state = SGPedometerReadSource(object);
    CMPedometerData *fixed = SGPedometerFixedReading(state);
    if (fixed) return fixed;
    IMP predecessor = atomic_load_explicit(&SGPedometerReadArchivePredecessor, memory_order_acquire);
    id replacement = ((id (*)(id, SEL, id))predecessor)(object, selector, archiver);
    return SGPedometerFixedReading(state) ?: replacement;
}

static BOOL SGPedometerReadProtected(id object) {
    return SGPedometerReadSource(object) && SGCurrentMode(@"pedometer") == SGModeSpoof;
}

static void SGPedometerReadEncode(id object, SEL selector, NSCoder *coder) {
    if (SGPedometerReadProtected(object)) {
        // The native format cannot represent the full range of fixed counts.
        [coder failWithError:[NSError errorWithDomain:NSCocoaErrorDomain code:NSCoderInvalidValueError
            userInfo:@{NSLocalizedDescriptionKey: @"This reading cannot be saved in its original format while step protection is on."}]];
        return;
    }
    IMP predecessor = atomic_load_explicit(&SGPedometerReadEncodePredecessor, memory_order_acquire);
    ((void (*)(id, SEL, NSCoder *))predecessor)(object, selector, coder);
}

typedef struct {
    const char *name;
    const char *result;
    SEL selector;
    _Atomic(IMP) predecessor;
} SGPedometerPrivateRead;

static SGPedometerPrivateRead SGPedometerPrivateReads[] = {
    {"firstStepTime", @encode(id)}, {"activeTime", @encode(id)}, {"sourceId", @encode(id)},
    {"numberOfPushes", @encode(id)}, {"workoutType", @encode(id)}, {"elevationAscended", @encode(id)},
    {"elevationDescended", @encode(id)}, {"distanceSource", @encode(id)}, {"recordId", @encode(NSInteger)},
    {"isOdometerDistance", @encode(BOOL)}, {"isOdometerPace", @encode(BOOL)}
};

static uintptr_t SGPedometerCallAddress(const void *address) {
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_return_address);
#endif
    return address ? (uintptr_t)address - 1 : 0;
}

static BOOL SGPedometerCallInRange(uintptr_t address, SGFunctionRange range) {
    return range.begin && address >= range.begin && address < range.end;
}

static BOOL SGPedometerIsNativeCopyRead(id object, const void *caller) {
    // A field copier can call back into App code. Only direct reads by the
    // sample copier itself see the original backing.
    return SGPedometerReadCopySource == (__bridge const void *)object &&
        SGPedometerCallInRange(SGPedometerCallAddress(caller), SGPedometerCopyRange);
}

// Foundation dispatches getter-backed keys to these same methods and boxes
// their results. Only the native copier reading its own source needs raw values.
#define SG_PEDOMETER_PRIVATE_READ(name, type, empty) \
    static type name(id object, SEL selector) { \
        SGPedometerPrivateRead *entry = SGPedometerPrivateReads; \
        while (entry->selector != selector) entry++; \
        IMP predecessor = atomic_load_explicit(&entry->predecessor, memory_order_acquire); \
        type (*original)(id, SEL) = (type (*)(id, SEL))predecessor; \
        if (!SGPedometerReadSource(object) || SGPedometerIsNativeCopyRead(object, __builtin_return_address(0))) \
            return original(object, selector); \
        if (SGCurrentMode(@"pedometer") == SGModeSpoof) return empty; \
        type value = original(object, selector); \
        return SGCurrentMode(@"pedometer") == SGModeSpoof ? empty : value; \
    }
SG_PEDOMETER_PRIVATE_READ(SGPedometerReadPrivateObject, id, nil)
SG_PEDOMETER_PRIVATE_READ(SGPedometerReadPrivateInteger, NSInteger, 0)
SG_PEDOMETER_PRIVATE_READ(SGPedometerReadPrivateBoolean, BOOL, NO)
#undef SG_PEDOMETER_PRIVATE_READ

static _Atomic(IMP) SGPedometerValueForKeyPredecessor;

static id SGPedometerReadPrivateKey(id object, SEL selector, NSString *key) {
    IMP predecessor = atomic_load_explicit(&SGPedometerValueForKeyPredecessor, memory_order_acquire);
    id (*original)(id, SEL, NSString *) = (id (*)(id, SEL, NSString *))predecessor;
    SGPedometerReadState *source = SGPedometerReadSource(object);
    NSString *fixedKey = source && key ? SGPedometerFixedKeys()[key] : nil;
    if (!fixedKey || SGPedometerIsNativeCopyRead(object, __builtin_return_address(0)))
        return original(object, selector, key);

    CMPedometerData *fixed = SGPedometerFixedReading(source);
    if (fixed) return fixedKey.length ? [fixed valueForKey:fixedKey] : nil;
    id value = original(object, selector, key);
    fixed = SGPedometerFixedReading(source);
    if (!fixed) return value;
    return fixedKey.length ? [fixed valueForKey:fixedKey] : nil;
}

// Foundation uses the ivar directly for these keys, bypassing the getters.
static const struct { const char *name; const char *type; const char *fixedKey; } SGPedometerBackingFields[] = {
    {"fStartDate", "@\"NSDate\"", "startDate"}, {"fEndDate", "@\"NSDate\"", "endDate"},
    {"fNumberOfSteps", "@\"NSNumber\"", "numberOfSteps"}, {"fDistance", "@\"NSNumber\"", "distance"},
    {"fFloorsAscended", "@\"NSNumber\"", "floorsAscended"}, {"fFloorsDescended", "@\"NSNumber\"", "floorsDescended"},
    {"fCurrentPace", "@\"NSNumber\"", "currentPace"}, {"fCurrentCadence", "@\"NSNumber\"", "currentCadence"},
    {"fRecordId", "@\"NSNumber\"", ""}, {"fFirstStepTime", "@\"NSDate\"", ""},
    {"fActiveTime", "@\"NSNumber\"", ""}, {"fSourceId", "@\"NSUUID\"", ""},
    {"fIsOdometerDistance", "@\"NSNumber\"", ""}, {"fIsOdometerPace", "@\"NSNumber\"", ""},
    {"fNumberOfPushes", "@\"NSNumber\"", ""}, {"fWorkoutType", "@\"NSNumber\"", ""},
    {"fElevationAscended", "@\"NSNumber\"", ""}, {"fElevationDescended", "@\"NSNumber\"", ""},
    {"fDistanceSource", "@\"NSNumber\"", ""}
};

static Method SGPedometerDirectKVCMethod(Class sample) {
    SEL valueForKey = @selector(valueForKey:), direct = @selector(accessInstanceVariablesDirectly);
    Method valueMethod = class_getInstanceMethod(sample, valueForKey);
    Method access = class_getClassMethod(sample, direct);
    const char *object[] = {@encode(id)};
    if (!SGDerivedMethodHasABI(valueMethod, @encode(id), 1, object) ||
        valueMethod != class_getInstanceMethod(NSObject.class, valueForKey) ||
        access != class_getClassMethod(NSObject.class, direct) ||
        !SGDerivedFoundationDirectKVC(sample, valueMethod, access)) return NULL;
    return valueMethod;
}

static NSDictionary<NSString *, NSString *> *SGPedometerFixedKeys(void) {
    static NSDictionary<NSString *, NSString *> *fixedKeys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class sample = CMPedometerData.class;
        if (class_getSuperclass(sample) != NSObject.class || !SGDerivedCoreMotionAddressImage((__bridge const void *)sample) ||
            !SGPedometerDirectKVCMethod(sample)) return;

        NSMutableDictionary<NSString *, NSString *> *keys = [NSMutableDictionary new];
        for (NSUInteger i = 0; i < sizeof(SGPedometerBackingFields) / sizeof(*SGPedometerBackingFields); i++) {
            const char *name = SGPedometerBackingFields[i].name;
            Ivar ivar = class_getInstanceVariable(sample, name);
            if (!ivar || ivar == class_getInstanceVariable(NSObject.class, name) ||
                strcmp(ivar_getTypeEncoding(ivar), SGPedometerBackingFields[i].type)) continue;
            NSString *key = @(name);
            if (SGDerivedDirectKeyMatches(sample, key, ivar, class_getInstanceMethod))
                keys[key] = @(SGPedometerBackingFields[i].fixedKey);
        }
        fixedKeys = [keys copy];
    });
    return fixedKeys;
}

static void SGInstallPedometerPrivateReads(Class sample, const void *classImage,
                                           NSMutableArray<NSString *> *entries) {
    NSUInteger count = sizeof(SGPedometerPrivateReads) / sizeof(*SGPedometerPrivateReads), installed = 0;
    for (NSUInteger i = 0; i < count; i++) {
        SGPedometerPrivateRead *entry = &SGPedometerPrivateReads[i];
        SEL selector = sel_registerName(entry->name);
        Method method = class_getInstanceMethod(sample, selector);
        if (!SGDerivedMethodHasABI(method, entry->result, 0, NULL) ||
            !SGDerivedCoreMotionOwnMethod(sample, selector, method, classImage)) continue;
        entry->selector = selector;
        IMP replacement = !strcmp(entry->result, @encode(id)) ? (IMP)SGPedometerReadPrivateObject :
            (!strcmp(entry->result, @encode(NSInteger)) ? (IMP)SGPedometerReadPrivateInteger : (IMP)SGPedometerReadPrivateBoolean);
        if (SGInstallDerivedPublishedHook(sample, method, replacement, &entry->predecessor)) installed++;
    }
    [entries addObject:[NSString stringWithFormat:@"%lu of %lu additional step getters use the fixed sample's empty fields",
        (unsigned long)installed, (unsigned long)count]];

    NSDictionary<NSString *, NSString *> *fixedKeys = SGPedometerFixedKeys();
    Method valueMethod = SGPedometerDirectKVCMethod(sample);
    NSUInteger coveredKeys = 0;
    if (fixedKeys.count && valueMethod && SGInstallDerivedPublishedHook(sample, valueMethod,
        (IMP)SGPedometerReadPrivateKey, &SGPedometerValueForKeyPredecessor)) coveredKeys = fixedKeys.count;
    [entries addObject:[NSString stringWithFormat:@"%lu of %lu alternate backing keys follow step protection",
        (unsigned long)coveredKeys, (unsigned long)(sizeof(SGPedometerBackingFields) / sizeof(*SGPedometerBackingFields))]];
}

static void SGInstallPedometerReadHooks(BOOL delivery) {
    Class sample = NSClassFromString(@"CMPedometerData");
    const char *zone[] = {@encode(NSZone *)}, *object[] = {@encode(id)};
    Method copy = class_getInstanceMethod(sample, @selector(copyWithZone:));
    Method encode = class_getInstanceMethod(sample, @selector(encodeWithCoder:));
    Method archive = class_getInstanceMethod(sample, @selector(replacementObjectForKeyedArchiver:));
    const char *path = sample ? class_getImageName(sample) : NULL;
    const void *classImage = path && !strcmp(path, SGDerivedCoreMotionPath) ?
        SGDerivedCoreMotionAddressImage((__bridge const void *)sample) : NULL;
    BOOL ready = classImage && delivery && class_getSuperclass(sample) == NSObject.class &&
        SGDerivedMethodHasABI(copy, @encode(id), 1, zone) &&
        SGDerivedCoreMotionOwnMethod(sample, @selector(copyWithZone:), copy, classImage) &&
        SGDerivedMethodHasABI(encode, @encode(void), 1, object) &&
        SGDerivedCoreMotionOwnMethod(sample, @selector(encodeWithCoder:), encode, classImage) &&
        SGDerivedMethodHasABI(archive, @encode(id), 1, object) &&
        archive == class_getInstanceMethod(NSObject.class, @selector(replacementObjectForKeyedArchiver:)) &&
        SGDerivedUsesNSObjectArchive(sample, archive) &&
        class_getMethodImplementation(SGFixedPedometerData.class, @selector(classForKeyedArchiver)) ==
            class_getMethodImplementation(NSObject.class, @selector(classForKeyedArchiver)) &&
        class_getMethodImplementation(SGFixedPedometerData.class, @selector(classForCoder)) ==
            class_getMethodImplementation(NSObject.class, @selector(classForCoder));
    if (ready) {
        const void *address = SGDerivedMethodAddress(copy);
        ready = SGResolveFunctionRanges(classImage, &address, &SGPedometerCopyRange, 1);
    }
    for (NSUInteger i = 0; ready && i < sizeof(SGPedometerPublicReads) / sizeof(*SGPedometerPublicReads); i++) {
        SEL selector = sel_registerName(SGPedometerPublicReads[i].name);
        Method method = class_getInstanceMethod(sample, selector);
        BOOL nativeOwner = (selector == @selector(debugDescription) &&
            method == class_getInstanceMethod(NSObject.class, selector)) ||
            SGDerivedCoreMotionOwnMethod(sample, selector, method, classImage);
        ready = nativeOwner && SGDerivedMethodHasABI(method, @encode(id), 0, NULL);
        SGPedometerPublicReads[i].selector = selector;
    }
    if (ready) {
        ready = SGInstallDerivedPublishedHook(sample, copy, (IMP)SGPedometerReadCopy, &SGPedometerReadCopyPredecessor) &&
            SGInstallDerivedPublishedHook(sample, encode, (IMP)SGPedometerReadEncode, &SGPedometerReadEncodePredecessor) &&
            SGInstallDerivedPublishedHook(sample, archive, (IMP)SGPedometerArchiveReplacement, &SGPedometerReadArchivePredecessor);
    }
    for (NSUInteger i = 0; ready && i < sizeof(SGPedometerPublicReads) / sizeof(*SGPedometerPublicReads); i++) {
        SGPedometerPublicRead *entry = &SGPedometerPublicReads[i];
        Method method = class_getInstanceMethod(sample, entry->selector);
        ready = SGInstallDerivedPublishedHook(sample, method, (IMP)SGPedometerReadPublic, &entry->predecessor);
    }
    if (!ready) {
        SGRegisterModule(@"pedometerRead", @"unavailable", @[@"Saved step readings require native Core Motion methods and delivery hooks"]);
        return;
    }
    NSMutableArray<NSString *> *entries = [@[
        @"Saved native step readings and their copies use current fixed values and the same period",
        @"Keyed archiving can save the fixed reading; direct native encoding is blocked while protected"
    ] mutableCopy];
    SGInstallPedometerPrivateReads(sample, classImage, entries);
    SGPedometerReadClass = sample;
    atomic_store_explicit(&SGPedometerReadReady, true, memory_order_release);
    SGRegisterModule(@"pedometerRead", @"partial", entries);
}

@interface SGActivityReadState : NSObject
@property(nonatomic, copy) NSDate *start;
@property(nonatomic, copy) NSDictionary *profile;
@property(nonatomic, strong) CMMotionActivity *fixed;
@end
@implementation SGActivityReadState
@end

static Class SGActivityReadClass;
static _Atomic(BOOL) SGActivityReadReady;
static char SGActivityReadStateKey;
static _Thread_local __unsafe_unretained id SGActivityCopySource;
static _Atomic(IMP) SGActivityCopyOriginal, SGActivityEncodeOriginal, SGActivityArchiveReplacementOriginal;

static SGActivityReadState *SGActivityReadSource(id object) {
    if (!SGActivityReadReady || object_getClass(object) != SGActivityReadClass) return nil;
    return objc_getAssociatedObject(object, &SGActivityReadStateKey);
}

static void SGActivityMarkNativeObject(id object, NSDate *requestedStart) {
    if (!SGActivityReadReady || object_getClass(object) != SGActivityReadClass) return;
    @synchronized (object) {
        if (SGActivityReadSource(object)) return;
        SGActivityReadState *state = [SGActivityReadState new];
        // Live callbacks do not carry the query window. Capture the native
        // activity's own start date before a later protected reread replaces
        // it with a synthetic sample. Historical queries pass their requested
        // start explicitly because that is the stable window boundary shared
        // by their returned objects.
        state.start = requestedStart ?: [object startDate];
        objc_setAssociatedObject(object, &SGActivityReadStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static CMMotionActivity *SGActivityFixedReading(SGActivityReadState *state) {
    if (!state) return nil;
    @synchronized (state) {
        NSDictionary *rule = SGRule(@"activity");
        if (SGModeForRule(rule) == SGModeNative) return nil;
        NSDictionary *profile = SGDerivedProfile(SGActivity, rule);
        if (!state.fixed) {
            // A query uses the requested window. A live sample starts its
            // synthetic timeline on the first protected read.
            state.start = state.start ?: NSDate.date;
            state.fixed = SGDerivedSample(SGActivity, profile, state.start, state.start, NO);
        } else if (![state.profile isEqual:profile]) {
            SGFixedActivity *sample = [SGFixedActivity new];
            sample.sgValues = profile;
            sample.sgStart = state.start;
            sample.sgTimestamp = state.fixed.timestamp;
            state.fixed = sample;
        }
        state.profile = profile;
        return state.fixed;
    }
}

typedef id (*SGActivityNativeCopier)(id, SEL, NSZone *) __attribute__((ns_returns_retained));
static id SGActivityReadCopy(id object, SEL selector, NSZone *zone) __attribute__((ns_returns_retained));
static id SGActivityReadCopy(id object, SEL selector, NSZone *zone) {
    SGActivityNativeCopier original = (SGActivityNativeCopier)
        atomic_load_explicit(&SGActivityCopyOriginal, memory_order_acquire);
    SGActivityReadState *state = SGActivityReadSource(object);
    if (!state) return original(object, selector, zone);
    // CMLogItem's native copy reads timestamp on the source. Preserve the
    // original backing and give the copy the same protected reading state.
    id previousSource = SGActivityCopySource;
    SGActivityCopySource = object;
    id copy;
    @try { copy = original(object, selector, zone); }
    @finally { SGActivityCopySource = previousSource; }
    if (object_getClass(copy) == SGActivityReadClass)
        objc_setAssociatedObject(copy, &SGActivityReadStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return copy;
}

static id SGActivityArchiveReplacement(id object, SEL selector, NSKeyedArchiver *archiver) {
    SGActivityReadState *state = SGActivityReadSource(object);
    CMMotionActivity *fixed = SGActivityFixedReading(state);
    if (fixed) return fixed;
    id (*original)(id, SEL, NSKeyedArchiver *) = (id (*)(id, SEL, NSKeyedArchiver *))
        atomic_load_explicit(&SGActivityArchiveReplacementOriginal, memory_order_acquire);
    id replacement = original(object, selector, archiver);
    return SGActivityFixedReading(state) ?: replacement;
}

static void SGActivityReadEncode(id object, SEL selector, NSCoder *coder) {
    if (SGActivityReadSource(object) && SGCurrentMode(@"activity") != SGModeNative) {
        // A direct encoder has already chosen the native class envelope.
        // Native coding uses a single activity type and cannot encode all
        // combinations of independent flags supported by the fixed object.
        [coder failWithError:[NSError errorWithDomain:NSCocoaErrorDomain code:NSCoderInvalidValueError
            userInfo:@{NSLocalizedDescriptionKey: @"This activity cannot be saved while activity protection is on."}]];
        return;
    }
    void (*original)(id, SEL, NSCoder *) = (void (*)(id, SEL, NSCoder *))
        atomic_load_explicit(&SGActivityEncodeOriginal, memory_order_acquire);
    original(object, selector, coder);
}

typedef struct {
    const char *name;
    const char *result;
    _Atomic(IMP) original;
} SGActivityReadEntry;

#define SG_ACTIVITY_READ_GETTER(type) imp_implementationWithBlock(^type(id object) { \
    type (*native)(id, SEL) = (type (*)(id, SEL))atomic_load_explicit(&entry->original, memory_order_acquire); \
    SGActivityReadState *state = object == SGActivityCopySource ? nil : SGActivityReadSource(object); \
    if (!state) return native(object, selector); \
    CMMotionActivity *fixed = SGActivityFixedReading(state); \
    if (fixed) return ((type (*)(id, SEL))[fixed methodForSelector:selector])(fixed, selector); \
    type value = native(object, selector); \
    fixed = SGActivityFixedReading(state); \
    return fixed ? ((type (*)(id, SEL))[fixed methodForSelector:selector])(fixed, selector) : value; \
})

static IMP SGActivityReadReplacement(SGActivityReadEntry *entry, SEL selector) {
    if (!strcmp(entry->result, @encode(BOOL))) return SG_ACTIVITY_READ_GETTER(BOOL);
    if (!strcmp(entry->result, @encode(CMMotionActivityConfidence))) return SG_ACTIVITY_READ_GETTER(CMMotionActivityConfidence);
    if (!strcmp(entry->result, @encode(NSTimeInterval))) return SG_ACTIVITY_READ_GETTER(NSTimeInterval);
    return SG_ACTIVITY_READ_GETTER(id);
}
#undef SG_ACTIVITY_READ_GETTER

static BOOL SGDerivedCoreMotionMethod(Method method) {
    return SGDerivedCoreMotionMethodImage(method) != NULL;
}

static void SGInstallActivityReadHooks(BOOL delivery) {
    Class sample = NSClassFromString(@"CMMotionActivity");
    static SGActivityReadEntry entries[] = {
        {"startDate", @encode(id)}, {"description", @encode(id)}, {"debugDescription", @encode(id)},
        {"timestamp", @encode(NSTimeInterval)}, {"confidence", @encode(CMMotionActivityConfidence)},
        {"unknown", @encode(BOOL)}, {"stationary", @encode(BOOL)}, {"walking", @encode(BOOL)},
        {"running", @encode(BOOL)}, {"automotive", @encode(BOOL)}, {"cycling", @encode(BOOL)}
    };
    const char *zone[] = {@encode(NSZone *)}, *object[] = {@encode(id)};
    Method copy = class_getInstanceMethod(sample, @selector(copyWithZone:));
    Method encode = class_getInstanceMethod(sample, @selector(encodeWithCoder:));
    Method archive = class_getInstanceMethod(sample, @selector(replacementObjectForKeyedArchiver:));
    const char *path = sample ? class_getImageName(sample) : NULL;
    BOOL ready = path && !strcmp(path, SGDerivedCoreMotionPath) &&
        delivery &&
        SGDerivedMethodHasABI(copy, @encode(id), 1, zone) && SGDerivedCoreMotionMethod(copy) &&
        SGDerivedMethodHasABI(encode, @encode(void), 1, object) && SGDerivedCoreMotionMethod(encode) &&
        SGDerivedMethodHasABI(archive, @encode(id), 1, object) &&
        class_getMethodImplementation(SGFixedActivity.class, @selector(classForKeyedArchiver)) ==
            class_getMethodImplementation(NSObject.class, @selector(classForKeyedArchiver)) &&
        class_getMethodImplementation(SGFixedActivity.class, @selector(classForCoder)) ==
            class_getMethodImplementation(NSObject.class, @selector(classForCoder));
    for (NSUInteger i = 0; ready && i < sizeof(entries) / sizeof(*entries); i++) {
        Method method = class_getInstanceMethod(sample, sel_registerName(entries[i].name));
        ready = SGDerivedMethodHasABI(method, entries[i].result, 0, NULL) &&
            (!strcmp(entries[i].name, "debugDescription") || SGDerivedCoreMotionMethod(method));
    }
    if (ready) {
        ready = SGInstallDerivedPublishedHook(sample, copy, (IMP)SGActivityReadCopy, &SGActivityCopyOriginal) &&
            SGInstallDerivedPublishedHook(sample, encode, (IMP)SGActivityReadEncode, &SGActivityEncodeOriginal) &&
            SGInstallDerivedPublishedHook(sample, archive, (IMP)SGActivityArchiveReplacement, &SGActivityArchiveReplacementOriginal);
    }
    for (NSUInteger i = 0; ready && i < sizeof(entries) / sizeof(*entries); i++) {
        SEL selector = sel_registerName(entries[i].name);
        IMP replacement = SGActivityReadReplacement(&entries[i], selector);
        Method method = class_getInstanceMethod(sample, selector);
        ready = SGInstallDerivedPublishedHook(sample, method, replacement, &entries[i].original);
        if (!ready) imp_removeBlock(replacement);
    }
    if (ready) SGActivityReadClass = sample;
    SGActivityReadReady = ready;
    SGRegisterModule(@"activityRead", ready ? @"partial" : @"unavailable", ready ? @[
        @"Retained native activity samples and their copies hide classification, confidence and original start time",
        @"Keyed archiving can replace the activity with fixed data; direct native encoding is blocked while protected"
    ] : @[@"Retained activity reads require matching delivery, getter, copy and keyed-coding methods"]);
}

static BOOL SGDerivedHasStreamStart(Method method, SGDerivedKind kind) {
    if (kind == SGLegacySteps) {
        const char *arguments[] = {@encode(id), @encode(NSInteger), "@?"};
        return SGDerivedMethodHasABI(method, @encode(void), 3, arguments);
    }
    const char *arguments[] = {@encode(id), "@?"};
    return SGDerivedMethodHasABI(method, @encode(void), 2, arguments);
}

static BOOL SGDerivedDataMethods(SGDerivedKind kind) {
    if (kind == SGLegacySteps) return YES;
    if (kind == SGAbsoluteAltitude) return SGAbsoluteAltitudePrepareSampleClass();
    Class cls = NSClassFromString(kind == SGSteps ? @"CMPedometerData" : (kind == SGAltitude ? @"CMAltitudeData" : @"CMMotionActivity"));
    NSArray *objectGetters = kind == SGSteps ? @[@"startDate", @"endDate", @"numberOfSteps", @"distance", @"floorsAscended", @"floorsDescended", @"currentPace", @"currentCadence", @"averageActivePace"] : (kind == SGAltitude ? @[@"relativeAltitude", @"pressure"] : @[@"startDate"]);
    for (NSString *name in objectGetters) if (!SGDerivedHasMethod(cls, NSSelectorFromString(name), @encode(id), 0)) return NO;
    if (kind != SGSteps && !SGDerivedHasMethod(cls, @selector(timestamp), @encode(NSTimeInterval), 0)) return NO;
    if (kind == SGActivity) {
        if (!SGDerivedHasMethod(cls, @selector(confidence), @encode(CMMotionActivityConfidence), 0)) return NO;
        for (NSString *name in @[@"unknown", @"stationary", @"walking", @"running", @"automotive", @"cycling"])
            if (!SGDerivedHasMethod(cls, NSSelectorFromString(name), @encode(BOOL), 0)) return NO;
    }
    return YES;
}

static void SGInstallPedometerEventHooks(void) {
    SGPedometerEventStates = [NSHashTable weakObjectsHashTable];
    Class cls = NSClassFromString(@"CMPedometer");
    SEL start = @selector(startPedometerEventUpdatesWithHandler:), stop = @selector(stopPedometerEventUpdates);
    Method startMethod = class_getInstanceMethod(cls, start), stopMethod = class_getInstanceMethod(cls, stop);
    const char *arguments[] = {"@?"};
    BOOL lifecycle = SGDerivedMethodHasABI(startMethod, @encode(void), 1, arguments) &&
        SGDerivedHasMethod(cls, stop, @encode(void), 0);
    NSMutableArray *entries = [NSMutableArray array];
    if (lifecycle) {
        BOOL startInstalled = SGInstallDerivedPublishedHook(cls, startMethod, (IMP)SGPedometerEventStart,
            &SGPedometerEventOriginalStart);
        BOOL stopInstalled = SGInstallDerivedPublishedHook(cls, stopMethod, (IMP)SGPedometerEventStop,
            &SGPedometerEventOriginalStop);
        SGPedometerEventHooksReady = startInstalled && stopInstalled;
        if (SGPedometerEventHooksReady) [entries addObjectsFromArray:@[NSStringFromSelector(start), NSStringFromSelector(stop)]];
    }
    SGRegisterModule(@"pedometerEvents", entries.count ? @"partial" : @"unavailable", entries);
}

void SGInstallDerivedMotionHooks(void) {
    SGDerivedStates = [NSHashTable weakObjectsHashTable];
    SGDerivedScheduler = dispatch_queue_create("dev.torrekie.reverie.derived-motion", DISPATCH_QUEUE_SERIAL);
    NSArray *classes = @[@"CMPedometer", @"CMAltimeter", @"CMMotionActivityManager", @"CMStepCounter", @"CMAltimeter"];
    IMP starts[] = {(IMP)SGStepStart, (IMP)SGAltitudeStart, (IMP)SGActivityStart, (IMP)SGLegacyStepStart, (IMP)SGAbsoluteAltitudeStart};
    const char *stepQueryArguments[] = {@encode(id), @encode(id), "@?"};
    const char *queuedQueryArguments[] = {@encode(id), @encode(id), @encode(id), "@?"};
    for (NSUInteger i = 0; i < SGDerivedCount; i++) {
        Class cls = NSClassFromString(classes[i]); NSMutableArray *entries = [NSMutableArray array];
        BOOL altimeter = i == SGAltitude || i == SGAbsoluteAltitude;
        SEL startSelector = SGDerivedStartSelector(i), stopSelector = SGDerivedStopSelector(i);
        Method start = class_getInstanceMethod(cls, startSelector), stop = class_getInstanceMethod(cls, stopSelector);
        BOOL hasStart = SGDerivedHasStreamStart(start, i);
        BOOL fixedDataReady = SGDerivedDataMethods(i);
        // The public start/stop ABI is sufficient to withhold samples. Keep the
        // stricter object lifetime evidence solely on fixed object construction.
        BOOL lifecycle = (i == SGAbsoluteAltitude || fixedDataReady) && hasStart && SGDerivedHasMethod(cls, stopSelector, @encode(void), 0);
        // An installed stop passes through until the start hook is ready to own the same stream.
        BOOL delivery = lifecycle &&
            SGInstallDerivedPublishedHook(cls, stop, (IMP)SGDerivedStop, &SGDerivedOriginalStop[i]) &&
            SGInstallDerivedPublishedHook(cls, start, starts[i], &SGDerivedOriginalStart[i]);
        if (delivery) {
            [entries addObject:NSStringFromSelector(startSelector)];
            [entries addObject:NSStringFromSelector(stopSelector)];
        }
        // Historical queries have their own delivery path and do not start a live stream.
        BOOL queryInstalled = NO;
        if (!altimeter && fixedDataReady) {
            SEL query = i == SGSteps ? @selector(queryPedometerDataFromDate:toDate:withHandler:) :
                (i == SGLegacySteps ? @selector(queryStepCountStartingFrom:to:toQueue:withHandler:) : @selector(queryActivityStartingFromDate:toDate:toQueue:withHandler:));
            IMP queryReplacement = i == SGSteps ? (IMP)SGStepQuery : (i == SGLegacySteps ? (IMP)SGLegacyStepQuery : (IMP)SGActivityQuery);
            Method method = class_getInstanceMethod(cls, query);
            queryInstalled = SGDerivedMethodHasABI(method, @encode(void),
                i == SGSteps ? 3 : 4, i == SGSteps ? stepQueryArguments : queuedQueryArguments) && SGDerivedCoreMotionMethod(method) &&
                SGInstallDerivedPublishedHook(cls, method, queryReplacement, &SGDerivedOriginalQuery[i]);
            if (queryInstalled) [entries addObject:NSStringFromSelector(query)];
        }
        // Connect retained reads before the first managed delivery can mark a sample.
        if (i == SGSteps) SGInstallPedometerReadHooks(delivery || queryInstalled);
        else if (i == SGActivity) SGInstallActivityReadHooks(delivery || queryInstalled);
        else if (i == SGAltitude) SGInstallRelativeAltitudeReadHooks(delivery);
        else if (i == SGAbsoluteAltitude) SGInstallAbsoluteAltitudeReadHooks(delivery);
        SGDerivedStreamReady[i] = delivery;
        SGDerivedQueryReady[i] = queryInstalled;
        if (delivery || queryInstalled) {
            Class meta = object_getClass(cls);
            if (i == SGSteps) {
                for (NSUInteger a = 0; a < 5; a++) {
                    SEL available = sel_registerName(SGStepAvailabilityNames[a]);
                    if (SGDerivedHasMethod(meta, available, @encode(BOOL), 0) &&
                        SGInstallDerivedPublishedHook(meta, class_getInstanceMethod(meta, available),
                            (IMP)SGStepsAvailable, &SGStepAvailability[a])) [entries addObject:NSStringFromSelector(available)];
                }
            } else if (i == SGLegacySteps) {
                SEL available = @selector(isStepCountingAvailable);
                if (SGDerivedHasMethod(meta, available, @encode(BOOL), 0) &&
                    SGInstallDerivedPublishedHook(meta, class_getInstanceMethod(meta, available),
                        (IMP)SGLegacyStepsAvailable, &SGLegacyStepAvailability)) [entries addObject:NSStringFromSelector(available)];
            } else if (i != SGAbsoluteAltitude) {
                SEL available = i == SGAltitude ? @selector(isRelativeAltitudeAvailable) : @selector(isActivityAvailable);
                IMP replacement = i == SGAltitude ? (IMP)SGAltitudeAvailable : (IMP)SGActivityAvailable;
                _Atomic(IMP) *original = i == SGAltitude ? &SGAltitudeAvailability : &SGActivityAvailability;
                if (SGDerivedHasMethod(meta, available, @encode(BOOL), 0) &&
                    SGInstallDerivedPublishedHook(meta, class_getInstanceMethod(meta, available), replacement, original))
                    [entries addObject:NSStringFromSelector(available)];
            }
        }
        NSString *module = i == SGLegacySteps ? @"stepCounter" : (i == SGAbsoluteAltitude ? @"altimeterAbsolute" : SGDerivedModule(i));
        NSString *status = entries.count ? @"partial" : @"unavailable";
        if (i == SGAbsoluteAltitude && delivery && !fixedDataReady) status = @"fixedDataUnavailable";
        SGRegisterModule(module, status, entries);
    }
    SGInstallPedometerEventHooks();
    [[NSNotificationCenter defaultCenter] addObserverForName:@"SGConfigurationDidChange" object:nil queue:nil usingBlock:^(NSNotification *notification) {
        (void)notification;
        NSArray *states; @synchronized (SGDerivedStates) { states = SGDerivedStates.allObjects; }
        for (SGDerivedState *state in states) @synchronized (state) {
            NSString *module = SGDerivedModule(state.kind);
            NSDictionary *rule = SGRule(module);
            SGMode mode = SGModeForRule(rule);
            NSDictionary *profile = mode == SGModeSpoof ? SGDerivedProfile(state.kind, rule) : nil;
            if (mode == SGModeSpoof) for (SGDerivedQuery *query in state.queries.allObjects) if (query.startedNative) SGDerivedScheduleQuery(state, query, profile);
            if (!state.manager) { SGDerivedCancelTimer(state); continue; }
            if (!state.requested) continue;
            if (mode == state.appliedMode && (mode == SGModeNative || [profile isEqual:state.profile])) {
                if (mode == SGModeSpoof && state.deliveryDeferred) SGDerivedEmit(state);
                continue;
            }
            state.generation++; SGDerivedCancelTimer(state);
            if (state.nativeRunning) {
                SGDerivedStopNative(state);
                rule = SGRule(module);
                mode = SGModeForRule(rule);
                profile = mode == SGModeSpoof ? SGDerivedProfile(state.kind, rule) : nil;
            }
            BOOL changedMode = mode != state.appliedMode;
            state.profile = profile; state.appliedMode = mode;
            if (changedMode && state.kind == SGAltitude) state.firstAltitude = YES;
            if (state.kind == SGActivity) state.startDate = NSDate.date;
            if (mode == SGModeSpoof) SGDerivedStartVirtual(state); else SGDerivedStartNative(state);
        }
        NSArray *eventStates; @synchronized (SGPedometerEventStates) { eventStates = SGPedometerEventStates.allObjects; }
        for (SGPedometerEventState *state in eventStates) @synchronized (state) {
            if (!state.manager) {
                state.generation++; state.requested = NO; state.nativeRunning = NO; state.handler = nil;
                continue;
            }
            SGMode mode = SGCurrentMode(@"pedometer");
            if (mode == state.appliedMode) continue;
            state.generation++;
            if (state.nativeRunning) {
                SGPedometerEventStopNative(state);
                mode = SGCurrentMode(@"pedometer");
            }
            state.appliedMode = mode;
            if (state.requested && mode == SGModeNative) SGPedometerEventStartNative(state);
        }
    }];
}
