#import "SGRuntime.h"
#import "SGAppCaller.h"
#import "SGMotionSample.h"
#import "SGMotionAccess.h"
#import "SGFusionAccess.h"
#import "SGPressureDelivery.h"
#import "../Shared/SGFunctionRange.h"
#import "../Shared/SGPhoneMotionSupport.h"
#import <CoreFoundation/CoreFoundation.h>
#import <CoreMotion/CoreMotion.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#include <float.h>
#import <math.h>
#include <stdatomic.h>
#import <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

// Older iPhoneOS SDK headers predate the public source-location enum. The
// runtime getter is still discovered by its ABI, and the default source value
// is zero on those SDKs.
#ifndef CMDeviceMotionSensorLocationDefault
#define CMDeviceMotionSensorLocationDefault 0
#endif

static CMQuaternion SGMotionQuaternion(NSDictionary *rule) {
    double r = [rule[@"roll"] doubleValue] * M_PI / 180, p = [rule[@"pitch"] doubleValue] * M_PI / 180, y = [rule[@"yaw"] doubleValue] * M_PI / 180;
    double cr = cos(r/2), sr = sin(r/2), cp = cos(p/2), sp = sin(p/2), cy = cos(y/2), sy = sin(y/2);
    // Core Motion's pitch/roll/yaw convention is Z-X-Y, with its direction
    // cosine matrix mapping reference coordinates into device coordinates.
    return (CMQuaternion){cr*sp*cy-sr*cp*sy, sr*cp*cy+cr*sp*sy, cr*cp*sy+sr*sp*cy, cr*cp*cy-sr*sp*sy};
}

static BOOL SGMotionSameDirection(NSDictionary *first, NSDictionary *second) {
    return [first[@"roll"] doubleValue] == [second[@"roll"] doubleValue] &&
        [first[@"pitch"] doubleValue] == [second[@"pitch"] doubleValue] &&
        [first[@"yaw"] doubleValue] == [second[@"yaw"] doubleValue];
}

static BOOL SGMotionFrameHasHeading(CMAttitudeReferenceFrame frame) {
    return frame != CMAttitudeReferenceFrameXArbitraryZVertical &&
        frame != CMAttitudeReferenceFrameXArbitraryCorrectedZVertical;
}

// These objects own their values; no undocumented Core Motion ivars are written.
static Class SGMotionSyntheticClass(id object);

@interface SGSyntheticAttitude : CMAttitude
@property(nonatomic) CMQuaternion sgQuaternion;
@property(nonatomic, copy) NSDictionary *sgMotionRule;
@end

@implementation SGSyntheticAttitude
+ (BOOL)supportsSecureCoding { return YES; }
- (instancetype)init { self = [super init]; if (self) _sgQuaternion = (CMQuaternion){0, 0, 0, 1}; return self; }
- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [self init];
    if (self) _sgQuaternion = (CMQuaternion){[coder decodeDoubleForKey:@"x"], [coder decodeDoubleForKey:@"y"], [coder decodeDoubleForKey:@"z"], [coder decodeDoubleForKey:@"w"]};
    return self;
}
- (void)encodeWithCoder:(NSCoder *)coder {
    CMQuaternion q = self.quaternion;
    [coder encodeDouble:q.x forKey:@"x"]; [coder encodeDouble:q.y forKey:@"y"];
    [coder encodeDouble:q.z forKey:@"z"]; [coder encodeDouble:q.w forKey:@"w"];
}
- (BOOL)isEqual:(id)object {
    if (object == self) return YES;
    if (SGMotionSyntheticClass(object) != SGSyntheticAttitude.class) return NO;
    CMQuaternion first = self.quaternion, second = [(SGSyntheticAttitude *)object quaternion];
    return first.x == second.x && first.y == second.y && first.z == second.z && first.w == second.w;
}
- (NSUInteger)hash {
    // The quaternion may change while this object is in a collection.
    return 0;
}
- (id)copyWithZone:(NSZone *)zone {
    SGSyntheticAttitude *copy = [[[self class] allocWithZone:zone] init];
    @synchronized (self) {
        copy.sgQuaternion = self.quaternion;
        copy.sgMotionRule = _sgMotionRule;
    }
    return copy;
}
- (CMQuaternion)quaternion {
    @synchronized (self) {
        if (_sgMotionRule) {
            NSDictionary *rule = SGRule(@"motion");
            if (SGModeForRule(rule) == SGModeSpoof && !SGMotionSameDirection(rule, _sgMotionRule)) {
                // Relative rotations belong to this saved attitude until the
                // configured direction changes; copies follow it independently.
                _sgQuaternion = SGMotionQuaternion(rule);
                _sgMotionRule = [rule copy];
            }
        }
        return _sgQuaternion;
    }
}
- (double)roll { CMQuaternion q = self.quaternion; return atan2(2 * (q.w*q.y - q.x*q.z), 1 - 2 * (q.x*q.x + q.y*q.y)); }
- (double)pitch { CMQuaternion q = self.quaternion; double s = 2 * (q.w*q.x + q.y*q.z); return asin(fmax(-1, fmin(1, s))); }
- (double)yaw { CMQuaternion q = self.quaternion; return atan2(2 * (q.w*q.z - q.x*q.y), 1 - 2 * (q.x*q.x + q.z*q.z)); }
- (CMRotationMatrix)rotationMatrix {
    CMQuaternion q = self.quaternion;
    return (CMRotationMatrix){
        1-2*(q.y*q.y+q.z*q.z), 2*(q.x*q.y+q.z*q.w), 2*(q.x*q.z-q.y*q.w),
        2*(q.x*q.y-q.z*q.w), 1-2*(q.x*q.x+q.z*q.z), 2*(q.y*q.z+q.x*q.w),
        2*(q.x*q.z+q.y*q.w), 2*(q.y*q.z-q.x*q.w), 1-2*(q.x*q.x+q.y*q.y)
    };
}
- (void)multiplyByInverseOfAttitude:(CMAttitude *)attitude {
    CMQuaternion b = attitude.quaternion;
    double n = b.x*b.x+b.y*b.y+b.z*b.z+b.w*b.w;
    if (n == 0) return;
    b = (CMQuaternion){-b.x/n, -b.y/n, -b.z/n, b.w/n};
    @synchronized (self) {
        CMQuaternion a = self.quaternion;
        _sgQuaternion = (CMQuaternion){b.w*a.x+b.x*a.w+b.y*a.z-b.z*a.y,
            b.w*a.y-b.x*a.z+b.y*a.w+b.z*a.x, b.w*a.z+b.x*a.y-b.y*a.x+b.z*a.w,
            a.w*b.w-a.x*b.x-a.y*b.y-a.z*b.z};
    }
}
- (NSString *)description { return [NSString stringWithFormat:@"%@ Pitch: %f, Roll: %f, Yaw: %f", NSStringFromClass(self.class), self.pitch * 180 / M_PI, self.roll * 180 / M_PI, self.yaw * 180 / M_PI]; }
- (NSString *)debugDescription { return self.description; }
@end

@interface SGSyntheticAcceleration : CMAccelerometerData
@property(nonatomic) NSTimeInterval sgTimestamp;
@property(nonatomic) CMAcceleration sgAcceleration;
@end
@implementation SGSyntheticAcceleration
+ (BOOL)supportsSecureCoding { return YES; }
- (NSTimeInterval)timestamp { return _sgTimestamp; }
- (CMAcceleration)acceleration { return _sgAcceleration; }
- (NSString *)description { return [NSString stringWithFormat:@"x %f y %f z %f @ %f", _sgAcceleration.x, _sgAcceleration.y, _sgAcceleration.z, _sgTimestamp]; }
- (NSString *)debugDescription { return self.description; }
- (id)copyWithZone:(NSZone *)zone { (void)zone; return self; }
- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super init]; if (self) { _sgTimestamp = [coder decodeDoubleForKey:@"t"]; _sgAcceleration = (CMAcceleration){[coder decodeDoubleForKey:@"x"], [coder decodeDoubleForKey:@"y"], [coder decodeDoubleForKey:@"z"]}; } return self;
}
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeDouble:_sgTimestamp forKey:@"t"]; [coder encodeDouble:_sgAcceleration.x forKey:@"x"]; [coder encodeDouble:_sgAcceleration.y forKey:@"y"]; [coder encodeDouble:_sgAcceleration.z forKey:@"z"];
}
@end

@interface SGSyntheticGyro : CMGyroData
@property(nonatomic) NSTimeInterval sgTimestamp;
@property(nonatomic) CMRotationRate sgRate;
@end
@implementation SGSyntheticGyro
+ (BOOL)supportsSecureCoding { return YES; }
- (NSTimeInterval)timestamp { return _sgTimestamp; }
- (CMRotationRate)rotationRate { return _sgRate; }
- (NSString *)description { return [NSString stringWithFormat:@"x %f y %f z %f @ %f", _sgRate.x, _sgRate.y, _sgRate.z, _sgTimestamp]; }
- (NSString *)debugDescription { return self.description; }
- (id)copyWithZone:(NSZone *)zone { (void)zone; return self; }
- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super init]; if (self) { _sgTimestamp = [coder decodeDoubleForKey:@"t"]; _sgRate = (CMRotationRate){[coder decodeDoubleForKey:@"x"], [coder decodeDoubleForKey:@"y"], [coder decodeDoubleForKey:@"z"]}; } return self;
}
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeDouble:_sgTimestamp forKey:@"t"]; [coder encodeDouble:_sgRate.x forKey:@"x"]; [coder encodeDouble:_sgRate.y forKey:@"y"]; [coder encodeDouble:_sgRate.z forKey:@"z"];
}
@end

@interface SGSyntheticMagnetometer : CMMagnetometerData
@property(nonatomic) NSTimeInterval sgTimestamp;
@property(nonatomic) CMMagneticField sgField;
@end
@implementation SGSyntheticMagnetometer
+ (BOOL)supportsSecureCoding { return YES; }
- (NSTimeInterval)timestamp { return _sgTimestamp; }
- (CMMagneticField)magneticField { return _sgField; }
- (NSString *)description { return [NSString stringWithFormat:@"x %f y %f z %f @ %f", _sgField.x, _sgField.y, _sgField.z, _sgTimestamp]; }
- (NSString *)debugDescription { return self.description; }
- (id)copyWithZone:(NSZone *)zone { (void)zone; return self; }
- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super init]; if (self) { _sgTimestamp = [coder decodeDoubleForKey:@"t"]; _sgField = (CMMagneticField){[coder decodeDoubleForKey:@"x"], [coder decodeDoubleForKey:@"y"], [coder decodeDoubleForKey:@"z"]}; } return self;
}
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeDouble:_sgTimestamp forKey:@"t"]; [coder encodeDouble:_sgField.x forKey:@"x"]; [coder encodeDouble:_sgField.y forKey:@"y"]; [coder encodeDouble:_sgField.z forKey:@"z"];
}
@end

@interface SGSyntheticMotion : CMDeviceMotion
@property(nonatomic) NSTimeInterval sgTimestamp;
@property(nonatomic, strong) SGSyntheticAttitude *sgAttitude;
@property(nonatomic) CMAcceleration sgGravity;
@property(nonatomic) CMMagneticField sgField;
@property(nonatomic) CMAttitudeReferenceFrame sgFrame;
@end
@implementation SGSyntheticMotion
+ (BOOL)supportsSecureCoding { return YES; }
- (BOOL)isEqual:(id)object {
    if (object == self) return YES;
    if (SGMotionSyntheticClass(object) != SGSyntheticMotion.class) return NO;
    SGSyntheticMotion *other = object;
    // Core Motion compares the attitude and magnetic field plus heading,
    // which here is derived from that attitude when the frame has a heading.
    return _sgTimestamp == other->_sgTimestamp &&
        SGMotionFrameHasHeading(_sgFrame) == SGMotionFrameHasHeading(other->_sgFrame) &&
        _sgField.x == other->_sgField.x && _sgField.y == other->_sgField.y && _sgField.z == other->_sgField.z &&
        (_sgAttitude == other->_sgAttitude || [_sgAttitude isEqual:other->_sgAttitude]);
}
- (NSUInteger)hash {
    // All matching motion samples share a timestamp. Their attitudes can change.
    return @(_sgTimestamp).hash;
}
- (NSTimeInterval)timestamp { return _sgTimestamp; }
- (CMAttitude *)attitude { return _sgAttitude; }
- (CMAcceleration)gravity { return _sgGravity; }
- (CMAcceleration)userAcceleration { return (CMAcceleration){0, 0, 0}; }
- (CMRotationRate)rotationRate { return (CMRotationRate){0, 0, 0}; }
- (CMCalibratedMagneticField)magneticField { return (CMCalibratedMagneticField){_sgField, CMMagneticFieldCalibrationAccuracyHigh}; }
- (double)heading {
    if (!SGMotionFrameHasHeading(_sgFrame)) return -1;
    double heading = -_sgAttitude.yaw * 180 / M_PI;
    return fmod(heading + 360, 360);
}
- (NSString *)description {
    CMQuaternion q = _sgAttitude.quaternion;
    return [NSString stringWithFormat:@"QuaternionX %f QuaternionY %f QuaternionZ %f QuaternionW %f UserAccelX 0 UserAccelY 0 UserAccelZ 0 RotationRateX 0 RotationRateY 0 RotationRateZ 0 MagneticFieldX %f MagneticFieldY %f MagneticFieldZ %f Heading %f @ %f", q.x, q.y, q.z, q.w, _sgField.x, _sgField.y, _sgField.z, self.heading, _sgTimestamp];
}
- (NSString *)debugDescription { return self.description; }
- (id)copyWithZone:(NSZone *)zone {
    SGSyntheticMotion *copy = [[[self class] allocWithZone:zone] init];
    copy.sgTimestamp = _sgTimestamp; copy.sgAttitude = [_sgAttitude copy]; copy.sgGravity = _sgGravity; copy.sgField = _sgField; copy.sgFrame = _sgFrame; return copy;
}
- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super init];
    if (self) { _sgTimestamp = [coder decodeDoubleForKey:@"t"]; _sgAttitude = [coder decodeObjectOfClass:[SGSyntheticAttitude class] forKey:@"attitude"];
        _sgGravity = (CMAcceleration){[coder decodeDoubleForKey:@"gx"], [coder decodeDoubleForKey:@"gy"], [coder decodeDoubleForKey:@"gz"]};
        _sgField = (CMMagneticField){[coder decodeDoubleForKey:@"mx"], [coder decodeDoubleForKey:@"my"], [coder decodeDoubleForKey:@"mz"]}; _sgFrame = (CMAttitudeReferenceFrame)[coder decodeIntegerForKey:@"frame"]; }
    return self;
}
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeDouble:_sgTimestamp forKey:@"t"]; [coder encodeObject:_sgAttitude forKey:@"attitude"];
    [coder encodeDouble:_sgGravity.x forKey:@"gx"]; [coder encodeDouble:_sgGravity.y forKey:@"gy"]; [coder encodeDouble:_sgGravity.z forKey:@"gz"];
    [coder encodeDouble:_sgField.x forKey:@"mx"]; [coder encodeDouble:_sgField.y forKey:@"my"]; [coder encodeDouble:_sgField.z forKey:@"mz"]; [coder encodeInteger:_sgFrame forKey:@"frame"];
}
@end

static Class SGMotionSyntheticClass(id object) {
    Class cls = object_getClass(object), motion = SGSyntheticMotion.class, attitude = SGSyntheticAttitude.class;
    for (; cls; cls = class_getSuperclass(cls))
        if (cls == motion || cls == attitude) return cls;
    return Nil;
}

BOOL SGMotionHasSyntheticFusionBacking(id object) {
    return SGMotionSyntheticClass(object) != Nil;
}

static NSInteger SGSyntheticMotionSensorLocation(id object, SEL selector) {
    (void)object; (void)selector;
    // This virtual source does not claim to represent either physical earpiece.
    // The constant also survives copying and archiving without additional state.
    return CMDeviceMotionSensorLocationDefault;
}

static double SGSyntheticMotionHeadingAccuracy(id object, SEL selector) {
    (void)selector;
    // The synthetic sample has no native backing. Match the fixed native factory.
    return [(SGSyntheticMotion *)object heading] < 0 ? -1 : 0;
}

static BOOL SGMotionHasMethod(Class cls, SEL selector, const char *result, NSUInteger count, const char *const *arguments);

static void SGMotionPrepareSyntheticGetters(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class base = [CMDeviceMotion class];
        const struct { const char *name, *result; IMP implementation; } getters[] = {
            {"sensorLocation", @encode(NSInteger), (IMP)SGSyntheticMotionSensorLocation},
            {"headingAccuracy", @encode(double), (IMP)SGSyntheticMotionHeadingAccuracy}
        };
        for (NSUInteger i = 0; i < sizeof(getters) / sizeof(getters[0]); i++) {
            SEL selector = sel_registerName(getters[i].name);
            if (!SGMotionHasMethod(base, selector, getters[i].result, 0, NULL)) continue;
            Method method = class_getInstanceMethod(base, selector);
            class_addMethod([SGSyntheticMotion class], selector, getters[i].implementation, method_getTypeEncoding(method));
        }
    });
}

typedef NS_ENUM(NSUInteger, SGMotionKind) {
    SGAccelerationKind = SGPhoneMotionAcceleration, SGGyroKind = SGPhoneMotionGyro,
    SGMagnetometerKind = SGPhoneMotionMagnetometer, SGDeviceMotionKind = SGPhoneMotionFusion,
    SGAmbientPressureKind, SGCompensatedPressureKind, SGMotionKindCount
};

typedef id (*SGMotionPressureInitializer)(id __attribute__((ns_consumed)), SEL,
    SGMotionPressureStorage, NSTimeInterval) __attribute__((ns_returns_retained));
typedef id (*SGMotionPressureCopier)(id, SEL, NSZone *) __attribute__((ns_returns_retained));

@interface SGMotionPressureSource : NSObject
@property(nonatomic) NSTimeInterval timestamp;
@property(nonatomic, copy) NSDictionary *profile;
@property(nonatomic, strong) id replacement;
@end
@implementation SGMotionPressureSource
@end

static Class SGMotionPressureClass;
static SEL SGMotionPressureInitSelector;
static SGMotionPressureInitializer SGMotionPressureInit;
static _Atomic(IMP) SGMotionPressureOriginalCopy;
static char SGMotionPressureSourceKey;
static atomic_bool SGMotionPressureReadsReady;
static _Thread_local __unsafe_unretained id SGMotionPressureCopySource;

static NSDictionary *SGMotionPressureProfile(NSDictionary *rule) {
    return @{@"pressure": rule[@"pressure"], @"temperature": rule[@"temperature"] ?: @20};
}

static BOOL SGMotionPressureValues(NSDictionary *rule, SGMotionPressureStorage *values) {
    double pressure = [rule[@"pressure"] doubleValue], temperature = [(rule[@"temperature"] ?: @20) doubleValue];
    if (!isfinite(pressure) || pressure <= 0 || pressure > FLT_MAX || !isfinite(temperature) ||
        fabs(temperature) > FLT_MAX) return NO;
    *values = (SGMotionPressureStorage){(float)pressure, (float)temperature};
    return values->pressure > 0;
}

static id SGMotionCreatePressureSample(NSDictionary *rule, NSTimeInterval timestamp) {
    SGMotionPressureStorage values;
    if (!SGMotionPressureInit || !SGMotionPressureValues(rule, &values)) return nil;
    return SGMotionPressureInit([SGMotionPressureClass alloc], SGMotionPressureInitSelector, values, timestamp);
}

static void SGMotionMarkPressureDelivery(id sample) {
    if (!SGMotionPressureReadsReady || object_getClass(sample) != SGMotionPressureClass) return;
    @synchronized (sample) {
        if (!objc_getAssociatedObject(sample, &SGMotionPressureSourceKey))
            objc_setAssociatedObject(sample, &SGMotionPressureSourceKey, [SGMotionPressureSource new], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static id SGMotionPressureReceiver(id sample, NSDictionary **selectedProfile, NSTimeInterval *selectedTimestamp) {
    SGMotionPressureSource *source = sample == SGMotionPressureCopySource ? nil :
        objc_getAssociatedObject(sample, &SGMotionPressureSourceKey);
    if (!source) return sample;
    @synchronized (source) {
        // The sample and its copies share the cache. Rules may change while a reader waits.
        NSDictionary *rule = SGRule(@"altimeter");
        SGMode mode = SGModeForRule(rule);
        if (mode == SGModeNative) return sample;
        if (mode != SGModeSpoof) return nil;
        NSDictionary *profile = SGMotionPressureProfile(rule);
        if (![profile isEqual:source.profile]) {
            if (!source.profile) source.timestamp = NSProcessInfo.processInfo.systemUptime;
            source.replacement = SGMotionCreatePressureSample(profile, source.timestamp);
            source.profile = profile;
        }
        if (selectedProfile) *selectedProfile = source.profile;
        if (selectedTimestamp) *selectedTimestamp = source.timestamp;
        return source.replacement;
    }
}

static id SGMotionPressureCopy(id sample, SEL selector, NSZone *zone) __attribute__((ns_returns_retained));
static id SGMotionPressureCopy(id sample, SEL selector, NSZone *zone) {
    SGMotionPressureSource *source = objc_getAssociatedObject(sample, &SGMotionPressureSourceKey);
    id result;
    __unsafe_unretained id previous = SGMotionPressureCopySource;
    SGMotionPressureCopySource = sample;
    @try { result = ((SGMotionPressureCopier)SGMotionPressureOriginalCopy)(sample, selector, zone); }
    @finally { SGMotionPressureCopySource = previous; }
    if (source && object_getClass(result) == SGMotionPressureClass)
        objc_setAssociatedObject(result, &SGMotionPressureSourceKey, source, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return result;
}

static BOOL SGMotionIsPressure(SGMotionKind kind) {
    return kind == SGAmbientPressureKind || kind == SGCompensatedPressureKind;
}

static BOOL SGMotionSampleProfileMatches(SGMotionKind kind, NSDictionary *rule, NSDictionary *profile) {
    if (SGMotionIsPressure(kind)) return [SGMotionPressureProfile(rule) isEqual:profile];
    return kind == SGGyroKind || SGMotionSameDirection(rule, profile);
}

static NSString *SGMotionModule(SGMotionKind kind) {
    return SGMotionIsPressure(kind) ? @"altimeter" : @"motion";
}

@class SGMotionStream;
@interface SGMotionPressureRegistration : NSObject
@property(nonatomic, weak) CMMotionManager *manager;
@property(nonatomic, weak) SGMotionStream *stream;
@property(nonatomic) SGMotionKind kind;
@property(atomic) BOOL cancelled;
@property(nonatomic, strong) id pendingLoop;
// The main queue, then the native run loop, own these blocks. The blocks hold the registration.
@property(nonatomic, weak) NSMutableArray<dispatch_block_t> *pendingWork;
@property(nonatomic) BOOL resumeQueued;
@end
@implementation SGMotionPressureRegistration
@end

typedef struct {
    __unsafe_unretained SGMotionPressureRegistration *registration;
    const void *queue;
    SGFunctionRange invoke;
    BOOL hasHandler;
} SGMotionPressureOperation;

@interface SGMotionPressureStart : NSObject
@property(nonatomic, strong) NSOperationQueue *queue;
@property(nonatomic, copy) id handler;
@property(nonatomic) BOOL usesHandler;
@end
@implementation SGMotionPressureStart
@end

@interface SGMotionStream : NSObject
@property(nonatomic, weak) CMMotionManager *manager;
@property(nonatomic) SGMotionKind kind;
@property(atomic) BOOL requested;
@property(nonatomic) BOOL nativeRunning;
@property(nonatomic) BOOL usesReferenceFrame;
@property(nonatomic) BOOL usesHandler;
@property(atomic) BOOL pressureLifecyclePassthrough;
@property(nonatomic) SGMode runMode;
@property(nonatomic, strong) NSDictionary *runPressureProfile;
@property(nonatomic) uint64_t generation;
@property(atomic) CMAttitudeReferenceFrame frame;
@property(nonatomic, strong) NSOperationQueue *queue;
@property(nonatomic, copy) void (^handler)(id, NSError *);
@property(nonatomic, strong) dispatch_source_t timer;
@property(nonatomic, strong) id lastSample;
@property(nonatomic, strong) NSDictionary *lastSampleProfile;
@property(nonatomic, strong) SGMotionPressureRegistration *pressureRegistration;
@property(nonatomic) NSUInteger pressureStopsInFlight;
@property(nonatomic) BOOL pressureResumeAfterStop;
@property(nonatomic, strong) NSMutableArray<SGMotionPressureStart *> *pressureStartsWaiting;
@end
@implementation SGMotionStream
- (void)dealloc { if (_timer) dispatch_source_cancel(_timer); }
@end

@interface SGMotionDeliveryFrame : NSObject
@property(nonatomic, weak) CMMotionManager *manager;
// nil means this callback has not seen its native start return. Zero is a readback too.
@property(atomic, strong) NSNumber *frame;
@end
@implementation SGMotionDeliveryFrame
@end

static char SGMotionStreamsKey;
static char SGMotionDeliveryFrameKey;
static char SGMotionPressureRegistrationKey;
static NSHashTable<CMMotionManager *> *SGMotionManagers;
static dispatch_queue_t SGMotionScheduler;
static _Thread_local unsigned SGMotionOriginalDepth;
static _Thread_local __unsafe_unretained CMMotionManager *SGMotionNativeFusionStart;
static _Thread_local const SGMotionPressureOperation *SGMotionSubmittingPressure;
static _Thread_local const SGMotionPressureOperation *SGMotionExecutingPressure;
static SGResolvedFunctionHook SGMotionInstallResolvedHook;
static void (*SGMotionSubmitRunLoopBlockOriginal)(CFRunLoopRef, CFTypeRef, void (^)(void));
static NSMutableDictionary<NSValue *, NSValue *> *SGMotionPressureInvokeRanges;

void SGMotionPerformNativeOperation(void (^operation)(void)) {
    SGMotionOriginalDepth++;
    @try { operation(); }
    @finally { SGMotionOriginalDepth--; }
}

static SGMode SGMotionAppliedMode;
static NSDictionary *SGMotionAppliedRule;
static atomic_bool SGMotionPhoneReady[SGAmbientPressureKind];
static atomic_bool SGMotionPressureReady[SGMotionKindCount];
static BOOL SGMotionPressureCallbacks[SGMotionKindCount];
static _Atomic(IMP) SGOriginalStart[SGMotionKindCount];
static _Atomic(IMP) SGOriginalStartWithHandler[SGMotionKindCount];
static _Atomic(IMP) SGOriginalStop[SGMotionKindCount];
static _Atomic(IMP) SGOriginalData[SGMotionKindCount];
static _Atomic(IMP) SGOriginalAvailable[SGMotionKindCount];
static _Atomic(IMP) SGOriginalActive[SGMotionKindCount];
static _Atomic(IMP) SGOriginalSetInterval[SGMotionKindCount];
static IMP SGMotionPressureIntervalGetters[SGMotionKindCount];
static SEL SGMotionPressureIntervalSelectors[SGMotionKindCount];
static IMP SGMotionNativePressureAvailability;
static _Atomic(IMP) SGOriginalPressureRegistration[SGMotionKindCount];
static const struct mach_header_64 *SGMotionPressureRegistrationImage[SGMotionKindCount];
static _Atomic(IMP) SGOriginalStartFrame;
static _Atomic(IMP) SGOriginalStartFrameHandler;
static _Atomic(IMP) SGOriginalStartPrivateFrameHandler;
static BOOL SGMotionPrivateFrameInstalled;
static SGFunctionRange SGMotionFusionStartRange;
static CMAttitudeReferenceFrame (*SGMotionNativeFrameGetter)(id, SEL);
static _Atomic(IMP) SGOriginalFrames;
static _Atomic(IMP) SGOriginalFrame;
static BOOL SGMotionFrameInstalled;

static BOOL SGMotionNativeFusionQuery(id manager, const void *returnAddress) {
    if (!SGMotionNativeFusionStart || (manager && manager != SGMotionNativeFusionStart)) return NO;
#if __has_feature(ptrauth_calls)
    returnAddress = ptrauth_strip(returnAddress, ptrauth_key_return_address);
#endif
    // The saved return PC points after the native message send.
    uintptr_t pc = (uintptr_t)returnAddress;
    if (pc > SGMotionFusionStartRange.begin && pc <= SGMotionFusionStartRange.end) return YES;
    // Inside this manager's verified start, only a direct App query follows the rule.
    return !SGIsDirectAppCaller(returnAddress);
}

static BOOL SGMotionLifecycleReady(id manager, SGMotionKind kind) {
    if (!SGMotionIsPressure(kind))
        return atomic_load_explicit(&SGMotionPhoneReady[kind], memory_order_acquire);
    return atomic_load_explicit(&SGMotionPressureReady[kind], memory_order_acquire) &&
        (SGMotionPressureCallbacks[kind] || object_getClass(manager) == CMMotionManager.class);
}

static const char *SGMotionStartNames[] = {SG_PHONE_MOTION_START_NAMES,
    SG_DIRECT_PRESSURE_START_NAMES};
static const char *SGMotionHandlerNames[] = {SG_PHONE_MOTION_HANDLER_NAMES,
    SG_DIRECT_PRESSURE_HANDLER_NAMES};
static const char *const SGMotionPressureRegistrationNames[SGMotionKindCount] = {
    [SGAmbientPressureKind] = SG_DIRECT_PRESSURE_REGISTRATION_NAMES,
};
static const char *SGMotionStopNames[] = {SG_PHONE_MOTION_STOP_NAMES,
    SG_DIRECT_PRESSURE_STOP_NAMES};
static const char *SGMotionDataNames[] = {SG_PHONE_MOTION_DATA_NAMES,
    SG_DIRECT_PRESSURE_DATA_NAMES};
static const char *SGMotionAvailableNames[] = {SG_PHONE_MOTION_AVAILABLE_NAMES,
    "isAmbientPressureAvailable", "isCompensatedAmbientPressureAvailable"};
static const char *SGMotionActiveNames[] = {SG_PHONE_MOTION_ACTIVE_NAMES,
    SG_DIRECT_PRESSURE_ACTIVE_NAMES};
static const char *SGMotionSetIntervalNames[] = {SG_PHONE_MOTION_SET_INTERVAL_NAMES,
    SG_DIRECT_PRESSURE_SET_INTERVAL_NAMES};

static SGMotionKind SGMotionKindForSelector(SEL selector, const char **names) {
    for (NSUInteger i = 0; i < SGMotionKindCount; i++) if (selector == sel_registerName(names[i])) return (SGMotionKind)i;
    return SGDeviceMotionKind;
}

static SGMotionStream *SGMotionGetStream(CMMotionManager *manager, SGMotionKind kind) {
    @synchronized (manager) {
        NSArray *streams = objc_getAssociatedObject(manager, &SGMotionStreamsKey);
        if (!streams) {
            NSMutableArray *created = [NSMutableArray array];
            for (NSUInteger i = 0; i < SGMotionKindCount; i++) {
                SGMotionStream *stream = [SGMotionStream new]; stream.manager = manager; stream.kind = (SGMotionKind)i;
                stream.frame = CMAttitudeReferenceFrameXArbitraryZVertical; [created addObject:stream];
            }
            streams = created; objc_setAssociatedObject(manager, &SGMotionStreamsKey, streams, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            @synchronized (SGMotionManagers) { [SGMotionManagers addObject:manager]; }
        }
        return streams[kind];
    }
}

CMDeviceMotion *SGMotionCreateMotion(NSDictionary *rule, CMAttitudeReferenceFrame frame) {
    SGMotionPrepareSyntheticGetters();
    SGSyntheticAttitude *attitude = [SGSyntheticAttitude new];
    attitude.sgQuaternion = SGMotionQuaternion(rule);
    CMRotationMatrix m = attitude.rotationMatrix;
    SGSyntheticMotion *sample = [SGSyntheticMotion new]; sample.sgTimestamp = NSProcessInfo.processInfo.systemUptime;
    sample.sgAttitude = attitude; sample.sgGravity = (CMAcceleration){-m.m13, -m.m23, -m.m33}; sample.sgFrame = frame;
    // A fixed reference field is transformed by the same attitude as gravity.
    sample.sgField = (CMMagneticField){20*m.m11-45*m.m13, 20*m.m21-45*m.m23, 20*m.m31-45*m.m33};
    return sample;
}

static id SGMotionCreateSample(SGMotionStream *stream, NSDictionary *rule) {
    SGSyntheticMotion *motion = (SGSyntheticMotion *)SGMotionCreateMotion(rule, stream.frame);
    switch (stream.kind) {
        case SGAccelerationKind: { SGSyntheticAcceleration *s = [SGSyntheticAcceleration new]; s.sgTimestamp = motion.timestamp; s.sgAcceleration = motion.gravity; return s; }
        case SGGyroKind: { SGSyntheticGyro *s = [SGSyntheticGyro new]; s.sgTimestamp = motion.timestamp; s.sgRate = (CMRotationRate){0,0,0}; return s; }
        case SGMagnetometerKind: { SGSyntheticMagnetometer *s = [SGSyntheticMagnetometer new]; s.sgTimestamp = motion.timestamp; s.sgField = motion.magneticField.field; return s; }
        case SGDeviceMotionKind:
            // The shared factory also serves headphones and native backing
            // construction. Only direct phone-motion delivery follows this rule.
            motion.sgAttitude.sgMotionRule = rule;
            return motion;
        default: return nil;
    }
}

static NSTimeInterval SGMotionInterval(SGMotionStream *stream) {
    CMMotionManager *manager = stream.manager;
    NSTimeInterval interval = 0;
    switch (stream.kind) {
        case SGAccelerationKind: interval = manager.accelerometerUpdateInterval; break;
        case SGGyroKind: interval = manager.gyroUpdateInterval; break;
        case SGMagnetometerKind: interval = manager.magnetometerUpdateInterval; break;
        case SGDeviceMotionKind: interval = manager.deviceMotionUpdateInterval; break;
        case SGAmbientPressureKind:
        case SGCompensatedPressureKind: {
            SEL selector = SGMotionPressureIntervalSelectors[stream.kind];
            return ((NSTimeInterval (*)(id, SEL))SGMotionPressureIntervalGetters[stream.kind])(manager, selector);
        }
        default: break;
    }
    // Zero requests the fastest interval. The virtual source has a documented 100 Hz ceiling.
    return interval > 0.01 ? interval : 0.01;
}

static void SGMotionCancelTimer(SGMotionStream *stream) {
    if (stream.timer) { dispatch_source_cancel(stream.timer); stream.timer = nil; }
}

static void SGMotionStartVirtual(SGMotionStream *stream) {
    SGMotionCancelTimer(stream);
    stream.lastSample = nil;
    stream.lastSampleProfile = nil;
    if (!stream.requested) return;
    NSString *module = SGMotionModule(stream.kind);
    SGMotionKind kind = stream.kind;
    BOOL pressure = SGMotionIsPressure(kind);
    NSDictionary *pressureRule = pressure ? SGRule(module) : nil;
    SGMode mode = pressure ? SGModeForRule(pressureRule) : SGCurrentMode(module);
    // A fixed request can intentionally remain empty if its sample or interval is unavailable.
    stream.runMode = mode == SGModeSpoof ? SGModeSpoof : SGModeUnavailable;
    if (pressure) stream.runPressureProfile = mode == SGModeSpoof ? SGMotionPressureProfile(pressureRule) : nil;
    if (mode != SGModeSpoof) return;
    uint64_t generation = stream.generation;
    NSTimeInterval interval = SGMotionInterval(stream);
    if (pressure) {
        SGMotionPressureStorage values;
        if (!SGMotionPressureInit || !SGMotionPressureValues(pressureRule, &values) ||
            !isfinite(interval) || interval <= 0 || interval > (double)INT64_MAX / NSEC_PER_SEC) return;
    }
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, SGMotionScheduler);
    __weak SGMotionStream *weakStream = stream;
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, (uint64_t)(interval * NSEC_PER_SEC), NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        SGMotionStream *s = weakStream;
        if (!s) return;
        NSOperationQueue *queue;
        void (^handler)(id, NSError *);
        id sample;
        NSDictionary *profile;
        @synchronized (s) {
            if (!s.requested || s.generation != generation) return;
            NSDictionary *rule = SGRule(module);
            if (SGModeForRule(rule) != SGModeSpoof) return;
            sample = pressure ? SGMotionCreatePressureSample(rule, NSProcessInfo.processInfo.systemUptime) :
                SGMotionCreateSample(s, rule);
            profile = sample ? (pressure ? SGMotionPressureProfile(rule) : rule) : nil;
            s.lastSampleProfile = profile;
            s.lastSample = sample;
            handler = s.handler; queue = s.queue;
        }
        if (!handler || !sample) return;
        // The app's queue and callback may synchronously stop this stream.
        [queue addOperationWithBlock:^{
            SGMotionStream *target = weakStream;
            if (!target) return;
            @synchronized (target) {
                if (!target.requested || target.generation != generation) return;
            }
            // A newer fixed rule may be visible before the notification invalidates this generation.
            NSDictionary *rule = SGRule(module);
            if (SGModeForRule(rule) == SGModeSpoof && SGMotionSampleProfileMatches(kind, rule, profile))
                handler(sample, nil);
        }];
    });
    stream.timer = timer; dispatch_resume(timer);
}

static void SGMotionCallOriginalStop(__unsafe_unretained CMMotionManager *manager, SGMotionKind kind) {
    SGMotionOriginalDepth++;
    // An App's dealloc can still call stop after the stream's weak manager was cleared.
    @try { ((void (*)(id, SEL))SGOriginalStop[kind])(manager, sel_registerName(SGMotionStopNames[kind])); }
    @finally { SGMotionOriginalDepth--; }
}

static void SGMotionStopOriginal(SGMotionStream *stream, __unsafe_unretained CMMotionManager *manager) {
    if (!stream.nativeRunning) return;
    stream.nativeRunning = NO;
    SGMotionCallOriginalStop(manager, stream.kind);
}

static void SGMotionMarkDelivery(id object, CMMotionManager *manager, SGMotionKind kind, SGMotionDeliveryFrame *delivery) {
    if (SGMotionIsPressure(kind)) { SGMotionMarkPressureDelivery(object); return; }
    SGMotionMarkNativeObject(object);
    if (kind != SGDeviceMotionKind) return;
    NSNumber *saved = delivery.frame;
    if (!saved && !SGMotionFrameInstalled) return;
    CMAttitudeReferenceFrame frame = saved ? saved.unsignedIntegerValue :
        ((CMAttitudeReferenceFrame (*)(id, SEL))SGOriginalFrame)(manager, @selector(attitudeReferenceFrame));
    SGFusionMarkNativeObject(object, frame);
}

static void SGMotionStartPrivateFrameHandler(id self, SEL selector, CMAttitudeReferenceFrame frame, id queue, id handler) {
    void (*original)(id, SEL, CMAttitudeReferenceFrame, id, id) = (void *)SGOriginalStartPrivateFrameHandler;
    if (!SGMotionLifecycleReady(self, SGDeviceMotionKind)) {
        original(self, selector, frame, queue, handler);
        return;
    }
    SGMotionDeliveryFrame *delivery = handler ? objc_getAssociatedObject(handler, &SGMotionDeliveryFrameKey) : nil;
    BOOL confirmFrame = delivery.manager == self;

    // A native change of reference frame stops the same manager on Core Motion's run loop.
    CMMotionManager *previous = SGMotionNativeFusionStart;
    SGMotionNativeFusionStart = self;
    @try {
        original(self, selector, frame, queue, handler);
        // An App queue may stay suspended until a later start has changed the manager's frame.
        if (confirmFrame)
            delivery.frame = @(SGMotionNativeFrameGetter(self, @selector(attitudeReferenceFrame)));
    } @finally {
        SGMotionNativeFusionStart = previous;
    }
}

static SGMotionPressureRegistration *SGMotionPressureRun(SGMotionStream *stream, CMMotionManager *manager) {
    SGMotionPressureRegistration *registration = stream.pressureRegistration;
    if (!registration) {
        registration = [SGMotionPressureRegistration new];
        registration.manager = manager;
        registration.stream = stream;
        registration.kind = stream.kind;
        stream.pressureRegistration = registration;
    }
    return registration;
}

static SGFunctionRange SGMotionPressureInvokeRange(void (^work)(void), const struct mach_header_64 *image) {
    SGFunctionRange range = {0};
    const char *encoding = SGAppBlockTypeEncoding(work);
    if (!encoding || strcmp(encoding, "v8@?0")) return range;
    const struct { const void *isa; int32_t flags, reserved; const void *invoke; } *header = (__bridge const void *)work;
    const void *invoke = header->invoke;
#if __has_feature(ptrauth_calls)
    invoke = ptrauth_strip(invoke, ptrauth_key_block_function);
#endif
    Dl_info owner;
    if (!invoke || !dladdr(invoke, &owner) || owner.dli_fbase != image) return range;
    NSValue *key = [NSValue valueWithPointer:invoke];
    @synchronized (SGMotionPressureInvokeRanges) {
        NSValue *cached = SGMotionPressureInvokeRanges[key];
        if (cached) [cached getValue:&range size:sizeof(range)];
        else {
            if (!SGResolveFunctionRanges(image, &invoke, &range, 1)) range = (SGFunctionRange){0};
            SGMotionPressureInvokeRanges[key] = [NSValue valueWithBytes:&range objCType:@encode(SGFunctionRange)];
        }
    }
    return range;
}

static void SGMotionUpdatePressureRule(SGMotionStream *stream, CMMotionManager *manager,
                                       SGMotionPressureRegistration *pending);
static void SGMotionRunPressureWork(SGMotionPressureRegistration *registration, dispatch_block_t task);

static void SGMotionResumePressureWork(SGMotionPressureRegistration *registration, NSArray *pending) {
    @synchronized (registration) {
        NSArray<dispatch_block_t> *tasks = registration.pendingWork;
        if (!tasks || (pending && pending != tasks) || registration.resumeQueued) return;
        registration.resumeQueued = YES;
        CFRunLoopRef loop = (__bridge CFRunLoopRef)registration.pendingLoop;
        SGMotionSubmitRunLoopBlockOriginal(loop, kCFRunLoopDefaultMode, ^{
            @synchronized (registration) {
                registration.pendingWork = nil;
                registration.pendingLoop = nil;
                registration.resumeQueued = NO;
            }
            for (dispatch_block_t task in tasks) SGMotionRunPressureWork(registration, task);
        });
        CFRunLoopWakeUp(loop);
    }
}

static void SGMotionRunPressureWork(SGMotionPressureRegistration *registration, dispatch_block_t task) {
    // Keep the entire native submission. Rebuilding the private registration
    // would lose work before/after it and collapse repeated starts into one.
    SGMotionStream *stream = registration.stream;
    BOOL hasManager = registration.manager != nil;
    NSMutableArray<dispatch_block_t> *paused = nil;
    @synchronized (registration) {
        if (registration.pendingWork) {
            if (registration.pendingLoop == (__bridge id)CFRunLoopGetCurrent()) {
                [registration.pendingWork addObject:task];
                return;
            }
        } else if (stream && hasManager && !registration.cancelled && !stream.pressureLifecyclePassthrough &&
                   SGCurrentMode(@"altimeter") != SGModeNative) {
            registration.pendingLoop = (__bridge id)CFRunLoopGetCurrent();
            paused = [NSMutableArray arrayWithObject:task];
            registration.pendingWork = paused;
        }
    }
    if (!paused) {
        task();
        return;
    }
    // Never acquire the stream lock on Core Motion's loop. A synchronous
    // stop can be waiting for this work while the main notification is queued.
    dispatch_async(dispatch_get_main_queue(), ^{
        CMMotionManager *manager = registration.manager;
        if (manager && !registration.cancelled)
            SGMotionUpdatePressureRule(stream, manager, registration);
        SGMotionResumePressureWork(registration, paused);
    });
}

static void SGMotionSubmitRunLoopBlock(CFRunLoopRef loop, CFTypeRef modes, void (^work)(void)) {
    const SGMotionPressureOperation *submission = SGMotionSubmittingPressure;
    if (submission && work) {
        SGMotionPressureRegistration *registration = submission->registration;
        const struct mach_header_64 *image = SGMotionPressureRegistrationImage[registration.kind];
        const void *caller = __builtin_return_address(0);
#if __has_feature(ptrauth_calls)
        caller = ptrauth_strip(caller, ptrauth_key_return_address);
#endif
        Dl_info owner;
        if (dladdr(caller, &owner) && owner.dli_fbase == image) {
            SGFunctionRange invoke = SGMotionPressureInvokeRange(work, image);
            if (invoke.begin) {
                const void *queue = submission->queue;
                BOOL hasHandler = submission->hasHandler;
                SGMotionSubmittingPressure = NULL;
                dispatch_block_t task = ^{
                    const SGMotionPressureOperation operation = {registration, queue, invoke, hasHandler};
                    const SGMotionPressureOperation *previous = SGMotionExecutingPressure;
                    SGMotionExecutingPressure = hasHandler ? NULL : &operation;
                    @try { work(); }
                    @finally { SGMotionExecutingPressure = previous; }
                };
                if (modes == kCFRunLoopDefaultMode) {
                    SGMotionSubmitRunLoopBlockOriginal(loop, modes, ^{
                        SGMotionRunPressureWork(registration, task);
                    });
                } else SGMotionSubmitRunLoopBlockOriginal(loop, modes, task);
                return;
            }
        }
    }
    SGMotionSubmitRunLoopBlockOriginal(loop, modes, work);
}

static BOOL SGMotionPreparePressureSubmission(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *name = "CFRunLoopPerformBlock";
        void *function = dlsym(RTLD_DEFAULT, name);
        const void *address = function;
#if __has_feature(ptrauth_calls)
        address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
        Dl_info provider;
        if (!address || !dladdr(address, &provider) || !provider.dli_fname ||
            strcmp(provider.dli_fname, "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")) return;
        SGMotionPressureInvokeRanges = [NSMutableDictionary new];
        if (SGMotionInstallResolvedHook)
            SGMotionInstallResolvedHook(name, function, (void *)SGMotionSubmitRunLoopBlock,
                                        (void **)&SGMotionSubmitRunLoopBlockOriginal);
        else SGInstallFunctionHook(name, (void *)SGMotionSubmitRunLoopBlock, (void **)&SGMotionSubmitRunLoopBlockOriginal);
    });
    return SGMotionSubmitRunLoopBlockOriginal != NULL;
}

static void SGMotionRegisterPressure(id manager, SEL selector, NSOperationQueue *queue, id handler) {
    SGMotionKind kind = selector == sel_registerName(SGMotionPressureRegistrationNames[SGAmbientPressureKind])
        ? SGAmbientPressureKind : SGCompensatedPressureKind;
    SGMotionPressureRegistration *registration = handler ? objc_getAssociatedObject(handler, &SGMotionPressureRegistrationKey) : nil;
    const SGMotionPressureOperation *operation = SGMotionExecutingPressure;
    if (!handler && operation && operation->queue == (__bridge const void *)queue &&
        operation->registration.manager == manager && operation->registration.kind == kind) {
        const void *caller = __builtin_return_address(0);
#if __has_feature(ptrauth_calls)
        caller = ptrauth_strip(caller, ptrauth_key_return_address);
#endif
        if ((uintptr_t)caller > operation->invoke.begin && (uintptr_t)caller <= operation->invoke.end) {
            registration = operation->registration;
            SGMotionExecutingPressure = NULL;
        }
    }
    if (registration.cancelled && registration.manager == manager && registration.kind == kind) return;
    ((void (*)(id, SEL, NSOperationQueue *, id))SGOriginalPressureRegistration[kind])(manager, selector, queue, handler);
}

static void (^SGMotionGuardPressureHandler(SGMotionStream *stream, SGMotionPressureRegistration *registration,
    void (^handler)(id, NSError *)))(id, NSError *);

static BOOL SGMotionStartNativePressure(SGMotionStream *stream, CMMotionManager *manager) {
    SGMotionKind kind = stream.kind;
    if (!SGMotionIsPressure(kind) || object_getClass(manager) != CMMotionManager.class) return NO;
    BOOL track = SGMotionPressureRegistrationImage[kind] && SGMotionPreparePressureSubmission();
    SGMotionPressureRegistration *registration = SGMotionPressureRun(stream, manager);
    void (^guarded)(id, NSError *) = nil;
    if (stream.handler) {
        guarded = SGMotionGuardPressureHandler(stream, registration, stream.handler);
        objc_setAssociatedObject(guarded, &SGMotionPressureRegistrationKey, registration, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // A nil callback stays nil. Only the original work can carry its stop marker.
    const SGMotionPressureOperation submission = {registration, (__bridge const void *)stream.queue, {0}, guarded != nil};
    const SGMotionPressureOperation *previous = SGMotionSubmittingPressure;
    SGMotionSubmittingPressure = track ? &submission : NULL;
    SGMotionOriginalDepth++;
    @try {
        if (stream.usesHandler)
            ((void (*)(id, SEL, id, id))SGOriginalStartWithHandler[kind])(manager,
                sel_registerName(SGMotionHandlerNames[kind]), stream.queue, guarded);
        else ((void (*)(id, SEL))SGOriginalStart[kind])(manager, sel_registerName(SGMotionStartNames[kind]));
        if (!SGMotionPressureCallbacks[kind] && (!track || SGMotionSubmittingPressure == &submission)) {
            // This implementation scheduled no work we can attribute and revoke.
            stream.pressureLifecyclePassthrough = YES;
            SGMotionResumePressureWork(registration, nil);
            stream.requested = NO;
            stream.queue = nil;
        }
    } @finally {
        SGMotionOriginalDepth--;
        SGMotionSubmittingPressure = previous;
    }
    return YES;
}

static void (^SGMotionGuardPressureHandler(SGMotionStream *stream, SGMotionPressureRegistration *registration,
    void (^handler)(id, NSError *)))(id, NSError *) {
    __weak SGMotionStream *weakStream = stream;
    return ^(id sample, NSError *error) {
        __attribute__((objc_precise_lifetime)) SGMotionStream *liveStream = weakStream;
        if (!liveStream || registration.cancelled || SGCurrentMode(@"altimeter") != SGModeNative) return;
        // A queue can execute the native work on Core Motion's own thread.
        // Stop cancels this run before waiting for that thread outside the stream lock.
        SGMotionMarkPressureDelivery(sample);
        if (SGCurrentMode(@"altimeter") == SGModeNative && !registration.cancelled) handler(sample, error);
    };
}

static void SGMotionStartOriginal(SGMotionStream *stream) {
    CMMotionManager *manager = stream.manager;
    uint64_t generation = stream.generation;
    stream.runMode = SGModeNative;
    stream.nativeRunning = YES;
    if (SGMotionStartNativePressure(stream, manager)) return;
    SGMotionOriginalDepth++;
    if (stream.usesHandler) {
        void (^handler)(id, NSError *) = stream.handler;
        void (^guarded)(id, NSError *) = nil;
        if (handler) {
            __weak SGMotionStream *weakStream = stream;
            NSString *module = SGMotionModule(stream.kind);
            SGMotionDeliveryFrame *delivery = stream.kind == SGDeviceMotionKind && SGMotionPrivateFrameInstalled ?
                [SGMotionDeliveryFrame new] : nil;
            guarded = [^(id data, NSError *error) {
                SGMotionStream *s = weakStream;
                if (!s) return;
                @synchronized (s) {
                    if (!s.requested || !s.nativeRunning || s.generation != generation || SGCurrentMode(module) != SGModeNative) return;
                    SGMotionMarkDelivery(data, s.manager, s.kind, delivery);
                }
                if (SGCurrentMode(module) == SGModeNative) handler(data, error);
            } copy];
            if (delivery) {
                delivery.manager = manager;
                objc_setAssociatedObject(guarded, &SGMotionDeliveryFrameKey, delivery, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
        if (stream.usesReferenceFrame) {
            ((void (*)(id, SEL, CMAttitudeReferenceFrame, id, id))SGOriginalStartFrameHandler)(manager, @selector(startDeviceMotionUpdatesUsingReferenceFrame:toQueue:withHandler:), stream.frame, stream.queue, guarded);
        } else ((void (*)(id, SEL, id, id))SGOriginalStartWithHandler[stream.kind])(manager, sel_registerName(SGMotionHandlerNames[stream.kind]), stream.queue, guarded);
    } else if (stream.usesReferenceFrame) {
        ((void (*)(id, SEL, CMAttitudeReferenceFrame))SGOriginalStartFrame)(manager, @selector(startDeviceMotionUpdatesUsingReferenceFrame:), stream.frame);
    } else ((void (*)(id, SEL))SGOriginalStart[stream.kind])(manager, sel_registerName(SGMotionStartNames[stream.kind]));
    SGMotionOriginalDepth--;
}

static BOOL SGMotionPressureHardwareUnavailable(CMMotionManager *manager) {
    if (!SGMotionNativePressureAvailability || object_getClass(manager) != CMMotionManager.class) return NO;
    SEL available = sel_registerName("isAmbientPressureAvailable");
    return class_getMethodImplementation(CMMotionManager.class, available) == SGMotionNativePressureAvailability &&
        !((BOOL (*)(id, SEL))SGMotionNativePressureAvailability)(manager, available);
}

static void SGMotionForwardPressureStart(CMMotionManager *manager, SGMotionKind kind, NSOperationQueue *queue,
                                         id handler, BOOL usesHandler) {
    SGMotionPerformNativeOperation(^{
        if (usesHandler)
            ((void (*)(id, SEL, id, id))SGOriginalStartWithHandler[kind])(manager,
                sel_registerName(SGMotionHandlerNames[kind]), queue, handler);
        else ((void (*)(id, SEL))SGOriginalStart[kind])(manager, sel_registerName(SGMotionStartNames[kind]));
    });
}

static void SGMotionPreparePressureStop(SGMotionStream *stream) {
    // The old work must be revoked before the native stop waits for its loop.
    stream.pressureRegistration.cancelled = YES;
    SGMotionResumePressureWork(stream.pressureRegistration, nil);
    stream.pressureRegistration = nil;
    stream.nativeRunning = NO;
    stream.pressureStopsInFlight++;
}

// Called with the stream locked and no stop outstanding. A true result
// leaves this request pending while the caller stops Core Motion outside the lock.
static BOOL SGMotionApplyPressureStart(SGMotionStream *stream, CMMotionManager *manager, NSOperationQueue *queue,
                                      id handler, BOOL usesHandler) {
    SGMotionKind kind = stream.kind;
    SGMode mode = SGCurrentMode(@"altimeter");
    if (mode == SGModeNative && SGMotionPressureHardwareUnavailable(manager)) {
        // Native rejects before registration. Keep the existing request and polling eligibility.
        SGMotionForwardPressureStart(manager, kind, queue, handler, usesHandler);
        return NO;
    }
    if (!SGMotionPressureCallbacks[kind] && (handler || stream.pressureLifecyclePassthrough)) {
        // A native request we cannot tag may register even after stop.
        // Leave this stream native for the lifetime of the manager.
        stream.pressureLifecyclePassthrough = YES;
        SGMotionResumePressureWork(stream.pressureRegistration, nil);
        stream.requested = NO;
        stream.generation++;
        SGMotionCancelTimer(stream);
        stream.lastSample = nil;
        stream.lastSampleProfile = nil;
        stream.queue = nil;
        SGMotionForwardPressureStart(manager, kind, queue, handler, usesHandler);
        return NO;
    }
    if (mode != SGModeNative && stream.nativeRunning) {
        stream.lastSample = nil;
        stream.lastSampleProfile = nil;
        SGMotionPreparePressureStop(stream);
        return YES;
    }
    // Repeated native starts share the run. Each retains its own callback.
    if (mode != SGModeNative || !stream.nativeRunning) stream.generation++;
    SGMotionCancelTimer(stream);
    stream.requested = YES;
    stream.queue = queue;
    stream.handler = handler;
    stream.usesHandler = usesHandler;
    if (mode == SGModeNative) SGMotionStartOriginal(stream); else SGMotionStartVirtual(stream);
    return NO;
}

static void SGMotionResumePressureStream(SGMotionStream *stream) {
    if (!stream.requested || stream.pressureLifecyclePassthrough) return;
    if (SGCurrentMode(@"altimeter") == SGModeNative) SGMotionStartOriginal(stream);
    else SGMotionStartVirtual(stream);
}

static void SGMotionFinishPressureStop(SGMotionStream *stream, __unsafe_unretained CMMotionManager *manager) {
    BOOL anotherStop;
    do {
        anotherStop = NO;
        BOOL stopped = NO;
        __attribute__((objc_precise_lifetime)) NSArray *retainedStarts = nil;
        @try {
            SGMotionCallOriginalStop(manager, stream.kind);
            stopped = YES;
        } @finally {
            @synchronized (stream) {
                if (--stream.pressureStopsInFlight == 0) {
                    BOOL resume = stream.pressureResumeAfterStop;
                    stream.pressureResumeAfterStop = NO;
                    // Dropping a queued callback can release App-owned objects.
                    retainedStarts = [stream.pressureStartsWaiting copy];
                    if (stopped) {
                        if (resume) SGMotionResumePressureStream(stream);
                        // Using the latest rule for a submitted start can open a new stop.
                        SGMotionPressureStart *request;
                        while ((request = stream.pressureStartsWaiting.firstObject)) {
                            anotherStop = SGMotionApplyPressureStart(stream, manager, request.queue, request.handler, request.usesHandler);
                            if (anotherStop) break;
                            [stream.pressureStartsWaiting removeObjectAtIndex:0];
                        }
                    }
                    if (!anotherStop) stream.pressureStartsWaiting = nil;
                }
            }
        }
    } while (anotherStop);
}

static void SGMotionBeginPressure(SGMotionStream *stream, CMMotionManager *manager, NSOperationQueue *queue,
                                  id handler, BOOL usesHandler) {
    BOOL stop = NO;
    @synchronized (stream) {
        if (!stream.pressureStopsInFlight) {
            stop = SGMotionApplyPressureStart(stream, manager, queue, handler, usesHandler);
            if (!stop) return;
        }
        SGMotionPressureStart *request = [SGMotionPressureStart new];
        request.queue = queue;
        request.handler = handler;
        request.usesHandler = usesHandler;
        if (!stream.pressureStartsWaiting) stream.pressureStartsWaiting = [NSMutableArray new];
        [stream.pressureStartsWaiting addObject:request];
    }
    if (stop) SGMotionFinishPressureStop(stream, manager);
}

static void SGMotionUpdatePressureRule(SGMotionStream *stream, CMMotionManager *manager,
                                       SGMotionPressureRegistration *pending) {
    BOOL stop;
    @synchronized (stream) {
        if (pending && stream.pressureRegistration != pending) return;
        // The outstanding stop will apply the current rule before replaying requests.
        if (!stream.requested || stream.pressureLifecyclePassthrough || stream.pressureStopsInFlight) return;
        NSDictionary *rule = SGRule(@"altimeter");
        SGMode mode = SGModeForRule(rule);
        if (stream.runMode == mode && stream.nativeRunning == (mode == SGModeNative) &&
            (mode != SGModeSpoof || [stream.runPressureProfile isEqual:SGMotionPressureProfile(rule)])) return;
        stream.generation++;
        SGMotionCancelTimer(stream);
        stream.lastSample = nil;
        stream.lastSampleProfile = nil;
        stop = stream.nativeRunning;
        if (stop) {
            stream.pressureResumeAfterStop = YES;
            SGMotionPreparePressureStop(stream);
        } else SGMotionResumePressureStream(stream);
    }
    if (stop) SGMotionFinishPressureStop(stream, manager);
}

static void SGMotionBegin(CMMotionManager *manager, SGMotionKind kind, NSOperationQueue *queue, id handler, CMAttitudeReferenceFrame frame, BOOL usesHandler, BOOL usesFrame) {
    SGMotionStream *stream = SGMotionGetStream(manager, kind);
    if (SGMotionIsPressure(kind)) {
        SGMotionBeginPressure(stream, manager, queue, handler, usesHandler);
        return;
    }
    NSString *module = SGMotionModule(kind);
    @synchronized (stream) {
        SGMode mode = SGCurrentMode(module);
        // Core Motion may still deliver operations queued by an earlier native start.
        if (mode != SGModeNative || !stream.nativeRunning) stream.generation++;
        SGMotionCancelTimer(stream);
        if (mode != SGModeNative) {
            SGMotionStopOriginal(stream, manager);
            // The synchronous native stop can outlast the rule at entry.
            mode = SGCurrentMode(module);
        }
        stream.requested = YES; stream.queue = queue; stream.handler = handler; stream.frame = frame;
        stream.usesHandler = usesHandler; stream.usesReferenceFrame = usesFrame;
        if (mode == SGModeNative) SGMotionStartOriginal(stream); else SGMotionStartVirtual(stream);
    }
}

static void SGMotionStart(id self, SEL selector) {
    SGMotionKind kind = SGMotionKindForSelector(selector, SGMotionStartNames);
    if (SGMotionOriginalDepth || !SGMotionLifecycleReady(self, kind)) { ((void (*)(id, SEL))SGOriginalStart[kind])(self, selector); return; }
    SGMotionBegin(self, kind, nil, nil, CMAttitudeReferenceFrameXArbitraryZVertical, NO, NO);
}

static void SGMotionStartHandler(id self, SEL selector, NSOperationQueue *queue, id handler) {
    SGMotionKind kind = SGMotionKindForSelector(selector, SGMotionHandlerNames);
    if (SGMotionOriginalDepth || !SGMotionLifecycleReady(self, kind)) { ((void (*)(id, SEL, id, id))SGOriginalStartWithHandler[kind])(self, selector, queue, handler); return; }
    SGMotionBegin(self, kind, queue, handler, CMAttitudeReferenceFrameXArbitraryZVertical, YES, NO);
}

static void SGMotionStartWithFrame(id self, SEL selector, CMAttitudeReferenceFrame frame) {
    if (SGMotionOriginalDepth || !SGMotionLifecycleReady(self, SGDeviceMotionKind)) {
        ((void (*)(id, SEL, CMAttitudeReferenceFrame))SGOriginalStartFrame)(self, selector, frame);
        return;
    }
    SGMotionBegin(self, SGDeviceMotionKind, nil, nil, frame, NO, YES);
}

static void SGMotionStartWithFrameHandler(id self, SEL selector, CMAttitudeReferenceFrame frame, NSOperationQueue *queue, id handler) {
    if (SGMotionOriginalDepth || !SGMotionLifecycleReady(self, SGDeviceMotionKind)) {
        ((void (*)(id, SEL, CMAttitudeReferenceFrame, id, id))SGOriginalStartFrameHandler)(self, selector, frame, queue, handler);
        return;
    }
    SGMotionBegin(self, SGDeviceMotionKind, queue, handler, frame, YES, YES);
}

static void SGMotionStop(id self, SEL selector) {
    SGMotionKind kind = SGMotionKindForSelector(selector, SGMotionStopNames);
    // A reference-frame change can stop through a subclass on the Core Motion
    // thread. Re-entering the stream lock here can wait on this very start.
    if (SGMotionOriginalDepth || !SGMotionLifecycleReady(self, kind) ||
        (kind == SGDeviceMotionKind && SGMotionNativeFusionStart == self)) {
        ((void (*)(id, SEL))SGOriginalStop[kind])(self, selector);
        return;
    }
    SGMotionStream *stream = SGMotionGetStream(self, kind);
    if (SGMotionIsPressure(kind)) {
        BOOL stop;
        // App-owned objects can run dealloc when a request is discarded.
        __attribute__((objc_precise_lifetime)) NSArray *discardedStarts;
        __attribute__((objc_precise_lifetime)) id discardedHandler;
        __attribute__((objc_precise_lifetime)) NSOperationQueue *discardedQueue;
        @synchronized (stream) {
            stream.requested = NO;
            stream.generation++;
            SGMotionCancelTimer(stream);
            discardedHandler = stream.handler;
            discardedQueue = stream.queue;
            discardedStarts = stream.pressureStartsWaiting;
            stream.handler = nil;
            stream.queue = nil;
            stream.pressureStartsWaiting = nil;
            stream.pressureResumeAfterStop = NO;
            stop = stream.nativeRunning || stream.pressureStopsInFlight || stream.pressureLifecyclePassthrough ||
                SGCurrentMode(@"altimeter") == SGModeNative;
            if (stop) SGMotionPreparePressureStop(stream);
        }
        // An inline App callback can issue its own synchronous stop while
        // another thread is waiting for Core Motion to return from that callback.
        if (stop) SGMotionFinishPressureStop(stream, self);
        return;
    }
    @synchronized (stream) {
        stream.requested = NO; stream.generation++; SGMotionCancelTimer(stream);
        if (stream.nativeRunning) SGMotionStopOriginal(stream, self);
        else if (SGCurrentMode(SGMotionModule(kind)) == SGModeNative) SGMotionCallOriginalStop(self, kind);
        stream.handler = nil; stream.queue = nil;
    }
}

static BOOL SGMotionPressureUsesNativeLifecycle(id manager, SGMotionKind kind) {
    if (!SGMotionIsPressure(kind) || SGMotionPressureCallbacks[kind]) return NO;
    NSArray<SGMotionStream *> *streams = objc_getAssociatedObject(manager, &SGMotionStreamsKey);
    SGMotionStream *stream = streams[kind];
    return stream.pressureLifecyclePassthrough;
}

static id SGMotionReadNativePressure(id manager, SEL selector, SGMotionKind kind, BOOL app) {
    id sample = ((id (*)(id, SEL))SGOriginalData[kind])(manager, selector);
    // The framework can read this getter internally while delivering a callback.
    if (app) SGMotionMarkPressureDelivery(sample);
    return sample;
}

static id SGMotionData(id self, SEL selector) {
    SGMotionKind kind = SGMotionKindForSelector(selector, SGMotionDataNames);
    BOOL pressure = SGMotionIsPressure(kind);
    BOOL lifecycleReady = SGMotionLifecycleReady(self, kind);
    if (SGMotionOriginalDepth || (!pressure && !lifecycleReady))
        return ((id (*)(id, SEL))SGOriginalData[kind])(self, selector);
    if (pressure && (!lifecycleReady || !SGMotionPressureCallbacks[kind])) {
        BOOL app = SGIsDirectAppCaller(__builtin_return_address(0));
        if (!app || !lifecycleReady || SGMotionPressureUsesNativeLifecycle(self, kind))
            return SGMotionReadNativePressure(self, selector, kind, app);
    }
    NSString *module = SGMotionModule(kind);
    SGMode mode = SGCurrentMode(module);
    id nativeSample = nil;
    BOOL didReadNative = NO;
    do {
        if (mode == SGModeNative) {
            nativeSample = ((id (*)(id, SEL))SGOriginalData[kind])(self, selector);
            SGMotionMarkDelivery(nativeSample, self, kind, nil);
            didReadNative = YES;
            mode = SGCurrentMode(module);
        }
        if (mode == SGModeSpoof) {
            SGMotionStream *stream = SGMotionGetStream(self, kind);
            BOOL nativePressure;
            @synchronized (stream) {
                // A callback start may have handed this stream back to Core Motion.
                nativePressure = pressure && stream.pressureLifecyclePassthrough;
                if (!nativePressure) {
                    NSDictionary *rule = SGRule(module);
                    mode = SGModeForRule(rule);
                    if (mode == SGModeSpoof) {
                        id sample = stream.lastSample;
                        if (sample && !SGMotionSampleProfileMatches(kind, rule, stream.lastSampleProfile))
                            return nil;
                        return sample;
                    }
                }
            }
            if (nativePressure)
                return didReadNative ? nativeSample : SGMotionReadNativePressure(self, selector, kind, YES);
        }
        // If the rule returned to native while waiting, fetch the original outside the stream lock.
    } while (mode == SGModeNative && !didReadNative);
    return mode == SGModeNative ? nativeSample : nil;
}

static id SGMotionNativePressureData(id self, SEL selector) {
    SGMotionKind kind = SGMotionKindForSelector(selector, SGMotionDataNames);
    return SGMotionReadNativePressure(self, selector, kind,
        !SGMotionOriginalDepth && SGIsDirectAppCaller(__builtin_return_address(0)));
}

static BOOL SGMotionAvailable(id self, SEL selector) {
    SGMotionKind kind = SGMotionKindForSelector(selector, SGMotionAvailableNames);
    // Pressure availability follows the separate altitude rule. Using the
    // phone-motion rule here could report a pressure sensor as available even
    // when altitude protection is set to hide it.
    SGMode mode = SGCurrentMode(SGMotionModule(kind));
    if (SGMotionOriginalDepth || !SGMotionLifecycleReady(self, kind) || mode == SGModeNative ||
        (kind == SGDeviceMotionKind && SGMotionNativeFusionQuery(self, __builtin_return_address(0))))
        return ((BOOL (*)(id, SEL))SGOriginalAvailable[kind])(self, selector);
    return mode == SGModeSpoof;
}

static BOOL SGMotionActive(id self, SEL selector) {
    SGMotionKind kind = SGMotionKindForSelector(selector, SGMotionActiveNames);
    NSString *module = SGMotionModule(kind);
    BOOL pressure = SGMotionIsPressure(kind);
    SGMode mode = SGCurrentMode(module);
    if (SGMotionOriginalDepth || !SGMotionLifecycleReady(self, kind) || mode == SGModeNative ||
        SGMotionPressureUsesNativeLifecycle(self, kind) ||
        (pressure && !SGMotionPressureCallbacks[kind] && !SGIsDirectAppCaller(__builtin_return_address(0))) ||
        (kind == SGDeviceMotionKind && SGMotionNativeFusionQuery(self, __builtin_return_address(0))))
        return ((BOOL (*)(id, SEL))SGOriginalActive[kind])(self, selector);
    if (kind == SGDeviceMotionKind && SGMotionNativeFusionStart == self) {
        // The thread that owns the stream lock may be waiting for this native start.
        NSArray<SGMotionStream *> *streams = objc_getAssociatedObject(self, &SGMotionStreamsKey);
        BOOL requested = streams[kind].requested;
        mode = SGCurrentMode(module);
        if (mode != SGModeNative) return mode == SGModeSpoof && requested;
        return ((BOOL (*)(id, SEL))SGOriginalActive[kind])(self, selector);
    }
    SGMotionStream *stream = SGMotionGetStream(self, kind);
    @synchronized (stream) {
        mode = SGCurrentMode(module);
        if (mode != SGModeNative && (!pressure || !stream.pressureLifecyclePassthrough))
            return mode == SGModeSpoof && (pressure ? stream.timer != nil : stream.requested);
    }
    return ((BOOL (*)(id, SEL))SGOriginalActive[kind])(self, selector);
}

static void SGMotionSetInterval(id self, SEL selector, NSTimeInterval interval) {
    SGMotionKind kind = SGMotionKindForSelector(selector, SGMotionSetIntervalNames);
    ((void (*)(id, SEL, NSTimeInterval))SGOriginalSetInterval[kind])(self, selector, interval);
    if (SGMotionOriginalDepth || !SGMotionLifecycleReady(self, kind)) return;
    NSString *module = SGMotionModule(kind);
    if (SGCurrentMode(module) == SGModeNative) return;
    SGMotionStream *stream = SGMotionGetStream(self, kind);
    @synchronized (stream) {
        // The original setter already updated the native interval. A pending transition owns any change of source.
        if (stream.pressureLifecyclePassthrough || stream.pressureStopsInFlight ||
            stream.nativeRunning || SGCurrentMode(module) == SGModeNative) return;
        stream.generation++;
        SGMotionStartVirtual(stream);
    }
}

static CMAttitudeReferenceFrame SGMotionFrames(id self, SEL selector) {
    SGMode mode = SGCurrentMode(@"motion");
    if (SGMotionOriginalDepth || !SGMotionLifecycleReady(nil, SGDeviceMotionKind) || mode == SGModeNative ||
        SGMotionNativeFusionQuery(nil, __builtin_return_address(0)))
        return ((CMAttitudeReferenceFrame (*)(id, SEL))SGOriginalFrames)(self, selector);
    return mode == SGModeSpoof ? (CMAttitudeReferenceFrame)(CMAttitudeReferenceFrameXArbitraryZVertical | CMAttitudeReferenceFrameXArbitraryCorrectedZVertical | CMAttitudeReferenceFrameXMagneticNorthZVertical | CMAttitudeReferenceFrameXTrueNorthZVertical) : (CMAttitudeReferenceFrame)0;
}

static CMAttitudeReferenceFrame SGMotionFrame(id self, SEL selector) {
    if (SGMotionOriginalDepth || !SGMotionLifecycleReady(self, SGDeviceMotionKind) || SGCurrentMode(@"motion") == SGModeNative ||
        SGMotionNativeFusionQuery(self, __builtin_return_address(0)))
        return ((CMAttitudeReferenceFrame (*)(id, SEL))SGOriginalFrame)(self, selector);
    // A reentrant read on Core Motion's run loop must not wait for stream setup.
    NSArray<SGMotionStream *> *streams = objc_getAssociatedObject(self, &SGMotionStreamsKey);
    SGMotionStream *stream = streams[SGDeviceMotionKind];
    return stream ? stream.frame : CMAttitudeReferenceFrameXArbitraryZVertical;
}

static BOOL SGMotionHasMethod(Class cls, SEL selector, const char *result, NSUInteger count, const char *const *arguments) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method_getNumberOfArguments(method) != count + 2) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (strcmp(signature.methodReturnType, result) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    for (NSUInteger i = 0; i < count; i++) {
        const char *actual = [signature getArgumentTypeAtIndex:i + 2];
        if (strcmp(actual, arguments[i])) return NO;
    }
    return YES;
}

static const void *SGMotionCoreMotionMethodImage(Class cls, IMP implementation) {
    const char *path = class_getImageName(cls);
    if (!path || strcmp(path, "/System/Library/Frameworks/CoreMotion.framework/CoreMotion")) return NULL;
    const void *address = (const void *)implementation;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info owner = {0};
    return dladdr(address, &owner) && owner.dli_fname && !strcmp(owner.dli_fname, path) ? owner.dli_fbase : NULL;
}

static IMP SGMotionPressureMethod(Class cls, SEL selector, const void *image, const char *result, NSUInteger count, const char **arguments) {
    if (!image || !SGMotionHasMethod(cls, selector, result, count, arguments)) return NULL;
    IMP implementation = method_getImplementation(class_getInstanceMethod(cls, selector));
    return SGMotionCoreMotionMethodImage(cls, implementation) == image ? implementation : NULL;
}

static const void *SGMotionPreparePrivateFrame(Class cls, Method start) {
    Class parent = class_getSuperclass(cls);
    if (!start || parent != NSObject.class || strcmp(method_getTypeEncoding(start), "v40@0:8Q16@24@?32")) return NULL;
    if (start == class_getInstanceMethod(parent, method_getName(start))) return NULL;
    SEL selector = @selector(attitudeReferenceFrame);
    Method frame = class_getInstanceMethod(cls, selector);
    if (!frame || frame == class_getInstanceMethod(parent, selector) ||
        strcmp(method_getTypeEncoding(frame), "Q16@0:8")) return NULL;
    const void *image = SGMotionCoreMotionMethodImage(cls, method_getImplementation(start));
    IMP getter = method_getImplementation(frame);
    if (!image || SGMotionCoreMotionMethodImage(cls, getter) != image) return NULL;
    SGMotionNativeFrameGetter = (CMAttitudeReferenceFrame (*)(id, SEL))getter;
    return image;
}

static void SGMotionResolveFusionStartRange(Class cls, Method start, const void *image) {
    if (!image) return;
    const struct {
        Class owner;
        SEL selector;
        const char *encoding;
    } methods[] = {
        {cls, @selector(stopDeviceMotionUpdates), "v16@0:8"},
        {cls, @selector(isDeviceMotionAvailable), "B16@0:8"},
        {cls, @selector(isDeviceMotionActive), "B16@0:8"},
        {object_getClass(cls), @selector(availableAttitudeReferenceFrames), "Q16@0:8"},
    };
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(*methods); i++) {
        Class owner = methods[i].owner;
        SEL selector = methods[i].selector;
        Method method = class_getInstanceMethod(owner, selector);
        if (!method || method == class_getInstanceMethod(class_getSuperclass(owner), selector) ||
            strcmp(methods[i].encoding, method_getTypeEncoding(method)) ||
            SGMotionCoreMotionMethodImage(cls, method_getImplementation(method)) != image) return;
    }
    const void *address = (const void *)method_getImplementation(start);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    SGFunctionRange range;
    if (SGResolveFunctionRanges(image, &address, &range, 1)) SGMotionFusionStartRange = range;
}

static BOOL SGMotionInstallStreamHook(Class cls, SEL selector, IMP replacement, _Atomic(IMP) *slot) {
    Method entry = class_getInstanceMethod(cls, selector);
    if (!entry) return NO;
    IMP current = method_getImplementation(entry);
    if (current == replacement) return NO;
    // Core Motion can enter the replacement before the backend writes its predecessor.
    atomic_store_explicit(slot, current, memory_order_release);
    IMP predecessor = NULL;
    if (!SGInstallInstanceHook(cls, selector, replacement, &predecessor)) return NO;
    atomic_store_explicit(slot, predecessor, memory_order_release);
    return YES;
}

static BOOL SGMotionPressureHasStorage(Class sample, SEL getter, const char *name) {
    if (!getter) return NO;
    objc_property_t property = class_getProperty(sample, sel_getName(getter));
    char *storage = property_copyAttributeValue(property, "V");
    BOOL matches = storage && !strcmp(storage, name) && class_getInstanceVariable(sample, name);
    free(storage);
    return matches;
}

static void SGMotionPreparePressureSamples(SGDirectPressureSample resolved) {
    Class sample = resolved.sampleClass;
    const void *image = resolved.image;
    SEL reading = resolved.aggregate;
    SGMotionPressureClass = sample;
    SGMotionPressureInitSelector = resolved.initializer;
    SGMotionPressureInit = (SGMotionPressureInitializer)resolved.constructor;

    if (!SGDirectPressureRetainedReadsMatch(&resolved, class_getInstanceMethod)) return;
    const char *objectArguments[] = {@encode(id)};
    static _Atomic(IMP) originalReading, originalTime, originalDescription, originalEncoder, originalWriter, originalValueForKey;
    SEL timestamp = @selector(timestamp), description = @selector(description), encoder = @selector(encodeWithCoder:);
    if (reading) {
        IMP read = imp_implementationWithBlock(^SGMotionPressureReading(id object) {
            id receiver = SGMotionPressureReceiver(object, NULL, NULL);
            SGMotionPressureReading (*original)(id, SEL) = (SGMotionPressureReading (*)(id, SEL))originalReading;
            if (receiver == object) {
                SGMotionPressureReading value = original(object, reading);
                receiver = SGMotionPressureReceiver(object, NULL, NULL);
                if (receiver == object) return value;
            }
            return receiver ? original(receiver, reading) : (SGMotionPressureReading){NAN, NAN};
        });
        if (!SGMotionInstallStreamHook(sample, reading, read, &originalReading)) {
            imp_removeBlock(read);
            return;
        }
    }
    IMP time = imp_implementationWithBlock(^NSTimeInterval(id object) {
        id receiver = SGMotionPressureReceiver(object, NULL, NULL);
        NSTimeInterval (*original)(id, SEL) = (NSTimeInterval (*)(id, SEL))originalTime;
        if (receiver == object) {
            NSTimeInterval value = original(object, timestamp);
            receiver = SGMotionPressureReceiver(object, NULL, NULL);
            if (receiver == object) return value;
        }
        return receiver ? original(receiver, timestamp) : 0;
    });
    IMP describe = imp_implementationWithBlock(^id(id object) {
        id receiver = SGMotionPressureReceiver(object, NULL, NULL);
        id (*original)(id, SEL) = (id (*)(id, SEL))originalDescription;
        if (receiver == object) {
            id value = original(object, description);
            receiver = SGMotionPressureReceiver(object, NULL, NULL);
            if (receiver == object) return value;
        }
        return receiver ? original(receiver, description) : @"<CMAmbientPressureData: unavailable>";
    });
    IMP encode = imp_implementationWithBlock(^(id object, NSCoder *coder) {
        id receiver = SGMotionPressureReceiver(object, NULL, NULL);
        if (receiver) ((void (*)(id, SEL, id))originalEncoder)(receiver, encoder, coder);
        else [coder failWithError:[NSError errorWithDomain:NSCocoaErrorDomain code:NSCoderInvalidValueError userInfo:nil]];
    });
    BOOL copied = SGMotionInstallStreamHook(sample, @selector(copyWithZone:), (IMP)SGMotionPressureCopy, &SGMotionPressureOriginalCopy);
    BOOL timeInstalled = SGMotionInstallStreamHook(sample, timestamp, time, &originalTime);
    BOOL descriptionInstalled = SGMotionInstallStreamHook(sample, description, describe, &originalDescription);
    BOOL encodingInstalled = SGMotionInstallStreamHook(sample, encoder, encode, &originalEncoder);
    if (!timeInstalled) imp_removeBlock(time);
    if (!descriptionInstalled) imp_removeBlock(describe);
    if (!encodingInstalled) imp_removeBlock(encode);
    if (!copied || !timeInstalled || !descriptionInstalled || !encodingInstalled) return;

    const SEL measurements[] = {resolved.pressure, resolved.temperature};
    static _Atomic(IMP) originals[sizeof(measurements) / sizeof(*measurements)];
    for (NSUInteger i = 0; i < sizeof(measurements) / sizeof(*measurements); i++) {
        SEL selector = measurements[i];
        if (!selector) continue;
        _Atomic(IMP) *original = &originals[i];
        IMP measurement = imp_implementationWithBlock(^NSMeasurement *(id object) {
            NSMeasurement *(*readMeasurement)(id, SEL) = (NSMeasurement *(*)(id, SEL))*original;
            id receiver = SGMotionPressureReceiver(object, NULL, NULL);
            if (receiver == object) {
                NSMeasurement *value = readMeasurement(object, selector);
                receiver = SGMotionPressureReceiver(object, NULL, NULL);
                if (receiver == object) return value;
            }
            // The original getter creates the measurement and chooses its units.
            return receiver ? readMeasurement(receiver, selector) : nil;
        });
        if (!SGMotionInstallStreamHook(sample, selector, measurement, original)) {
            imp_removeBlock(measurement);
            if (!reading) return;
        }
    }

    SEL valueForKey = @selector(valueForKey:);
    if (SGMotionHasMethod(sample, valueForKey, @encode(id), 1, objectArguments) &&
        class_getMethodImplementation(sample, valueForKey) == class_getMethodImplementation(NSObject.class, valueForKey)) {
        BOOL storedPressure = SGMotionPressureHasStorage(sample, resolved.pressure, "_pressure");
        BOOL storedTemperature = SGMotionPressureHasStorage(sample, resolved.temperature, "_temperature");
        IMP backingValue = imp_implementationWithBlock(^id(id object, NSString *key) {
            id (*original)(id, SEL, NSString *) = (id (*)(id, SEL, NSString *))originalValueForKey;
            BOOL measurement = (storedPressure && [key isEqualToString:@"_pressure"]) ||
                (storedTemperature && [key isEqualToString:@"_temperature"]);
            if (!measurement && ![key isEqualToString:@"internal"] && ![key isEqualToString:@"_internal"] &&
                ![key isEqualToString:@"internalLogItem"] && ![key isEqualToString:@"_internalLogItem"])
                return original(object, valueForKey, key);
            NSDictionary *profile = nil;
            NSTimeInterval time = 0;
            id receiver = SGMotionPressureReceiver(object, &profile, &time);
            if (receiver == object) {
                id value = original(object, valueForKey, key);
                receiver = SGMotionPressureReceiver(object, &profile, &time);
                if (receiver == object) return value;
            }
            if (!receiver) return nil;
            if (measurement) return original(receiver, valueForKey, key);
            // KVC exposes mutable backing objects. Give this read its own fixed
            // sample so the caller cannot change what later reads return.
            id replacement = SGMotionCreatePressureSample(profile, time);
            return replacement ? original(replacement, valueForKey, key) : nil;
        });
        if (!SGMotionInstallStreamHook(sample, valueForKey, backingValue, &originalValueForKey)) imp_removeBlock(backingValue);
    }
    SEL writer = sel_registerName("sr_writeUTF8RepresentationToOutputStream:");
    if (SGMotionPressureMethod(sample, writer, image, @encode(NSInteger), 1, objectArguments)) {
        IMP write = imp_implementationWithBlock(^NSInteger(id object, NSOutputStream *stream) {
            id receiver = SGMotionPressureReceiver(object, NULL, NULL);
            return receiver ? ((NSInteger (*)(id, SEL, id))originalWriter)(receiver, writer, stream) : -1;
        });
        if (!SGMotionInstallStreamHook(sample, writer, write, &originalWriter)) imp_removeBlock(write);
    }
    SGMotionPressureReadsReady = true;
}

static BOOL SGMotionInstallPressureLifecycle(Class manager, SGMotionKind kind) {
    SEL start = sel_registerName(SGMotionStartNames[kind]), handler = sel_registerName(SGMotionHandlerNames[kind]);
    SEL stop = sel_registerName(SGMotionStopNames[kind]);
    SEL active = sel_registerName(SGMotionActiveNames[kind]), setter = sel_registerName(SGMotionSetIntervalNames[kind]);
    return SGMotionInstallStreamHook(manager, start, (IMP)SGMotionStart, &SGOriginalStart[kind]) &&
        SGMotionInstallStreamHook(manager, handler, (IMP)SGMotionStartHandler, &SGOriginalStartWithHandler[kind]) &&
        SGMotionInstallStreamHook(manager, stop, (IMP)SGMotionStop, &SGOriginalStop[kind]) &&
        SGMotionInstallStreamHook(manager, active, (IMP)SGMotionActive, &SGOriginalActive[kind]) &&
        SGMotionInstallStreamHook(manager, setter, (IMP)SGMotionSetInterval, &SGOriginalSetInterval[kind]);
}

static BOOL SGMotionInstallFusionFrameHooks(Class cls, Method privateStartMethod, const void *privateStartImage,
                                            NSMutableArray<NSString *> *entries) {
    SEL frameStart = @selector(startDeviceMotionUpdatesUsingReferenceFrame:);
    SEL frameHandler = @selector(startDeviceMotionUpdatesUsingReferenceFrame:toQueue:withHandler:);
    const char *frameArguments[] = {@encode(CMAttitudeReferenceFrame)};
    const char *frameHandlerArguments[] = {@encode(CMAttitudeReferenceFrame), @encode(id), "@?"};
    // The public frame starts share the same native subscription and stop.
    BOOL hasFrameStart = SGMotionHasMethod(cls, frameStart, @encode(void), 1, frameArguments);
    BOOL hasFrameHandler = SGMotionHasMethod(cls, frameHandler, @encode(void), 3, frameHandlerArguments);
    if ((hasFrameStart && !SGMotionInstallStreamHook(cls, frameStart, (IMP)SGMotionStartWithFrame, &SGOriginalStartFrame)) ||
        (hasFrameHandler && !SGMotionInstallStreamHook(cls, frameHandler, (IMP)SGMotionStartWithFrameHandler,
            &SGOriginalStartFrameHandler)))
        return NO;

    if (privateStartImage) {
        SEL privateStart = method_getName(privateStartMethod);
        SGMotionPrivateFrameInstalled = SGMotionInstallStreamHook(cls, privateStart,
            (IMP)SGMotionStartPrivateFrameHandler, &SGOriginalStartPrivateFrameHandler);
        if (SGMotionPrivateFrameInstalled)
            [entries addObject:NSStringFromSelector(privateStart)];
    }
    if (hasFrameStart) [entries addObject:NSStringFromSelector(frameStart)];
    if (hasFrameHandler) [entries addObject:NSStringFromSelector(frameHandler)];
    Class metaclass = object_getClass(cls);
    SEL frames = @selector(availableAttitudeReferenceFrames), frame = @selector(attitudeReferenceFrame);
    if (SGMotionHasMethod(metaclass, frames, @encode(CMAttitudeReferenceFrame), 0, NULL) &&
        SGMotionInstallStreamHook(metaclass, frames, (IMP)SGMotionFrames, &SGOriginalFrames))
        [entries addObject:NSStringFromSelector(frames)];
    SGMotionFrameInstalled = SGMotionHasMethod(cls, frame, @encode(CMAttitudeReferenceFrame), 0, NULL) &&
        SGMotionInstallStreamHook(cls, frame, (IMP)SGMotionFrame, &SGOriginalFrame);
    if (SGMotionFrameInstalled) [entries addObject:NSStringFromSelector(frame)];
    return YES;
}

void SGInstallMotionHooks(void) {
    SGInstallMotionHooksWithResolvedInstaller(NULL);
}

void SGInstallMotionHooksWithResolvedInstaller(SGResolvedFunctionHook installResolvedHook) {
    SGMotionInstallResolvedHook = installResolvedHook;
    SGMotionPrepareSyntheticGetters();
    Class cls = NSClassFromString(@"CMMotionManager");
    if (!cls) { SGRegisterModule(@"motion", @"unavailable", @[]); return; }
    SGMotionManagers = [NSHashTable weakObjectsHashTable];
    SGMotionScheduler = dispatch_queue_create("dev.torrekie.reverie.motion", DISPATCH_QUEUE_SERIAL);
    SGMotionAppliedMode = SGCurrentMode(@"motion");
    SGMotionAppliedRule = SGRule(@"motion");
    NSMutableArray *entries = [NSMutableArray array];
    SEL privateStart = sel_registerName("startDeviceMotionUpdatesPrivateUsingReferenceFrame:toQueue:withHandler:");
    Method privateStartMethod = class_getInstanceMethod(cls, privateStart);
    const void *privateStartImage = SGMotionPreparePrivateFrame(cls, privateStartMethod);
    SGMotionResolveFusionStartRange(cls, privateStartMethod, privateStartImage);
    for (NSUInteger i = 0; i < SGAmbientPressureKind; i++) {
        // An installed hook keeps forwarding until the lifecycle can both own and stop requests.
        if (!SGPhoneMotionLifecycleMatches(cls, (SGPhoneMotionKind)i, SGMotionHasMethod) ||
            !SGMotionInstallStreamHook(cls, sel_registerName(SGMotionStopNames[i]), (IMP)SGMotionStop, &SGOriginalStop[i]) ||
            !SGMotionInstallStreamHook(cls, sel_registerName(SGMotionStartNames[i]), (IMP)SGMotionStart, &SGOriginalStart[i]) ||
            !SGMotionInstallStreamHook(cls, sel_registerName(SGMotionHandlerNames[i]), (IMP)SGMotionStartHandler, &SGOriginalStartWithHandler[i])) continue;
        if (i == SGDeviceMotionKind && !SGMotionInstallFusionFrameHooks(cls, privateStartMethod, privateStartImage, entries)) continue;
        [entries addObjectsFromArray:@[@(SGMotionStartNames[i]), @(SGMotionHandlerNames[i]), @(SGMotionStopNames[i])]];
        if (SGMotionInstallStreamHook(cls, sel_registerName(SGMotionDataNames[i]), (IMP)SGMotionData, &SGOriginalData[i])) [entries addObject:@(SGMotionDataNames[i])];
        if (SGMotionInstallStreamHook(cls, sel_registerName(SGMotionAvailableNames[i]), (IMP)SGMotionAvailable, &SGOriginalAvailable[i])) [entries addObject:@(SGMotionAvailableNames[i])];
        if (SGMotionInstallStreamHook(cls, sel_registerName(SGMotionActiveNames[i]), (IMP)SGMotionActive, &SGOriginalActive[i])) [entries addObject:@(SGMotionActiveNames[i])];
        if (SGMotionInstallStreamHook(cls, sel_registerName(SGMotionSetIntervalNames[i]), (IMP)SGMotionSetInterval, &SGOriginalSetInterval[i])) [entries addObject:@(SGMotionSetIntervalNames[i])];
        atomic_store_explicit(&SGMotionPhoneReady[i], true, memory_order_release);
    }
    NSMutableArray<NSString *> *pressureEntries = [NSMutableArray array];
    SGDirectPressureSample sample;
    BOOL hasSample = SGResolveDirectPressureSample(&sample);
    BOOL pressureInstalled = NO;
    for (NSUInteger i = SGAmbientPressureKind; i < SGMotionKindCount; i++) {
        BOOL compensated = i == SGCompensatedPressureKind;
        Method registration = NULL;
        BOOL lifecycle = SGResolveDirectPressureStream(cls, compensated, &SGMotionPressureIntervalGetters[i],
            &SGMotionPressureIntervalSelectors[i], &registration);
        const void *image = lifecycle ? SGMotionCoreMotionMethodImage(cls, SGMotionPressureIntervalGetters[i]) : NULL;
        // The outer block parameter suffices for nil. Prove nonnull delivery
        // from the native registration and producer before replacing either.
        BOOL callbacks = image && sample.image == image &&
            SGPressureDeliveryMatches(cls, compensated, registration, &sample);
        // Both kinds of native starts can register after a synchronous stop.
        lifecycle = image && (callbacks || hasSample) &&
            SGMotionInstallStreamHook(cls, method_getName(registration), (IMP)SGMotionRegisterPressure,
                                      &SGOriginalPressureRegistration[i]);
        if (lifecycle) {
            SGMotionPressureRegistrationImage[i] = image;
            lifecycle = SGMotionInstallPressureLifecycle(cls, i);
        }
        SEL getter = sel_registerName(SGMotionDataNames[i]);
        if (!lifecycle && (!hasSample ||
            !SGDirectPressureGetterMatches(cls, getter, sample.image, class_getInstanceMethod))) continue;
        if (hasSample && !SGMotionPressureClass) SGMotionPreparePressureSamples(sample);

        // Choose the getter only after the other hooks have been installed.
        // A partial lifecycle can still register samples from native polling.
        if (lifecycle) {
            if (!SGMotionInstallStreamHook(cls, getter, (IMP)SGMotionData, &SGOriginalData[i])) continue;
            if (!pressureInstalled) {
                SEL available = sel_registerName("isAmbientPressureAvailable");
                if (class_getInstanceMethod(cls, available) != class_getInstanceMethod(class_getSuperclass(cls), available))
                    SGMotionNativePressureAvailability = SGMotionPressureMethod(cls, available, image, @encode(BOOL), 0, NULL);
            }
            SGMotionPressureCallbacks[i] = callbacks;
            atomic_store_explicit(&SGMotionPressureReady[i], true, memory_order_release);
            pressureInstalled = YES;
            [pressureEntries addObject:@(SGMotionStartNames[i])];
            if (callbacks) [pressureEntries addObject:@(SGMotionHandlerNames[i])];
        } else if (SGMotionPressureReadsReady &&
                   SGMotionInstallStreamHook(cls, getter, (IMP)SGMotionNativePressureData, &SGOriginalData[i])) {
            [pressureEntries addObject:NSStringFromSelector(getter)];
        }
    }
    if (pressureInstalled) {
        [pressureEntries addObject:@"Native hardware capability and authorization queries are preserved"];
        [pressureEntries addObject:SGMotionPressureInit ? @"Fixed pressure and temperature use the native sample constructor" :
            @"Fixed streams withhold readings because the native sample constructor could not be verified"];
        if (SGMotionPressureReadsReady) [pressureEntries addObject:@"Retained readings from intercepted streams also follow the fixed settings"];
    }
    SGRegisterModule(@"ambientPressure", pressureEntries.count ? @"partial" : @"unavailable", pressureEntries);
    [[NSNotificationCenter defaultCenter] addObserverForName:@"SGConfigurationDidChange" object:nil queue:nil usingBlock:^(NSNotification *note) {
        (void)note;
        NSDictionary *rule = SGRule(@"motion");
        SGMode mode = SGModeForRule(rule);
        BOOL motionChanged = mode != SGMotionAppliedMode || (mode != SGModeNative && ![rule isEqual:SGMotionAppliedRule]);
        SGMotionAppliedMode = mode; SGMotionAppliedRule = rule;
        NSArray *managers; @synchronized (SGMotionManagers) { managers = SGMotionManagers.allObjects; }
        for (CMMotionManager *manager in managers) {
            NSArray *streams = objc_getAssociatedObject(manager, &SGMotionStreamsKey);
            for (SGMotionStream *stream in streams) {
                if (SGMotionIsPressure(stream.kind)) {
                    if (pressureInstalled) SGMotionUpdatePressureRule(stream, manager, nil);
                    continue;
                }
                @synchronized (stream) {
                    // A request can change the stream after worker publication and before the notification.
                    NSString *module = SGMotionModule(stream.kind);
                    SGMode current = SGCurrentMode(module);
                    if (current == SGModeNative && stream.requested && stream.runMode == SGModeNative && stream.nativeRunning)
                        continue;
                    if (!motionChanged && (!stream.requested || (stream.runMode == current &&
                        stream.nativeRunning == (current == SGModeNative)))) continue;
                    stream.generation++; SGMotionCancelTimer(stream); SGMotionStopOriginal(stream, manager); stream.lastSample = nil;
                    stream.lastSampleProfile = nil;
                    if (!stream.requested) continue;
                    // A synchronous native stop can outlast the rule that initiated it.
                    if (SGCurrentMode(module) == SGModeNative) SGMotionStartOriginal(stream);
                    else SGMotionStartVirtual(stream);
                }
            }
        }
    }];
    // Unavailable has no complete native start/error trace yet. It is not a supported UI profile.
    SGRegisterModule(@"motion", entries.count ? @"partial" : @"unavailable", entries);
}
