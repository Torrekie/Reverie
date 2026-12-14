#import "SGRuntime.h"
#import "SGLocationAccess.h"
#import "SGHeadingSample.h"
#import "SGRegionStore.h"
#import "../Shared/SGFunctionRange.h"
#import <CoreLocation/CoreLocation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdbool.h>
#import <math.h>
#import <string.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

@interface SGSyntheticHeading : CLHeading
@property(nonatomic) CLLocationDirection sgDirection;
@property(nonatomic, copy) NSDate *sgTimestamp;
@end

@implementation SGSyntheticHeading
+ (BOOL)supportsSecureCoding { return YES; }
- (CLLocationDirection)magneticHeading { return _sgDirection; }
- (CLLocationDirection)trueHeading { return _sgDirection; }
- (CLLocationDirection)headingAccuracy { return 1; }
- (CLHeadingComponentValue)x { return -50 * sin(_sgDirection * M_PI / 180); }
- (CLHeadingComponentValue)y { return 50 * cos(_sgDirection * M_PI / 180); }
- (CLHeadingComponentValue)z { return 0; }
- (NSDate *)timestamp { return _sgTimestamp; }
- (id)copyWithZone:(NSZone *)zone { (void)zone; return self; }
- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super init];
    if (self) { _sgDirection = [coder decodeDoubleForKey:@"direction"]; _sgTimestamp = [coder decodeObjectOfClass:NSDate.class forKey:@"timestamp"]; }
    return self;
}
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeDouble:_sgDirection forKey:@"direction"]; [coder encodeObject:_sgTimestamp forKey:@"timestamp"];
}
- (NSString *)description {
    return [NSString stringWithFormat:@"<CLHeading: magnetic %.3f, true %.3f, accuracy %.3f, x %.3f, y %.3f, z %.3f, timestamp %@>",
        self.magneticHeading, self.trueHeading, self.headingAccuracy, self.x, self.y, self.z, self.timestamp];
}
- (NSString *)debugDescription { return self.description; }
- (NSString *)shortDescription { return self.description; }
@end

static NSDictionary *SGLocationPositionProfile(NSDictionary *rule) {
    return [rule dictionaryWithValuesForKeys:@[@"latitude", @"longitude", @"altitude", @"accuracy"]];
}

@class SGLocationDelegate;
@interface SGLocationState : NSObject
@property(nonatomic, weak) CLLocationManager *manager;
@property(nonatomic, weak) id<CLLocationManagerDelegate> delegate;
@property(nonatomic, strong) SGLocationDelegate *proxy;
@property(nonatomic) CFRunLoopRef runLoop;
@property(nonatomic) BOOL continuous;
@property(nonatomic) BOOL oneShot;
@property(nonatomic) BOOL oneShotNeedsReplay;
@property(nonatomic) BOOL locationDeliveryDeferred;
@property(nonatomic) BOOL unavailableReported;
@property(nonatomic) BOOL headingRequested;
@property(nonatomic) BOOL headingDeliveryDeferred;
@property(nonatomic) BOOL significantRequested;
@property(nonatomic) BOOL significantDeliveryDeferred;
// Shared delegate callbacks cannot prove that a standard request has ended.
// Retain its cleanup obligation until an explicit original stop.
@property(nonatomic) BOOL nativeLocation;
@property(nonatomic) BOOL nativeHeading;
@property(nonatomic) BOOL nativeSignificant;
@property(nonatomic) uint64_t locationGeneration;
@property(nonatomic) uint64_t headingGeneration;
@property(nonatomic) uint64_t significantGeneration;
@property(nonatomic) uint64_t visitDeliveredGeneration;
@property(nonatomic, strong) NSTimer *locationTimer;
@property(nonatomic, strong) NSTimer *headingTimer;
@property(nonatomic, strong) CLLocation *lastLocation;
@property(nonatomic, copy) NSDictionary *lastLocationProfile;
@property(nonatomic, strong) CLHeading *lastHeading;
@property(nonatomic) CLLocationDirection lastHeadingDirection;
@property(nonatomic) SGMode appliedMode;
@property(nonatomic, copy) NSDictionary *appliedRule;
@property(nonatomic) SGMode significantMode;
@property(nonatomic, copy) NSDictionary *significantRule;
@end

@implementation SGLocationState
- (instancetype)init {
    self = [super init];
    if (self) {
        _runLoop = (CFRunLoopRef)CFRetain(CFRunLoopGetCurrent());
        _appliedRule = SGRule(@"location"); _appliedMode = SGModeForRule(_appliedRule);
        _significantMode = _appliedMode; _significantRule = SGLocationPositionProfile(_appliedRule);
    }
    return self;
}
- (void)dealloc {
    [_locationTimer invalidate]; [_headingTimer invalidate]; CFRelease(_runLoop);
}
@end

static char SGLocationStateKey;
static NSHashTable<SGLocationState *> *SGLocationStates;
static _Thread_local unsigned SGLocationOriginalDepth;
static char SGLocationAuthorizationKey;
static NSObject *SGLocationAuthorizationLock;
static atomic_bool SGLocationAuthorizationAvailable;
static _Atomic(IMP) SGLocationAuthorizationEventPredecessor;
static _Atomic(IMP) SGLocationReadAuthorizationStatusPredecessor, SGLocationReadAuthorizationValidPredecessor;
static _Atomic(IMP) SGLocationSetAuthorizationStatusPredecessor, SGLocationSetAuthorizationValidPredecessor;
static Class SGLocationAuthorizationBacking, SGLocationAuthorizationTracker;
static Ivar SGLocationAuthorizationInternalIvar, SGLocationAuthorizationTrackerIvar;
static SGFunctionRange SGLocationAuthorizationEventRange;

typedef struct {
    __unsafe_unretained id tracker;
    __unsafe_unretained SGLocationAuthorization *authorization;
    CLAuthorizationStatus status;
    BOOL readValid, readStatus, wroteTracker, pendingStatus;
} SGLocationAuthorizationObservation;

static _Thread_local SGLocationAuthorizationObservation *SGLocationAuthorizationEventScope;
static IMP SGLocationOriginalInit;
static IMP SGLocationOriginalSetDelegate;
static IMP SGLocationOriginalDelegate;
static IMP SGLocationOriginalLocation;
static IMP SGLocationOriginalHeading;
static IMP SGLocationOriginalStart;
static IMP SGLocationOriginalStop;
static IMP SGLocationOriginalRequest;
static atomic_bool SGLocationUpdateLifecycle;
static void (*SGLocationOriginalAllowDeferredUpdates)(CLLocationManager *, SEL, CLLocationDistance, NSTimeInterval);
static IMP SGLocationOriginalStartHeading;
static IMP SGLocationOriginalStopHeading;
static BOOL SGLocationHeadingLifecycle;
static IMP SGLocationOriginalHeadingAvailable;
static IMP SGLocationOriginalInstanceHeadingAvailable;
static IMP SGLocationOriginalSetDistanceFilter;
static IMP SGLocationOriginalSetHeadingFilter;
static IMP SGLocationOriginalStartSignificant;
static IMP SGLocationOriginalStopSignificant;
static atomic_bool SGLocationSignificantLifecycle;
static IMP SGLocationOriginalRequestRegionState;
static IMP SGLocationOriginalStartRegion;
static IMP SGLocationOriginalStartLegacyRegion;
static IMP SGLocationOriginalStopRegion;
static IMP SGLocationOriginalMonitoredRegions;
static BOOL SGLocationRegionsReady;
static BOOL SGLocationLegacyRegionGeometryReady;
static BOOL SGLocationRegionLimitReady;
static NSURL *SGLocationStateDirectory;
static Class SGLocationMonitorCircle;
static atomic_bool SGLocationMonitorReady;
static _Atomic(IMP) SGLocationOriginalMonitorAdd;
static _Atomic(IMP) SGLocationOriginalMonitorAddWithState;
static atomic_bool SGLocationMonitorReadsReady;
static Class SGLocationMonitorRecordClass;
static IMP SGLocationMonitorRecordCondition;
static _Atomic(IMP) SGLocationOriginalMonitorRecord;
static _Atomic(IMP) SGLocationOriginalMonitorIdentifiers;
static _Thread_local unsigned SGLocationMonitorNativeReadDepth;
static Class SGLocationCircularRegionClass;
static Class SGLocationBeaconRegionClass;
static BOOL SGLocationCircularRegionQueryReady;
static Class SGLocationLegacyRegionClass;
static char SGLocationLegacyRegionKey;
static IMP SGLocationOriginalLegacyRegionInit;
static IMP SGLocationOriginalLegacyRegionCopy;
static IMP SGLocationOriginalStartVisits;
static IMP SGLocationOriginalStopVisits;
static atomic_bool SGLocationVisitLifecycle;
// Serialize App-level bookkeeping with its corresponding original service call.
static NSObject *SGLocationVisitLock;
static BOOL SGLocationVisitRequested;
static BOOL SGLocationVisitNative;
static BOOL SGLocationVisitNativeCleanup;
static NSDate *SGLocationVisitArrival;
static NSDictionary *SGLocationVisitProfile;
static uint64_t SGLocationVisitGeneration;
static SGMode SGLocationVisitMode;
static NSURL *SGLocationVisitStoreURL;
static Class SGLocationVisitClass;
static SEL SGLocationVisitInitializer;
static IMP SGLocationVisitInitialize;

static void SGLocationScheduleVisit(SGLocationState *state);
static void SGLocationApplyVisits(CLLocationManager *manager);

static BOOL SGLocationIsLegacyCircularRegion(CLRegion *region) {
    return SGLocationLegacyRegionClass && object_getClass(region) == SGLocationLegacyRegionClass &&
        [objc_getAssociatedObject(region, &SGLocationLegacyRegionKey) boolValue];
}

static BOOL SGLocationIsBeaconRegion(CLRegion *region) {
    if (!SGLocationBeaconRegionClass) return NO;
    for (Class cls = object_getClass(region); cls; cls = class_getSuperclass(cls))
        if (cls == SGLocationBeaconRegionClass) return YES;
    return NO;
}

static BOOL SGLocationIsCircularRegion(CLRegion *region) {
    return !SGLocationIsBeaconRegion(region) &&
        ((SGLocationCircularRegionClass && [region isKindOfClass:SGLocationCircularRegionClass]) ||
            SGLocationIsLegacyCircularRegion(region));
}

static BOOL SGLocationHasProtectedRegionIdentifier(CLRegion *region) {
    if (!region || SGCurrentMode(@"location") == SGModeNative || !SGLocationStateDirectory ||
        SGLocationIsBeaconRegion(region)) return NO;
    NSString *identifier = region.identifier;
    if (!identifier.length) return NO;
    NSDictionary *records = SGRegionStoreRead(SGLocationStateDirectory);
    return [records[identifier] isKindOfClass:NSDictionary.class];
}

static BOOL SGLocationIsProtectedRegion(CLRegion *region) {
    if (SGCurrentMode(@"location") == SGModeNative) return NO;
    BOOL protectedRegion = SGLocationIsCircularRegion(region) || SGLocationHasProtectedRegionIdentifier(region);
    // Classification can call an App override before deciding whether to suppress the callback.
    return protectedRegion && SGCurrentMode(@"location") != SGModeNative;
}

static CLLocationCoordinate2D SGLocationFixedRegionCoordinate(NSDictionary *rule) {
    return CLLocationCoordinate2DMake([rule[@"latitude"] doubleValue], [rule[@"longitude"] doubleValue]);
}

static BOOL SGLocationRegionCoordinateMatches(NSDictionary *rule, CLLocationCoordinate2D coordinate) {
    return [rule[@"latitude"] doubleValue] == coordinate.latitude && [rule[@"longitude"] doubleValue] == coordinate.longitude;
}

static CLRegionState SGLocationFixedRegionState(CLRegion *region, CLLocationCoordinate2D coordinate) {
    // The tracked legacy initializer has the same public geometry contract.
    return [(CLCircularRegion *)region containsCoordinate:coordinate] ? CLRegionStateInside : CLRegionStateOutside;
}

typedef id (*SGLocationLegacyRegionInitializer)(id __attribute__((ns_consumed)), SEL,
    CLLocationCoordinate2D, CLLocationDistance, NSString *) __attribute__((ns_returns_retained));
typedef id (*SGLocationLegacyRegionCopier)(id, SEL, NSZone *) __attribute__((ns_returns_retained));

static id SGLocationLegacyRegionInit(id __attribute__((ns_consumed)) region, SEL selector,
    CLLocationCoordinate2D center, CLLocationDistance radius, NSString *identifier) __attribute__((ns_returns_retained));
static id SGLocationLegacyRegionInit(id __attribute__((ns_consumed)) region, SEL selector,
    CLLocationCoordinate2D center, CLLocationDistance radius, NSString *identifier) {
    id result = ((SGLocationLegacyRegionInitializer)SGLocationOriginalLegacyRegionInit)(region, selector, center, radius, identifier);
    if (SGLocationLegacyRegionClass && object_getClass(result) == SGLocationLegacyRegionClass)
        objc_setAssociatedObject(result, &SGLocationLegacyRegionKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return result;
}

static id SGLocationLegacyRegionCopy(id region, SEL selector, NSZone *zone) __attribute__((ns_returns_retained));
static id SGLocationLegacyRegionCopy(id region, SEL selector, NSZone *zone) {
    BOOL circular = SGLocationIsLegacyCircularRegion(region);
    id result = ((SGLocationLegacyRegionCopier)SGLocationOriginalLegacyRegionCopy)(region, selector, zone);
    if (circular && object_getClass(result) == SGLocationLegacyRegionClass)
        objc_setAssociatedObject(result, &SGLocationLegacyRegionKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return result;
}

static SGLocationAuthorization *SGLocationManagerAuthorization(CLLocationManager *manager) {
    if (!atomic_load_explicit(&SGLocationAuthorizationAvailable, memory_order_acquire)) return nil;
    SGLocationAuthorization *authorization = objc_getAssociatedObject(manager, &SGLocationAuthorizationKey);
    if (authorization) return authorization;
    @synchronized (SGLocationAuthorizationLock) {
        authorization = objc_getAssociatedObject(manager, &SGLocationAuthorizationKey);
        if (!authorization) {
            authorization = [SGLocationAuthorization new];
            objc_setAssociatedObject(manager, &SGLocationAuthorizationKey, authorization, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return authorization;
    }
}

static void SGLocationObserveAuthorization(SGLocationAuthorization *authorization, CLAuthorizationStatus status,
                                           BOOL onlyIfUnobserved) {
    switch (status) {
        case kCLAuthorizationStatusRestricted:
        case kCLAuthorizationStatusDenied:
        case kCLAuthorizationStatusNotDetermined:
            [authorization observeNativeLocationDenied:YES onlyIfUnobserved:onlyIfUnobserved];
            break;
        case kCLAuthorizationStatusAuthorizedAlways:
        case kCLAuthorizationStatusAuthorizedWhenInUse:
            [authorization observeNativeLocationDenied:NO onlyIfUnobserved:onlyIfUnobserved];
            break;
    }
}

static SGLocationAuthorizationObservation *SGLocationAuthorizationObservationForCall(id tracker, const void *caller) {
    SGLocationAuthorizationObservation *scope = SGLocationAuthorizationEventScope;
    if (!scope || tracker != scope->tracker) return NULL;
#if __has_feature(ptrauth_calls)
    caller = ptrauth_strip(caller, ptrauth_key_return_address);
#endif
    uintptr_t address = (uintptr_t)caller - 1;
    return address >= SGLocationAuthorizationEventRange.begin && address < SGLocationAuthorizationEventRange.end ? scope : NULL;
}

static BOOL SGLocationReadAuthorizationValid(id tracker, SEL selector) {
    SGLocationAuthorizationObservation *scope = SGLocationAuthorizationObservationForCall(tracker, __builtin_return_address(0));
    IMP predecessor = atomic_load_explicit(&SGLocationReadAuthorizationValidPredecessor, memory_order_acquire);
    BOOL valid = ((BOOL (*)(id, SEL))predecessor)(tracker, selector);
    if (scope && !scope->wroteTracker) {
        scope->readValid = valid;
        scope->readStatus = NO;
    }
    return valid;
}

static CLAuthorizationStatus SGLocationReadAuthorizationStatus(id tracker, SEL selector) {
    SGLocationAuthorizationObservation *scope = SGLocationAuthorizationObservationForCall(tracker, __builtin_return_address(0));
    IMP predecessor = atomic_load_explicit(&SGLocationReadAuthorizationStatusPredecessor, memory_order_acquire);
    CLAuthorizationStatus status = ((CLAuthorizationStatus (*)(id, SEL))predecessor)(tracker, selector);
    if (scope && scope->readValid && !scope->wroteTracker) {
        scope->status = status;
        scope->readStatus = YES;
    }
    return status;
}

static void SGLocationSetAuthorizationStatus(id tracker, SEL selector, CLAuthorizationStatus status) {
    SGLocationAuthorizationObservation *scope = SGLocationAuthorizationObservationForCall(tracker, __builtin_return_address(0));
    IMP predecessor = atomic_load_explicit(&SGLocationSetAuthorizationStatusPredecessor, memory_order_acquire);
    ((void (*)(id, SEL, CLAuthorizationStatus))predecessor)(tracker, selector, status);
    if (scope) {
        scope->wroteTracker = YES;
        scope->pendingStatus = YES;
        scope->status = status;
    }
}

static void SGLocationSetAuthorizationValid(id tracker, SEL selector, BOOL valid) {
    SGLocationAuthorizationObservation *scope = SGLocationAuthorizationObservationForCall(tracker, __builtin_return_address(0));
    IMP predecessor = atomic_load_explicit(&SGLocationSetAuthorizationValidPredecessor, memory_order_acquire);
    ((void (*)(id, SEL, BOOL))predecessor)(tracker, selector, valid);
    if (!scope) return;
    scope->wroteTracker = YES;
    // Publish the status accepted by CoreLocation before its delegate can reenter.
    if (valid && scope->pendingStatus) SGLocationObserveAuthorization(scope->authorization, scope->status, NO);
    scope->pendingStatus = NO;
}

static void SGLocationAuthorizationEvent(CLLocationManager *manager, SEL selector, id event) {
    IMP predecessor = atomic_load_explicit(&SGLocationAuthorizationEventPredecessor, memory_order_acquire);
    void (*original)(id, SEL, id) = (void (*)(id, SEL, id))predecessor;
    if (!atomic_load_explicit(&SGLocationAuthorizationAvailable, memory_order_acquire)) {
        original(manager, selector, event);
        return;
    }
    __attribute__((objc_precise_lifetime)) id backing, tracker;
    Ivar internal = SGLocationAuthorizationInternalIvar;
    // Inherited original events also use the base manager's storage.
    if (internal && class_getInstanceVariable(object_getClass(manager), "_internal") == internal) {
        backing = object_getIvar(manager, internal);
        if (object_getClass(backing) == SGLocationAuthorizationBacking)
            tracker = object_getIvar(backing, SGLocationAuthorizationTrackerIvar);
    }
    BOOL track = tracker && object_getClass(tracker) == SGLocationAuthorizationTracker;
    __attribute__((objc_precise_lifetime)) SGLocationAuthorization *authorization = track ? SGLocationManagerAuthorization(manager) : nil;
    SGLocationAuthorizationObservation scope = {.tracker = tracker, .authorization = authorization};
    SGLocationAuthorizationObservation *previous = SGLocationAuthorizationEventScope;
    SGLocationAuthorizationEventScope = track ? &scope : NULL;
    @try {
        original(manager, selector, event);
        // A later event may already have published after the native lock was released.
        if (scope.readValid && scope.readStatus && !scope.wroteTracker)
            SGLocationObserveAuthorization(authorization, scope.status, YES);
    } @finally {
        SGLocationAuthorizationEventScope = previous;
    }
}

@interface SGLocationDelegate : NSObject <CLLocationManagerDelegate>
@property(nonatomic, weak) SGLocationState *state;
@end

// Older clients can still subscribe through this delegate entry.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static void SGLocationForwardLegacyUpdate(id<CLLocationManagerDelegate> delegate, CLLocationManager *manager, CLLocation *location, CLLocation *previous) {
    [delegate locationManager:manager didUpdateToLocation:location fromLocation:previous];
}
#pragma clang diagnostic pop

static BOOL SGLocationAllowsNativeReading(NSDictionary *rule, SGLocationAuthorization *authorization) {
    return SGModeForRule(rule) == SGModeNative && !SGLocationAuthorizationBlocksNativeLocation(authorization, rule);
}

static id<CLLocationManagerDelegate> SGLocationNativePositionTarget(SGLocationState *state, SEL selector,
    NSDictionary *rule, SGLocationAuthorization *authorization) {
    uint64_t generation = state.locationGeneration;
    id<CLLocationManagerDelegate> target = nil;
    BOOL delivers = NO;
    if (SGLocationAllowsNativeReading(rule, authorization)) {
        target = state.delegate;
        delivers = [target respondsToSelector:selector];
        rule = SGRule(@"location");
    }
    // Standard and significant updates share this callback. A reentrant request
    // invalidates the bookkeeping, but cannot identify the native result's source.
    if (generation == state.locationGeneration) {
        if (SGModeForRule(rule) == SGModeNative) {
            state.oneShot = NO;
            state.oneShotNeedsReplay = NO;
        } else if (state.oneShot && state.nativeLocation) state.oneShotNeedsReplay = YES;
    }
    return delivers && target == state.delegate && SGLocationAllowsNativeReading(rule, authorization) ? target : nil;
}

static id<CLLocationManagerDelegate> SGLocationNativeUpdateNotificationTarget(SGLocationState *state, SEL selector) {
    if (SGCurrentMode(@"location") != SGModeNative) return nil;
    id<CLLocationManagerDelegate> target = state.delegate;
    return [target respondsToSelector:selector] && target == state.delegate &&
        SGCurrentMode(@"location") == SGModeNative ? target : nil;
}

static id<CLLocationManagerDelegate> SGLocationNativeRegionTarget(SGLocationState *state, SEL selector,
                                                                 CLRegion *region) {
    if (SGLocationRegionsReady && SGLocationIsProtectedRegion(region)) return nil;
    id<CLLocationManagerDelegate> target = state.delegate;
    if (![target respondsToSelector:selector] || target != state.delegate) return nil;
    // The optional method query and the following region classification can reenter the App.
    if (SGLocationRegionsReady && SGLocationIsProtectedRegion(region)) return nil;
    return target == state.delegate ? target : nil;
}

@implementation SGLocationDelegate
- (BOOL)respondsToSelector:(SEL)selector {
    // Keep the real delegate's optional-method and authorization callback surface.
    if (selector == @selector(locationManager:didUpdateLocations:) ||
        selector == @selector(locationManager:didUpdateToLocation:fromLocation:) ||
        selector == @selector(locationManager:didUpdateHeading:) ||
        selector == @selector(locationManager:didVisit:) ||
        selector == @selector(locationManager:didEnterRegion:) ||
        selector == @selector(locationManager:didExitRegion:) ||
        selector == @selector(locationManager:didDetermineState:forRegion:) ||
        selector == @selector(locationManager:didStartMonitoringForRegion:) ||
        selector == @selector(locationManager:monitoringDidFailForRegion:withError:) ||
        selector == @selector(locationManagerDidPauseLocationUpdates:) ||
        selector == @selector(locationManagerDidResumeLocationUpdates:) ||
        selector == @selector(locationManager:didFinishDeferredUpdatesWithError:) ||
        selector == @selector(locationManagerShouldDisplayHeadingCalibration:) ||
        selector == @selector(locationManager:didFailWithError:)) return [self.state.delegate respondsToSelector:selector];
    return [super respondsToSelector:selector] || [self.state.delegate respondsToSelector:selector];
}
- (id)forwardingTargetForSelector:(SEL)selector {
    id target = self.state.delegate;
    return [target respondsToSelector:selector] ? target : [super forwardingTargetForSelector:selector];
}
- (void)locationManager:(CLLocationManager *)manager didUpdateLocations:(NSArray<CLLocation *> *)locations {
    SGLocationState *state = self.state;
    SGLocationAuthorization *authorization = SGLocationManagerAuthorization(manager);
    @synchronized (state) {
        NSDictionary *rule = SGRule(@"location");
        if (SGLocationAllowsNativeReading(rule, authorization)) {
            for (CLLocation *location in locations) SGLocationMarkNativeObjectWithAuthorization(location, authorization);
        }
        id<CLLocationManagerDelegate> target = SGLocationNativePositionTarget(state, _cmd, rule, authorization);
        [target locationManager:manager didUpdateLocations:locations];
    }
}
- (void)locationManager:(CLLocationManager *)manager didUpdateToLocation:(CLLocation *)location fromLocation:(CLLocation *)oldLocation {
    SGLocationState *state = self.state;
    SGLocationAuthorization *authorization = SGLocationManagerAuthorization(manager);
    @synchronized (state) {
        NSDictionary *rule = SGRule(@"location");
        if (SGLocationAllowsNativeReading(rule, authorization)) {
            SGLocationMarkNativeObjectWithAuthorization(location, authorization);
            SGLocationMarkNativeObjectWithAuthorization(oldLocation, authorization);
        }
        id<CLLocationManagerDelegate> target = SGLocationNativePositionTarget(state, _cmd, rule, authorization);
        if (target) SGLocationForwardLegacyUpdate(target, manager, location, oldLocation);
    }
}
- (void)locationManager:(CLLocationManager *)manager didUpdateHeading:(CLHeading *)heading {
    SGLocationState *state = self.state;
    SGLocationAuthorization *authorization = SGLocationManagerAuthorization(manager);
    @synchronized (state) {
        if (!SGLocationAllowsNativeReading(SGRule(@"location"), authorization)) return;
        SGLocationMarkNativeObjectWithAuthorization(heading, authorization);
        uint64_t generation = state.headingGeneration;
        id<CLLocationManagerDelegate> target = state.delegate;
        if ([target respondsToSelector:_cmd] && generation == state.headingGeneration &&
            target == state.delegate && SGLocationAllowsNativeReading(SGRule(@"location"), authorization))
            [target locationManager:manager didUpdateHeading:heading];
    }
}
- (void)locationManager:(CLLocationManager *)manager didVisit:(CLVisit *)visit {
    SGLocationState *state = self.state;
    SGLocationAuthorization *authorization = SGLocationManagerAuthorization(manager);
    @synchronized (state) {
        if (!SGLocationAllowsNativeReading(SGRule(@"location"), authorization)) return;
        id<CLLocationManagerDelegate> target = state.delegate;
        if ([target respondsToSelector:_cmd] && target == state.delegate &&
            SGLocationAllowsNativeReading(SGRule(@"location"), authorization)) {
            SGLocationMarkNativeObjectWithAuthorization(visit, authorization);
            // Policy or system authorization can change while marking waits on the visit.
            if (SGLocationAllowsNativeReading(SGRule(@"location"), authorization))
                [target locationManager:manager didVisit:visit];
        }
    }
}
- (void)locationManager:(CLLocationManager *)manager didFailWithError:(NSError *)error {
    SGLocationState *state = self.state;
    @synchronized (state) {
        // Native authorization errors use this same delegate entry.
        id<CLLocationManagerDelegate> target = SGLocationNativePositionTarget(state, _cmd, SGRule(@"location"), nil);
        [target locationManager:manager didFailWithError:error];
    }
}
- (void)locationManagerDidPauseLocationUpdates:(CLLocationManager *)manager {
    SGLocationState *state = self.state;
    @synchronized (state) {
        id<CLLocationManagerDelegate> target = SGLocationNativeUpdateNotificationTarget(state, _cmd);
        [target locationManagerDidPauseLocationUpdates:manager];
    }
}
- (void)locationManagerDidResumeLocationUpdates:(CLLocationManager *)manager {
    SGLocationState *state = self.state;
    @synchronized (state) {
        id<CLLocationManagerDelegate> target = SGLocationNativeUpdateNotificationTarget(state, _cmd);
        [target locationManagerDidResumeLocationUpdates:manager];
    }
}
- (void)locationManager:(CLLocationManager *)manager didFinishDeferredUpdatesWithError:(NSError *)error {
    SGLocationState *state = self.state;
    @synchronized (state) {
        id<CLLocationManagerDelegate> target = SGLocationNativeUpdateNotificationTarget(state, _cmd);
        [target locationManager:manager didFinishDeferredUpdatesWithError:error];
    }
}
- (BOOL)locationManagerShouldDisplayHeadingCalibration:(CLLocationManager *)manager {
    SGLocationState *state = self.state;
    @synchronized (state) {
        if (SGCurrentMode(@"location") != SGModeNative) return NO;
        uint64_t generation = state.headingGeneration;
        id<CLLocationManagerDelegate> target = state.delegate;
        if (![target respondsToSelector:_cmd] || generation != state.headingGeneration ||
            target != state.delegate || SGCurrentMode(@"location") != SGModeNative) return NO;
        BOOL display = [target locationManagerShouldDisplayHeadingCalibration:manager];
        return display && generation == state.headingGeneration && target == state.delegate &&
            SGCurrentMode(@"location") == SGModeNative;
    }
}
- (void)locationManager:(CLLocationManager *)manager didDetermineState:(CLRegionState)regionState forRegion:(CLRegion *)region {
    SGLocationState *state = self.state;
    @synchronized (state) {
        id<CLLocationManagerDelegate> target = SGLocationNativeRegionTarget(state, _cmd, region);
        [target locationManager:manager didDetermineState:regionState forRegion:region];
    }
}
- (void)locationManager:(CLLocationManager *)manager didEnterRegion:(CLRegion *)region {
    SGLocationState *state = self.state;
    @synchronized (state) {
        id<CLLocationManagerDelegate> target = SGLocationNativeRegionTarget(state, _cmd, region);
        [target locationManager:manager didEnterRegion:region];
    }
}
- (void)locationManager:(CLLocationManager *)manager didExitRegion:(CLRegion *)region {
    SGLocationState *state = self.state;
    @synchronized (state) {
        id<CLLocationManagerDelegate> target = SGLocationNativeRegionTarget(state, _cmd, region);
        [target locationManager:manager didExitRegion:region];
    }
}
- (void)locationManager:(CLLocationManager *)manager didStartMonitoringForRegion:(CLRegion *)region {
    SGLocationState *state = self.state;
    @synchronized (state) {
        id<CLLocationManagerDelegate> target = SGLocationNativeRegionTarget(state, _cmd, region);
        [target locationManager:manager didStartMonitoringForRegion:region];
    }
}
- (void)locationManager:(CLLocationManager *)manager monitoringDidFailForRegion:(CLRegion *)region withError:(NSError *)error {
    SGLocationState *state = self.state;
    @synchronized (state) {
        id<CLLocationManagerDelegate> target = SGLocationNativeRegionTarget(state, _cmd, region);
        [target locationManager:manager monitoringDidFailForRegion:region withError:error];
    }
}
@end

static SGLocationState *SGLocationGetState(CLLocationManager *manager) {
    @synchronized (manager) {
        SGLocationState *state = objc_getAssociatedObject(manager, &SGLocationStateKey);
        if (!state) {
            state = [SGLocationState new]; state.manager = manager;
            state.proxy = [SGLocationDelegate new]; state.proxy.state = state;
            objc_setAssociatedObject(manager, &SGLocationStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            @synchronized (SGLocationStates) { [SGLocationStates addObject:state]; }
        }
        return state;
    }
}

CLLocation *SGLocationCreateFixedLocation(NSDictionary *rule, NSDate *timestamp) {
    CLLocationCoordinate2D coordinate = CLLocationCoordinate2DMake([rule[@"latitude"] doubleValue], [rule[@"longitude"] doubleValue]);
    CLLocationAccuracy accuracy = [rule[@"accuracy"] doubleValue];
    return [[CLLocation alloc] initWithCoordinate:coordinate altitude:[rule[@"altitude"] doubleValue]
                              horizontalAccuracy:accuracy verticalAccuracy:accuracy course:-1 speed:0 timestamp:timestamp];
}

CLHeading *SGLocationCreateFixedHeading(NSDictionary *rule, NSDate *timestamp) {
    CLHeading *native = SGCreateHeadingSample(rule, timestamp);
    if (native) return native;
    SGSyntheticHeading *heading = [SGSyntheticHeading new];
    heading.sgDirection = [rule[@"heading"] doubleValue]; heading.sgTimestamp = timestamp;
    return heading;
}

typedef id (*SGLocationVisitInitFunction)(id __attribute__((ns_consumed)), SEL, CLLocationCoordinate2D,
    CLLocationAccuracy, NSDate *, NSDate *, NSDate *) __attribute__((ns_returns_retained));

CLVisit *SGLocationCreateFixedVisit(NSDictionary *profile, NSDate *arrival) {
    if (!SGLocationVisitInitialize) return nil;
    CLLocationCoordinate2D coordinate = CLLocationCoordinate2DMake([profile[@"latitude"] doubleValue], [profile[@"longitude"] doubleValue]);
    return ((SGLocationVisitInitFunction)SGLocationVisitInitialize)([SGLocationVisitClass alloc], SGLocationVisitInitializer,
        coordinate, [profile[@"accuracy"] doubleValue], arrival, NSDate.distantFuture, NSDate.date);
}

CLVisit *SGLocationCreateUnavailableVisit(void) {
    if (!SGLocationVisitInitialize) return nil;
    return ((SGLocationVisitInitFunction)SGLocationVisitInitialize)([SGLocationVisitClass alloc], SGLocationVisitInitializer,
        kCLLocationCoordinate2DInvalid, -1, NSDate.distantPast, NSDate.distantFuture, NSDate.distantPast);
}

static void SGLocationReportVisitStorage(BOOL available) {
    SGRegisterModule(@"locationVisitStorage", available ? @"available" : @"persistenceUnavailable",
        @[@"App visit subscription"]);
}

static BOOL SGLocationValidVisitProfile(id profile) {
    if (![profile isKindOfClass:NSDictionary.class] || [profile count] != 3) return NO;
    for (NSString *key in @[@"latitude", @"longitude", @"accuracy"])
        if (![profile[key] isKindOfClass:NSNumber.class] || !isfinite([profile[key] doubleValue])) return NO;
    return fabs([profile[@"latitude"] doubleValue]) <= 90 && fabs([profile[@"longitude"] doubleValue]) <= 180 &&
        [profile[@"accuracy"] doubleValue] >= 0;
}

static NSURL *SGLocationStoreURL(NSURL *support, NSArray<NSString *> *scope) {
    NSData *identity = [NSPropertyListSerialization dataWithPropertyList:scope
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    if (!identity) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH]; CC_SHA256(identity.bytes, (CC_LONG)identity.length, digest);
    NSMutableString *name = [NSMutableString stringWithCapacity:sizeof(digest) * 2];
    for (NSUInteger i = 0; i < sizeof(digest); i++) [name appendFormat:@"%02x", digest[i]];
    return [[support URLByAppendingPathComponent:@"dev.torrekie.reverie" isDirectory:YES]
        URLByAppendingPathComponent:name isDirectory:YES];
}

static BOOL SGLocationMigrateStore(NSURL *legacy, NSURL *directory) {
    struct stat entry;
    if (lstat(directory.fileSystemRepresentation, &entry) == 0) return YES;
    if (errno != ENOENT) return NO;
    if (lstat(legacy.fileSystemRepresentation, &entry) != 0) return errno == ENOENT;
    if (!S_ISDIR(entry.st_mode)) return NO;
    // Move the ledgers and their lock together. An existing bundle store may
    // already reflect a stop or removal and must not be repopulated.
    return renamex_np(legacy.fileSystemRepresentation, directory.fileSystemRepresentation, RENAME_EXCL) == 0 ||
        errno == EEXIST || errno == ENOENT;
}

static NSURL *SGLocationStoreDirectory(void) {
    NSBundle *bundle = NSBundle.mainBundle;
    NSString *identifier = bundle.bundleIdentifier;
    BOOL extension = [bundle.bundlePath.pathExtension isEqual:@"appex"];
    BOOL appBundle = identifier.length && (SGIsApplicationBundle(bundle) || extension);
    BOOL inferred = appBundle && !extension && !bundle.infoDictionary[@"CFBundlePackageType"];
    // This literal identifier shares the old location scope with its motion ledger.
    if (inferred && [identifier isEqual:@"executable"]) appBundle = NO;
    NSString *executable = bundle.executablePath ?: NSProcessInfo.processInfo.arguments.firstObject;
    NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    if (!support.isFileURL || (!appBundle && !executable.isAbsolutePath)) return nil;
    // App updates can move the executable while retaining Application Support.
    NSURL *directory = SGLocationStoreURL(support, appBundle ? @[@"bundle", identifier] : @[@"executable", executable]);
    if (!directory) return nil;
    if (appBundle && inferred && executable.isAbsolutePath) {
        NSURL *legacy = SGLocationStoreURL(support, @[@"executable", executable]);
        if (!legacy || !SGLocationMigrateStore(legacy, directory)) return nil;
    }
    NSDictionary *attributes = @{NSFilePosixPermissions: @0700, NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication};
    if (![NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:attributes error:NULL] ||
        ![NSFileManager.defaultManager setAttributes:attributes ofItemAtPath:directory.path error:NULL]) {
        return nil;
    }
    return directory;
}

static void SGLocationLoadVisitSubscription(void) {
    if (!SGLocationStateDirectory) { SGLocationReportVisitStorage(NO); return; }
    SGLocationVisitStoreURL = [SGLocationStateDirectory URLByAppendingPathComponent:@"visits.plist"];
    NSError *error;
    NSData *data = [NSData dataWithContentsOfURL:SGLocationVisitStoreURL options:0 error:&error];
    if (!data) { SGLocationReportVisitStorage([error.domain isEqual:NSCocoaErrorDomain] && error.code == NSFileReadNoSuchFileError); return; }
    id record = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL];
    if (![record isKindOfClass:NSDictionary.class] || ![record[@"requested"] isEqual:@YES] ||
        ![record[@"arrivalDate"] isKindOfClass:NSDate.class] || !isfinite([record[@"arrivalDate"] timeIntervalSinceReferenceDate]) ||
        (record[@"profile"] && !SGLocationValidVisitProfile(record[@"profile"]))) {
        SGLocationReportVisitStorage(NO); return;
    }
    SGLocationVisitRequested = YES; SGLocationVisitArrival = record[@"arrivalDate"];
    SGLocationVisitProfile = record[@"profile"];
    // A native App subscription may outlive its process. A protected relaunch
    // must stop that possible source before delivering the saved virtual visit.
    SGLocationVisitNativeCleanup = YES;
    SGLocationReportVisitStorage(YES);
}

static void SGLocationWriteVisitSubscription(void) {
    if (!SGLocationVisitStoreURL) { SGLocationReportVisitStorage(NO); return; }
    if (!SGLocationVisitRequested) {
        BOOL removed = !unlink(SGLocationVisitStoreURL.fileSystemRepresentation) || errno == ENOENT;
        SGLocationReportVisitStorage(removed); return;
    }
    NSMutableDictionary *record = [@{@"requested": @YES, @"arrivalDate": SGLocationVisitArrival} mutableCopy];
    if (SGLocationVisitProfile) record[@"profile"] = SGLocationVisitProfile;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:record
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    if (!data) { SGLocationReportVisitStorage(NO); return; }
    NSURL *temporary = [SGLocationVisitStoreURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingString:@".tmp"]];
    int descriptor = open(temporary.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (descriptor < 0) { SGLocationReportVisitStorage(NO); return; }
    close(descriptor);
    BOOL written = [data writeToURL:temporary options:NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication error:NULL];
    if (written) written = [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0600,
        NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication} ofItemAtPath:temporary.path error:NULL];
    if (written) written = !rename(temporary.fileSystemRepresentation, SGLocationVisitStoreURL.fileSystemRepresentation);
    if (!written) [NSFileManager.defaultManager removeItemAtURL:temporary error:NULL];
    SGLocationReportVisitStorage(written);
}

static SEL SGLocationUpdateSelector(id<CLLocationManagerDelegate> target) {
    SEL modern = @selector(locationManager:didUpdateLocations:);
    if ([target respondsToSelector:modern]) return modern;
    SEL legacy = @selector(locationManager:didUpdateToLocation:fromLocation:);
    return [target respondsToSelector:legacy] ? legacy : NULL;
}

static void SGLocationDeliverFixedPosition(SGLocationState *state, CLLocationManager *manager,
    id<CLLocationManagerDelegate> target, SEL callback, NSDictionary *rule) {
    NSDictionary *profile = SGLocationPositionProfile(rule);
    CLLocation *sample = SGLocationCreateFixedLocation(rule, NSDate.date);
    CLLocation *previous = [state.lastLocationProfile isEqualToDictionary:profile] ? state.lastLocation : nil;
    state.lastLocation = sample;
    state.lastLocationProfile = profile;
    if (callback == @selector(locationManager:didUpdateLocations:)) [target locationManager:manager didUpdateLocations:@[sample]];
    else if (callback) SGLocationForwardLegacyUpdate(target, manager, sample, previous);
}

static void SGLocationEmitLocation(SGLocationState *state, uint64_t generation) {
    @synchronized (state) {
        if (state.locationGeneration != generation || (!state.continuous && !state.oneShot)) return;
        CLLocationManager *manager = state.manager;
        NSDictionary *rule = SGRule(@"location");
        if (!manager) return;
        if (SGModeForRule(rule) != SGModeSpoof) {
            state.locationDeliveryDeferred = state.locationTimer == nil;
            return;
        }
        id<CLLocationManagerDelegate> target = state.delegate;
        SEL callback = SGLocationUpdateSelector(target);
        // The App can stop, replace the delegate or publish a rule during method lookup.
        if (state.locationGeneration != generation || (!state.continuous && !state.oneShot)) return;
        if (![rule isEqual:SGRule(@"location")]) {
            state.locationDeliveryDeferred = state.locationTimer == nil;
            return;
        }
        if (target != state.delegate) return;
        state.oneShot = NO;
        SGLocationDeliverFixedPosition(state, manager, target, callback, rule);
    }
}

static void SGLocationEmitHeading(SGLocationState *state, uint64_t generation) {
    @synchronized (state) {
        if (state.headingGeneration != generation || !state.headingRequested) return;
        CLLocationManager *manager = state.manager;
        NSDictionary *rule = SGRule(@"location");
        if (!manager) return;
        if (SGModeForRule(rule) != SGModeSpoof) {
            state.headingDeliveryDeferred = state.headingTimer == nil;
            return;
        }
        id<CLLocationManagerDelegate> target = state.delegate;
        BOOL delivers = [target respondsToSelector:@selector(locationManager:didUpdateHeading:)];
        if (state.headingGeneration != generation) return;
        if (![rule isEqual:SGRule(@"location")]) {
            state.headingDeliveryDeferred = state.headingTimer == nil;
            return;
        }
        if (target != state.delegate) return;
        CLHeading *sample = SGLocationCreateFixedHeading(rule, NSDate.date);
        state.lastHeading = sample;
        state.lastHeadingDirection = [rule[@"heading"] doubleValue];
        if (delivers) [target locationManager:manager didUpdateHeading:sample];
    }
}

static void SGLocationScheduleVirtual(SGLocationState *state, BOOL heading) {
    if (heading) state.headingDeliveryDeferred = NO;
    else state.locationDeliveryDeferred = NO;
    uint64_t generation = heading ? state.headingGeneration : state.locationGeneration;
    __weak SGLocationState *weakState = state;
    // Core Location delivers delegate events on the run loop where its manager was created.
    CFRunLoopPerformBlock(state.runLoop, kCFRunLoopCommonModes, ^{
        SGLocationState *s = weakState;
        if (!s) return;
        @synchronized (s) {
            if (generation != (heading ? s.headingGeneration : s.locationGeneration)) return;
            if (heading) { [s.headingTimer invalidate]; s.headingTimer = nil; }
            else { [s.locationTimer invalidate]; s.locationTimer = nil; }
            SGMode mode = SGCurrentMode(@"location");
            // The configuration callback restarts virtual delivery after stopping the native subscription.
            if (heading ? s.nativeHeading : s.nativeLocation) return;
            if (mode == SGModeNative || (heading && mode != SGModeSpoof)) {
                if (heading) s.headingDeliveryDeferred = s.headingRequested;
                else s.locationDeliveryDeferred = s.oneShot || (s.continuous && !s.unavailableReported);
                return;
            }
            if (mode == SGModeUnavailable && !heading && (s.oneShot || (s.continuous && !s.unavailableReported))) {
                id<CLLocationManagerDelegate> target = s.delegate;
                CLLocationManager *manager = s.manager;
                BOOL delivers = manager && [target respondsToSelector:@selector(locationManager:didFailWithError:)];
                if (s.locationGeneration != generation || (!s.oneShot && (!s.continuous || s.unavailableReported))) return;
                if (SGCurrentMode(@"location") != SGModeUnavailable) {
                    s.locationDeliveryDeferred = YES;
                    return;
                }
                if (target != s.delegate) return;
                s.oneShot = NO;
                if (delivers) {
                    s.unavailableReported = s.continuous;
                    [target locationManager:manager didFailWithError:
                        [NSError errorWithDomain:kCLErrorDomain code:kCLErrorLocationUnknown userInfo:nil]];
                }
                return;
            }
            if (mode != SGModeSpoof) return;
            if (heading) SGLocationEmitHeading(s, generation); else SGLocationEmitLocation(s, generation);
            if (generation != (heading ? s.headingGeneration : s.locationGeneration)) return;
            CLLocationManager *manager = s.manager;
            BOOL repeat = heading ? (s.headingRequested && manager.headingFilter == kCLHeadingFilterNone) : (s.continuous && manager.distanceFilter == kCLDistanceFilterNone);
            if (!repeat) return;
            NSTimer *timer = [NSTimer timerWithTimeInterval:1 repeats:YES block:^(NSTimer *fired) {
                (void)fired;
                SGLocationState *target = weakState;
                if (target) { if (heading) SGLocationEmitHeading(target, generation); else SGLocationEmitLocation(target, generation); }
            }];
            [[NSRunLoop currentRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
            if (heading) { s.headingTimer = timer; s.headingDeliveryDeferred = NO; }
            else { s.locationTimer = timer; s.locationDeliveryDeferred = NO; }
        }
    });
    CFRunLoopWakeUp(state.runLoop);
}

static void SGLocationScheduleSignificant(SGLocationState *state) {
    state.significantDeliveryDeferred = NO;
    uint64_t generation = state.significantGeneration;
    __weak SGLocationState *weakState = state;
    CFRunLoopPerformBlock(state.runLoop, kCFRunLoopCommonModes, ^{
        SGLocationState *s = weakState;
        if (!s) return;
        @synchronized (s) {
            if (!s.significantRequested || s.significantGeneration != generation) return;
            NSDictionary *rule = SGRule(@"location");
            if (SGModeForRule(rule) != SGModeSpoof || ![SGLocationPositionProfile(rule) isEqual:s.significantRule]) {
                s.significantDeliveryDeferred = YES;
                return;
            }
            CLLocationManager *manager = s.manager;
            if (!manager) return;
            id<CLLocationManagerDelegate> target = s.delegate;
            SEL callback = SGLocationUpdateSelector(target);
            if (s.significantGeneration != generation) return;
            rule = SGRule(@"location");
            if (SGModeForRule(rule) != SGModeSpoof || ![SGLocationPositionProfile(rule) isEqual:s.significantRule]) {
                s.significantDeliveryDeferred = YES;
                return;
            }
            if (target != s.delegate) {
                // This event has no periodic timer to notify the replacement delegate.
                SGLocationScheduleSignificant(s);
                return;
            }
            // This independent source does not consume a standard one-shot request,
            // use distanceFilter, or generate periodic significant-change events.
            SGLocationDeliverFixedPosition(s, manager, target, callback, rule);
        }
    });
    CFRunLoopWakeUp(state.runLoop);
}

static void SGLocationScheduleVisit(SGLocationState *state) {
    if (!atomic_load_explicit(&SGLocationVisitLifecycle, memory_order_acquire)) return;
    uint64_t generation;
    @synchronized (SGLocationVisitLock) { generation = SGLocationVisitGeneration; }
    __weak SGLocationState *weakState = state;
    CFRunLoopPerformBlock(state.runLoop, kCFRunLoopCommonModes, ^{
        SGLocationState *s = weakState;
        if (!s) return;
        @synchronized (s) {
            NSDictionary *rule = SGRule(@"location");
            CLLocationManager *manager = s.manager;
            id<CLLocationManagerDelegate> target = s.delegate;
            if (!manager || SGModeForRule(rule) != SGModeSpoof ||
                ![target respondsToSelector:@selector(locationManager:didVisit:)] || target != s.delegate) return;
            NSDate *arrival;
            NSDictionary *profile;
            @synchronized (SGLocationVisitLock) {
                if (!SGLocationVisitRequested || !SGLocationVisitProfile || SGLocationVisitGeneration != generation ||
                    s.visitDeliveredGeneration == generation) return;
                arrival = SGLocationVisitArrival;
                profile = SGLocationVisitProfile;
            }
            CLVisit *visit = SGLocationCreateFixedVisit(profile, arrival);
            if (!visit) return;
            @synchronized (SGLocationVisitLock) {
                if (!SGLocationVisitRequested || SGLocationVisitGeneration != generation || SGCurrentMode(@"location") != SGModeSpoof) return;
                s.visitDeliveredGeneration = generation;
            }
            [target locationManager:manager didVisit:visit];
        }
    });
    CFRunLoopWakeUp(state.runLoop);
}

static void SGLocationScheduleAllVisits(void) {
    NSArray *states; @synchronized (SGLocationStates) { states = SGLocationStates.allObjects; }
    for (SGLocationState *state in states) SGLocationScheduleVisit(state);
}

static void SGLocationUpdateVisitMode(SGMode mode) {
    if (mode == SGLocationVisitMode) return;
    SGLocationVisitMode = mode; SGLocationVisitGeneration++;
}

static void SGLocationCallVisitService(CLLocationManager *manager, BOOL start) {
    IMP original = start ? SGLocationOriginalStartVisits : SGLocationOriginalStopVisits;
    if (!manager || !original) return;
    SGLocationOriginalDepth++;
    @try {
        ((void (*)(id, SEL))original)(manager, start ? @selector(startMonitoringVisits) : @selector(stopMonitoringVisits));
    } @finally { SGLocationOriginalDepth--; }
}

static void SGLocationApplyVisits(CLLocationManager *manager) {
    if (!manager || !atomic_load_explicit(&SGLocationVisitLifecycle, memory_order_acquire)) return;
    BOOL schedule;
    @synchronized (SGLocationVisitLock) {
        NSDictionary *rule = SGRule(@"location"); SGMode mode = SGModeForRule(rule);
        SGLocationUpdateVisitMode(mode);
        if (mode == SGModeSpoof && SGLocationVisitRequested && !SGLocationVisitProfile) {
            SGLocationVisitProfile = [rule dictionaryWithValuesForKeys:@[@"latitude", @"longitude", @"accuracy"]];
            SGLocationWriteVisitSubscription();
        }
        BOOL start = mode == SGModeNative && SGLocationVisitRequested && !SGLocationVisitNative;
        BOOL stop = mode != SGModeNative && (SGLocationVisitNative || SGLocationVisitNativeCleanup);
        if (start || stop) {
            SGLocationVisitNative = start; SGLocationVisitNativeCleanup = NO;
            SGLocationCallVisitService(manager, start);
        }
        schedule = mode == SGModeSpoof && SGLocationVisitRequested;
    }
    if (schedule) SGLocationScheduleAllVisits();
}

static void SGLocationStartVisits(CLLocationManager *self, SEL selector) {
    if (SGLocationOriginalDepth || !atomic_load_explicit(&SGLocationVisitLifecycle, memory_order_acquire)) {
        ((void (*)(id, SEL))SGLocationOriginalStartVisits)(self, selector);
        return;
    }
    SGLocationGetState(self);
    @synchronized (SGLocationVisitLock) {
        NSDictionary *rule = SGRule(@"location"); SGMode mode = SGModeForRule(rule);
        SGLocationUpdateVisitMode(mode);
        BOOL write = NO;
        if (!SGLocationVisitRequested) {
            SGLocationVisitRequested = YES; SGLocationVisitArrival = NSDate.date; SGLocationVisitGeneration++;
            write = YES;
        }
        // A native-only subscription has no fixed position until protection
        // first supplies a virtual visit. Later edits retain this same record.
        if (mode == SGModeSpoof && !SGLocationVisitProfile) {
            SGLocationVisitProfile = [rule dictionaryWithValuesForKeys:@[@"latitude", @"longitude", @"accuracy"]];
            write = YES;
        }
        if (write) SGLocationWriteVisitSubscription();
        BOOL start = mode == SGModeNative;
        BOOL stop = !start && (SGLocationVisitNative || SGLocationVisitNativeCleanup);
        if (start || stop) {
            SGLocationVisitNative = start; SGLocationVisitNativeCleanup = NO;
            SGLocationCallVisitService(self, start);
        }
    }
    SGLocationScheduleAllVisits();
}

static void SGLocationStopVisits(CLLocationManager *self, SEL selector) {
    if (SGLocationOriginalDepth || !atomic_load_explicit(&SGLocationVisitLifecycle, memory_order_acquire)) {
        ((void (*)(id, SEL))SGLocationOriginalStopVisits)(self, selector);
        return;
    }
    @synchronized (SGLocationVisitLock) {
        SGMode mode = SGCurrentMode(@"location"); SGLocationUpdateVisitMode(mode);
        SGLocationVisitRequested = NO; SGLocationVisitArrival = nil; SGLocationVisitProfile = nil; SGLocationVisitGeneration++;
        BOOL stop = SGLocationVisitNative || SGLocationVisitNativeCleanup || mode == SGModeNative;
        SGLocationVisitNative = NO; SGLocationVisitNativeCleanup = NO;
        SGLocationWriteVisitSubscription();
        if (stop) SGLocationCallVisitService(self, NO);
    }
}

// A public stop may be called from dealloc after the weak manager can no longer be loaded.
static void SGLocationStopNative(SGLocationState *state, __unsafe_unretained CLLocationManager *manager, BOOL heading) {
    if (heading ? !state.nativeHeading : !state.nativeLocation) return;
    if (heading) state.nativeHeading = NO;
    else {
        state.nativeLocation = NO;
        state.oneShotNeedsReplay = NO;
    }
    if (!manager) return;
    SGLocationOriginalDepth++;
    @try {
        IMP original = heading ? SGLocationOriginalStopHeading : SGLocationOriginalStop;
        ((void (*)(id, SEL))original)(manager, heading ? @selector(stopUpdatingHeading) : @selector(stopUpdatingLocation));
    } @finally { SGLocationOriginalDepth--; }
}

static void SGLocationStartNative(SGLocationState *state, BOOL heading, BOOL oneShot) {
    CLLocationManager *manager = state.manager;
    if (!manager) return;
    SGLocationOriginalDepth++;
    @try {
        if (heading) {
            state.nativeHeading = YES;
            ((void (*)(id, SEL))SGLocationOriginalStartHeading)(manager, @selector(startUpdatingHeading));
        } else {
            state.oneShotNeedsReplay = NO;
            state.nativeLocation = YES;
            ((void (*)(id, SEL))(oneShot ? SGLocationOriginalRequest : SGLocationOriginalStart))(manager, oneShot ? @selector(requestLocation) : @selector(startUpdatingLocation));
        }
    } @finally { SGLocationOriginalDepth--; }
}

static void SGLocationStopNativeSignificant(SGLocationState *state, __unsafe_unretained CLLocationManager *manager) {
    if (!state.nativeSignificant) return;
    state.nativeSignificant = NO;
    if (!manager) return;
    SGLocationOriginalDepth++;
    @try {
        ((void (*)(id, SEL))SGLocationOriginalStopSignificant)(manager, @selector(stopMonitoringSignificantLocationChanges));
    } @finally { SGLocationOriginalDepth--; }
}

static void SGLocationStartNativeSignificant(SGLocationState *state) {
    CLLocationManager *manager = state.manager;
    if (!manager) return;
    state.nativeSignificant = YES;
    SGLocationOriginalDepth++;
    @try {
        ((void (*)(id, SEL))SGLocationOriginalStartSignificant)(manager, @selector(startMonitoringSignificantLocationChanges));
    } @finally { SGLocationOriginalDepth--; }
}

static void SGLocationApplySignificant(SGLocationState *state, SGMode mode, NSDictionary *rule) {
    NSDictionary *profile = SGLocationPositionProfile(rule);
    BOOL changed = mode != state.significantMode || (mode == SGModeSpoof && ![profile isEqual:state.significantRule]);
    if (!changed) {
        // The pending event may have seen an intermediate rule that this run loop skipped.
        if (state.significantDeliveryDeferred) SGLocationScheduleSignificant(state);
        return;
    }
    state.significantDeliveryDeferred = NO;
    state.significantGeneration++; state.significantMode = mode; state.significantRule = profile;
    if (mode != SGModeNative) SGLocationStopNativeSignificant(state, state.manager);
    else if (state.significantRequested && !state.nativeSignificant) SGLocationStartNativeSignificant(state);
    if (mode == SGModeSpoof && state.significantRequested) SGLocationScheduleSignificant(state);
}

typedef id (*SGLocationInitFunction)(id __attribute__((ns_consumed)), SEL) __attribute__((ns_returns_retained));
static id SGLocationInit(id self __attribute__((ns_consumed)), SEL selector) __attribute__((ns_returns_retained));
static id SGLocationInit(id self __attribute__((ns_consumed)), SEL selector) {
    id manager = ((SGLocationInitFunction)SGLocationOriginalInit)(self, selector);
    if (manager) { SGLocationGetState(manager); SGLocationApplyVisits(manager); }
    return manager;
}

static void SGLocationSetDelegate(CLLocationManager *self, SEL selector, id<CLLocationManagerDelegate> delegate) {
    SGLocationState *state = SGLocationGetState(self);
    @synchronized (state) {
        if ((id)delegate == state.proxy) { ((void (*)(id, SEL, id))SGLocationOriginalSetDelegate)(self, selector, delegate); return; }
        state.delegate = delegate;
        ((void (*)(id, SEL, id))SGLocationOriginalSetDelegate)(self, selector, delegate ? state.proxy : nil);
        if (delegate && SGCurrentMode(@"location") != SGModeNative) {
            state.locationGeneration++; state.headingGeneration++;
            SGLocationScheduleVirtual(state, NO); SGLocationScheduleVirtual(state, YES);
        }
    }
    SGLocationApplyVisits(self);
    if (delegate) SGLocationScheduleVisit(state);
}

static id SGLocationGetDelegate(CLLocationManager *self, SEL selector) {
    SGLocationState *state = objc_getAssociatedObject(self, &SGLocationStateKey);
    if (!state) return ((id (*)(id, SEL))SGLocationOriginalDelegate)(self, selector);
    @synchronized (state) { return state.delegate; }
}

static id SGLocationData(CLLocationManager *self, SEL selector) {
    BOOL heading = selector == @selector(heading);
    NSDictionary *rule = SGRule(@"location");
    SGLocationAuthorization *authorization = nil;
    id nativeValue = nil;
    BOOL didReadNative = NO, didMarkNative = NO;
    for (;;) {
        SGMode mode = SGModeForRule(rule);
        if (mode == SGModeSpoof) {
            SGLocationState *state = SGLocationGetState(self);
            @synchronized (state) {
                rule = SGRule(@"location");
                if (SGModeForRule(rule) == SGModeSpoof) {
                    // This manager's run loop may not have processed the new settings yet.
                    if (heading) {
                        return state.lastHeadingDirection == [rule[@"heading"] doubleValue] ? state.lastHeading : nil;
                    }
                    NSDictionary *profile = SGLocationPositionProfile(rule);
                    return [state.lastLocationProfile isEqualToDictionary:profile] ? state.lastLocation : nil;
                }
            }
            // If the rule changed while waiting, handle it outside the state lock.
            continue;
        }
        if (mode != SGModeNative) return nil;
        if (!didReadNative) authorization = SGLocationManagerAuthorization(self);
        if (SGLocationAuthorizationBlocksNativeLocation(authorization, rule)) return nil;
        if (!didReadNative) {
            nativeValue = ((id (*)(id, SEL))(heading ? SGLocationOriginalHeading : SGLocationOriginalLocation))(self, selector);
            didReadNative = YES;
        } else if (!didMarkNative) {
            SGLocationMarkNativeObjectWithAuthorization(nativeValue, authorization);
            didMarkNative = YES;
        } else {
            return nativeValue;
        }
        rule = SGRule(@"location");
    }
}

static CLCircularRegion *SGLocationRestoreRegion(NSString *identifier, NSDictionary *record) {
    CLLocationCoordinate2D center = CLLocationCoordinate2DMake([record[@"latitude"] doubleValue],
                                                               [record[@"longitude"] doubleValue]);
    CLCircularRegion *region = [[SGLocationCircularRegionClass alloc] initWithCenter:center
        radius:[record[@"radius"] doubleValue] identifier:identifier];
    region.notifyOnEntry = [record[@"notifyOnEntry"] boolValue];
    region.notifyOnExit = [record[@"notifyOnExit"] boolValue];
    return region;
}

static void SGLocationReportRegionStorageFailure(void) {
    SGRegisterModule(@"locationRegions", @"persistenceUnavailable", @[@"Saved circular areas could not be read or updated"]);
}

static NSDictionary *SGLocationReadRegionRegistration(NSString *identifier, NSString *token) {
    NSDictionary *records = SGRegionStoreRead(SGLocationStateDirectory);
    if (!records) { SGLocationReportRegionStorageFailure(); return nil; }
    NSDictionary *record = records[identifier];
    return [record[@"token"] isEqual:token] ? record : nil;
}

static NSSet<CLRegion *> *SGLocationReadNativeRegions(CLLocationManager *manager) {
    SGLocationOriginalDepth++;
    @try {
        return ((id (*)(id, SEL))SGLocationOriginalMonitoredRegions)(manager, @selector(monitoredRegions));
    } @finally { SGLocationOriginalDepth--; }
}

static void SGLocationScheduleRegionRegistration(CLLocationManager *manager, CLRegion *region, NSString *identifier,
                                                  NSString *token, SGMode mode) {
    SGLocationState *state = SGLocationGetState(manager);
    __weak SGLocationState *weakState = state;
    CFRunLoopPerformBlock(state.runLoop, kCFRunLoopCommonModes, ^{
        SGLocationState *active = weakState;
        if (!active) return;
        @synchronized (active) {
            CLLocationManager *source = active.manager;
            if (!source || SGCurrentMode(@"location") != mode) return;
            id<CLLocationManagerDelegate> target = active.delegate;
            if (token) {
                if (!SGLocationReadRegionRegistration(identifier, token) ||
                    SGCurrentMode(@"location") != mode) return;
                if ([target respondsToSelector:@selector(locationManager:didStartMonitoringForRegion:)]) {
                    // The optional-method query can stop or replace this registration.
                    if (!SGLocationReadRegionRegistration(identifier, token) ||
                        SGCurrentMode(@"location") != mode) return;
                    if (target == active.delegate)
                        [target locationManager:source didStartMonitoringForRegion:region];
                }

                // The callback can remove or replace the registration, change the
                // delegate, or edit the region object without changing the registration.
                if (!SGLocationCircularRegionQueryReady) return;
                target = active.delegate;
                if (![target respondsToSelector:@selector(locationManager:didEnterRegion:)] ||
                    target != active.delegate) return;
                NSDictionary *record = SGLocationReadRegionRegistration(identifier, token);
                if (![record[@"notifyOnEntry"] boolValue]) return;

                // A fixed location represents one arrival when it is inside
                // the saved circle. Keep the virtual visit open and do not
                // synthesize a matching exit event.
                NSDictionary *rule = SGRule(@"location");
                while (SGModeForRule(rule) == SGModeSpoof) {
                    CLLocationCoordinate2D coordinate = SGLocationFixedRegionCoordinate(rule);
                    BOOL entered = SGLocationFixedRegionState(region, coordinate) == CLRegionStateInside;

                    // Geometry ran outside the persisted registration transaction.
                    if (entered) {
                        record = SGLocationReadRegionRegistration(identifier, token);
                        if (![record[@"notifyOnEntry"] boolValue] || target != active.delegate) return;
                    }
                    rule = SGRule(@"location");
                    if (!SGLocationRegionCoordinateMatches(rule, coordinate)) continue;
                    if (entered && SGModeForRule(rule) == SGModeSpoof)
                        [target locationManager:source didEnterRegion:region];
                    break;
                }
            } else if ([target respondsToSelector:@selector(locationManager:monitoringDidFailForRegion:withError:)] &&
                       target == active.delegate && SGCurrentMode(@"location") == mode) {
                [target locationManager:source monitoringDidFailForRegion:region
                    withError:[NSError errorWithDomain:kCLErrorDomain code:kCLErrorRegionMonitoringFailure userInfo:nil]];
            }
        }
    });
    CFRunLoopWakeUp(state.runLoop);
}

static BOOL SGLocationRejectUncommittedRegion(CLLocationManager *manager, CLRegion *region) {
    // App-overridable getters can change the policy before the registration is committed.
    SGMode mode = SGCurrentMode(@"location");
    if (mode == SGModeNative) return NO;
    SGLocationScheduleRegionRegistration(manager, region, nil, nil, mode);
    return YES;
}

static BOOL SGLocationStartFixedRegion(CLLocationManager *manager, CLRegion *region) {
    if (!SGLocationRegionsReady || SGLocationOriginalDepth || !SGLocationIsCircularRegion(region)) return NO;
    SGMode mode = SGCurrentMode(@"location");
    if (mode == SGModeNative) return NO;
    if (mode == SGModeUnavailable) {
        SGLocationScheduleRegionRegistration(manager, region, nil, nil, mode);
        return YES;
    }

    NSString *identifier = [region.identifier copy];
    BOOL geometryAvailable = [region isKindOfClass:SGLocationCircularRegionClass] || SGLocationLegacyRegionGeometryReady;
    if (!identifier || !geometryAvailable) return SGLocationRejectUncommittedRegion(manager, region);
    CLCircularRegion *circle = (CLCircularRegion *)region;
    CLLocationCoordinate2D center = circle.center;
    CLLocationDistance radius = circle.radius;
    CLLocationDistance limit = SGLocationRegionLimitReady ? manager.maximumRegionMonitoringDistance : -1;
    if (!isfinite(center.latitude) || !isfinite(center.longitude) ||
        fabs(center.latitude) > 90 || fabs(center.longitude) > 180 ||
        !isfinite(radius) || radius <= 0 || (limit > 0 && radius > limit))
        return SGLocationRejectUncommittedRegion(manager, region);

    NSMutableSet<NSString *> *nativeIdentifiers = [NSMutableSet new];
    CLRegion *replacedRegion;
    for (CLRegion *existing in SGLocationReadNativeRegions(manager)) {
        NSString *existingIdentifier = existing.identifier;
        if ([existingIdentifier isEqualToString:identifier]) {
            // This setting governs circular fences. Leave other kinds alone.
            if (!SGLocationIsCircularRegion(existing))
                return SGLocationRejectUncommittedRegion(manager, region);
            replacedRegion = existing;
        }
        if (existingIdentifier) [nativeIdentifiers addObject:existingIdentifier];
    }
    NSString *token = NSUUID.UUID.UUIDString;
    NSDictionary *record = @{
        @"latitude": @(center.latitude), @"longitude": @(center.longitude), @"radius": @(radius),
        @"notifyOnEntry": @((BOOL)region.notifyOnEntry), @"notifyOnExit": @((BOOL)region.notifyOnExit), @"token": token
    };
    __block BOOL committed = NO;
    BOOL stored = SGRegionStoreChange(SGLocationStateDirectory, ^BOOL(NSMutableDictionary *records) {
        if (SGCurrentMode(@"location") != SGModeSpoof) return NO;
        NSMutableSet *identifiers = [nativeIdentifiers mutableCopy];
        [identifiers addObjectsFromArray:records.allKeys];
        if (identifiers.count >= 20 && ![identifiers containsObject:identifier]) return NO;
        records[identifier] = record;
        committed = YES;
        return YES;
    });
    if (!stored) SGLocationReportRegionStorageFailure();
    if (!stored || !committed) return SGLocationRejectUncommittedRegion(manager, region);
    if (replacedRegion) {
        NSDictionary *latest = SGRegionStoreRead(SGLocationStateDirectory);
        if (!latest) SGLocationReportRegionStorageFailure();
        if ([latest[identifier][@"token"] isEqual:token] && SGCurrentMode(@"location") == SGModeSpoof) {
            SGLocationOriginalDepth++;
            @try {
                ((void (*)(id, SEL, id))SGLocationOriginalStopRegion)(manager, @selector(stopMonitoringForRegion:), replacedRegion);
            } @finally { SGLocationOriginalDepth--; }
        }
    }
    SGLocationScheduleRegionRegistration(manager, SGLocationRestoreRegion(identifier, record), identifier, token, mode);
    return YES;
}

static void SGLocationStartRegion(CLLocationManager *self, SEL selector, CLRegion *region) {
    if (!SGLocationStartFixedRegion(self, region))
        ((void (*)(id, SEL, id))SGLocationOriginalStartRegion)(self, selector, region);
}

static void SGLocationStartLegacyRegion(CLLocationManager *self, SEL selector, CLRegion *region, CLLocationAccuracy accuracy) {
    if (SGLocationStartFixedRegion(self, region)) return;
    SGLocationOriginalDepth++;
    @try {
        ((void (*)(id, SEL, id, CLLocationAccuracy))SGLocationOriginalStartLegacyRegion)(self, selector, region, accuracy);
    } @finally { SGLocationOriginalDepth--; }
}

static void SGLocationStopRegion(CLLocationManager *self, SEL selector, CLRegion *region) {
    // Stopping a known circular region also clears its saved registration in native mode.
    if (SGLocationRegionsReady && !SGLocationOriginalDepth &&
        (SGLocationIsCircularRegion(region) || SGLocationHasProtectedRegionIdentifier(region))) {
        NSString *identifier = [region.identifier copy];
        if (identifier && !SGRegionStoreChange(SGLocationStateDirectory, ^BOOL(NSMutableDictionary *records) {
            if (!records[identifier]) return NO;
            [records removeObjectForKey:identifier];
            return YES;
        })) SGLocationReportRegionStorageFailure();
    }
    ((void (*)(id, SEL, id))SGLocationOriginalStopRegion)(self, selector, region);
}

static NSSet<CLRegion *> *SGLocationMonitoredRegions(CLLocationManager *self, SEL selector) {
    if (!SGLocationRegionsReady || SGLocationOriginalDepth)
        return ((id (*)(id, SEL))SGLocationOriginalMonitoredRegions)(self, selector);
    NSSet<CLRegion *> *native = SGLocationReadNativeRegions(self);
    if (SGCurrentMode(@"location") == SGModeNative) return native;
    NSDictionary *records = SGRegionStoreRead(SGLocationStateDirectory);
    if (!records) { SGLocationReportRegionStorageFailure(); return native; }
    if (!records.count || SGCurrentMode(@"location") == SGModeNative) return native;
    NSMutableSet<CLRegion *> *regions = [NSMutableSet set];
    NSMutableSet<NSString *> *originalIdentifiers = [NSMutableSet set];
    for (CLRegion *region in native) {
        NSString *identifier = region.identifier;
        // A beacon can have been registered in native mode while this circle was saved.
        if (identifier && [records[identifier] isKindOfClass:NSDictionary.class] &&
            !SGLocationIsBeaconRegion(region)) continue;
        if (identifier) [originalIdentifiers addObject:identifier];
        [regions addObject:region];
    }
    for (NSString *identifier in records) {
        if ([originalIdentifiers containsObject:identifier]) continue;
        CLCircularRegion *region = SGLocationRestoreRegion(identifier, records[identifier]);
        if (region) [regions addObject:region];
    }
    NSSet<CLRegion *> *merged = [regions copy];
    return SGCurrentMode(@"location") == SGModeNative ? native : merged;
}

static void SGLocationRequestRegionState(CLLocationManager *self, SEL selector, CLRegion *region) {
    BOOL circular = SGLocationIsCircularRegion(region);
    BOOL protectedRegion = circular || SGLocationHasProtectedRegionIdentifier(region);
    BOOL fixedRegion = circular && (SGLocationCircularRegionQueryReady || SGLocationIsLegacyCircularRegion(region));
    // Region classification and identifier lookup can enter App code.
    SGMode mode = SGCurrentMode(@"location");
    if (SGLocationOriginalDepth || mode == SGModeNative || !protectedRegion || (mode == SGModeSpoof && !fixedRegion)) {
        SGLocationOriginalDepth++;
        @try {
            ((void (*)(id, SEL, id))SGLocationOriginalRequestRegionState)(self, selector, region);
        } @finally { SGLocationOriginalDepth--; }
        return;
    }
    SGLocationState *state = SGLocationGetState(self);
    __weak SGLocationState *weakState = state;
    // Each query is independent of location and monitoring subscriptions.
    CFRunLoopPerformBlock(state.runLoop, kCFRunLoopCommonModes, ^{
        SGLocationState *s = weakState;
        if (!s) return;
        @synchronized (s) {
            CLLocationManager *manager = s.manager;
            if (!manager) return;
            NSDictionary *rule = SGRule(@"location");
            SGMode current = SGModeForRule(rule);
            id<CLLocationManagerDelegate> target = nil;
            BOOL delivers = NO;
            CLRegionState result = CLRegionStateUnknown;
            if (current != SGModeNative) {
                target = s.delegate;
                delivers = [target respondsToSelector:@selector(locationManager:didDetermineState:forRegion:)];
                rule = SGRule(@"location");
                current = SGModeForRule(rule);
                while (delivers && target == s.delegate && current == SGModeSpoof && fixedRegion) {
                    CLLocationCoordinate2D coordinate = SGLocationFixedRegionCoordinate(rule);
                    result = SGLocationFixedRegionState(region, coordinate);
                    // The App's geometry can run while a new rule is published.
                    rule = SGRule(@"location");
                    current = SGModeForRule(rule);
                    if (SGLocationRegionCoordinateMatches(rule, coordinate)) break;
                }
            }
            if (current == SGModeNative) {
                SGLocationOriginalDepth++;
                @try {
                    ((void (*)(id, SEL, id))SGLocationOriginalRequestRegionState)(manager, selector, region);
                } @finally { SGLocationOriginalDepth--; }
                return;
            }
            if (delivers && target == s.delegate)
                [target locationManager:manager didDetermineState:current == SGModeSpoof ? result : CLRegionStateUnknown forRegion:region];
        }
    });
    CFRunLoopWakeUp(state.runLoop);
}

static void SGLocationStart(CLLocationManager *self, SEL selector) {
    BOOL heading = selector == @selector(startUpdatingHeading);
    BOOL oneShot = selector == @selector(requestLocation);
    BOOL ready = heading ? SGLocationHeadingLifecycle :
        atomic_load_explicit(&SGLocationUpdateLifecycle, memory_order_acquire);
    if (!ready || SGLocationOriginalDepth) {
        IMP original = heading ? SGLocationOriginalStartHeading : (oneShot ? SGLocationOriginalRequest : SGLocationOriginalStart);
        ((void (*)(id, SEL))original)(self, selector);
        return;
    }
    SGLocationState *state = SGLocationGetState(self);
    @synchronized (state) {
        SGMode mode = SGCurrentMode(@"location");
        if (oneShot && state.continuous) {
            // A single request cannot replace or start a new delivery cycle for a continuous subscription.
            // If native delivery has just been reenabled, resume that subscription instead of starting a one-shot.
            if (mode == SGModeNative) SGLocationStartNative(state, NO, state.nativeLocation);
            else SGLocationStopNative(state, self, NO);
            return;
        }
        if (heading) { state.headingRequested = YES; state.headingGeneration++; }
        else if (oneShot) { state.oneShot = YES; state.locationGeneration++; }
        else { state.continuous = YES; state.oneShot = NO; state.locationGeneration++; }
        if (mode == SGModeNative) SGLocationStartNative(state, heading, oneShot);
        else SGLocationStopNative(state, self, heading);
        SGLocationScheduleVirtual(state, heading);
    }
}

static void SGLocationAllowDeferredUpdates(CLLocationManager *manager, SEL selector,
                                           CLLocationDistance distance, NSTimeInterval timeout) {
    SGLocationState *state = objc_getAssociatedObject(manager, &SGLocationStateKey);
    @synchronized (state) {
        BOOL pending = state.oneShot;
        uint64_t generation = state.locationGeneration;
        SGLocationOriginalAllowDeferredUpdates(manager, selector, distance, timeout);
        // Leave any new request made from a reentrant native callback in place.
        if (pending && state.oneShot && state.locationGeneration == generation) {
            state.oneShot = NO;
            state.oneShotNeedsReplay = NO;
            state.locationDeliveryDeferred = NO;
            state.locationGeneration++;
        }
    }
}

static void SGLocationStop(__unsafe_unretained CLLocationManager *self, SEL selector) {
    BOOL heading = selector == @selector(stopUpdatingHeading);
    BOOL ready = heading ? SGLocationHeadingLifecycle :
        atomic_load_explicit(&SGLocationUpdateLifecycle, memory_order_acquire);
    IMP original = heading ? SGLocationOriginalStopHeading : SGLocationOriginalStop;
    if (!ready || SGLocationOriginalDepth) { ((void (*)(id, SEL))original)(self, selector); return; }
    SGLocationState *state = objc_getAssociatedObject(self, &SGLocationStateKey) ?: SGLocationGetState(self);
    @synchronized (state) {
        if (heading) { state.headingRequested = NO; state.headingGeneration++; }
        else { state.continuous = NO; state.oneShot = NO; state.unavailableReported = NO; state.locationGeneration++; }
        if (heading ? state.nativeHeading : state.nativeLocation) SGLocationStopNative(state, self, heading);
        else if (SGCurrentMode(@"location") == SGModeNative) {
            SGLocationOriginalDepth++;
            @try {
                ((void (*)(id, SEL))original)(self, selector);
            } @finally { SGLocationOriginalDepth--; }
        }
        SGLocationScheduleVirtual(state, heading);
    }
}

static void SGLocationStartSignificant(CLLocationManager *self, SEL selector) {
    if (SGLocationOriginalDepth || !atomic_load_explicit(&SGLocationSignificantLifecycle, memory_order_acquire)) {
        ((void (*)(id, SEL))SGLocationOriginalStartSignificant)(self, selector);
        return;
    }
    SGLocationState *state = SGLocationGetState(self);
    @synchronized (state) {
        NSDictionary *rule = SGRule(@"location"); SGMode mode = SGModeForRule(rule);
        NSDictionary *profile = SGLocationPositionProfile(rule);
        BOOL initial = !state.significantRequested || mode != state.significantMode ||
            (mode == SGModeSpoof && ![profile isEqual:state.significantRule]);
        state.significantRequested = YES; state.significantMode = mode; state.significantRule = profile;
        if (initial) {
            state.significantGeneration++;
            state.significantDeliveryDeferred = NO;
        }
        if (mode == SGModeNative) SGLocationStartNativeSignificant(state);
        else {
            SGLocationStopNativeSignificant(state, self);
            if (mode == SGModeSpoof && initial) SGLocationScheduleSignificant(state);
        }
    }
}

static void SGLocationStopSignificant(__unsafe_unretained CLLocationManager *self, SEL selector) {
    if (SGLocationOriginalDepth || !atomic_load_explicit(&SGLocationSignificantLifecycle, memory_order_acquire)) {
        ((void (*)(id, SEL))SGLocationOriginalStopSignificant)(self, selector);
        return;
    }
    SGLocationState *state = objc_getAssociatedObject(self, &SGLocationStateKey) ?: SGLocationGetState(self);
    @synchronized (state) {
        state.significantRequested = NO; state.significantGeneration++;
        state.significantDeliveryDeferred = NO;
        if (state.nativeSignificant) SGLocationStopNativeSignificant(state, self);
        else if (SGCurrentMode(@"location") == SGModeNative) {
            SGLocationOriginalDepth++;
            @try {
                ((void (*)(id, SEL))SGLocationOriginalStopSignificant)(self, selector);
            } @finally { SGLocationOriginalDepth--; }
        }
    }
}

static BOOL SGLocationHeadingAvailable(id self, SEL selector) {
    SGMode mode = SGCurrentMode(@"location");
    if (mode == SGModeNative) return ((BOOL (*)(id, SEL))SGLocationOriginalHeadingAvailable)(self, selector);
    return mode == SGModeSpoof;
}

static BOOL SGLocationInstanceHeadingAvailable(id self, SEL selector) {
    SGMode mode = SGCurrentMode(@"location");
    if (mode == SGModeNative) return ((BOOL (*)(id, SEL))SGLocationOriginalInstanceHeadingAvailable)(self, selector);
    return mode == SGModeSpoof;
}

static void SGLocationSetFilter(CLLocationManager *self, SEL selector, double value) {
    BOOL heading = selector == @selector(setHeadingFilter:);
    ((void (*)(id, SEL, double))(heading ? SGLocationOriginalSetHeadingFilter : SGLocationOriginalSetDistanceFilter))(self, selector, value);
    if (SGCurrentMode(@"location") != SGModeSpoof) return;
    SGLocationState *state = SGLocationGetState(self);
    @synchronized (state) {
        if (heading) state.headingGeneration++; else state.locationGeneration++;
        SGLocationScheduleVirtual(state, heading);
    }
}

static void SGLocationApplyConfiguration(SGLocationState *state) {
    __weak SGLocationState *weakState = state;
    CFRunLoopPerformBlock(state.runLoop, kCFRunLoopCommonModes, ^{
        SGLocationState *s = weakState;
        if (!s) return;
        SGLocationApplyVisits(s.manager);
        @synchronized (s) {
            NSDictionary *rule = SGRule(@"location"); SGMode mode = SGModeForRule(rule);
            SGLocationApplySignificant(s, mode, rule);
            BOOL ruleChanged = mode != s.appliedMode || (mode == SGModeSpoof && ![rule isEqual:s.appliedRule]);
            // A public start can act on an intermediate rule before this run loop sees it.
            // The final rule can match the applied rule even though an initial virtual delivery saw another one.
            BOOL scheduleLocation = ruleChanged || (mode == SGModeNative ? s.locationTimer != nil :
                (s.nativeLocation || (s.locationDeliveryDeferred && (s.oneShot || s.continuous))));
            BOOL scheduleHeading = ruleChanged || (mode == SGModeNative ? s.headingTimer != nil :
                (s.nativeHeading || (mode == SGModeSpoof && s.headingDeliveryDeferred && s.headingRequested)));
            if (scheduleLocation) s.locationGeneration++;
            if (scheduleHeading) s.headingGeneration++;
            if (ruleChanged) {
                s.appliedMode = mode; s.appliedRule = rule;
                if (mode != SGModeUnavailable) s.unavailableReported = NO;
                // A request can generate a sample for this rule before the run loop applies it.
                if (mode != SGModeSpoof || ![s.lastLocationProfile isEqualToDictionary:SGLocationPositionProfile(rule)]) {
                    s.lastLocation = nil;
                    s.lastLocationProfile = nil;
                }
                if (mode != SGModeSpoof || s.lastHeadingDirection != [rule[@"heading"] doubleValue]) s.lastHeading = nil;
            }
            if (mode != SGModeNative) { SGLocationStopNative(s, s.manager, NO); SGLocationStopNative(s, s.manager, YES); }
            else {
                // A suppressed result may have ended the native one-shot. The original request is
                // a no-op if location services are still running.
                if ((s.continuous || s.oneShot) && (!s.nativeLocation || s.oneShotNeedsReplay))
                    SGLocationStartNative(s, NO, !s.continuous);
                if (s.headingRequested && !s.nativeHeading) SGLocationStartNative(s, YES, NO);
            }
            if (scheduleLocation) SGLocationScheduleVirtual(s, NO);
            if (scheduleHeading) SGLocationScheduleVirtual(s, YES);
        }
    });
    CFRunLoopWakeUp(state.runLoop);
}

static BOOL SGLocationHasMethod(Class cls, SEL selector, const char *result, NSUInteger count, const char **arguments) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method_getNumberOfArguments(method) != count + 2) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (strcmp(signature.methodReturnType, result) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    for (NSUInteger i = 0; i < count; i++) {
        const char *actual = [signature getArgumentTypeAtIndex:i + 2];
        if (arguments[i][0] == '@' && actual[0] == '@' && actual[1] != '?') continue;
        if (strcmp(actual, arguments[i])) return NO;
    }
    return YES;
}

static BOOL SGLocationHasRegionGeometry(Class cls) {
    return SGLocationHasMethod(cls, @selector(center), @encode(CLLocationCoordinate2D), 0, NULL) &&
           SGLocationHasMethod(cls, @selector(radius), @encode(CLLocationDistance), 0, NULL);
}

static void SGLocationInstallRegionMonitoring(Class manager, Class circular) {
    const char *object[] = {@encode(id)}, *boolean[] = {@encode(BOOL)};
    const char *geometry[] = {@encode(CLLocationCoordinate2D), @encode(CLLocationDistance), @encode(id)};
    if (!SGLocationOriginalSetDelegate || !SGLocationHasRegionGeometry(circular) ||
        !SGLocationHasMethod(circular, @selector(initWithCenter:radius:identifier:), @encode(id), 3, geometry) ||
        !SGLocationHasMethod(circular, @selector(identifier), @encode(id), 0, NULL) ||
        !SGLocationHasMethod(circular, @selector(notifyOnEntry), @encode(BOOL), 0, NULL) ||
        !SGLocationHasMethod(circular, @selector(notifyOnExit), @encode(BOOL), 0, NULL) ||
        !SGLocationHasMethod(circular, @selector(setNotifyOnEntry:), @encode(void), 1, boolean) ||
        !SGLocationHasMethod(circular, @selector(setNotifyOnExit:), @encode(void), 1, boolean) ||
        !SGLocationHasMethod(manager, @selector(startMonitoringForRegion:), @encode(void), 1, object) ||
        !SGLocationHasMethod(manager, @selector(stopMonitoringForRegion:), @encode(void), 1, object) ||
        !SGLocationHasMethod(manager, @selector(monitoredRegions), @encode(id), 0, NULL)) {
        SGRegisterModule(@"locationRegions", @"unsupported", @[@"The circular monitoring methods do not have the required signatures"]);
        return;
    }
    SGLocationLegacyRegionGeometryReady = SGLocationHasRegionGeometry(SGLocationLegacyRegionClass);
    SGLocationRegionLimitReady = SGLocationHasMethod(manager, @selector(maximumRegionMonitoringDistance),
                                                      @encode(CLLocationDistance), 0, NULL);
    SGLocationRegionsReady =
        SGInstallInstanceHook(manager, @selector(monitoredRegions), (IMP)SGLocationMonitoredRegions, &SGLocationOriginalMonitoredRegions) &&
        SGInstallInstanceHook(manager, @selector(stopMonitoringForRegion:), (IMP)SGLocationStopRegion, &SGLocationOriginalStopRegion) &&
        SGInstallInstanceHook(manager, @selector(startMonitoringForRegion:), (IMP)SGLocationStartRegion, &SGLocationOriginalStartRegion);
    if (!SGLocationRegionsReady) {
        SGRegisterModule(@"locationRegions", @"unsupported", @[@"The circular monitoring methods could not all be connected"]);
        return;
    }
    NSMutableArray *entries = [@[
        @"startMonitoringForRegion: (fixed circular registration)", @"stopMonitoringForRegion: (remove by identifier)",
        @"monitoredRegions (shared saved registrations)", @"Registration result on the manager run loop"
    ] mutableCopy];
    SEL legacy = NSSelectorFromString(@"startMonitoringForRegion:desiredAccuracy:");
    const char *legacyArguments[] = {@encode(id), @encode(CLLocationAccuracy)};
    if (SGLocationHasMethod(manager, legacy, @encode(void), 2, legacyArguments) &&
        SGInstallInstanceHook(manager, legacy, (IMP)SGLocationStartLegacyRegion, &SGLocationOriginalStartLegacyRegion))
        [entries addObject:@"startMonitoringForRegion:desiredAccuracy: (fixed circular registration)"];
    SGRegisterModule(@"locationRegions", @"partial", entries);
}

static BOOL SGLocationInstallPublishedHook(Class cls, Method method, IMP replacement, _Atomic(IMP) *predecessor) {
    IMP current = method_getImplementation(method);
    if (!current || current == replacement) return NO;
    // The replacement can receive a call before the backend writes its predecessor.
    atomic_store_explicit(predecessor, current, memory_order_release);
    IMP original = NULL;
    if (!SGInstallInstanceHook(cls, method_getName(method), replacement, &original)) return NO;
    atomic_store_explicit(predecessor, original, memory_order_release);
    return YES;
}

static void SGLocationMonitorAdd(id monitor, SEL selector, id condition, NSString *identifier) {
    if (atomic_load_explicit(&SGLocationMonitorReady, memory_order_acquire) &&
        [condition isKindOfClass:SGLocationMonitorCircle] && SGCurrentMode(@"location") != SGModeNative) return;
    IMP original = atomic_load_explicit(&SGLocationOriginalMonitorAdd, memory_order_acquire);
    ((void (*)(id, SEL, id, NSString *))original)(monitor, selector, condition, identifier);
}

static void SGLocationMonitorAddWithState(id monitor, SEL selector, id condition, NSString *identifier, NSUInteger state) {
    if (atomic_load_explicit(&SGLocationMonitorReady, memory_order_acquire) &&
        [condition isKindOfClass:SGLocationMonitorCircle] && SGCurrentMode(@"location") != SGModeNative) return;
    IMP original = atomic_load_explicit(&SGLocationOriginalMonitorAddWithState, memory_order_acquire);
    ((void (*)(id, SEL, id, NSString *, NSUInteger))original)(monitor, selector, condition, identifier, state);
}

static const void *SGLocationMethodImage(Class cls, SEL selector) {
    IMP implementation = class_getMethodImplementation(cls, selector);
#if __has_feature(ptrauth_calls)
    implementation = ptrauth_strip(implementation, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    return implementation && dladdr((const void *)implementation, &image) ? image.dli_fbase : NULL;
}

static BOOL SGLocationClassInImage(Class cls, const Dl_info *image) {
    const char *path = cls ? class_getImageName(cls) : NULL;
    Dl_info owner = {0};
    return path && !strcmp(path, image->dli_fname) && dladdr((__bridge const void *)cls, &owner) &&
        owner.dli_fbase == image->dli_fbase;
}

static BOOL SGLocationMonitorIsCircularRecord(id record) {
    if (object_getClass(record) != SGLocationMonitorRecordClass) return NO;
    id condition = ((id (*)(id, SEL))SGLocationMonitorRecordCondition)(record, sel_registerName("condition"));
    return [condition isKindOfClass:SGLocationMonitorCircle];
}

static id SGLocationMonitorReadOriginalRecord(id monitor, SEL selector, NSString *identifier) {
    // A native read must see other native getters' unfiltered results.
    IMP original = atomic_load_explicit(&SGLocationOriginalMonitorRecord, memory_order_acquire);
    SGLocationMonitorNativeReadDepth++;
    @try { return ((id (*)(id, SEL, NSString *))original)(monitor, selector, identifier); }
    @finally { SGLocationMonitorNativeReadDepth--; }
}

static id SGLocationMonitorRecord(id monitor, SEL selector, NSString *identifier) {
    id record = SGLocationMonitorReadOriginalRecord(monitor, selector, identifier);
    if (!atomic_load_explicit(&SGLocationMonitorReadsReady, memory_order_acquire) ||
        SGLocationMonitorNativeReadDepth || SGCurrentMode(@"location") == SGModeNative)
        return record;
    return SGLocationMonitorIsCircularRecord(record) && SGCurrentMode(@"location") != SGModeNative ? nil : record;
}

static NSArray *SGLocationMonitorIdentifiers(id monitor, SEL selector) {
    NSArray *identifiers;
    IMP original = atomic_load_explicit(&SGLocationOriginalMonitorIdentifiers, memory_order_acquire);
    SGLocationMonitorNativeReadDepth++;
    @try { identifiers = ((NSArray *(*)(id, SEL))original)(monitor, selector); }
    @finally { SGLocationMonitorNativeReadDepth--; }
    if (!atomic_load_explicit(&SGLocationMonitorReadsReady, memory_order_acquire) ||
        SGLocationMonitorNativeReadDepth || SGCurrentMode(@"location") == SGModeNative)
        return identifiers;

    SEL recordSelector = sel_registerName("monitoringRecordForIdentifier:");
    NSMutableIndexSet *hidden = [NSMutableIndexSet indexSet];
    [identifiers enumerateObjectsUsingBlock:^(NSString *identifier, NSUInteger index, BOOL *stop) {
        id record = SGLocationMonitorReadOriginalRecord(monitor, recordSelector, identifier);
        if (SGLocationMonitorIsCircularRecord(record)) [hidden addIndex:index];
    }];
    if (!hidden.count) return identifiers;
    NSMutableArray *visible = [identifiers mutableCopy];
    [visible removeObjectsAtIndexes:hidden];
    NSArray *filtered = [visible copy];
    return SGCurrentMode(@"location") == SGModeNative ? identifiers : filtered;
}

static BOOL SGLocationInstallConditionReads(Class monitor, const Dl_info *image) {
    Class record = NSClassFromString(@"CLMonitoringRecord");
    SEL condition = sel_registerName("condition");
    SEL lookup = sel_registerName("monitoringRecordForIdentifier:");
    SEL identifiers = sel_registerName("monitoredIdentifiers");
    const char *arguments[] = {@encode(id)};
    if (!SGLocationClassInImage(record, image) ||
        !SGLocationHasMethod(record, condition, @encode(id), 0, NULL) ||
        !SGLocationHasMethod(monitor, lookup, @encode(id), 1, arguments) ||
        !SGLocationHasMethod(monitor, identifiers, @encode(id), 0, NULL) ||
        SGLocationMethodImage(record, condition) != image->dli_fbase ||
        SGLocationMethodImage(monitor, lookup) != image->dli_fbase ||
        SGLocationMethodImage(monitor, identifiers) != image->dli_fbase) return NO;
    SGLocationMonitorRecordClass = record;
    SGLocationMonitorRecordCondition = class_getMethodImplementation(record, condition);
    BOOL installed =
        SGLocationInstallPublishedHook(monitor, class_getInstanceMethod(monitor, lookup),
                                       (IMP)SGLocationMonitorRecord, &SGLocationOriginalMonitorRecord) &&
        SGLocationInstallPublishedHook(monitor, class_getInstanceMethod(monitor, identifiers),
                                       (IMP)SGLocationMonitorIdentifiers, &SGLocationOriginalMonitorIdentifiers);
    atomic_store_explicit(&SGLocationMonitorReadsReady, installed, memory_order_release);
    return installed;
}

static void SGLocationInstallConditionMonitoring(void) {
    Class monitor = NSClassFromString(@"CLMonitor");
    Class circle = NSClassFromString(@"CLCircularGeographicCondition");
    if (!monitor || !circle) {
        SGRegisterModule(@"locationConditions", @"unavailable", @[]);
        return;
    }
    SEL add = NSSelectorFromString(@"addConditionForMonitoring:identifier:");
    SEL addWithState = NSSelectorFromString(@"addConditionForMonitoring:identifier:assumedState:");
    const char *arguments[] = {@encode(id), @encode(id), @encode(NSUInteger)};
    Dl_info image = {0};
    const char *path = class_getImageName(monitor);
    if (!path || strcmp(path, "/System/Library/Frameworks/CoreLocation.framework/CoreLocation") ||
        !dladdr((__bridge const void *)monitor, &image) || !image.dli_fname || strcmp(path, image.dli_fname) ||
        !SGLocationClassInImage(circle, &image)) {
        SGRegisterModule(@"locationConditions", @"unsupported", @[@"The system classes for circular condition monitoring could not be verified"]);
        return;
    }
    SGLocationMonitorCircle = circle;
    BOOL registration = SGLocationHasMethod(monitor, add, @encode(void), 2, arguments) &&
        SGLocationHasMethod(monitor, addWithState, @encode(void), 3, arguments) &&
        SGLocationMethodImage(monitor, add) == image.dli_fbase && SGLocationMethodImage(monitor, addWithState) == image.dli_fbase &&
        SGLocationInstallPublishedHook(monitor, class_getInstanceMethod(monitor, add),
                                       (IMP)SGLocationMonitorAdd, &SGLocationOriginalMonitorAdd) &&
        SGLocationInstallPublishedHook(monitor, class_getInstanceMethod(monitor, addWithState),
                                       (IMP)SGLocationMonitorAddWithState, &SGLocationOriginalMonitorAddWithState);
    atomic_store_explicit(&SGLocationMonitorReady, registration, memory_order_release);
    BOOL reads = SGLocationInstallConditionReads(monitor, &image);
    SGRegisterModule(@"locationConditions", registration || reads ? @"partial" : @"unsupported", @[
        registration ? @"New circular conditions are blocked" :
            @"The circular condition registration methods could not both be connected",
        reads ? @"Circular conditions are hidden from the identifier list and record lookup while location is protected" :
            @"The identifier list and record lookup could not both be connected",
        @"Native removal, event delivery, previously returned records, and authorization diagnostics keep their original behavior"
    ]);
}

static BOOL SGLocationInstallAuthorizationTracker(Class manager, Method event) {
    const void *implementation = (const void *)method_getImplementation(event);
#if __has_feature(ptrauth_calls)
    implementation = ptrauth_strip(implementation, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    if (!dladdr(implementation, &image) || !image.dli_fname ||
        strcmp(image.dli_fname, "/System/Library/Frameworks/CoreLocation.framework/CoreLocation")) return NO;

    Class backing = objc_lookUpClass("CLLocationManagerInternal");
    Class tracker = objc_lookUpClass("CLLocationManagerStateTracker");
    Class trackerParent = class_getSuperclass(tracker);
    if (class_getSuperclass(manager) != NSObject.class || class_getSuperclass(backing) != NSObject.class ||
        trackerParent != objc_lookUpClass("CLStateTracker") || !SGLocationClassInImage(manager, &image) ||
        !SGLocationClassInImage(backing, &image) || !SGLocationClassInImage(tracker, &image) ||
        !SGLocationClassInImage(trackerParent, &image)) return NO;

    Ivar internal = class_getInstanceVariable(manager, "_internal"), state = class_getInstanceVariable(backing, "fState");
    const char *internalType = internal ? ivar_getTypeEncoding(internal) : NULL;
    if (!internalType || (strcmp(internalType, "@") && strcmp(internalType, "@\"CLLocationManagerInternal\"")) ||
        internal == class_getInstanceVariable(NSObject.class, "_internal") || !state ||
        state == class_getInstanceVariable(NSObject.class, "fState") ||
        strcmp(ivar_getTypeEncoding(state), "@\"CLLocationManagerStateTracker\"")) return NO;

    const struct { const char *name, *encoding; IMP replacement; _Atomic(IMP) *predecessor; } entries[] = {
        {"previousAuthorizationStatusValid", "B16@0:8", (IMP)SGLocationReadAuthorizationValid, &SGLocationReadAuthorizationValidPredecessor},
        {"previousAuthorizationStatus", "i16@0:8", (IMP)SGLocationReadAuthorizationStatus, &SGLocationReadAuthorizationStatusPredecessor},
        {"setPreviousAuthorizationStatus:", "v20@0:8i16", (IMP)SGLocationSetAuthorizationStatus, &SGLocationSetAuthorizationStatusPredecessor},
        {"setPreviousAuthorizationStatusValid:", "v20@0:8B16", (IMP)SGLocationSetAuthorizationValid, &SGLocationSetAuthorizationValidPredecessor},
    };
    Method methods[sizeof(entries) / sizeof(*entries)];
    for (NSUInteger i = 0; i < sizeof(entries) / sizeof(*entries); i++) {
        SEL selector = sel_registerName(entries[i].name);
        Method method = class_getInstanceMethod(tracker, selector);
        if (!method || method == class_getInstanceMethod(trackerParent, selector) ||
            strcmp(method_getTypeEncoding(method), entries[i].encoding) || SGLocationMethodImage(tracker, selector) != image.dli_fbase) return NO;
        methods[i] = method;
    }
    SGFunctionRange range;
    if (!SGResolveFunctionRanges(image.dli_fbase, &implementation, &range, 1)) return NO;
    for (NSUInteger i = 0; i < sizeof(entries) / sizeof(*entries); i++) {
        if (!SGLocationInstallPublishedHook(tracker, methods[i], entries[i].replacement, entries[i].predecessor)) return NO;
    }

    SGLocationAuthorizationInternalIvar = internal;
    SGLocationAuthorizationTrackerIvar = state;
    SGLocationAuthorizationBacking = backing;
    SGLocationAuthorizationTracker = tracker;
    SGLocationAuthorizationEventRange = range;
    return YES;
}

static BOOL SGLocationInstallNativeAuthorization(Class manager) {
    SEL selector = sel_registerName("onClientEventAuthStatus:");
    Method method = class_getInstanceMethod(manager, selector);
    const char *arguments[] = {@encode(id)};
    if (!SGLocationHasMethod(manager, selector, @encode(void), 1, arguments) ||
        method == class_getInstanceMethod(class_getSuperclass(manager), selector)) return NO;
    if (!SGLocationInstallAuthorizationTracker(manager, method)) return NO;

    SGLocationAuthorizationLock = [NSObject new];
    atomic_store_explicit(&SGLocationAuthorizationAvailable, true, memory_order_release);
    BOOL installed =
        SGLocationInstallPublishedHook(manager, method, (IMP)SGLocationAuthorizationEvent, &SGLocationAuthorizationEventPredecessor);
    if (!installed) atomic_store_explicit(&SGLocationAuthorizationAvailable, false, memory_order_release);
    return installed;
}

static const void *SGLocationPrepareVisitFactory(void) {
    Class visit = NSClassFromString(@"CLVisit");
    const void *image;
    Method initializer = SGLocationInspectVisitInitializer(visit, class_getInstanceMethod, &image);
    if (!initializer) return NULL;
    SGLocationVisitClass = visit;
    SGLocationVisitInitializer = method_getName(initializer);
    SGLocationVisitInitialize = method_getImplementation(initializer);
    return image;
}

static void SGLocationInstallHeading(Class cls, NSMutableArray<NSString *> *entries) {
    const char *filterArguments[] = {@encode(double)};
    BOOL heading = SGLocationHasMethod(cls, @selector(heading), @encode(id), 0, NULL) &&
        SGLocationHasMethod(cls, @selector(startUpdatingHeading), @encode(void), 0, NULL) &&
        SGLocationHasMethod(cls, @selector(headingFilter), @encode(CLLocationDegrees), 0, NULL) &&
        SGLocationHasMethod(cls, @selector(setHeadingFilter:), @encode(void), 1, filterArguments) &&
        SGLocationHasMethod(cls, @selector(stopUpdatingHeading), @encode(void), 0, NULL);
    if (!heading) return;
    if (SGInstallInstanceHook(cls, @selector(heading), (IMP)SGLocationData, &SGLocationOriginalHeading)) [entries addObject:@"heading"];
    BOOL start = SGInstallInstanceHook(cls, @selector(startUpdatingHeading), (IMP)SGLocationStart, &SGLocationOriginalStartHeading);
    BOOL stop = SGInstallInstanceHook(cls, @selector(stopUpdatingHeading), (IMP)SGLocationStop, &SGLocationOriginalStopHeading);
    SGLocationHeadingLifecycle = start && stop;
    if (!SGLocationHeadingLifecycle) return;
    [entries addObjectsFromArray:@[@"startUpdatingHeading", @"stopUpdatingHeading"]];
    if (SGInstallInstanceHook(cls, @selector(setHeadingFilter:), (IMP)SGLocationSetFilter, &SGLocationOriginalSetHeadingFilter)) [entries addObject:@"setHeadingFilter:"];
    if (SGLocationHasMethod(object_getClass(cls), @selector(headingAvailable), @encode(BOOL), 0, NULL) && SGInstallClassHook(cls, @selector(headingAvailable), (IMP)SGLocationHeadingAvailable, &SGLocationOriginalHeadingAvailable)) [entries addObject:@"+headingAvailable"];
    if (SGLocationHasMethod(cls, @selector(headingAvailable), @encode(BOOL), 0, NULL) && SGInstallInstanceHook(cls, @selector(headingAvailable), (IMP)SGLocationInstanceHeadingAvailable, &SGLocationOriginalInstanceHeadingAvailable)) [entries addObject:@"-headingAvailable"];
}

static void SGLocationObserveConfiguration(void) {
    [[NSNotificationCenter defaultCenter] addObserverForName:@"SGConfigurationDidChange" object:nil queue:nil usingBlock:^(NSNotification *note) {
        (void)note;
        NSArray *states; @synchronized (SGLocationStates) { states = SGLocationStates.allObjects; }
        for (SGLocationState *state in states) SGLocationApplyConfiguration(state);
    }];
}

void SGInstallWebContentHeadingHooks(void) {
    Class cls = NSClassFromString(@"CLLocationManager");
    NSMutableArray *entries = [NSMutableArray array];
    // Older WebCore starts and polls a compass manager in this process.
    if (SGLocationHasMethod(cls, @selector(init), @encode(id), 0, NULL)) {
        SGLocationStates = [NSHashTable weakObjectsHashTable];
        SGPrepareHeadingSampleFactory();
        SGInstallInstanceHook(cls, @selector(init), (IMP)SGLocationInit, &SGLocationOriginalInit);
        SGLocationInstallHeading(cls, entries);
        SGLocationObserveConfiguration();
    }
    SGRegisterModule(@"location", entries.count ? @"partial" : @"unavailable", entries);
}

void SGInstallLocationHooks(void) {
    // Saved locations, updates and CLMonitor have their own contracts.
    const void *visitImage = SGLocationPrepareVisitFactory();
    SGInstallLocationReadHooks(visitImage);
    SGLocationInstallConditionMonitoring();
    Class cls = NSClassFromString(@"CLLocationManager");
    const char *delegateArguments[] = {@encode(id)};
    const char *filterArguments[] = {@encode(double)};
    BOOL basic = cls && SGLocationHasMethod(cls, @selector(init), @encode(id), 0, NULL) &&
        SGLocationHasMethod(cls, @selector(setDelegate:), @encode(void), 1, delegateArguments) &&
        SGLocationHasMethod(cls, @selector(delegate), @encode(id), 0, NULL) &&
        SGLocationHasMethod(cls, @selector(location), @encode(id), 0, NULL) &&
        SGLocationHasMethod(cls, @selector(startUpdatingLocation), @encode(void), 0, NULL) &&
        SGLocationHasMethod(cls, @selector(stopUpdatingLocation), @encode(void), 0, NULL) &&
        SGLocationHasMethod(cls, @selector(distanceFilter), @encode(CLLocationDistance), 0, NULL) &&
        SGLocationHasMethod(cls, @selector(setDistanceFilter:), @encode(void), 1, filterArguments) &&
        SGLocationHasMethod(cls, @selector(requestLocation), @encode(void), 0, NULL);
    if (!basic) {
        SGRegisterModule(@"location", @"unavailable", @[]);
        SGRegisterModule(@"locationAuthorization", @"unavailable", @[]);
        return;
    }
    BOOL authorization = SGLocationInstallNativeAuthorization(cls);
    SGRegisterModule(@"locationAuthorization", authorization ? @"partial" : @"unavailable", authorization ? @[
        @"Reads native location authorization events without changing the system's decision or delegate callbacks",
        @"An observed denial replaces affected saved readings and filters queued updates from that manager",
        @"Fixed readings remain available. Changes after the source manager is released are not observed"
    ] : @[@"The current system's location authorization event could not be verified"]);
    SGLocationStates = [NSHashTable weakObjectsHashTable];
    SGLocationStateDirectory = SGLocationStoreDirectory();
    SGLocationVisitLock = [NSObject new]; SGLocationVisitGeneration = 1;
    SGLocationVisitMode = SGCurrentMode(@"location");
    NSMutableArray *entries = [NSMutableArray array];
    NSMutableArray *visitEntries = [NSMutableArray arrayWithObject:@"didVisit: (native data gating)"];
    BOOL visits = SGLocationHasMethod(cls, @selector(startMonitoringVisits), @encode(void), 0, NULL) &&
        SGLocationHasMethod(cls, @selector(stopMonitoringVisits), @encode(void), 0, NULL);
    if (visits &&
        SGInstallInstanceHook(cls, @selector(stopMonitoringVisits), (IMP)SGLocationStopVisits, &SGLocationOriginalStopVisits) &&
        SGInstallInstanceHook(cls, @selector(startMonitoringVisits), (IMP)SGLocationStartVisits, &SGLocationOriginalStartVisits)) {
        SGLocationLoadVisitSubscription();
        atomic_store_explicit(&SGLocationVisitLifecycle, true, memory_order_release);
        [visitEntries addObject:@"startMonitoringVisits (App subscription)"];
        [visitEntries addObject:@"stopMonitoringVisits (App subscription)"];
        if (visitImage) [visitEntries addObject:@"CLVisit (native fixed arrival; no departure)"];
        SGRegisterModule(@"locationVisits", visitImage ? @"partial" : @"fixedDataUnavailable", visitEntries);
    } else SGRegisterModule(@"locationVisits", @"unavailable", visitEntries);
    if (SGInstallInstanceHook(cls, @selector(init), (IMP)SGLocationInit, &SGLocationOriginalInit)) [entries addObject:@"init (manager run loop)"];
    if (SGInstallInstanceHook(cls, @selector(setDelegate:), (IMP)SGLocationSetDelegate, &SGLocationOriginalSetDelegate)) {
        [entries addObject:@"setDelegate: (data proxy; authorization callbacks unchanged)"];
        [entries addObject:@"didPause/didResume/didFinishDeferred (native lifecycle gating)"];
        [entries addObject:@"shouldDisplayHeadingCalibration (NO while protected)"];
    }
    SGInstallInstanceHook(cls, @selector(delegate), (IMP)SGLocationGetDelegate, &SGLocationOriginalDelegate);
    if (SGInstallInstanceHook(cls, @selector(location), (IMP)SGLocationData, &SGLocationOriginalLocation)) [entries addObject:@"location"];
    // Continuous and one-shot requests share stop and runtime reconciliation.
    if (SGInstallInstanceHook(cls, @selector(stopUpdatingLocation), (IMP)SGLocationStop, &SGLocationOriginalStop) &&
        SGInstallInstanceHook(cls, @selector(startUpdatingLocation), (IMP)SGLocationStart, &SGLocationOriginalStart) &&
        SGInstallInstanceHook(cls, @selector(requestLocation), (IMP)SGLocationStart, &SGLocationOriginalRequest)) {
        [entries addObjectsFromArray:@[@"startUpdatingLocation", @"stopUpdatingLocation", @"requestLocation"]];
        SEL defer = sel_registerName("allowDeferredLocationUpdatesUntilTraveled:timeout:");
        const char *deferArguments[] = {@encode(CLLocationDistance), @encode(NSTimeInterval)};
        const void *image = SGLocationMethodImage(cls, @selector(distanceFilter));
        if (image && SGLocationHasMethod(cls, defer, @encode(void), 2, deferArguments) &&
            SGLocationMethodImage(cls, defer) == image &&
            SGInstallInstanceHook(cls, defer, (IMP)SGLocationAllowDeferredUpdates, (IMP *)&SGLocationOriginalAllowDeferredUpdates))
            [entries addObject:@"Deferred updates cancel a pending one-shot location request"];
        atomic_store_explicit(&SGLocationUpdateLifecycle, true, memory_order_release);
    }
    if (SGInstallInstanceHook(cls, @selector(setDistanceFilter:), (IMP)SGLocationSetFilter, &SGLocationOriginalSetDistanceFilter)) [entries addObject:@"setDistanceFilter:"];
    Class circularRegion = NSClassFromString(@"CLCircularRegion");
    SGLocationCircularRegionClass = circularRegion;
    Class beaconRegion = objc_lookUpClass("CLBeaconRegion");
    const char *beaconPath = beaconRegion ? class_getImageName(beaconRegion) : NULL;
    if (beaconPath && !strcmp(beaconPath, "/System/Library/Frameworks/CoreLocation.framework/CoreLocation"))
        SGLocationBeaconRegionClass = beaconRegion;
    const char *coordinateArguments[] = {@encode(CLLocationCoordinate2D)};
    SGLocationCircularRegionQueryReady = SGLocationHasMethod(circularRegion, @selector(containsCoordinate:), @encode(BOOL), 1, coordinateArguments);
    Class legacyRegion = NSClassFromString(@"CLRegion");
    SEL legacyInitializer = NSSelectorFromString(@"initCircularRegionWithCenter:radius:identifier:");
    const char *legacyArguments[] = {@encode(CLLocationCoordinate2D), @encode(CLLocationDistance), @encode(id)};
    const char *copyArguments[] = {@encode(NSZone *)};
    BOOL legacy = SGLocationHasMethod(legacyRegion, legacyInitializer, @encode(id), 3, legacyArguments) &&
        SGLocationHasMethod(legacyRegion, @selector(copyWithZone:), @encode(id), 1, copyArguments) &&
        SGLocationHasMethod(legacyRegion, @selector(containsCoordinate:), @encode(BOOL), 1, coordinateArguments);
    if (legacy &&
        SGInstallInstanceHook(legacyRegion, legacyInitializer, (IMP)SGLocationLegacyRegionInit, &SGLocationOriginalLegacyRegionInit) &&
        SGInstallInstanceHook(legacyRegion, @selector(copyWithZone:), (IMP)SGLocationLegacyRegionCopy, &SGLocationOriginalLegacyRegionCopy)) {
        SGLocationLegacyRegionClass = legacyRegion;
        [entries addObject:@"CLRegion legacy circular initializer/copy (exact-class provenance)"];
        [entries addObject:@"Legacy circular decoding and native reconstruction are not classified"];
    }
    if (SGLocationHasMethod(cls, @selector(requestStateForRegion:), @encode(void), 1, delegateArguments) &&
        (SGLocationLegacyRegionClass || SGLocationCircularRegionQueryReady) &&
        SGInstallInstanceHook(cls, @selector(requestStateForRegion:), (IMP)SGLocationRequestRegionState, &SGLocationOriginalRequestRegionState)) {
        [entries addObject:@"requestStateForRegion: (circular fixed-point query)"];
    }
    if (circularRegion || SGLocationLegacyRegionClass) {
        [entries addObject:@"didDetermineState:forRegion: (native circular data gating)"];
        [entries addObject:@"didEnterRegion:/didExitRegion: (native circular data gating)"];
    }
    SGLocationInstallRegionMonitoring(cls, circularRegion);
    BOOL significant = SGLocationHasMethod(cls, @selector(startMonitoringSignificantLocationChanges), @encode(void), 0, NULL) &&
        SGLocationHasMethod(cls, @selector(stopMonitoringSignificantLocationChanges), @encode(void), 0, NULL);
    // Keep native forwarding until both ends of the subscription are connected.
    if (significant &&
        SGInstallInstanceHook(cls, @selector(stopMonitoringSignificantLocationChanges),
            (IMP)SGLocationStopSignificant, &SGLocationOriginalStopSignificant) &&
        SGInstallInstanceHook(cls, @selector(startMonitoringSignificantLocationChanges),
            (IMP)SGLocationStartSignificant, &SGLocationOriginalStartSignificant)) {
        atomic_store_explicit(&SGLocationSignificantLifecycle, true, memory_order_release);
        [entries addObjectsFromArray:@[@"startMonitoringSignificantLocationChanges", @"stopMonitoringSignificantLocationChanges"]];
    }
    SGLocationInstallHeading(cls, entries);
    SGLocationObserveConfiguration();
    // Significant changes cover only subscriptions in this running process;
    // registration across termination and system relaunch remain uncovered.
    // Circular state queries do not change registrations or replay native requests
    // that have not returned. Visit subscriptions retain one App-level arrival
    // across process exits, without simulating a system relaunch or wakeup.
    // Beacons and liveUpdates remain separate lifecycles.
    SGRegisterModule(@"location", @"partial", entries);
}
