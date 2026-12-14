#import "SGRuntime.h"
#import "SGLocationAccess.h"
#import <MapKit/MapKit.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

@interface SGMapLocationState : NSObject
@property (nonatomic, weak) MKMapView *map;
@property (nonatomic, strong) NSDate *timestamp;
@end

@implementation SGMapLocationState
@end

static const char SGMapLocationFrameworkPath[] = "/System/Library/Frameworks/MapKit.framework/MapKit";
static const CLLocationCoordinate2D SGMapLocationClearedCoordinate = {-180., -180.};
static void *SGMapLocationFramework;
static Class SGMapLocationMarkerClass;
static char SGMapLocationStateKey, SGMapLocationRequestedHeadingKey;
static id (*SGMapLocationOriginalMarker)(id, SEL);
static void (*SGMapLocationOriginalSetShowsMarker)(id, SEL, BOOL);
static void (*SGMapLocationOriginalSetTrackingMode)(id, SEL, MKUserTrackingMode, BOOL);
static id (*SGMapLocationOriginalLocation)(id, SEL);
static id (*SGMapLocationOriginalHeading)(id, SEL);
static id (*SGMapLocationOriginalFixedLocation)(id, SEL);
static id (*SGMapLocationOriginalPredictedLocation)(id, SEL);
static CLLocationCoordinate2D (*SGMapLocationOriginalCoordinate)(id, SEL);
static BOOL (*SGMapLocationShowsMarker)(id, SEL);
static MKUserTrackingMode (*SGMapLocationTrackingMode)(id, SEL);

static id SGMapLocationMarker(id map, SEL selector) {
    id marker = SGMapLocationOriginalMarker(map, selector);
    if (object_getClass(marker) != SGMapLocationMarkerClass) return marker;
    @synchronized (marker) {
        SGMapLocationState *state = objc_getAssociatedObject(marker, &SGMapLocationStateKey);
        if (!state) {
            state = [SGMapLocationState new];
            objc_setAssociatedObject(marker, &SGMapLocationStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        state.map = map;
    }
    return marker;
}

static void SGMapLocationSetShowsMarker(id map, SEL selector, BOOL shows) {
    SGMapLocationOriginalSetShowsMarker(map, selector, shows);
    if (shows && SGMapLocationShowsMarker(map, @selector(showsUserLocation)))
        SGMapLocationMarker(map, @selector(userLocation));
}

static void SGMapLocationSetTrackingMode(id map, SEL selector, MKUserTrackingMode mode, BOOL animated) {
    // MapKit can reduce FollowWithHeading to Follow before storing the mode.
    // Keep the request for fixed heading reads while leaving MapKit's mode alone.
    objc_setAssociatedObject(map, &SGMapLocationRequestedHeadingKey,
        mode == MKUserTrackingModeFollowWithHeading ? @YES : nil, OBJC_ASSOCIATION_RETAIN);
    SGMapLocationOriginalSetTrackingMode(map, selector, mode, animated);
    if (SGMapLocationShowsMarker(map, @selector(showsUserLocation))) SGMapLocationMarker(map, @selector(userLocation));
}

static SGMapLocationState *SGMapLocationRequestedState(id marker, BOOL heading) {
    SGMapLocationState *state;
    MKMapView *map;
    @synchronized (marker) {
        state = objc_getAssociatedObject(marker, &SGMapLocationStateKey);
        map = state.map;
    }
    if (!map || !SGMapLocationShowsMarker(map, @selector(showsUserLocation))) return nil;
    if (heading) {
        if (!SGMapLocationTrackingMode) return nil;
        MKUserTrackingMode mode = SGMapLocationTrackingMode(map, @selector(userTrackingMode));
        if (mode != MKUserTrackingModeFollowWithHeading &&
            (mode != MKUserTrackingModeFollow || !objc_getAssociatedObject(map, &SGMapLocationRequestedHeadingKey))) return nil;
    }
    return state;
}

static id SGMapLocationObject(id marker, SEL selector, id (*original)(id, SEL)) {
    BOOL heading = selector == @selector(heading);
    NSDictionary *rule = SGRule(@"location");
    SGMapLocationState *state = nil;
    id nativeReading = nil;
    BOOL readNative = NO, markedNative = NO, checkedState = NO;
    for (;;) {
        SGMode mode = SGModeForRule(rule);
        if (mode == SGModeNative) {
            if (!readNative) {
                nativeReading = original(marker, selector);
                readNative = YES;
                checkedState = NO;
            } else if (!markedNative) {
                SGLocationMarkNativeObject(nativeReading);
                markedNative = YES;
            } else return nativeReading;
            rule = SGRule(@"location");
            continue;
        }
        if (mode != SGModeSpoof) return nil;
        if (!checkedState) {
            state = SGMapLocationRequestedState(marker, heading);
            checkedState = YES;
            rule = SGRule(@"location");
            continue;
        }
        if (!state) return nil;
        NSDate *timestamp;
        @synchronized (marker) {
            // Initialize the shared timestamp only if fixed mode still applies.
            rule = SGRule(@"location");
            if (SGModeForRule(rule) != SGModeSpoof) continue;
            if (!state.timestamp) state.timestamp = NSDate.date;
            timestamp = state.timestamp;
        }
        return heading ? SGLocationCreateFixedHeading(rule, timestamp) : SGLocationCreateFixedLocation(rule, timestamp);
    }
}

static id SGMapLocationReadLocation(id marker, SEL selector) {
    return SGMapLocationObject(marker, selector, SGMapLocationOriginalLocation);
}

static id SGMapLocationReadHeading(id marker, SEL selector) {
    return SGMapLocationObject(marker, selector, SGMapLocationOriginalHeading);
}

static id SGMapLocationReadFixedLocation(id marker, SEL selector) {
    return SGMapLocationObject(marker, selector, SGMapLocationOriginalFixedLocation);
}

static id SGMapLocationReadPredictedLocation(id marker, SEL selector) {
    return SGMapLocationObject(marker, selector, SGMapLocationOriginalPredictedLocation);
}

static CLLocationCoordinate2D SGMapLocationCoordinate(id marker, SEL selector) {
    NSDictionary *rule = SGRule(@"location");
    CLLocationCoordinate2D nativeCoordinate = SGMapLocationClearedCoordinate;
    BOOL readNative = NO, checkedState = NO, hasState = NO;
    for (;;) {
        SGMode mode = SGModeForRule(rule);
        if (mode == SGModeNative) {
            if (readNative) return nativeCoordinate;
            nativeCoordinate = SGMapLocationOriginalCoordinate(marker, selector);
            readNative = YES;
            checkedState = NO;
        } else if (mode == SGModeSpoof) {
            if (checkedState) {
                if (!hasState) return SGMapLocationClearedCoordinate;
                return CLLocationCoordinate2DMake([rule[@"latitude"] doubleValue], [rule[@"longitude"] doubleValue]);
            }
            hasState = SGMapLocationRequestedState(marker, NO) != nil;
            checkedState = YES;
        } else return SGMapLocationClearedCoordinate;
        rule = SGRule(@"location");
    }
}

static IMP SGMapLocationMethod(Class cls, SEL selector, const char *result, NSUInteger count, const char *const *arguments) {
    if (!cls) return NULL;
    const char *owner = class_getImageName(cls);
    if (!owner || strcmp(owner, SGMapLocationFrameworkPath)) return NULL;
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method == class_getInstanceMethod(class_getSuperclass(cls), selector)) return NULL;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (signature.numberOfArguments != count + 2 || strcmp(signature.methodReturnType, result) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NULL;
    for (NSUInteger i = 0; i < count; i++)
        if (strcmp([signature getArgumentTypeAtIndex:i + 2], arguments[i])) return NULL;

    IMP implementation = method_getImplementation(method);
    const void *address = (const void *)implementation;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    return dladdr(address, &image) && image.dli_fname && !strcmp(image.dli_fname, owner) ? implementation : NULL;
}

void SGInstallMapLocationHooks(void) {
    Class map = NSClassFromString(@"MKMapView");
    if (!map) {
        SGMapLocationFramework = dlopen(SGMapLocationFrameworkPath, RTLD_LAZY | RTLD_LOCAL);
        map = NSClassFromString(@"MKMapView");
    }
    Class marker = NSClassFromString(@"MKUserLocation");
    SGMapLocationMarkerClass = marker;
    SGMapLocationShowsMarker = (BOOL (*)(id, SEL))SGMapLocationMethod(map, @selector(showsUserLocation), @encode(BOOL), 0, NULL);
    SGMapLocationTrackingMode = (MKUserTrackingMode (*)(id, SEL))SGMapLocationMethod(map, @selector(userTrackingMode), @encode(MKUserTrackingMode), 0, NULL);
    NSMutableArray<NSString *> *entries = [NSMutableArray new];
    if (marker && SGMapLocationShowsMarker && SGMapLocationMethod(map, @selector(userLocation), @encode(id), 0, NULL) &&
        SGInstallInstanceHook(map, @selector(userLocation), (IMP)SGMapLocationMarker, (IMP *)&SGMapLocationOriginalMarker)) {
        [entries addObject:@"MKMapView userLocation (tracks the map's marker without replacing it)"];
        const char *shows[] = {@encode(BOOL)}, *tracking[] = {@encode(MKUserTrackingMode), @encode(BOOL)};
        SEL setShows = @selector(setShowsUserLocation:), setTracking = @selector(setUserTrackingMode:animated:);
        if (SGMapLocationMethod(map, setShows, @encode(void), 1, shows) &&
            SGInstallInstanceHook(map, setShows, (IMP)SGMapLocationSetShowsMarker, (IMP *)&SGMapLocationOriginalSetShowsMarker))
            [entries addObject:@"Binds the map marker when the app enables user location"];
        if (SGMapLocationTrackingMode && SGMapLocationMethod(map, setTracking, @encode(void), 2, tracking) &&
            SGInstallInstanceHook(map, setTracking, (IMP)SGMapLocationSetTrackingMode, (IMP *)&SGMapLocationOriginalSetTrackingMode))
            [entries addObject:@"Retains the actual follow-with-heading request for fixed readings"];
    }
    struct {
        SEL selector;
        const char *result;
        IMP replacement;
        IMP *original;
        NSString *__unsafe_unretained entry;
    } getters[] = {
        {@selector(location), @encode(id), (IMP)SGMapLocationReadLocation, (IMP *)&SGMapLocationOriginalLocation, @"MKUserLocation location"},
        {@selector(coordinate), @encode(CLLocationCoordinate2D), (IMP)SGMapLocationCoordinate, (IMP *)&SGMapLocationOriginalCoordinate, @"MKUserLocation coordinate"},
        {@selector(heading), @encode(id), (IMP)SGMapLocationReadHeading, (IMP *)&SGMapLocationOriginalHeading, @"MKUserLocation heading"},
        {sel_registerName("fixedLocation"), @encode(id), (IMP)SGMapLocationReadFixedLocation, (IMP *)&SGMapLocationOriginalFixedLocation,
            @"MKUserLocation fixedLocation"},
        {sel_registerName("predictedLocation"), @encode(id), (IMP)SGMapLocationReadPredictedLocation, (IMP *)&SGMapLocationOriginalPredictedLocation,
            @"MKUserLocation predictedLocation"},
    };
    NSUInteger installedReads = 0;
    for (NSUInteger i = 0; i < sizeof(getters) / sizeof(*getters); ++i) {
        if (SGMapLocationMethod(marker, getters[i].selector, getters[i].result, 0, NULL) &&
            SGInstallInstanceHook(marker, getters[i].selector, getters[i].replacement, getters[i].original)) {
            ++installedReads;
            [entries addObject:getters[i].entry];
        }
    }
    if (!SGMapLocationOriginalMarker || !SGMapLocationTrackingMode)
        [entries addObject:@"Map association or heading tracking is unavailable; protected unidentified reads are empty"];
    SGRegisterModule(@"mapLocation", installedReads ? @"partial" : @"unavailable", entries);
}
