#import "SGCapabilities.h"
#import "SGCapabilityProbe.h"
#import "../Shared/SGLocationSampleSupport.h"
#import <CoreLocation/CoreLocation.h>
#import <MapKit/MapKit.h>
#import <objc/runtime.h>
#include <string.h>

static const char SGCoreLocationPath[] = "/System/Library/Frameworks/CoreLocation.framework/CoreLocation";
static const char SGMapKitPath[] = "/System/Library/Frameworks/MapKit.framework/MapKit";

static Class SGLocationFrameworkClass(const char *name, const char *path) {
    Class cls = objc_lookUpClass(name);
    const char *owner = cls ? class_getImageName(cls) : NULL;
    return owner && !strcmp(owner, path) ? cls : Nil;
}

static BOOL SGLocationManagerInitMatches(Class manager) {
    SEL selector = sel_registerName("init");
    Method method = SGDeclaredMethod(manager, selector);
    const char *implementation = SGMethodImagePath(method);
    if (!implementation) return NO;

    Class declaration = manager;
    for (Class parent = class_getSuperclass(declaration);
         parent && SGDeclaredMethod(parent, selector) == method; parent = class_getSuperclass(declaration)) {
        declaration = parent;
    }
    const char *owner = class_getImageName(declaration);
    if (!owner || strcmp(owner, implementation)) return NO;
    // The manager may inherit the system's NSObject initializer.
    if (strcmp(owner, SGCoreLocationPath) && declaration != objc_lookUpClass("NSObject")) return NO;
    return SGMethodHasSignature(method, @encode(id), 0, NULL, NO);
}

static BOOL SGLocationManagerMatches(Class manager) {
    const char *path = SGCoreLocationPath;
    const char *delegate[] = {@encode(id)};
    const char *distance[] = {@encode(CLLocationDistance)};
    return manager && SGLocationManagerInitMatches(manager) &&
        SGSystemMethodCapability(manager, path, "delegate", @encode(id), 0, NULL) == SGCapabilityPresent &&
        SGSystemMethodCapability(manager, path, "setDelegate:", @encode(void), 1, delegate) == SGCapabilityPresent &&
        SGSystemMethodCapability(manager, path, "location", @encode(id), 0, NULL) == SGCapabilityPresent &&
        SGSystemMethodCapability(manager, path, "startUpdatingLocation", @encode(void), 0, NULL) == SGCapabilityPresent &&
        SGSystemMethodCapability(manager, path, "stopUpdatingLocation", @encode(void), 0, NULL) == SGCapabilityPresent &&
        SGSystemMethodCapability(manager, path, "distanceFilter", @encode(CLLocationDistance), 0, NULL) == SGCapabilityPresent &&
        SGSystemMethodCapability(manager, path, "setDistanceFilter:", @encode(void), 1, distance) == SGCapabilityPresent &&
        SGSystemMethodCapability(manager, path, "requestLocation", @encode(void), 0, NULL) == SGCapabilityPresent;
}

static BOOL SGLocationManagerHeadingMatches(Class manager) {
    const char *path = SGCoreLocationPath;
    const char *filter[] = {@encode(CLLocationDegrees)};
    return SGSystemMethodCapability(manager, path, "heading", @encode(id), 0, NULL) == SGCapabilityPresent &&
        SGSystemMethodCapability(manager, path, "startUpdatingHeading", @encode(void), 0, NULL) == SGCapabilityPresent &&
        SGSystemMethodCapability(manager, path, "stopUpdatingHeading", @encode(void), 0, NULL) == SGCapabilityPresent &&
        SGSystemMethodCapability(manager, path, "headingFilter", @encode(CLLocationDegrees), 0, NULL) == SGCapabilityPresent &&
        SGSystemMethodCapability(manager, path, "setHeadingFilter:", @encode(void), 1, filter) == SGCapabilityPresent;
}

static SGCapability SGLocationConstructorCapability(Class location) {
    if (!location) return SGCapabilityAbsent;
    const char *owner = class_getImageName(location);
    if (!owner || strcmp(owner, SGCoreLocationPath)) return SGCapabilityUnconfirmed;
    const char *arguments[] = {@encode(CLLocationCoordinate2D), @encode(CLLocationDistance), @encode(CLLocationAccuracy),
        @encode(CLLocationAccuracy), @encode(CLLocationDirection), @encode(CLLocationSpeed), @encode(id)};
    return SGSystemMethodCapability(location, SGCoreLocationPath,
        "initWithCoordinate:altitude:horizontalAccuracy:verticalAccuracy:course:speed:timestamp:",
        @encode(id), 7, arguments);
}

static BOOL SGLocationVisitMatches(Class manager) {
    const char *path = SGCoreLocationPath;
    Class visit = SGLocationFrameworkClass("CLVisit", path);
    return visit && SGLocationInspectVisitInitializer(visit, SGDeclaredMethod, NULL) &&
        SGSystemMethodCapability(manager, path, "startMonitoringVisits", @encode(void), 0, NULL) == SGCapabilityPresent &&
        SGSystemMethodCapability(manager, path, "stopMonitoringVisits", @encode(void), 0, NULL) == SGCapabilityPresent;
}

static BOOL SGLocationCircleMatches(Class manager) {
    const char *path = SGCoreLocationPath;
    Class circle = SGLocationFrameworkClass("CLCircularRegion", path);
    const char *region[] = {@encode(id)};
    const char *point[] = {@encode(CLLocationCoordinate2D)};
    return circle &&
        SGSystemMethodCapability(manager, path, "requestStateForRegion:", @encode(void), 1, region) == SGCapabilityPresent &&
        SGSystemMethodCapability(circle, path, "containsCoordinate:", @encode(BOOL), 1, point) == SGCapabilityPresent;
}

static BOOL SGLocationOwnedGetterMatches(Class cls, const char *path, const char *name, const char *result) {
    SEL selector = sel_registerName(name);
    if (!SGDeclaredMethod(cls, selector)) return NO;
    Method method = class_getInstanceMethod(cls, selector);
    Class parent = class_getSuperclass(cls);
    if (!method || (SGDeclaredMethod(parent, selector) && method == class_getInstanceMethod(parent, selector))) return NO;
    const char *owner = SGMethodImagePath(method);
    return owner && !strcmp(owner, path) && SGMethodHasSignature(method, result, 0, NULL, NO);
}

SGLocationCapabilities SGReadLocationCapabilities(void) {
    static void *locationImage;
    SGCapability framework = SGSystemFramework(&locationImage, SGCoreLocationPath);
    // The sensor library links CoreLocation for all location paths, including MapKit.
    if (framework == SGCapabilityAbsent) return (SGLocationCapabilities){0};
    SGLocationCapabilities capabilities =
        {SGCapabilityUnconfirmed, SGCapabilityUnconfirmed, SGCapabilityUnconfirmed, SGCapabilityUnconfirmed};
    SGCapability constructor = SGCapabilityUnconfirmed;
    BOOL headingClass = NO;
    if (framework == SGCapabilityPresent) {
        Class manager = SGLocationFrameworkClass("CLLocationManager", SGCoreLocationPath);
        Class location = objc_lookUpClass("CLLocation");
        constructor = SGLocationConstructorCapability(location);
        headingClass = SGLocationFrameworkClass("CLHeading", SGCoreLocationPath) != Nil;
        BOOL managerMatches = SGLocationManagerMatches(manager);
        Class update = SGLocationFrameworkClass("CLUpdate", SGCoreLocationPath);
        if ((managerMatches && constructor == SGCapabilityPresent) ||
            (SGLocationOwnedGetterMatches(update, SGCoreLocationPath, "location", @encode(id)) &&
             SGLocationUpdateFactoryMatches(location, SGDeclaredMethod)))
            capabilities.coordinates = capabilities.altitude = capabilities.accuracy = SGCapabilityPresent;
        else if (constructor == SGCapabilityAbsent || constructor == SGCapabilityIncompatible)
            capabilities.altitude = constructor;

        if (managerMatches) {
            if (capabilities.accuracy != SGCapabilityPresent && SGLocationVisitMatches(manager))
                capabilities.coordinates = capabilities.accuracy = SGCapabilityPresent;
            if (capabilities.coordinates != SGCapabilityPresent && SGLocationCircleMatches(manager))
                capabilities.coordinates = SGCapabilityPresent;
            if (headingClass && SGLocationManagerHeadingMatches(manager))
                capabilities.heading = SGCapabilityPresent;
        }
    }

    if (capabilities.altitude == SGCapabilityPresent && capabilities.heading == SGCapabilityPresent)
        return capabilities;

    // Check the independently installed map hooks only for unconfirmed fields.
    // Visits, geofence queries and older WebContent paths can have different evidence.
    static void *mapImage;
    if (SGSystemFramework(&mapImage, SGMapKitPath) != SGCapabilityPresent) return capabilities;
    Class map = SGLocationFrameworkClass("MKMapView", SGMapKitPath);
    Class marker = SGLocationFrameworkClass("MKUserLocation", SGMapKitPath);
    if (!map || !marker || !SGLocationOwnedGetterMatches(map, SGMapKitPath, "showsUserLocation", @encode(BOOL)) ||
        !SGLocationOwnedGetterMatches(map, SGMapKitPath, "userLocation", @encode(id))) return capabilities;

    if (capabilities.altitude != SGCapabilityPresent && constructor == SGCapabilityPresent &&
        (SGLocationOwnedGetterMatches(marker, SGMapKitPath, "location", @encode(id)) ||
         SGLocationOwnedGetterMatches(marker, SGMapKitPath, "fixedLocation", @encode(id)) ||
         SGLocationOwnedGetterMatches(marker, SGMapKitPath, "predictedLocation", @encode(id)))) {
        capabilities.coordinates = capabilities.altitude = capabilities.accuracy = SGCapabilityPresent;
    }
    if (capabilities.coordinates != SGCapabilityPresent &&
        SGLocationOwnedGetterMatches(marker, SGMapKitPath, "coordinate", @encode(CLLocationCoordinate2D))) capabilities.coordinates = SGCapabilityPresent;
    if (capabilities.heading != SGCapabilityPresent && headingClass &&
        SGLocationOwnedGetterMatches(map, SGMapKitPath, "userTrackingMode", @encode(MKUserTrackingMode)) &&
        SGLocationOwnedGetterMatches(marker, SGMapKitPath, "heading", @encode(id))) capabilities.heading = SGCapabilityPresent;
    return capabilities;
}
