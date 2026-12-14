#import "SGProbe.h"
#import "SGDepthPixels.h"
#import "SGScreenCaptureCheck.h"
#import <UIKit/UIKit.h>
#import <CoreMotion/CoreMotion.h>
#import <CoreLocation/CoreLocation.h>
#import <MapKit/MapKit.h>
#import <Metal/MTLDevice.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreBluetooth/CoreBluetooth.h>
#import <SystemConfiguration/CaptiveNetwork.h>
#import <Network/Network.h>
#import <GameController/GameController.h>
#import <CoreNFC/CoreNFC.h>
#import <ARKit/ARKit.h>
#import <HomeKit/HomeKit.h>
#import <HealthKit/HealthKit.h>
#import <ReplayKit/RPScreenRecorder.h>
#import <VisionKit/VNDocumentCameraScan.h>
#import <VisionKit/VNDocumentCameraViewController.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <stdatomic.h>
#import <math.h>
#import <errno.h>
#import <stddef.h>
#import <stdlib.h>
#import <string.h>
#import <sys/socket.h>

@class CMAbsoluteAltitudeData;

// The CoreMotion SDK declares these sensorLocation values with an NSInteger ABI.
typedef NS_ENUM(NSInteger, SGDeviceMotionSensorLocation) {
    SGDeviceMotionSensorLocationDefault = 0,
    SGDeviceMotionSensorLocationHeadphoneLeft = 1,
    SGDeviceMotionSensorLocationHeadphoneRight = 2
};

typedef struct {
    double pressure;
    double temperature;
} SGAmbientPressureValues;

typedef struct {
    NSUInteger callbacks;
    NSUInteger maps;
    NSUInteger drops;
    size_t width;
    size_t height;
    CMTime timestamp;
} SGDepthCheckReadings;

static dispatch_queue_t SGPreviewCaptureQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    // The live preview and depth checks release the camera asynchronously on this queue.
    dispatch_once(&once, ^{ queue = dispatch_queue_create("dev.torrekie.reverie.check.preview", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

static NSString *SGL(NSString *value) { return NSLocalizedString(value, nil); }
static const NSInteger SGLegacyStepUpdateThreshold = 10;
static const NSUInteger SGRecordedMotionDisplayLimit = 100;

typedef NS_ENUM(NSUInteger, SGARAnchorEvent) {
    SGARAnchorsAdded,
    SGARAnchorsUpdated,
    SGARAnchorsRemoved,
    SGARAnchorNodeRequested,
    SGARAnchorNodeWillUpdate,
    SGARAnchorEventCount,
};

typedef struct {
    NSUInteger planes, markers;
} SGARAnchorCounts;

typedef struct {
    SGARAnchorCounts events[SGARAnchorEventCount];
} SGARAnchorEventCounts;

static NSString * const SGARAnchorEventTitles[] = {
    @"Anchors added", @"Anchors updated", @"Anchors removed", @"Anchor node requests", @"Before anchor node updates",
};

static NSString *SGDateText(NSDate *date) {
    return date ? [NSDateFormatter localizedStringFromDate:date dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterMediumStyle] : SGL(@"No value");
}

static NSArray<NSString *> *SGNetworkPathReadingLabels(void) {
    return @[@"Connection status", @"Uses Wi-Fi", @"Uses mobile data", @"Reported interface types",
             @"Interface in description", @"Interface in debug description", @"Interface in list description",
             @"Interface in list without locale", @"Interface in indented list without locale",
             @"Interface in formatted description"];
}

static NSString *SGNetworkInterfaceMarkerText(NSString *description) {
    if (!description) return SGL(@"No value");
    BOOL hasMarker = [description containsString:@", interface: "] || [description containsString:@", fallback: "];
    return SGL(hasMarker ? @"Yes" : @"No");
}

static NSDictionary<NSString *, NSString *> *SGNetworkPathReadings(nw_path_t path, nw_path_status_t pathStatus) {
    NSString *status = @"Unknown";
    switch (pathStatus) {
        case nw_path_status_satisfied: status = @"Connected"; break;
        case nw_path_status_unsatisfied: status = @"Not connected"; break;
        case nw_path_status_satisfiable: status = @"Connection required"; break;
        default: break;
    }
    NSMutableOrderedSet<NSString *> *types = [NSMutableOrderedSet orderedSet];
    nw_path_enumerate_interfaces(path, ^bool(nw_interface_t interface) {
        NSString *label;
        switch (nw_interface_get_type(interface)) {
            case nw_interface_type_wifi: label = @"Wi-Fi"; break;
            case nw_interface_type_cellular: label = @"Mobile data"; break;
            case nw_interface_type_wired: label = @"Ethernet"; break;
            case nw_interface_type_loopback: label = @"Loopback"; break;
            default: label = @"Other interface"; break;
        }
        [types addObject:SGL(label)];
        return true;
    });
    NSString *descriptionInterface, *debugInterface, *listInterface, *unlocalizedListInterface,
        *indentedListInterface, *formattedInterface;
    @autoreleasepool {
        id pathObject = path;
        // Keep only the presence of interface fields from the native descriptions.
        descriptionInterface = SGNetworkInterfaceMarkerText([pathObject description]);
        debugInterface = SGNetworkInterfaceMarkerText([pathObject debugDescription]);
        listInterface = SGNetworkInterfaceMarkerText([@[pathObject] description]);
        unlocalizedListInterface = SGNetworkInterfaceMarkerText([@[pathObject] descriptionWithLocale:nil]);
        indentedListInterface = SGNetworkInterfaceMarkerText([@[pathObject] descriptionWithLocale:nil indent:0]);
        formattedInterface = SGNetworkInterfaceMarkerText([NSString stringWithFormat:@"%@", pathObject]);
    }
    return @{
        @"Connection status": SGL(status),
        @"Uses Wi-Fi": SGL(nw_path_uses_interface_type(path, nw_interface_type_wifi) ? @"Yes" : @"No"),
        @"Uses mobile data": SGL(nw_path_uses_interface_type(path, nw_interface_type_cellular) ? @"Yes" : @"No"),
        @"Reported interface types": types.count ? [types.array componentsJoinedByString:@", "] : SGL(@"None"),
        @"Interface in description": descriptionInterface,
        @"Interface in debug description": debugInterface,
        @"Interface in list description": listInterface,
        @"Interface in list without locale": unlocalizedListInterface,
        @"Interface in indented list without locale": indentedListInterface,
        @"Interface in formatted description": formattedInterface,
    };
}

static BOOL SGLocalTunnelInterfaceName(const char *name) {
    if (!name || strncmp(name, "utun", 4)) return NO;
    const char *unit = name + 4;
    return *unit && unit[strspn(unit, "0123456789")] == '\0';
}

static NSString *SGLocalTunnelInterfaceCount(void) {
    struct ifaddrs *addresses = NULL;
    if (getifaddrs(&addresses) != 0) return SGL(@"No value");
    NSUInteger count = 0;
    for (const struct ifaddrs *entry = addresses; entry; entry = entry->ifa_next) {
        if (entry->ifa_addr && entry->ifa_addr->sa_family == AF_LINK && SGLocalTunnelInterfaceName(entry->ifa_name)) count++;
    }
    freeifaddrs(addresses);
    return [NSNumberFormatter localizedStringFromNumber:@(count) numberStyle:NSNumberFormatterDecimalStyle];
}

static NSString *SGLocalTunnelIndexCount(void) {
    struct if_nameindex *indices = if_nameindex();
    if (!indices) return SGL(@"No value");
    NSUInteger count = 0;
    for (const struct if_nameindex *entry = indices; entry->if_name; entry++)
        if (SGLocalTunnelInterfaceName(entry->if_name)) count++;
    if_freenameindex(indices);
    return [NSNumberFormatter localizedStringFromNumber:@(count) numberStyle:NSNumberFormatterDecimalStyle];
}

static void SGNetworkAppendNameSnapshot(NSMutableData *snapshot, const char *name) {
    size_t length = name ? strlen(name) + 1 : 0;
    [snapshot appendBytes:&length length:sizeof(length)];
    if (length) [snapshot appendBytes:name length:length];
}

static NSData *SGNetworkAddressSnapshot(const struct ifaddrs *addresses, NSUInteger *count) {
    NSMutableData *snapshot = [NSMutableData data];
    *count = 0;
    for (const struct ifaddrs *entry = addresses; entry; entry = entry->ifa_next) {
        ++(*count);
        SGNetworkAppendNameSnapshot(snapshot, entry->ifa_name);
        [snapshot appendBytes:&entry->ifa_flags length:sizeof(entry->ifa_flags)];
        const struct sockaddr *fields[] = {entry->ifa_addr, entry->ifa_netmask, entry->ifa_dstaddr};
        for (NSUInteger i = 0; i < sizeof(fields) / sizeof(*fields); i++) {
            const struct sockaddr *address = fields[i];
            uint8_t present = address != NULL;
            [snapshot appendBytes:&present length:sizeof(present)];
            if (address) {
                [snapshot appendBytes:&address->sa_len length:sizeof(address->sa_len)];
                [snapshot appendBytes:&address->sa_family length:sizeof(address->sa_family)];
                [snapshot appendBytes:address length:address->sa_len];
            }
        }
        // ifa_data has no general length contract. Compare only its presence.
        uint8_t dataPresent = entry->ifa_data != NULL;
        [snapshot appendBytes:&dataPresent length:sizeof(dataPresent)];
    }
    return [snapshot copy];
}

static NSData *SGNetworkIndexSnapshot(const struct if_nameindex *indices, NSUInteger *count) {
    NSMutableData *snapshot = [NSMutableData data];
    *count = 0;
    const struct if_nameindex *entry = indices;
    for (; entry->if_name; entry++) {
        ++(*count);
        [snapshot appendBytes:&entry->if_index length:sizeof(entry->if_index)];
        SGNetworkAppendNameSnapshot(snapshot, entry->if_name);
    }
    [snapshot appendBytes:&entry->if_index length:sizeof(entry->if_index)];
    return [snapshot copy];
}

@interface SGNetworkInterfaceSample : NSObject
- (BOOL)hasRetainedLists;
- (NSDictionary<NSString *, NSString *> *)readingsRereading:(BOOL)reread;
@end

@implementation SGNetworkInterfaceSample {
    struct ifaddrs *_addresses;
    struct if_nameindex *_indices;
    int _addressResult, _addressError, _indexError;
    NSUInteger _addressCount, _indexCount;
    NSData *_addressSnapshot, *_indexSnapshot;
}
- (instancetype)init {
    if ((self = [super init])) {
        _addressResult = getifaddrs(&_addresses);
        _addressError = _addressResult ? errno : 0;
        if (_addressResult) _addresses = NULL;
        _indices = if_nameindex();
        _indexError = _indices ? 0 : errno;
        // These copies stay private and in memory. Only counts and equality
        // enter the readings; names and addresses are never formatted or saved.
        if (!_addressResult) _addressSnapshot = SGNetworkAddressSnapshot(_addresses, &_addressCount);
        if (_indices) _indexSnapshot = SGNetworkIndexSnapshot(_indices, &_indexCount);
    }
    return self;
}
- (void)releaseLists {
    if (_indices) { if_freenameindex(_indices); _indices = NULL; }
    if (_addresses) { freeifaddrs(_addresses); _addresses = NULL; }
}
- (BOOL)hasRetainedLists { return _addresses || _indices; }
- (void)dealloc { [self releaseLists]; }
- (NSDictionary<NSString *, NSString *> *)readingsRereading:(BOOL)reread {
    NSString *addresses, *indices;
    if (_addressResult) {
        addresses = [NSString stringWithFormat:SGL(@"getifaddrs returned %d (errno %d)."), _addressResult, _addressError];
    } else if (!_addresses) {
        addresses = SGL(@"No address records were returned.");
    } else if (reread) {
        NSUInteger count;
        NSData *snapshot = SGNetworkAddressSnapshot(_addresses, &count);
        addresses = [NSString stringWithFormat:SGL(@"%lu records; fields match capture: %@"), (unsigned long)count,
            SGL(count == _addressCount && [_addressSnapshot isEqualToData:snapshot] ? @"Yes" : @"No")];
    } else {
        addresses = [NSString stringWithFormat:SGL(@"%lu records retained."), (unsigned long)_addressCount];
    }
    if (!_indices) {
        indices = [NSString stringWithFormat:SGL(@"if_nameindex returned NULL (errno %d)."), _indexError];
    } else if (reread) {
        NSUInteger count;
        NSData *snapshot = SGNetworkIndexSnapshot(_indices, &count);
        BOOL matches = count == _indexCount && [_indexSnapshot isEqualToData:snapshot];
        indices = [NSString stringWithFormat:SGL(count ? @"%lu records; fields match capture: %@" :
            @"%lu records; empty-array terminator matches capture: %@"), (unsigned long)count, SGL(matches ? @"Yes" : @"No")];
    } else {
        indices = [NSString stringWithFormat:SGL(@"%lu records retained."), (unsigned long)_indexCount];
    }
    BOOL retained = [self hasRetainedLists];
    if (reread) [self releaseLists];
    return @{@"Retained interface addresses": addresses, @"Retained interface indices": indices,
        @"Retained interface list release": SGL(!retained ? @"No interface lists were retained." :
            (reread ? @"Retained lists released in reverse order." : @"Retained until the next saved reading."))};
}
@end

static NSString *SGMeasure(NSNumber *value, NSString *unit) {
    return value ? [NSString stringWithFormat:@"%@ %@", value, unit] : SGL(@"No value");
}

static NSString *SGPedometerReadingText(CMPedometerData *data) {
    return [NSString stringWithFormat:@"%@: %@\n%@: %@\n%@: %@\n%@: %@\n%@: %@\n%@: %@\n%@: %@\n%@: %@\n%@: %@",
        SGL(@"Period began"), SGDateText(data.startDate), SGL(@"Period ended"), SGDateText(data.endDate),
        SGL(@"Steps"), data.numberOfSteps ?: SGL(@"No value"), SGL(@"Distance"), SGMeasure(data.distance, @"m"),
        SGL(@"Floors up"), data.floorsAscended ?: SGL(@"No value"), SGL(@"Floors down"), data.floorsDescended ?: SGL(@"No value"),
        SGL(@"Current pace"), SGMeasure(data.currentPace, @"s/m"), SGL(@"Current cadence"), SGMeasure(data.currentCadence, SGL(@"steps/s")),
        SGL(@"Average moving pace"), SGMeasure(data.averageActivePace, @"s/m")];
}

static Class SGHotspotNetworkClass(void) {
    Class cls = NSClassFromString(@"NEHotspotNetwork");
    if (cls) return cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // The framework may live in the shared cache; resolve its install name directly.
        (void)dlopen("/System/Library/Frameworks/NetworkExtension.framework/NetworkExtension", RTLD_LAZY | RTLD_LOCAL);
    });
    return NSClassFromString(@"NEHotspotNetwork");
}

static BOOL SGHotspotFetchMatches(Method method) {
    if (!method || method_getNumberOfArguments(method) != 3) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    return !strcmp(signature.methodReturnType, @encode(void)) && !strcmp([signature getArgumentTypeAtIndex:2], "@?");
}

static IMP SGHotspotGetter(id network, SEL selector, const char *result) {
    Method method = class_getInstanceMethod(object_getClass(network), selector);
    if (!method || method_getNumberOfArguments(method) != 2) return NULL;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    const char *actual = signature.methodReturnType;
    if (result[0] == '@' ? actual[0] != '@' : strcmp(actual, result)) return NULL;
    return method_getImplementation(method);
}

static IMP SGProbeMethod(Class cls, SEL selector, const char *result, unsigned int arguments) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method_getNumberOfArguments(method) != arguments) return NULL;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    const char *actual = signature.methodReturnType;
    if (result[0] == '@' ? actual[0] != '@' : strcmp(actual, result)) return NULL;
    if (arguments == 4) {
        const char *queue = [signature getArgumentTypeAtIndex:2];
        if (queue[0] != '@' || queue[1] == '?' || strcmp([signature getArgumentTypeAtIndex:3], "@?")) return NULL;
    }
    return method_getImplementation(method);
}

static IMP SGTypedProbeMethod(Class cls, SEL selector, const char *result, NSUInteger count, const char **arguments) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method_getNumberOfArguments(method) != count + 2) return NULL;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    const char *receiver = [signature getArgumentTypeAtIndex:0];
    if ((strcmp(receiver, @encode(id)) && strcmp(receiver, @encode(Class))) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NULL;
    const char *actual = signature.methodReturnType;
    if (result[0] == '@' && result[1] != '?' ? (actual[0] != '@' || actual[1] == '?') : strcmp(actual, result)) return NULL;
    for (NSUInteger i = 0; i < count; i++) {
        actual = [signature getArgumentTypeAtIndex:i + 2];
        if (arguments[i][0] == '@' && arguments[i][1] != '?' && actual[0] == '@' && actual[1] != '?') continue;
        if (strcmp(actual, arguments[i])) return NULL;
    }
    return method_getImplementation(method);
}

static Class SGDocumentCameraClass(NSString *name) {
    static const char *visionKitPath = "/System/Library/Frameworks/VisionKit.framework/VisionKit";
    static const char *documentCameraPath = "/System/Library/PrivateFrameworks/DocumentCamera.framework/DocumentCamera";
    static void *framework;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        framework = dlopen(visionKitPath, RTLD_LAZY | RTLD_LOCAL);
    });
    if (!framework) return Nil;
    Class cls = NSClassFromString(name);
    const char *image = cls ? class_getImageName(cls) : NULL;
    return image && (!strcmp(image, visionKitPath) || !strcmp(image, documentCameraPath)) ? cls : Nil;
}

static NSNumber *SGDocumentScanPageCount(VNDocumentCameraScan *scan) {
    SEL selector = @selector(pageCount);
    IMP getter = SGTypedProbeMethod(object_getClass(scan), selector, @encode(NSUInteger), 0, NULL);
    return getter ? @(((NSUInteger (*)(id, SEL))getter)(scan, selector)) : nil;
}

static UIImage *SGDocumentScanFirstPage(VNDocumentCameraScan *scan) {
    const char *indexArgument[] = {@encode(NSUInteger)};
    SEL selector = @selector(imageOfPageAtIndex:);
    IMP getter = SGTypedProbeMethod(object_getClass(scan), selector, @encode(id), 1, indexArgument);
    return getter ? ((id (*)(id, SEL, NSUInteger))getter)(scan, selector, 0) : nil;
}

static NSString *SGPedometerBackingReading(CMPedometerData *sample, NSString *key, NSString *unit) {
    @try {
        id value = [sample valueForKey:key];
        if (!value) return SGL(@"No value");
        if ([value isKindOfClass:NSNumber.class]) return unit ? SGMeasure(value, unit) : [value stringValue];
    } @catch (NSException *exception) {
        if (![exception.name isEqualToString:NSUndefinedKeyException]) @throw;
    }
    return SGL(@"This reading method is not available.");
}

static NSString *SGPedometerBackingDetails(CMPedometerData *sample) {
    Class cls = object_getClass(sample);
    NSUInteger supported = 0, populated = 0;
    for (NSString *name in @[@"firstStepTime", @"activeTime", @"sourceId", @"numberOfPushes", @"workoutType",
        @"elevationAscended", @"elevationDescended", @"distanceSource"]) {
        SEL selector = NSSelectorFromString(name);
        IMP getter = SGTypedProbeMethod(cls, selector, @encode(id), 0, NULL);
        if (!getter) continue;
        supported++;
        if (((id (*)(id, SEL))getter)(sample, selector)) populated++;
    }
    NSString *optional = supported ? [NSString stringWithFormat:SGL(@"%lu of %lu"), (unsigned long)populated, (unsigned long)supported] :
        SGL(@"This reading method is not available.");
    return [NSString stringWithFormat:@"%@: %@\n%@: %@\n%@: %@\n%@: %@\n%@: %@",
        SGL(@"Steps"), SGPedometerBackingReading(sample, @"fNumberOfSteps", nil),
        SGL(@"Distance"), SGPedometerBackingReading(sample, @"fDistance", @"m"),
        SGL(@"Floors up"), SGPedometerBackingReading(sample, @"fFloorsAscended", nil),
        SGL(@"Floors down"), SGPedometerBackingReading(sample, @"fFloorsDescended", nil),
        SGL(@"Extra measures with values"), optional];
}

static NSString *SGLocationFloorText(id floor) {
    if (!floor) return SGL(@"No value");
    SEL selector = @selector(level);
    IMP getter = SGTypedProbeMethod(object_getClass(floor), selector, @encode(NSInteger), 0, NULL);
    return getter ? [@(((NSInteger (*)(id, SEL))getter)(floor, selector)) stringValue] : SGL(@"This reading method is not available.");
}

static NSString *SGSavedFloorText(CLFloor *floor, CLLocation *location, CLFloor *previousCopy, CLFloor **currentCopy) {
    NSString *unavailable = SGL(@"This reading method is not available.");
    if (!floor) {
        return SGTypedProbeMethod(object_getClass(location), @selector(floor), @encode(id), 0, NULL)
            ? SGL(@"The saved location contained no floor.") : unavailable;
    }
    NSString *level = SGLocationFloorText(floor);
    NSString *copyLevel = unavailable, *decodedLevel = unavailable;
    @try {
        if ([floor respondsToSelector:@selector(copyWithZone:)]) {
            CLFloor *copy = [floor copy];
            *currentCopy = copy;
            copyLevel = copy ? SGLocationFloorText(copy) : SGL(@"The floor could not be copied.");
        }
    } @catch (NSException *exception) {
        copyLevel = [NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name];
    }
    @try {
        if ([floor.class supportsSecureCoding]) {
            NSError *error = nil;
            NSData *archive = [NSKeyedArchiver archivedDataWithRootObject:floor requiringSecureCoding:YES error:&error];
            CLFloor *decoded = archive ? [NSKeyedUnarchiver unarchivedObjectOfClass:CLFloor.class fromData:archive error:&error] : nil;
            decodedLevel = error ? [NSString stringWithFormat:@"%@: %@ (%@ %ld)", SGL(@"Error"), error.localizedDescription, error.domain, (long)error.code]
                : decoded ? SGLocationFloorText(decoded) : SGL(@"The floor could not be restored from the archive.");
        }
    } @catch (NSException *exception) {
        decodedLevel = [NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name];
    }
    return [NSString stringWithFormat:@"%@\n%@: %@\n%@: %@\n%@: %@", level,
        SGL(@"Floor in copy from last reread"), SGLocationFloorText(previousCopy),
        SGL(@"Floor in copy"), copyLevel, SGL(@"Floor from archive"), decodedLevel];
}

static NSString *SGLocationSourceText(id source) {
    if (!source) return SGL(@"No value");
    Class cls = object_getClass(source);
    SEL simulatedSelector = sel_registerName("isSimulatedBySoftware");
    SEL accessorySelector = sel_registerName("isProducedByAccessory");
    IMP simulated = SGTypedProbeMethod(cls, simulatedSelector, @encode(BOOL), 0, NULL);
    IMP accessory = SGTypedProbeMethod(cls, accessorySelector, @encode(BOOL), 0, NULL);
    NSString *unavailable = SGL(@"This reading method is not available.");
    return [NSString stringWithFormat:SGL(@"%@: %@\n%@: %@"),
        SGL(@"Simulated by software"), simulated ? SGL(((BOOL (*)(id, SEL))simulated)(source, simulatedSelector) ? @"Yes" : @"No") : unavailable,
        SGL(@"From an accessory"), accessory ? SGL(((BOOL (*)(id, SEL))accessory)(source, accessorySelector) ? @"Yes" : @"No") : unavailable];
}

static NSString *SGLocationChildReadings(CLLocation *location, id *savedFloor, id *savedSource) {
    Class cls = object_getClass(location);
    SEL floorSelector = @selector(floor);
    SEL sourceSelector = sel_registerName("sourceInformation");
    IMP floorGetter = SGTypedProbeMethod(cls, floorSelector, @encode(id), 0, NULL);
    IMP sourceGetter = SGTypedProbeMethod(cls, sourceSelector, @encode(id), 0, NULL);
    id floor = floorGetter ? ((id (*)(id, SEL))floorGetter)(location, floorSelector) : nil;
    id source = sourceGetter ? ((id (*)(id, SEL))sourceGetter)(location, sourceSelector) : nil;
    if (savedFloor) *savedFloor = floor;
    if (savedSource) *savedSource = source;
    NSString *unavailable = SGL(@"This reading method is not available.");
    return [NSString stringWithFormat:@"%@: %@\n%@: %@", SGL(@"Floor"), floorGetter ? SGLocationFloorText(floor) : unavailable,
        SGL(@"Reading source"), sourceGetter ? SGLocationSourceText(source) : unavailable];
}

static NSString *SGLocationReadingText(CLLocation *location, BOOL *validReading, id *savedFloor, id *savedSource, NSDictionary **presentation) {
    Class cls = object_getClass(location);
    IMP coordinateGetter = SGTypedProbeMethod(cls, @selector(coordinate), @encode(CLLocationCoordinate2D), 0, NULL);
    IMP accuracyGetter = SGTypedProbeMethod(cls, @selector(horizontalAccuracy), @encode(CLLocationAccuracy), 0, NULL);
    BOOL valid = NO;
    NSString *reading = SGL(@"This reading method is not available.");
    if (presentation) *presentation = nil;
    if (coordinateGetter && accuracyGetter) {
        CLLocationCoordinate2D coordinate = ((CLLocationCoordinate2D (*)(id, SEL))coordinateGetter)(location, @selector(coordinate));
        CLLocationAccuracy accuracy = ((CLLocationAccuracy (*)(id, SEL))accuracyGetter)(location, @selector(horizontalAccuracy));
        valid = isfinite(coordinate.latitude) && isfinite(coordinate.longitude) &&
            CLLocationCoordinate2DIsValid(coordinate) && isfinite(accuracy) && accuracy >= 0;
        reading = valid ? [NSString stringWithFormat:@"%.7f, %.7f\n%@: %.2f m\n%@: %.2f m\n%@: %@",
            coordinate.latitude, coordinate.longitude, SGL(@"Height"), location.altitude,
            SGL(@"Accuracy"), accuracy, SGL(@"Reading time"), location.timestamp] : SGL(@"No value");
        if (presentation && valid) *presentation = @{@"latitude": @(coordinate.latitude), @"longitude": @(coordinate.longitude), @"accuracy": @(accuracy)};
    }
    if (validReading) *validReading = valid;
    return [NSString stringWithFormat:@"%@\n%@", reading, SGLocationChildReadings(location, savedFloor, savedSource)];
}

static NSString *SGLocationUpdateReadingText(id update, BOOL *validReading, NSString **notice, NSString **availability) {
    Class cls = object_getClass(update);
    SEL stationarySelector = sel_registerName("stationary");
    IMP stationary = SGTypedProbeMethod(cls, stationarySelector, @encode(BOOL), 0, NULL);
    if (!stationary) {
        stationarySelector = sel_registerName("isStationary");
        stationary = SGTypedProbeMethod(cls, stationarySelector, @encode(BOOL), 0, NULL);
    }
    BOOL still = stationary && ((BOOL (*)(id, SEL))stationary)(update, stationarySelector);
    *notice = SGL(stationary ?
        (still ? @"The system reports that updates may pause while the device is still." : @"No pause for stillness was reported.") :
        @"This reading method is not available.");

    SEL unavailableSelector = sel_registerName("locationUnavailable");
    IMP unavailable = SGTypedProbeMethod(cls, unavailableSelector, @encode(BOOL), 0, NULL);
    *availability = SGL(unavailable ?
        (((BOOL (*)(id, SEL))unavailable)(update, unavailableSelector) ? @"Yes" : @"No") :
        @"This reading method is not available.");

    IMP location = SGTypedProbeMethod(cls, @selector(location), @encode(id), 0, NULL);
    if (validReading) *validReading = NO;
    if (!location) return SGL(@"This reading method is not available.");
    CLLocation *position = ((id (*)(id, SEL))location)(update, @selector(location));
    return position ? SGLocationReadingText(position, validReading, NULL, NULL, NULL) : SGL(@"The update contained no location.");
}

static NSString *SGMapAlternatePositionText(MKUserLocation *userLocation, SEL selector) {
    IMP getter = SGTypedProbeMethod(object_getClass(userLocation), selector, @encode(id), 0, NULL);
    if (!getter) return SGL(@"This reading method is not available.");
    CLLocation *location = ((id (*)(id, SEL))getter)(userLocation, selector);
    if (!location) return SGL(@"No value");
    if (![location isKindOfClass:CLLocation.class]) return SGL(@"No usable position");
    CLLocationCoordinate2D coordinate = location.coordinate;
    CLLocationAccuracy accuracy = location.horizontalAccuracy;
    if (!isfinite(coordinate.latitude) || !isfinite(coordinate.longitude) ||
        !CLLocationCoordinate2DIsValid(coordinate) || !isfinite(accuracy) || accuracy < 0) return SGL(@"No usable position");
    return [NSString stringWithFormat:@"%.7f, %.7f (%@: %.2f m)", coordinate.latitude, coordinate.longitude,
        SGL(@"Accuracy"), accuracy];
}

static NSString *SGMapUserLocationText(MKUserLocation *userLocation) {
    NSString *noValue = SGL(@"No value");
    if (!userLocation) return noValue;
    Class cls = object_getClass(userLocation);
    NSString *unavailable = SGL(@"This reading method is not available.");
    NSString *locationText = unavailable;
    if (SGTypedProbeMethod(cls, @selector(location), @encode(id), 0, NULL)) {
        CLLocation *location = userLocation.location;
        locationText = location ? SGLocationReadingText(location, NULL, NULL, NULL, NULL) : noValue;
    }
    NSString *coordinateText = unavailable;
    if (SGTypedProbeMethod(cls, @selector(coordinate), @encode(CLLocationCoordinate2D), 0, NULL)) {
        CLLocationCoordinate2D coordinate = userLocation.coordinate;
        coordinateText = CLLocationCoordinate2DIsValid(coordinate) ?
            [NSString stringWithFormat:@"%.7f, %.7f", coordinate.latitude, coordinate.longitude] : noValue;
    }
    NSString *headingText = unavailable;
    if (SGTypedProbeMethod(cls, @selector(heading), @encode(id), 0, NULL)) {
        CLHeading *heading = userLocation.heading;
        headingText = heading ? [NSString stringWithFormat:@"%.3f° / %.3f°", heading.magneticHeading, heading.trueHeading] : noValue;
    }
    return [NSString stringWithFormat:@"%@: %@\n%@: %@\n%@: %@\n%@: %@\n%@: %@", SGL(@"Location"), locationText,
        SGL(@"Map annotation coordinates"), coordinateText, SGL(@"Compass"), headingText,
        SGL(@"Alternate map position"), SGMapAlternatePositionText(userLocation, sel_registerName("fixedLocation")),
        SGL(@"Predicted map position"), SGMapAlternatePositionText(userLocation, sel_registerName("predictedLocation"))];
}

typedef struct {
    NSDate *__strong arrival;
    NSDate *__strong departure;
} SGVisitDates;

static NSString *SGVisitReadingText(CLVisit *visit, SGVisitDates *dates);
static NSString *SGActivityText(CMMotionActivity *activity);

static NSString *SGAmbientPressureText(id sample, NSTimeInterval *sampleTime) {
    Class dataClass = NSClassFromString(@"CMAmbientPressureData");
    if (!dataClass || ![sample isKindOfClass:dataClass]) return nil;
    Class cls = object_getClass(sample);
    IMP timeGetter = SGTypedProbeMethod(cls, @selector(timestamp), @encode(NSTimeInterval), 0, NULL);
    if (!timeGetter) return nil;
    NSTimeInterval timestamp = ((NSTimeInterval (*)(id, SEL))timeGetter)(sample, @selector(timestamp));
    // Measurement objects carry their own units when this runtime exposes them.
    SEL pressure = @selector(pressure);
    SEL temperature = NSSelectorFromString(@"temperature");
    IMP pressureGetter = SGTypedProbeMethod(cls, pressure, @encode(id), 0, NULL);
    IMP temperatureGetter = SGTypedProbeMethod(cls, temperature, @encode(id), 0, NULL);
    NSMeasurement *pressureMeasurement = pressureGetter ? ((id (*)(id, SEL))pressureGetter)(sample, pressure) : nil;
    NSMeasurement *temperatureMeasurement = temperatureGetter ? ((id (*)(id, SEL))temperatureGetter)(sample, temperature) : nil;
    BOOL hasPressureMeasurement = [pressureMeasurement isKindOfClass:NSMeasurement.class];
    BOOL hasTemperatureMeasurement = [temperatureMeasurement isKindOfClass:NSMeasurement.class];
    SGAmbientPressureValues values = {NAN, NAN};
    if (!hasPressureMeasurement || !hasTemperatureMeasurement) {
        SEL reading = NSSelectorFromString(@"ambientPressure");
        IMP valuesGetter = SGTypedProbeMethod(cls, reading, @encode(SGAmbientPressureValues), 0, NULL);
        if (valuesGetter) values = ((SGAmbientPressureValues (*)(id, SEL))valuesGetter)(sample, reading);
    }
    double pressureValue = hasPressureMeasurement ? pressureMeasurement.doubleValue : values.pressure;
    double temperatureValue = hasTemperatureMeasurement ? temperatureMeasurement.doubleValue : values.temperature;
    if (!isfinite(timestamp) || !isfinite(pressureValue) || !isfinite(temperatureValue)) return nil;
    if (sampleTime) *sampleTime = timestamp;
    NSString *pressureText = hasPressureMeasurement ?
        [NSString stringWithFormat:@"%.3f %@", pressureValue, pressureMeasurement.unit.symbol] :
        [NSString stringWithFormat:@"%.3f", pressureValue];
    NSString *temperatureText = hasTemperatureMeasurement ?
        [NSString stringWithFormat:@"%.2f %@", temperatureValue, temperatureMeasurement.unit.symbol] :
        [NSString stringWithFormat:@"%.2f", temperatureValue];
    return [NSString stringWithFormat:@"%@: %@\n%@: %@\n%@: %.5f s", SGL(@"Air pressure"), pressureText,
        SGL(@"Temperature"), temperatureText, SGL(@"Time since restart"), timestamp];
}

static id SGSampleDetail(id sample, NSString *detailKey, NSString *fieldKey) {
    @try {
        return [[sample valueForKey:detailKey] valueForKey:fieldKey];
    } @catch (NSException *exception) {
        if (![exception.name isEqualToString:NSUndefinedKeyException]) @throw;
        return nil;
    }
}

static NSString *SGAmbientPressureDetails(id sample, NSString *valuesKey, NSString *timeKey) {
    typedef struct { float pressure, temperature; } SGPressureDetails;
    NSValue *values = SGSampleDetail(sample, valuesKey, @"fPressure");
    NSNumber *time = SGSampleDetail(sample, timeKey, @"fTimestamp");
    NSString *unavailable = SGL(@"This reading method is not available.");
    NSString *pressure = unavailable, *temperature = unavailable, *timestamp = unavailable;
    if ([values isKindOfClass:NSValue.class] && !strcmp(values.objCType, @encode(SGPressureDetails))) {
        SGPressureDetails details;
        [values getValue:&details size:sizeof(details)];
        if (isfinite(details.pressure)) pressure = [NSString stringWithFormat:@"%.3f kPa", details.pressure];
        if (isfinite(details.temperature)) temperature = [NSString stringWithFormat:@"%.2f °C", details.temperature];
    }
    if ([time isKindOfClass:NSNumber.class] && isfinite(time.doubleValue))
        timestamp = [NSString stringWithFormat:@"%.5f s", time.doubleValue];
    return [NSString stringWithFormat:@"%@: %@\n%@: %@\n%@: %@", SGL(@"Air pressure"), pressure,
        SGL(@"Temperature"), temperature, SGL(@"Time since restart"), timestamp];
}

static NSString *SGRelativeAltitudeDetails(id sample, NSString *valuesKey, NSString *timeKey) {
    NSString *unavailable = SGL(@"This reading method is not available.");
    NSNumber *height = SGSampleDetail(sample, valuesKey, @"fAltitude");
    NSNumber *pressure = SGSampleDetail(sample, valuesKey, @"fPressure");
    NSNumber *timestamp = SGSampleDetail(sample, timeKey, @"fTimestamp");
    NSString *heightText = height ? [NSString stringWithFormat:@"%.3f m", height.doubleValue] : unavailable;
    NSString *pressureText = pressure ? [NSString stringWithFormat:@"%.3f kPa", pressure.doubleValue / 1000] : unavailable;
    NSString *timeText = timestamp ? [NSString stringWithFormat:@"%.3f s", timestamp.doubleValue] : unavailable;
    return [NSString stringWithFormat:@"%@: %@\n%@: %@\n%@: %@", SGL(@"Height change"), heightText,
        SGL(@"Air pressure"), pressureText, SGL(@"Time since restart"), timeText];
}

static Class SGSavedSampleClass(NSString *identifier) {
    if ([@[@"accel", @"accel-poll"] containsObject:identifier]) return CMAccelerometerData.class;
    if ([@[@"gyro", @"gyro-poll"] containsObject:identifier]) return CMGyroData.class;
    if ([identifier isEqualToString:@"magnetic"]) return CMMagnetometerData.class;
    if ([identifier isEqualToString:@"motion"]) return CMDeviceMotion.class;
    if ([identifier isEqualToString:@"attitude"]) return CMAttitude.class;
    if ([identifier isEqualToString:@"steps"] || [identifier isEqualToString:@"steps-history"]) return CMPedometerData.class;
    if ([identifier isEqualToString:@"altitude"]) return NSClassFromString(@"CMAltitudeData");
    if ([identifier isEqualToString:@"altitude-absolute"]) return NSClassFromString(@"CMAbsoluteAltitudeData");
    if ([identifier hasPrefix:@"ambient-pressure-"]) return NSClassFromString(@"CMAmbientPressureData");
    if ([identifier isEqualToString:@"activity"] || [identifier isEqualToString:@"activity-history"]) return CMMotionActivity.class;
    if ([identifier isEqualToString:@"location-visits"]) return CLVisit.class;
    return [identifier isEqualToString:@"heading"] ? CLHeading.class : CLLocation.class;
}

static NSString *SGSavedSampleValuesWithVisitDates(id sample, NSString *identifier, SGVisitDates *dates);

static NSString *SGSavedSampleValues(id sample, NSString *identifier) {
    return SGSavedSampleValuesWithVisitDates(sample, identifier, NULL);
}

static NSString *SGDeviceMotionHeadingText(CMDeviceMotion *sample) {
    SEL selector = @selector(heading);
    IMP getter = SGTypedProbeMethod(object_getClass(sample), selector, @encode(double), 0, NULL);
    return getter ? [NSString stringWithFormat:@"%.5f°", ((double (*)(id, SEL))getter)(sample, selector)] : SGL(@"This reading method is not available.");
}

static NSString *SGSavedSampleValuesWithVisitDates(id sample, NSString *identifier, SGVisitDates *dates) {
    if (!sample) return SGL(@"No value");
    if ([identifier hasPrefix:@"ambient-pressure-"])
        return SGAmbientPressureText(sample, NULL) ?: SGL(@"The pressure sample could not be read.");
    Class cls = object_getClass(sample);
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    if ([identifier isEqualToString:@"legacy-acceleration"]) {
        for (NSString *field in @[@"x", @"y", @"z"]) {
            SEL selector = NSSelectorFromString(field);
            IMP getter = SGTypedProbeMethod(cls, selector, @encode(double), 0, NULL);
            NSString *value = getter ? [NSString stringWithFormat:@"%.5f g", ((double (*)(id, SEL))getter)(sample, selector)] : SGL(@"This reading method is not available.");
            [lines addObject:[NSString stringWithFormat:@"%@ %@", field, value]];
        }
        IMP timestamp = SGTypedProbeMethod(cls, @selector(timestamp), @encode(double), 0, NULL);
        NSString *time = timestamp ? [NSString stringWithFormat:@"%.3f s", ((double (*)(id, SEL))timestamp)(sample, @selector(timestamp))] : SGL(@"This reading method is not available.");
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(@"Sample timestamp"), time]];
        return [lines componentsJoinedByString:@"\n"];
    }
    Class sampleClass = SGSavedSampleClass(identifier);
    if (sampleClass == CMPedometerData.class) return SGPedometerReadingText(sample);
    if (sampleClass == CLVisit.class) return SGVisitReadingText(sample, dates) ?: SGL(@"This reading method is not available.");
    if (sampleClass == CMMotionActivity.class) {
        IMP timestamp = SGTypedProbeMethod(cls, @selector(timestamp), @encode(NSTimeInterval), 0, NULL);
        NSString *time = timestamp ? [NSString stringWithFormat:@"%.3f s", ((NSTimeInterval (*)(id, SEL))timestamp)(sample, @selector(timestamp))] :
            SGL(@"This reading method is not available.");
        return [NSString stringWithFormat:@"%@\n%@: %@", SGActivityText(sample), SGL(@"Sample timestamp"), time];
    }
    if ([identifier isEqualToString:@"altitude"]) {
        if (!sampleClass || ![sample isKindOfClass:sampleClass]) return SGL(@"This reading method is not available.");
        for (NSArray *field in @[@[@"relativeAltitude", @"Height change", @"m"], @[@"pressure", @"Air pressure", @"kPa"]]) {
            SEL selector = NSSelectorFromString(field[0]);
            IMP getter = SGTypedProbeMethod(cls, selector, @encode(id), 0, NULL);
            NSString *value = getter ? SGMeasure(((id (*)(id, SEL))getter)(sample, selector), field[2]) : SGL(@"This reading method is not available.");
            [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(field[1]), value]];
        }
        IMP timestamp = SGTypedProbeMethod(cls, @selector(timestamp), @encode(NSTimeInterval), 0, NULL);
        NSString *time = timestamp ? [NSString stringWithFormat:@"%.3f s", ((NSTimeInterval (*)(id, SEL))timestamp)(sample, @selector(timestamp))] : SGL(@"This reading method is not available.");
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(@"Time since restart"), time]];
        return [lines componentsJoinedByString:@"\n"];
    }
    if ([identifier isEqualToString:@"altitude-absolute"]) {
        if (!sampleClass || ![sample isKindOfClass:sampleClass]) return SGL(@"This reading method is not available.");
        for (NSArray *field in @[@[@"altitude", @"Height above sea level"], @[@"accuracy", @"Accuracy"], @[@"precision", @"Precision"]]) {
            SEL selector = NSSelectorFromString(field[0]);
            IMP getter = SGTypedProbeMethod(cls, selector, @encode(double), 0, NULL);
            NSString *value = getter ? [NSString stringWithFormat:@"%.3f m", ((double (*)(id, SEL))getter)(sample, selector)] : SGL(@"This reading method is not available.");
            [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(field[1]), value]];
        }
        IMP timestamp = SGTypedProbeMethod(cls, @selector(timestamp), @encode(NSTimeInterval), 0, NULL);
        NSString *time = timestamp ? [NSString stringWithFormat:@"%.3f s", ((NSTimeInterval (*)(id, SEL))timestamp)(sample, @selector(timestamp))] : SGL(@"This reading method is not available.");
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(@"Time since restart"), time]];
        return [lines componentsJoinedByString:@"\n"];
    }
    if (sampleClass == CMAttitude.class) {
        for (NSArray *field in @[@[@"roll", @"Roll"], @[@"pitch", @"Pitch"], @[@"yaw", @"Yaw"]]) {
            SEL selector = NSSelectorFromString(field[0]);
            IMP getter = SGTypedProbeMethod(cls, selector, @encode(double), 0, NULL);
            NSString *value = getter ? [NSString stringWithFormat:@"%.5f rad", ((double (*)(id, SEL))getter)(sample, selector)] : SGL(@"This reading method is not available.");
            [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(field[1]), value]];
        }
        IMP quaternion = SGTypedProbeMethod(cls, @selector(quaternion), @encode(CMQuaternion), 0, NULL);
        NSString *rotation = SGL(@"This reading method is not available.");
        if (quaternion) {
            CMQuaternion q = ((CMQuaternion (*)(id, SEL))quaternion)(sample, @selector(quaternion));
            rotation = [NSString stringWithFormat:@"x %.5f, y %.5f, z %.5f, w %.5f", q.x, q.y, q.z, q.w];
        }
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(@"Rotation values"), rotation]];
        IMP matrix = SGTypedProbeMethod(cls, @selector(rotationMatrix), @encode(CMRotationMatrix), 0, NULL);
        NSString *directions = SGL(@"This reading method is not available.");
        if (matrix) {
            CMRotationMatrix m = ((CMRotationMatrix (*)(id, SEL))matrix)(sample, @selector(rotationMatrix));
            directions = [NSString stringWithFormat:@"%.5f, %.5f, %.5f\n%.5f, %.5f, %.5f\n%.5f, %.5f, %.5f", m.m11, m.m12, m.m13, m.m21, m.m22, m.m23, m.m31, m.m32, m.m33];
        }
        [lines addObject:[NSString stringWithFormat:@"%@:\n%@", SGL(@"Direction matrix"), directions]];
        return [lines componentsJoinedByString:@"\n"];
    }
    if (sampleClass == CMDeviceMotion.class) {
        IMP attitude = SGTypedProbeMethod(cls, @selector(attitude), @encode(id), 0, NULL);
        NSString *direction = attitude ? SGSavedSampleValues(((id (*)(id, SEL))attitude)(sample, @selector(attitude)), @"attitude") : SGL(@"This reading method is not available.");
        [lines addObject:[NSString stringWithFormat:@"%@:\n%@", SGL(@"Attitude"), direction]];
        for (NSArray *field in @[@[@"gravity", @"Gravity"], @[@"userAcceleration", @"Movement"]]) {
            SEL selector = NSSelectorFromString(field[0]);
            IMP getter = SGTypedProbeMethod(cls, selector, @encode(CMAcceleration), 0, NULL);
            NSString *value = SGL(@"This reading method is not available.");
            if (getter) {
                CMAcceleration v = ((CMAcceleration (*)(id, SEL))getter)(sample, selector);
                value = [NSString stringWithFormat:@"x %.5f g, y %.5f g, z %.5f g", v.x, v.y, v.z];
            }
            [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(field[1]), value]];
        }
        IMP rotationRate = SGTypedProbeMethod(cls, @selector(rotationRate), @encode(CMRotationRate), 0, NULL);
        NSString *rotation = SGL(@"This reading method is not available.");
        if (rotationRate) {
            CMRotationRate v = ((CMRotationRate (*)(id, SEL))rotationRate)(sample, @selector(rotationRate));
            rotation = [NSString stringWithFormat:@"x %.5f rad/s, y %.5f rad/s, z %.5f rad/s", v.x, v.y, v.z];
        }
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(@"Rotation"), rotation]];
        IMP magnetic = SGTypedProbeMethod(cls, @selector(magneticField), @encode(CMCalibratedMagneticField), 0, NULL);
        NSString *field = SGL(@"This reading method is not available.");
        if (magnetic) {
            CMCalibratedMagneticField v = ((CMCalibratedMagneticField (*)(id, SEL))magnetic)(sample, @selector(magneticField));
            field = [NSString stringWithFormat:@"x %.5f µT, y %.5f µT, z %.5f µT\n%@: %d", v.field.x, v.field.y, v.field.z, SGL(@"Accuracy"), v.accuracy];
        }
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(@"Magnetic field"), field]];
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(@"Heading"), SGDeviceMotionHeadingText(sample)]];
        SEL accuracySelector = NSSelectorFromString(@"headingAccuracy");
        IMP accuracy = SGTypedProbeMethod(cls, accuracySelector, @encode(double), 0, NULL);
        if (accuracy) {
            double value = ((double (*)(id, SEL))accuracy)(sample, accuracySelector);
            [lines addObject:[NSString stringWithFormat:@"%@: %.5f", SGL(@"Heading accuracy"), value]];
        }
        SEL source = NSSelectorFromString(@"sensorLocation");
        IMP sensor = SGTypedProbeMethod(cls, source, @encode(NSInteger), 0, NULL);
        NSString *location = SGL(@"This reading method is not available.");
        if (sensor) {
            NSInteger value = ((NSInteger (*)(id, SEL))sensor)(sample, source);
            location = value == SGDeviceMotionSensorLocationDefault ? SGL(@"Default") :
                (value == SGDeviceMotionSensorLocationHeadphoneLeft ? SGL(@"Left headphone") :
                 (value == SGDeviceMotionSensorLocationHeadphoneRight ? SGL(@"Right headphone") : [@(value) stringValue]));
        }
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(@"Reading source"), location]];
        IMP timestamp = SGTypedProbeMethod(cls, @selector(timestamp), @encode(NSTimeInterval), 0, NULL);
        NSString *time = timestamp ? [NSString stringWithFormat:@"%.5f s", ((NSTimeInterval (*)(id, SEL))timestamp)(sample, @selector(timestamp))] : SGL(@"This reading method is not available.");
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(@"Sample timestamp"), time]];
        return [lines componentsJoinedByString:@"\n"];
    }
    if (sampleClass == CMAccelerometerData.class || sampleClass == CMGyroData.class || sampleClass == CMMagnetometerData.class) {
        SEL selector = sampleClass == CMAccelerometerData.class ? @selector(acceleration) :
            (sampleClass == CMGyroData.class ? @selector(rotationRate) : @selector(magneticField));
        const char *result = sampleClass == CMAccelerometerData.class ? @encode(CMAcceleration) :
            (sampleClass == CMGyroData.class ? @encode(CMRotationRate) : @encode(CMMagneticField));
        IMP getter = SGTypedProbeMethod(cls, selector, result, 0, NULL);
        if (getter) {
            double x, y, z;
            if (sampleClass == CMAccelerometerData.class) {
                CMAcceleration vector = ((CMAcceleration (*)(id, SEL))getter)(sample, selector);
                x = vector.x; y = vector.y; z = vector.z;
            } else if (sampleClass == CMGyroData.class) {
                CMRotationRate vector = ((CMRotationRate (*)(id, SEL))getter)(sample, selector);
                x = vector.x; y = vector.y; z = vector.z;
            } else {
                CMMagneticField vector = ((CMMagneticField (*)(id, SEL))getter)(sample, selector);
                x = vector.x; y = vector.y; z = vector.z;
            }
            NSString *unit = sampleClass == CMAccelerometerData.class ? @"g" : (sampleClass == CMGyroData.class ? @"rad/s" : @"µT");
            [lines addObject:[NSString stringWithFormat:@"x %.5f %@\ny %.5f %@\nz %.5f %@", x, unit, y, unit, z, unit]];
        } else [lines addObject:SGL(@"This reading method is not available.")];
        IMP timestamp = SGTypedProbeMethod(cls, @selector(timestamp), @encode(NSTimeInterval), 0, NULL);
        NSString *time = timestamp ? [NSString stringWithFormat:@"%.5f s", ((NSTimeInterval (*)(id, SEL))timestamp)(sample, @selector(timestamp))] : SGL(@"This reading method is not available.");
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(@"Sample timestamp"), time]];
        return [lines componentsJoinedByString:@"\n"];
    }
    BOOL heading = sampleClass == CLHeading.class;
    if (!heading) {
        IMP coordinate = SGTypedProbeMethod(cls, @selector(coordinate), @encode(CLLocationCoordinate2D), 0, NULL);
        NSString *value = SGL(@"This reading method is not available.");
        if (coordinate) {
            CLLocationCoordinate2D point = ((CLLocationCoordinate2D (*)(id, SEL))coordinate)(sample, @selector(coordinate));
            value = CLLocationCoordinate2DIsValid(point) ?
                [NSString stringWithFormat:@"%.7f, %.7f", point.latitude, point.longitude] : SGL(@"No value");
        }
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(@"Coordinates"), value]];
    }
    NSArray *fields = heading ? @[@[@"magneticHeading", @"Magnetic north"], @[@"trueHeading", @"True north"],
        @[@"headingAccuracy", @"Accuracy"], @[@"x", @"x"], @[@"y", @"y"], @[@"z", @"z"]] :
        @[@[@"altitude", @"Height"], @[@"horizontalAccuracy", @"Horizontal accuracy"], @[@"verticalAccuracy", @"Vertical accuracy"],
          @[@"course", @"Course"], @[@"courseAccuracy", @"Course accuracy"], @[@"speed", @"Speed"], @[@"speedAccuracy", @"Speed accuracy"]];
    for (NSArray *field in fields) {
        SEL selector = NSSelectorFromString(field[0]);
        IMP getter = SGTypedProbeMethod(cls, selector, @encode(double), 0, NULL);
        NSString *value = getter ? [NSString stringWithFormat:@"%.5f", ((double (*)(id, SEL))getter)(sample, selector)] : SGL(@"This reading method is not available.");
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(field[1]), value]];
    }
    IMP timestamp = SGTypedProbeMethod(cls, @selector(timestamp), @encode(id), 0, NULL);
    NSString *date = timestamp ? SGDateText(((id (*)(id, SEL))timestamp)(sample, @selector(timestamp))) : SGL(@"This reading method is not available.");
    [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(@"Reading time"), date]];
    if (!heading) {
        [lines addObject:SGLocationChildReadings(sample, NULL, NULL)];
        const char *coordinates[] = {@encode(double), @encode(double)};
        const char *object[] = {@encode(id)};
        if (SGTypedProbeMethod(CLLocation.class, @selector(initWithLatitude:longitude:), @encode(id), 2, coordinates)) {
            CLLocation *origin = [[CLLocation alloc] initWithLatitude:0 longitude:0];
            // Exercise both operands: the reference point belongs to this app.
            SEL methods[] = {@selector(distanceFromLocation:), sel_registerName("getDistanceFrom:")};
            NSArray<NSArray<NSString *> *> *labels = @[
                @[@"Distance to (0°, 0°)", @"Distance from (0°, 0°)"],
                @[@"Distance to (0°, 0°) — older method", @"Distance from (0°, 0°) — older method"]
            ];
            for (NSUInteger method = 0; method < labels.count; method++) {
                SEL selector = methods[method];
                for (NSUInteger direction = 0; direction < 2; direction++) {
                    id receiver = direction ? origin : sample, argument = direction ? sample : origin;
                    IMP distance = SGTypedProbeMethod(object_getClass(receiver), selector, @encode(CLLocationDistance), 1, object);
                    NSString *value = distance ? [NSString stringWithFormat:@"%.3f m", ((CLLocationDistance (*)(id, SEL, id))distance)(receiver, selector, argument)] : SGL(@"This reading method is not available.");
                    [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(labels[method][direction]), value]];
                }
            }
        } else [lines addObject:SGL(@"Distance reading is not available.")];
    }
    return [lines componentsJoinedByString:@"\n"];
}

static NSString *SGAdditionalLocationDetails(CLLocation *location) {
    Class cls = object_getClass(location);
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    SEL selector = sel_registerName("rawCoordinate");
    IMP getter = SGTypedProbeMethod(cls, selector, @encode(CLLocationCoordinate2D), 0, NULL);
    if (getter) {
        CLLocationCoordinate2D point = ((CLLocationCoordinate2D (*)(id, SEL))getter)(location, selector);
        NSString *value = CLLocationCoordinate2DIsValid(point) ?
            [NSString stringWithFormat:@"%.7f, %.7f", point.latitude, point.longitude] : SGL(@"No value");
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(@"Raw coordinates"), value]];
    }

    const struct { const char *method; NSString *label; NSString *unit; } measurements[] = {
        {"rawHorizontalAccuracy", @"Raw horizontal accuracy", @"m"},
        {"rawCourse", @"Raw course", @"°"},
        {"rawCourseAccuracy", @"Raw course accuracy", @"°"},
        {"altitudeWgs84", @"WGS84 altitude", @"m"},
    };
    for (NSUInteger i = 0; i < sizeof(measurements) / sizeof(measurements[0]); i++) {
        selector = sel_registerName(measurements[i].method);
        getter = SGTypedProbeMethod(cls, selector, @encode(double), 0, NULL);
        if (getter) {
            double value = ((double (*)(id, SEL))getter)(location, selector);
            [lines addObject:[NSString stringWithFormat:@"%@: %.5f %@", SGL(measurements[i].label), value, measurements[i].unit]];
        }
    }
    selector = sel_registerName("isAltitudeWgs84Available");
    getter = SGTypedProbeMethod(cls, selector, @encode(BOOL), 0, NULL);
    if (getter) {
        BOOL available = ((BOOL (*)(id, SEL))getter)(location, selector);
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(@"WGS84 altitude available"), SGL(available ? @"Yes" : @"No")]];
    }

    selector = sel_registerName("jsonObject");
    getter = SGTypedProbeMethod(cls, selector, @encode(id), 0, NULL);
    if (getter) {
        id json = ((id (*)(id, SEL))getter)(location, selector);
        NSString *value = SGL(@"No value");
        if ([json isKindOfClass:NSDictionary.class]) {
            // Keep only the two coordinate values, never the full dictionary.
            id latitude = json[@"latitude"], longitude = json[@"longitude"];
            if ([latitude isKindOfClass:NSNumber.class] && [longitude isKindOfClass:NSNumber.class]) {
                CLLocationCoordinate2D point = CLLocationCoordinate2DMake([latitude doubleValue], [longitude doubleValue]);
                if (CLLocationCoordinate2DIsValid(point))
                    value = [NSString stringWithFormat:@"%.7f, %.7f", point.latitude, point.longitude];
            }
        }
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(@"Coordinates in JSON"), value]];
    }
    selector = sel_registerName("iso6709Notation");
    getter = SGTypedProbeMethod(cls, selector, @encode(id), 0, NULL);
    if (getter) {
        id notation = ((id (*)(id, SEL))getter)(location, selector);
        NSString *value = [notation isKindOfClass:NSString.class] ? notation : SGL(@"No value");
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(@"ISO 6709"), value]];
    }
    return lines.count ? [lines componentsJoinedByString:@"\n"] : SGL(@"This reading method is not available.");
}

static NSString *SGDerivedLocationText(CLLocation *location) {
    if (!location) return SGL(@"No value");
    CLLocationCoordinate2D coordinate = location.coordinate;
    NSString *position = CLLocationCoordinate2DIsValid(coordinate) ?
        [NSString stringWithFormat:@"%.7f, %.7f", coordinate.latitude, coordinate.longitude] : SGL(@"No value");
    return [NSString stringWithFormat:@"%@: %@\n%@: %.2f m\n%@: %@", SGL(@"Coordinates"), position,
        SGL(@"Horizontal accuracy"), location.horizontalAccuracy, SGL(@"Reading time"), SGDateText(location.timestamp)];
}

typedef id (*SGSavedSampleCopy)(id, SEL, NSZone *) __attribute__((ns_returns_retained));

static NSString *SGMotionEqualityText(id first, id second, NSString *firstTitle, NSString *secondTitle) {
    NSString *noValue = SGL(@"No value");
    if (!first) return noValue;
    NSString *unavailable = SGL(@"This reading method is not available.");
    Class firstClass = object_getClass(first), secondClass = object_getClass(second);
    SEL equalSelector = @selector(isEqual:), hashSelector = @selector(hash);
    const char *object[] = {@encode(id)};
    IMP firstEqual = SGTypedProbeMethod(firstClass, equalSelector, @encode(BOOL), 1, object);
    IMP secondEqual = SGTypedProbeMethod(secondClass, equalSelector, @encode(BOOL), 1, object);
    IMP firstHash = SGTypedProbeMethod(firstClass, hashSelector, @encode(NSUInteger), 0, NULL);
    IMP secondHash = SGTypedProbeMethod(secondClass, hashSelector, @encode(NSUInteger), 0, NULL);
    NSString *selfEquality = firstEqual ? SGL(((BOOL (*)(id, SEL, id))firstEqual)(first, equalSelector, first) ? @"Yes" : @"No") : unavailable;
    NSString *sameObject = noValue, *forward = noValue, *reverse = noValue, *hashes = noValue;
    if (second) {
        sameObject = SGL(first == second ? @"Yes" : @"No");
        forward = firstEqual ? SGL(((BOOL (*)(id, SEL, id))firstEqual)(first, equalSelector, second) ? @"Yes" : @"No") : unavailable;
        reverse = secondEqual ? SGL(((BOOL (*)(id, SEL, id))secondEqual)(second, equalSelector, first) ? @"Yes" : @"No") : unavailable;
        hashes = unavailable;
        if (firstHash && secondHash) {
            NSUInteger firstValue = ((NSUInteger (*)(id, SEL))firstHash)(first, hashSelector);
            NSUInteger secondValue = ((NSUInteger (*)(id, SEL))secondHash)(second, hashSelector);
            hashes = SGL(firstValue == secondValue ? @"Yes" : @"No");
        }
    }
    return [NSString stringWithFormat:@"%@: %@\n%@: %@\n%@: %@\n%@: %@\n%@: %@",
        SGL(@"Equal to itself"), selfEquality, SGL(@"Same object"), sameObject,
        [NSString localizedStringWithFormat:SGL(@"%@ equals %@"), firstTitle, secondTitle], forward,
        [NSString localizedStringWithFormat:SGL(@"%@ equals %@"), secondTitle, firstTitle], reverse,
        SGL(@"Hashes match"), hashes];
}

static NSString *SGMotionComparisonTime(CMLogItem *sample) {
    SEL selector = @selector(timestamp);
    IMP getter = SGTypedProbeMethod(object_getClass(sample), selector, @encode(NSTimeInterval), 0, NULL);
    return getter ? [NSString stringWithFormat:@"%.5f s", ((NSTimeInterval (*)(id, SEL))getter)(sample, selector)] : SGL(@"This reading method is not available.");
}

@interface SGPhotoReadCustomizer : NSObject <AVCapturePhotoFileDataRepresentationCustomizer>
@end
@implementation SGPhotoReadCustomizer
@end

static NSString *SGDepthPixelCheck(CVPixelBufferRef map) {
    if (!map) return SGL(@"No value");
    SGDepthPixelCounts counts = SGSampleDepthPixels(map, 8);
    if (!counts.sampled) return SGL(@"These depth pixels could not be checked.");
    return SGL(counts.valid ? @"A valid value was found in the sampled pixels." : @"No valid values were found in the sampled pixels.");
}

static NSDictionary<NSString *, id> *SGDepthPresentationSample(CVPixelBufferRef map, AVDepthDataAccuracy accuracy) {
    OSType format = CVPixelBufferGetPixelFormatType(map);
    BOOL disparity = format == kCVPixelFormatType_DisparityFloat16 || format == kCVPixelFormatType_DisparityFloat32;
    BOOL half = format == kCVPixelFormatType_DepthFloat16 || format == kCVPixelFormatType_DisparityFloat16;
    if (!disparity && !half && format != kCVPixelFormatType_DepthFloat32) return nil;
    size_t width = CVPixelBufferGetWidth(map), height = CVPixelBufferGetHeight(map);
    size_t stride = CVPixelBufferGetBytesPerRow(map), pixelSize = half ? sizeof(uint16_t) : sizeof(float);
    if (!width || !height || CVPixelBufferIsPlanar(map) || width > stride / pixelSize ||
        CVPixelBufferLockBaseAddress(map, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return nil;

    size_t longest = MAX(width, height);
    size_t columns = longest > 96 ? MAX((size_t)1, width * 96 / longest) : width;
    size_t rows = longest > 96 ? MAX((size_t)1, height * 96 / longest) : height;
    NSMutableData *samples = [NSMutableData dataWithLength:columns * rows * sizeof(float)];
    float *values = samples.mutableBytes;
    const uint8_t *base = CVPixelBufferGetBaseAddress(map);
    BOOL usable = NO;
    for (size_t y = 0; base && y < rows; y++) {
        const uint8_t *row = base + ((2 * y + 1) * height / (2 * rows)) * stride;
        for (size_t x = 0; x < columns; x++) {
            const uint8_t *pixel = row + ((2 * x + 1) * width / (2 * columns)) * pixelSize;
            float value = NAN;
            if (half) {
                uint16_t bits;
                memcpy(&bits, pixel, sizeof(bits));
                // Decode positive finite binary16 in its native depth/disparity units.
                if (bits > 0 && bits < 0x7c00) {
                    int exponent = bits >> 10;
                    int mantissa = bits & 0x03ff;
                    value = exponent ? ldexpf(1024 + mantissa, exponent - 25) : ldexpf(mantissa, -24);
                }
            } else {
                memcpy(&value, pixel, sizeof(value));
            }
            BOOL valid = isfinite(value) && value > 0;
            values[y * columns + x] = valid ? value : NAN;
            usable |= valid;
        }
    }
    CVPixelBufferUnlockBaseAddress(map, kCVPixelBufferLock_ReadOnly);
    return usable ? @{@"pixels": [samples copy], @"width": @(columns), @"height": @(rows),
        @"disparity": @(disparity), @"relative": @(accuracy == AVDepthDataAccuracyRelative)} : nil;
}

static AVCaptureDeviceFormat *SGDepthCaptureFormat(AVCaptureDevice * _Nullable * _Nullable deviceOut) {
    NSMutableArray<AVCaptureDeviceType> *types = [NSMutableArray arrayWithArray:@[
        AVCaptureDeviceTypeBuiltInTrueDepthCamera, AVCaptureDeviceTypeBuiltInDualCamera, AVCaptureDeviceTypeBuiltInWideAngleCamera]];
    for (NSString *name in @[@"AVCaptureDeviceTypeBuiltInLiDARDepthCamera", @"AVCaptureDeviceTypeBuiltInDualWideCamera", @"AVCaptureDeviceTypeBuiltInTripleCamera"]) {
        const CFStringRef *type = dlsym(RTLD_DEFAULT, name.UTF8String);
        if (type && *type) [types addObject:(__bridge NSString *)*type];
    }
    AVCaptureDeviceDiscoverySession *discovery = [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:types
                                                                                                      mediaType:AVMediaTypeVideo
                                                                                                       position:AVCaptureDevicePositionUnspecified];
    for (AVCaptureDevice *candidate in discovery.devices) {
        AVCaptureDeviceFormat *active = candidate.activeFormat;
        if (active.supportedDepthDataFormats.count) {
            if (deviceOut) *deviceOut = candidate;
            return active;
        }
        for (AVCaptureDeviceFormat *available in candidate.formats) {
            if (!available.supportedDepthDataFormats.count) continue;
            if (deviceOut) *deviceOut = candidate;
            return available;
        }
    }
    if (deviceOut) *deviceOut = nil;
    return nil;
}

static NSString *SGPhotoMatteLabel(NSString *type, NSUInteger index) {
    const struct { const char *symbol; NSString *label; } knownTypes[] = {
        {"AVSemanticSegmentationMatteTypeHair", @"Hair mask"},
        {"AVSemanticSegmentationMatteTypeSkin", @"Skin mask"},
        {"AVSemanticSegmentationMatteTypeTeeth", @"Teeth mask"},
        {"AVSemanticSegmentationMatteTypeGlasses", @"Glasses mask"},
    };
    for (NSUInteger i = 0; i < sizeof(knownTypes) / sizeof(*knownTypes); i++) {
        const CFStringRef *value = dlsym(RTLD_DEFAULT, knownTypes[i].symbol);
        if (value && [type isEqualToString:(__bridge NSString *)*value]) return SGL(knownTypes[i].label);
    }
    return [NSString stringWithFormat:SGL(@"Segmentation mask %lu"), (unsigned long)(index + 1)];
}

static NSString *SGPhotoMatteText(id matte, BOOL *readable) {
    if (readable) *readable = NO;
    if (!matte) return SGL(@"No mask was returned.");
    IMP getter = SGTypedProbeMethod(object_getClass(matte), @selector(mattingImage), @encode(CVPixelBufferRef), 0, NULL);
    if (!getter) return SGL(@"This reading method is not available.");
    CVPixelBufferRef map = ((CVPixelBufferRef (*)(id, SEL))getter)(matte, @selector(mattingImage));
    if (!map) return SGL(@"The mask has no pixel image.");
    size_t width = CVPixelBufferGetWidth(map), height = CVPixelBufferGetHeight(map);
    size_t stride = CVPixelBufferGetBytesPerRow(map);
    size_t sampled = 0, nonzero = 0;
    if (CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_OneComponent8 &&
        width && height && width <= stride && !CVPixelBufferIsPlanar(map) &&
        CVPixelBufferLockBaseAddress(map, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
        const uint8_t *pixels = CVPixelBufferGetBaseAddress(map);
        size_t rows = MIN(height, (size_t)16), columns = MIN(width, (size_t)16);
        for (size_t y = 0; pixels && y < rows; y++) {
            const uint8_t *row = pixels + ((2 * y + 1) * height / (2 * rows)) * stride;
            for (size_t x = 0; x < columns; x++) {
                sampled++;
                if (row[(2 * x + 1) * width / (2 * columns)] != 0) nonzero++;
            }
        }
        CVPixelBufferUnlockBaseAddress(map, kCVPixelBufferLock_ReadOnly);
    }
    if (readable) *readable = sampled > 0;
    NSString *values = sampled ? [NSString stringWithFormat:SGL(@"Nonzero sampled pixels: %zu of %zu"), nonzero, sampled] :
        SGL(@"The image pixels could not be read.");
    return [NSString stringWithFormat:@"%zu × %zu\n%@", width, height, values];
}

static NSString *SGPhotoReadSummary(AVCapturePhoto *photo) {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    Class cls = object_getClass(photo);
    NSArray<NSArray<NSString *> *> *images = @[
        @[@"pixelBuffer", @"Main pixel image"], @[@"previewPixelBuffer", @"Preview pixel image"],
        @[@"CGImageRepresentation", @"Converted image"], @[@"previewCGImageRepresentation", @"Converted preview"]
    ];
    for (NSUInteger i = 0; i < images.count; i++) {
        // Native conversions may create a full-size image on each call. Keep only
        // its dimensions and drain that conversion's temporary objects promptly.
        @autoreleasepool {
            SEL selector = NSSelectorFromString(images[i][0]);
            BOOL pixels = i < 2;
            IMP getter = SGTypedProbeMethod(cls, selector, pixels ? @encode(CVPixelBufferRef) : @encode(CGImageRef), 0, NULL);
            NSString *text = SGL(@"This reading method is not available.");
            if (getter) {
                size_t width = 0, height = 0;
                BOOL present;
                if (pixels) {
                    CVPixelBufferRef buffer = ((CVPixelBufferRef (*)(id, SEL))getter)(photo, selector);
                    present = buffer != NULL;
                    if (buffer) { width = CVPixelBufferGetWidth(buffer); height = CVPixelBufferGetHeight(buffer); }
                } else {
                    CGImageRef image = ((CGImageRef (*)(id, SEL))getter)(photo, selector);
                    present = image != NULL;
                    if (image) { width = CGImageGetWidth(image); height = CGImageGetHeight(image); }
                }
                text = present ? [NSString stringWithFormat:@"%lu × %lu", (unsigned long)width, (unsigned long)height] : SGL(@"No value");
            }
            [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(images[i][1]), text]];
        }
    }
    NSArray<NSArray<NSString *> *> *objects = @[
        @[@"metadata", @"Metadata entries"], @[@"embeddedThumbnailPhotoFormat", @"Thumbnail details"],
        @[@"depthData", @"Depth image"], @[@"portraitEffectsMatte", @"Portrait mask"],
        @[@"cameraCalibrationData", @"Camera calibration"], @[@"sourceDeviceType", @"Source camera"],
        @[@"bracketSettings", @"Bracket settings"]
    ];
    for (NSUInteger i = 0; i < objects.count; i++) {
        @autoreleasepool {
            SEL selector = NSSelectorFromString(objects[i][0]);
            IMP getter = SGTypedProbeMethod(cls, selector, @encode(id), 0, NULL);
            NSString *text = SGL(@"This reading method is not available.");
            if (getter) {
                id value = ((id (*)(id, SEL))getter)(photo, selector);
                text = value ? (i == 0 ? [@([(NSDictionary *)value count]) stringValue] : SGL(@"Received")) : SGL(@"No value");
            }
            [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(objects[i][1]), text]];
        }
    }
    @autoreleasepool {
        SEL selector = NSSelectorFromString(@"semanticSegmentationMatteForType:");
        const char *arguments[] = {@encode(id)};
        IMP getter = SGTypedProbeMethod(cls, selector, @encode(id), 1, arguments);
        const CFStringRef *hair = dlsym(RTLD_DEFAULT, "AVSemanticSegmentationMatteTypeHair");
        NSString *text = SGL(@"This reading method is not available.");
        if (getter && hair && *hair) {
            id value = ((id (*)(id, SEL, id))getter)(photo, selector, (__bridge NSString *)*hair);
            text = SGL(value ? @"Received" : @"No value");
        }
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(@"Hair mask"), text]];
    }
    NSArray<NSArray<NSString *> *> *files = @[
        @[@"fileDataRepresentationWithCustomizer:", @"Customized file"],
        @[@"fileDataRepresentationWithReplacementMetadata:replacementEmbeddedThumbnailPhotoFormat:replacementEmbeddedThumbnailPixelBuffer:replacementDepthData:", @"File with replacements"]
    ];
    for (NSUInteger i = 0; i < files.count; i++) {
        @autoreleasepool {
            SEL selector = NSSelectorFromString(files[i][0]);
            const char *arguments[] = {@encode(id), @encode(id), @encode(CVPixelBufferRef), @encode(id)};
            IMP getter = SGTypedProbeMethod(cls, selector, @encode(id), i == 0 ? 1 : 4, arguments);
            NSString *text = SGL(@"This reading method is not available.");
            if (getter) {
                NSData *data = i == 0 ? ((id (*)(id, SEL, id))getter)(photo, selector, [SGPhotoReadCustomizer new]) :
                    ((id (*)(id, SEL, id, id, CVPixelBufferRef, id))getter)(photo, selector, nil, nil, NULL, nil);
                text = data ? [NSString stringWithFormat:@"%lu %@", (unsigned long)data.length, SGL(@"bytes")] : SGL(@"No value");
            }
            [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(files[i][1]), text]];
        }
    }
    return [lines componentsJoinedByString:@"\n"];
}

static void *SGResearchFramework;

static NSString *SGResearchSensor(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SGResearchFramework = dlopen("/System/Library/Frameworks/SensorKit.framework/SensorKit", RTLD_LAZY | RTLD_LOCAL);
    });
    const CFStringRef *sensor = dlsym(SGResearchFramework ?: RTLD_DEFAULT, "SRSensorAmbientLightSensor");
    return sensor && *sensor && CFGetTypeID(*sensor) == CFStringGetTypeID() ? (__bridge NSString *)*sensor : nil;
}

typedef id (*SGResearchReaderInit)(id __attribute__((ns_consumed)), SEL, NSString *) __attribute__((ns_returns_retained));
typedef id (*SGResearchRequestInit)(id __attribute__((ns_consumed)), SEL) __attribute__((ns_returns_retained));

static id SGResearchReader(void) {
    NSString *sensor = SGResearchSensor();
    Class cls = NSClassFromString(@"SRSensorReader");
    SEL selector = NSSelectorFromString(@"initWithSensor:");
    const char *arguments[] = {@encode(id)};
    IMP init = SGTypedProbeMethod(cls, selector, @encode(id), 1, arguments);
    return sensor && init ? ((SGResearchReaderInit)init)([cls alloc], selector, sensor) : nil;
}

static NSString *SGResearchAuthorizationText(NSInteger status) {
    switch (status) {
        case 0: return SGL(@"Not requested");
        case 1: return SGL(@"Allowed");
        case 2: return SGL(@"Not allowed");
        default: return [@(status) stringValue];
    }
}

static NSString *SGResearchSampleText(id result, CFAbsoluteTime (*toCFAbsoluteTime)(double)) {
    if (!result) return SGL(@"No research result was returned.");
    IMP sampleGetter = SGTypedProbeMethod(object_getClass(result), NSSelectorFromString(@"sample"), @encode(id), 0, NULL);
    IMP timestampGetter = SGTypedProbeMethod(object_getClass(result), NSSelectorFromString(@"timestamp"), @encode(double), 0, NULL);
    if (!sampleGetter || !timestampGetter) return SGL(@"The returned research result could not be read.");
    // The public contract allows sample construction to throw. Read it before the callback ends.
    id sample = ((id (*)(id, SEL))sampleGetter)(result, NSSelectorFromString(@"sample"));
    Class sampleClass = NSClassFromString(@"SRAmbientLightSample");
    if (!sampleClass || ![sample isKindOfClass:sampleClass]) return SGL(@"No ambient light sample was returned.");
    IMP luxGetter = SGTypedProbeMethod(object_getClass(sample), NSSelectorFromString(@"lux"), @encode(id), 0, NULL);
    if (!luxGetter) return SGL(@"The returned ambient light sample could not be read.");
    id lux = ((id (*)(id, SEL))luxGetter)(sample, NSSelectorFromString(@"lux"));
    double timestamp = ((double (*)(id, SEL))timestampGetter)(result, NSSelectorFromString(@"timestamp"));
    return [NSString stringWithFormat:@"%@: %@\n%@: %@", SGL(@"Light level"), [lux description] ?: SGL(@"No value"),
        SGL(@"Sample time"), SGDateText([NSDate dateWithTimeIntervalSinceReferenceDate:toCFAbsoluteTime(timestamp)])];
}

static void *SGCellularFramework;

static Class SGCellularInfoClass(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // The framework can live in the shared cache. Keep its handle for notification constants.
        SGCellularFramework = dlopen("/System/Library/Frameworks/CoreTelephony.framework/CoreTelephony", RTLD_LAZY | RTLD_LOCAL);
    });
    return NSClassFromString(@"CTTelephonyNetworkInfo");
}

static NSString *SGCellularNotificationName(const char *symbol) {
    const CFStringRef *address = dlsym(SGCellularFramework ?: RTLD_DEFAULT, symbol);
    if (!address || !*address || CFGetTypeID(*address) != CFStringGetTypeID()) return nil;
    return (__bridge NSString *)*address;
}

static NSString *SGCellularCarrierText(id carrier) {
    if (!carrier) return SGL(@"No carrier was returned.");
    NSArray<NSArray<NSString *> *> *fields = @[
        @[@"carrierName", @"Carrier name"], @[@"mobileCountryCode", @"Mobile country code"],
        @[@"mobileNetworkCode", @"Mobile network code"], @[@"isoCountryCode", @"Country code"]
    ];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    for (NSArray<NSString *> *field in fields) {
        SEL selector = NSSelectorFromString(field[0]);
        IMP getter = SGTypedProbeMethod(object_getClass(carrier), selector, @encode(id), 0, NULL);
        NSString *value = getter ? ((id (*)(id, SEL))getter)(carrier, selector) ?: SGL(@"No value") : SGL(@"This reading method is not available.");
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(field[1]), value]];
    }
    SEL allows = NSSelectorFromString(@"allowsVOIP");
    IMP getter = SGTypedProbeMethod(object_getClass(carrier), allows, @encode(BOOL), 0, NULL);
    NSString *value = getter ? SGL(((BOOL (*)(id, SEL))getter)(carrier, allows) ? @"Yes" : @"No") : SGL(@"This reading method is not available.");
    [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(@"Internet calls allowed"), value]];
    return [lines componentsJoinedByString:@"\n"];
}

static NSString *SGCellularDictionaryText(NSDictionary *dictionary, BOOL carriers) {
    if (!dictionary) return SGL(@"No list was returned.");
    if (!dictionary.count) return SGL(@"An empty list was returned.");
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    for (NSString *line in [dictionary.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        id value = dictionary[line];
        [lines addObject:[NSString stringWithFormat:@"%@: %@\n%@", SGL(@"Line identifier"), line,
            carriers ? SGCellularCarrierText(value) : value]];
    }
    return [lines componentsJoinedByString:@"\n\n"];
}

typedef NS_OPTIONS(NSUInteger, SGCellularListeners) {
    SGCellularLegacyNotifier = 1 << 0,
    SGCellularServiceNotifier = 1 << 1,
    SGCellularDataDelegate = 1 << 2
};

static void SGClearCellularListeners(id info, SGCellularListeners listeners) {
    if (!listeners) return;
    NSArray<NSString *> *names = @[@"setSubscriberCellularProviderDidUpdateNotifier:",
        @"setServiceSubscriberCellularProvidersDidUpdateNotifier:", @"setDelegate:"];
    for (NSUInteger i = 0; i < names.count; i++) {
        if (!(listeners & (1 << i))) continue;
        SEL selector = NSSelectorFromString(names[i]);
        const char *arguments[] = {i == 2 ? @encode(id) : "@?"};
        IMP setter = SGTypedProbeMethod(object_getClass(info), selector, @encode(void), 1, arguments);
        if (setter) ((void (*)(id, SEL, id))setter)(info, selector, nil);
    }
}

static NSString *SGPixelFormatText(OSType format) {
    char characters[5] = {(char)(format >> 24), (char)(format >> 16), (char)(format >> 8), (char)format, 0};
    BOOL printable = YES;
    for (NSUInteger i = 0; i < 4; i++) if (characters[i] < 32 || characters[i] > 126) printable = NO;
    return printable ? [NSString stringWithFormat:@"%s (0x%08X)", characters, (unsigned int)format] :
        [NSString stringWithFormat:@"0x%08X", (unsigned int)format];
}

static BOOL SGARMatrixGetterMatches(Class cls, SEL selector) {
    Method method = class_getInstanceMethod(cls, selector);
    const char *actual = method ? method_getTypeEncoding(method) : NULL;
    // Clang omits vector elements from this matrix encoding. Avoid parsing it
    // through NSMethodSignature; the call itself uses the SDK's typed ABI.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wencode-type"
    const char *result = @encode(simd_float4x4);
#pragma clang diagnostic pop
    size_t length = strlen(result);
    if (!actual || strncmp(actual, result, length)) return NO;
    actual += length;
    while (*actual >= '0' && *actual <= '9') actual++;
    if (*actual++ != '@') return NO;
    while (*actual >= '0' && *actual <= '9') actual++;
    if (*actual++ != ':') return NO;
    while (*actual >= '0' && *actual <= '9') actual++;
    return *actual == '\0';
}

static IMP SGARReferenceObjectMethod(Class cls) {
    Method method = class_getInstanceMethod(cls, @selector(createReferenceObjectWithTransform:center:extent:completionHandler:));
    // The matrix elements and both SIMD arguments have no type text in this encoding.
    return method && !strcmp(method_getTypeEncoding(method), "v120@0:8{?=[4]}168096@?112") ? method_getImplementation(method) : NULL;
}

static NSString *SGARRayVectorText(ARRaycastQuery *ray, SEL selector) {
    Method method = class_getInstanceMethod(object_getClass(ray), selector);
    if (!method || strcmp(method_getTypeEncoding(method), "16@0:8")) return SGL(@"This reading method is not available.");
    simd_float3 vector = selector == @selector(origin) ? ray.origin : ray.direction;
    return [NSString stringWithFormat:@"%.9g, %.9g, %.9g", vector.x, vector.y, vector.z];
}

static NSString *SGARRayText(ARRaycastQuery *ray) {
    if (!ray) return SGL(@"No value");
    return [NSString stringWithFormat:@"%@\n%@  %@\n%@  %@", NSStringFromClass(object_getClass(ray)),
        SGL(@"Ray origin"), SGARRayVectorText(ray, @selector(origin)),
        SGL(@"Ray direction"), SGARRayVectorText(ray, @selector(direction))];
}

static BOOL SGARNamedAnchorConstructorMatches(Class cls) {
    Method method = class_getInstanceMethod(cls, @selector(initWithName:transform:));
    if (!method || method_getNumberOfArguments(method) != 4) return NO;
    // Read the matrix's encoded type without asking NSMethodSignature to
    // interpret the vector fields. The call below uses the SDK declaration.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wencode-type"
    const char *arguments[] = {@encode(id), @encode(SEL), @encode(id), @encode(simd_float4x4)};
#pragma clang diagnostic pop
    char *type = method_copyReturnType(method);
    BOOL matches = type && !strcmp(type, @encode(id));
    free(type);
    for (unsigned i = 0; matches && i < 4; i++) {
        type = method_copyArgumentType(method, i);
        matches = type && !strcmp(type, arguments[i]);
        free(type);
    }
    return matches;
}

static NSString *SGBlackSampleResult(BOOL black) {
    return SGL(black ? @"Sampled pixels match black. The full image was not checked." : @"Some sampled pixels differ from black.");
}

static NSString *SGBlackSampleText(CVPixelBufferRef image) {
    OSType format = CVPixelBufferGetPixelFormatType(image);
    BOOL bgra = format == kCVPixelFormatType_32BGRA;
    BOOL yuv = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
        format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    if (!bgra && !yuv) return SGL(@"This pixel format is not checked for black values.");
    CVReturn result = CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    if (result != kCVReturnSuccess)
        return [NSString stringWithFormat:SGL(@"The image could not be opened for pixel checks (%d)."), (int)result];
    BOOL readable = bgra ? !CVPixelBufferIsPlanar(image) : CVPixelBufferIsPlanar(image) && CVPixelBufferGetPlaneCount(image) == 2;
    BOOL black = YES;
    for (size_t plane = 0; readable && plane < (bgra ? 1 : 2); plane++) {
        size_t width = bgra ? CVPixelBufferGetWidth(image) : CVPixelBufferGetWidthOfPlane(image, plane);
        size_t height = bgra ? CVPixelBufferGetHeight(image) : CVPixelBufferGetHeightOfPlane(image, plane);
        size_t stride = bgra ? CVPixelBufferGetBytesPerRow(image) : CVPixelBufferGetBytesPerRowOfPlane(image, plane);
        const uint8_t *bytes = bgra ? CVPixelBufferGetBaseAddress(image) : CVPixelBufferGetBaseAddressOfPlane(image, plane);
        size_t components = bgra ? 4 : (plane == 0 ? 1 : 2);
        if (!bytes || !width || !height || stride < width * components) { readable = NO; break; }
        size_t columns[] = {0, width / 2, width - 1};
        size_t rows[] = {0, height / 2, height - 1};
        uint8_t expected = plane == 0 ? (format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 16 : 0) : 128;
        for (NSUInteger row = 0; row < 3; row++) {
            for (NSUInteger column = 0; column < 3; column++) {
                const uint8_t *pixel = bytes + rows[row] * stride + columns[column] * components;
                for (size_t component = 0; component < (bgra ? 3 : components); component++)
                    if (pixel[component] != expected) black = NO;
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    if (!readable) return SGL(@"The image pixels could not be read.");
    return SGBlackSampleResult(black);
}

enum { SGPhotoSampleSide = 3, SGPhotoSampleCount = SGPhotoSampleSide * SGPhotoSampleSide };

static BOOL SGReadPhotoSamplePixels(CGImageRef image, uint8_t pixels[SGPhotoSampleCount][4]) {
    memset(pixels, 0, SGPhotoSampleCount * sizeof(*pixels));
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    if (!colorSpace) return NO;
    CGContextRef context = CGBitmapContextCreate(pixels, SGPhotoSampleSide, SGPhotoSampleSide,
        8, SGPhotoSampleSide * sizeof(*pixels), colorSpace,
        kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(colorSpace);
    if (!context) return NO;
    CGContextSetInterpolationQuality(context, kCGInterpolationNone);
    CGContextDrawImage(context, CGRectMake(0, 0, SGPhotoSampleSide, SGPhotoSampleSide), image);
    CGContextRelease(context);
    // A transparent or untouched pixel is not a reading.
    for (size_t i = 0; i < SGPhotoSampleCount; i++) if (pixels[i][3] != 255) return NO;
    return YES;
}

static NSString *SGPhotoSampleText(CGImageRef image, BOOL checkVariation, BOOL *readable) {
    if (readable) *readable = NO;
    uint8_t pixels[SGPhotoSampleCount][4];
    if (!SGReadPhotoSamplePixels(image, pixels)) return SGL(@"The image pixels could not be read.");
    BOOL black = YES;
    BOOL varied = NO;
    for (size_t i = 0; i < SGPhotoSampleCount; i++) {
        if (pixels[i][0] || pixels[i][1] || pixels[i][2]) black = NO;
        if (checkVariation && memcmp(pixels[i], pixels[0], sizeof(pixels[i]))) varied = YES;
    }
    if (readable) *readable = YES;
    NSString *blackness = SGBlackSampleResult(black);
    if (!checkVariation) return blackness;
    NSString *variation = SGL(varied ? @"Sampled pixels have different colors." : @"Sampled pixels have the same color.");
    return [NSString stringWithFormat:@"%@\n%@", blackness, variation];
}

static NSString *SGARFrameReadingStatus(BOOL available) {
    return SGL(available ? @"No sample has been received in this check." : @"This reading method is not available.");
}

static NSString *SGARSurfaceHitCount(NSArray *hits) {
    return hits ? [@(hits.count) stringValue] : SGL(@"No value");
}

static NSString *SGARCameraGrainText(Class frameClass, ARFrame *frame) {
    SEL selector = NSSelectorFromString(@"cameraGrainIntensity");
    IMP getter = SGTypedProbeMethod(frameClass, selector, @encode(float), 0, NULL);
    if (!getter || !frame) return SGARFrameReadingStatus(getter != NULL);
    float intensity = ((float (*)(id, SEL))getter)(frame, selector);
    return [NSString stringWithFormat:@"%.9g", intensity];
}

static NSString *SGARWorldMappingText(Class frameClass, ARFrame *frame) {
    BOOL available = SGTypedProbeMethod(frameClass, @selector(worldMappingStatus), @encode(ARWorldMappingStatus), 0, NULL) != NULL;
    if (!available || !frame) return SGARFrameReadingStatus(available);
    ARWorldMappingStatus status = frame.worldMappingStatus;
    switch (status) {
        case ARWorldMappingStatusNotAvailable: return SGL(@"Unavailable");
        case ARWorldMappingStatusLimited: return SGL(@"Limited map coverage");
        case ARWorldMappingStatusExtending: return SGL(@"Mapping nearby");
        case ARWorldMappingStatusMapped: return SGL(@"Mapped");
    }
    return [@(status) stringValue];
}

static NSString *SGARLightReading(ARLightEstimate *estimate, SEL selector) {
    @try {
        IMP getter = SGTypedProbeMethod(object_getClass(estimate), selector, @encode(CGFloat), 0, NULL);
        if (!getter) return SGL(@"This reading method is not available.");
        return [NSString stringWithFormat:@"%.2f", ((CGFloat (*)(id, SEL))getter)(estimate, selector)];
    } @catch (NSException *exception) {
        return [NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name];
    }
}

static NSString *SGARHarmonicsText(NSData *data) {
    if (!data) return SGL(@"No value");
    // ARKit supplies three non-interleaved sets of nine Float32 coefficients.
    float rgb[3][9];
    if (data.length != sizeof(rgb))
        return [NSString localizedStringWithFormat:SGL(@"Expected 108 bytes, received %lu."), (unsigned long)data.length];
    [data getBytes:rgb length:sizeof(rgb)];
    NSUInteger nonzero = 0;
    for (NSUInteger channel = 0; channel < 3; channel++)
        for (NSUInteger term = 1; term < 9; term++)
            if (rgb[channel][term] != 0) nonzero++;
    return [NSString localizedStringWithFormat:SGL(@"RGB constant terms %.6g, %.6g, %.6g\nNonzero directional terms %lu / 24"),
        rgb[0][0], rgb[1][0], rgb[2][0], (unsigned long)nonzero];
}

static NSString *SGARLightText(ARLightEstimate *light) {
    if (!light) return SGL(@"No value");
    NSString *ambient = [NSString stringWithFormat:@"%@\n%@: %@\n%@: %@", NSStringFromClass(object_getClass(light)),
        SGL(@"Light level"), SGARLightReading(light, @selector(ambientIntensity)),
        SGL(@"Ambient color temperature (K)"), SGARLightReading(light, @selector(ambientColorTemperature))];
    if (![light isKindOfClass:NSClassFromString(@"ARDirectionalLightEstimate")]) return ambient;
    ARDirectionalLightEstimate *directional = (ARDirectionalLightEstimate *)light;
    simd_float3 v = directional.primaryLightDirection;
    return [NSString stringWithFormat:@"%@\n%@: %@\n%@: %.6g, %.6g, %.6g\n%@", ambient,
        SGL(@"Primary light intensity"), SGARLightReading(directional, @selector(primaryLightIntensity)),
        SGL(@"Primary light direction"), v.x, v.y, v.z, SGARHarmonicsText(directional.sphericalHarmonicsCoefficients)];
}

static NSString *SGAROptionalVisualText(ARFrame *frame) {
    NSArray *fields = @[
        @[@"Depth image", @"capturedDepthData", @NO],
        @[@"Feature points", @"rawFeaturePoints", @NO],
        @[@"Person mask", @"segmentationBuffer", @YES],
        @[@"Estimated depth image", @"estimatedDepthData", @YES],
        @[@"Scene depth", @"sceneDepth", @NO],
        @[@"Smoothed scene depth", @"smoothedSceneDepth", @NO]
    ];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    for (NSArray *field in fields) {
        SEL selector = NSSelectorFromString(field[1]);
        BOOL pixelBuffer = [field[2] boolValue];
        IMP getter = SGTypedProbeMethod(object_getClass(frame), selector, pixelBuffer ? @encode(CVPixelBufferRef) : @encode(id), 0, NULL);
        NSString *value;
        if (!getter) value = SGL(@"This reading method is not available.");
        else {
            BOOL present = pixelBuffer ? ((CVPixelBufferRef (*)(id, SEL))getter)(frame, selector) != NULL :
                ((id (*)(id, SEL))getter)(frame, selector) != nil;
            value = SGL(present ? @"Present" : @"Absent");
        }
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(field[0]), value]];
    }
    return [lines componentsJoinedByString:@"\n"];
}

static CVPixelBufferRef SGARSceneDepthMap(id depth) {
    if (!depth) return NULL;
    SEL selector = @selector(depthMap);
    IMP getter = SGTypedProbeMethod(object_getClass(depth), selector, @encode(CVPixelBufferRef), 0, NULL);
    return getter ? ((CVPixelBufferRef (*)(id, SEL))getter)(depth, selector) : NULL;
}

static id SGProbeReadField(id object, NSString *key, BOOL *defined) {
    @try {
        *defined = YES;
        return [object valueForKey:key];
    } @catch (NSException *exception) {
        if (![exception.name isEqualToString:NSUndefinedKeyException]) @throw;
        *defined = NO;
        return nil;
    }
}

static NSString *SGProbeFieldStatus(id value, BOOL defined, id saved) {
    if (!defined) return SGL(@"Undefined key");
    if (!value) return SGL(@"No value");
    if (!saved) return SGL(@"Present");
    return SGL(value == saved ? @"Same as the saved object" : @"Different from the saved object");
}

static id SGPhotoReadBacking(AVCapturePhoto *photo, BOOL *defined) {
    id backing = SGProbeReadField(photo, @"internal", defined);
    return *defined ? backing : SGProbeReadField(photo, @"_internal", defined);
}

static AVDepthData *SGPhotoReadDepth(AVCapturePhoto *photo, BOOL *available) {
    IMP getter = SGTypedProbeMethod(object_getClass(photo), @selector(depthData), @encode(id), 0, NULL);
    *available = getter != NULL;
    return getter ? ((AVDepthData *(*)(id, SEL))getter)(photo, @selector(depthData)) : nil;
}

static NSString *SGARSceneDepthText(id depth, CVPixelBufferRef map, SGDepthPixelCounts pixels) {
    NSString *size = map ? [NSString stringWithFormat:@"%zu × %zu", CVPixelBufferGetWidth(map), CVPixelBufferGetHeight(map)] : SGL(@"No value");
    NSString *unreadable = SGL(map ? @"These depth pixels could not be checked." : @"No value");
    NSString *valid = pixels.sampled ? [NSString stringWithFormat:@"%zu / %zu", pixels.valid, pixels.sampled] : unreadable;
    NSString *undefined = pixels.sampled ? [NSString stringWithFormat:@"%zu / %zu", pixels.undefined, pixels.sampled] : unreadable;
    SEL selector = @selector(confidenceMap);
    IMP getter = SGTypedProbeMethod(object_getClass(depth), selector, @encode(CVPixelBufferRef), 0, NULL);
    CVPixelBufferRef confidence = getter ? ((CVPixelBufferRef (*)(id, SEL))getter)(depth, selector) : NULL;
    NSString *confidenceText = confidence ? [NSString stringWithFormat:@"%zu × %zu", CVPixelBufferGetWidth(confidence), CVPixelBufferGetHeight(confidence)] :
        SGL(getter ? @"No value" : @"This reading method is not available.");
    return [NSString stringWithFormat:@"%@: %@\n%@: %@\n%@: %@\n%@: %@",
        SGL(@"Depth map"), size, SGL(@"Valid depth samples"), valid, SGL(@"Undefined depth samples"), undefined,
        SGL(@"Confidence map"), confidenceText];
}

static NSString * const SGOwnedRegionsKey = @"OwnedCircularRegions";
static NSString * const SGOwnedVisitMonitoringKey = @"OwnedVisitMonitoring";
static NSString * const SGCheckMonitorName = @"ReverieCheckArea";
static NSString * const SGCheckConditionIdentifier = @"ReverieCheckCircle";
// The framework allows one open request per name. This also covers a request
// started on a page that was closed before its completion was delivered.
static BOOL SGCheckMonitorOpening;

static BOOL SGVisitDataMethodsAvailable(Class cls) {
    return SGTypedProbeMethod(cls, @selector(coordinate), @encode(CLLocationCoordinate2D), 0, NULL) &&
        SGTypedProbeMethod(cls, @selector(horizontalAccuracy), @encode(CLLocationAccuracy), 0, NULL) &&
        SGTypedProbeMethod(cls, @selector(arrivalDate), @encode(id), 0, NULL) &&
        SGTypedProbeMethod(cls, @selector(departureDate), @encode(id), 0, NULL);
}

static NSString *SGVisitReadingText(CLVisit *visit, SGVisitDates *dates) {
    if (!SGVisitDataMethodsAvailable(object_getClass(visit))) return nil;
    NSDate *arrival = visit.arrivalDate;
    if (dates) dates->arrival = arrival;
    NSDate *departure = visit.departureDate;
    if (dates) dates->departure = departure;
    NSString *arrivalText = [arrival isEqualToDate:NSDate.distantPast] ? SGL(@"Arrival time unavailable") : SGDateText(arrival);
    NSString *departureText = [departure isEqualToDate:NSDate.distantFuture] ? SGL(@"Has not left yet") : SGDateText(departure);
    CLLocationCoordinate2D coordinate = visit.coordinate;
    if (!CLLocationCoordinate2DIsValid(coordinate) || visit.horizontalAccuracy < 0) return SGL(@"No value");
    return [NSString stringWithFormat:@"%.7f, %.7f\n%@: %.2f m\n%@: %@\n%@: %@",
        coordinate.latitude, coordinate.longitude, SGL(@"Accuracy"), visit.horizontalAccuracy,
        SGL(@"Arrival time"), arrivalText, SGL(@"Departure time"), departureText];
}

static NSString *SGVisitDateMatch(NSDate *original, NSDate *other) {
    if (![original isKindOfClass:NSDate.class] || ![other isKindOfClass:NSDate.class]) return SGL(@"Cannot compare");
    return [original isEqualToDate:other] ? SGL(@"Exact match") : SGL(@"Different");
}

typedef id (*SGRegionInitFunction)(id __attribute__((ns_consumed)), SEL, CLLocationCoordinate2D, CLLocationDistance, NSString *) __attribute__((ns_returns_retained));

static const CLLocationDistance SGCheckRegionRadius = 500;
static const CLLocationDistance SGCheckReplacementRegionRadius = 750;

static CLRegion *SGCheckRegion(NSString *identifier, CLLocationDistance radius) {
    Class cls = NSClassFromString(@"CLCircularRegion");
    SEL selector = @selector(initWithCenter:radius:identifier:);
    const char *arguments[] = {@encode(CLLocationCoordinate2D), @encode(CLLocationDistance), @encode(id)};
    IMP init = SGTypedProbeMethod(cls, selector, @encode(id), 3, arguments);
    if (!init) return nil;
    CLRegion *region = ((SGRegionInitFunction)init)([cls alloc], selector,
        CLLocationCoordinate2DMake(38.8977, -77.0365), radius, identifier);
    if ([region isKindOfClass:CLCircularRegion.class]) {
        ((CLCircularRegion *)region).notifyOnEntry = YES;
        ((CLCircularRegion *)region).notifyOnExit = YES;
    }
    return region;
}

typedef id (*SGConditionInitFunction)(id __attribute__((ns_consumed)), SEL, CLLocationCoordinate2D, CLLocationDistance) __attribute__((ns_returns_retained));

static id SGConditionObject(id object, SEL selector) {
    IMP getter = SGTypedProbeMethod(object_getClass(object), selector, @encode(id), 0, NULL);
    return getter ? ((id (*)(id, SEL))getter)(object, selector) : nil;
}

static NSArray *SGConditionIdentifiers(id monitor) {
    id identifiers = SGConditionObject(monitor, NSSelectorFromString(@"monitoredIdentifiers"));
    return [identifiers isKindOfClass:NSArray.class] ? identifiers : nil;
}

static BOOL SGRequestCheckConditionRemoval(id monitor) {
    SEL removeSelector = NSSelectorFromString(@"removeConditionFromMonitoringWithIdentifier:");
    const char *arguments[] = {@encode(id)};
    IMP remove = SGTypedProbeMethod(object_getClass(monitor), removeSelector, @encode(void), 1, arguments);
    if (!remove) return NO;
    ((void (*)(id, SEL, id))remove)(monitor, removeSelector, SGCheckConditionIdentifier);
    return YES;
}

static NSString *SGConditionEventState(id event) {
    SEL stateSelector = NSSelectorFromString(@"state");
    // CLMonitoringState is defined as NSUInteger in CLMonitoringEvent.h.
    IMP state = SGTypedProbeMethod(object_getClass(event), stateSelector, @encode(NSUInteger), 0, NULL);
    if (!state) return SGL(@"No value");
    NSUInteger value = ((NSUInteger (*)(id, SEL))state)(event, stateSelector);
    switch (value) {
        case 0: return SGL(@"Area state unknown");
        case 1: return SGL(@"Inside the area");
        case 2: return SGL(@"Outside the area");
        case 3: return SGL(@"Area is no longer monitored");
        default: return [@(value) stringValue];
    }
}

static NSString *SGActivityText(CMMotionActivity *activity) {
    if (!activity) return SGL(@"No value");
    NSArray *confidence = @[@"Low", @"Medium", @"High"];
    NSString *certainty = activity.confidence < confidence.count ? SGL(confidence[activity.confidence]) : [@(activity.confidence) stringValue];
    return [NSString stringWithFormat:@"%@: %@\n%@: %@\n%@: %@\n%@: %@\n%@: %@\n%@: %@\n%@: %@\n%@: %@",
        SGL(@"Activity began"), SGDateText(activity.startDate),
        SGL(@"Confidence"), certainty,
        SGL(@"Still"), SGL(activity.stationary ? @"Yes" : @"No"),
        SGL(@"Walking"), SGL(activity.walking ? @"Yes" : @"No"),
        SGL(@"Running on foot"), SGL(activity.running ? @"Yes" : @"No"),
        SGL(@"Cycling"), SGL(activity.cycling ? @"Yes" : @"No"),
        SGL(@"In a vehicle"), SGL(activity.automotive ? @"Yes" : @"No"),
        SGL(@"Unknown activity"), SGL(activity.unknown ? @"Yes" : @"No")];
}

NSArray<NSDictionary *> *SGProbeCatalog(void) {
    return @[
        @{@"id":@"battery", @"title":@"Battery", @"note":@"Read the battery level and charging state."},
        @{@"id":@"brightness", @"title":@"Screen brightness", @"note":@"Read the main screen’s brightness and count change notices. This check does not adjust brightness."},
        @{@"id":@"orientation", @"title":@"Device position", @"note":@"Turn or tilt the device to compare its position with the change notices."},
        @{@"id":@"proximity", @"title":@"Near and far", @"note":@"The screen may turn off while an object is close to the device."},
        @{@"id":@"proximity-legacy", @"title":@"Near and far — older method", @"note":@"The screen may turn off while an object is close to the device."},
        @{@"id":@"thermal", @"title":@"Heat level", @"note":@"Read the heat level reported to this app. This is not a temperature measurement."},
        @{@"id":@"lowPower", @"title":@"Low Power Mode", @"note":@"Read the Low Power Mode state reported to this app."},
        @{@"id":@"accel", @"title":@"Acceleration — updates", @"note":@"Receive acceleration readings as they arrive."},
        @{@"id":@"accel-poll", @"title":@"Acceleration — repeated reads", @"note":@"Read the latest acceleration value repeatedly."},
        @{@"id":@"accel-repeat-start", @"title":@"Acceleration — repeat queued start", @"note":@"Start with updates held in a first queue. Start again on a second queue, then release the first after the second receives a reading."},
        @{@"id":@"legacy-acceleration", @"title":@"Acceleration — older method", @"note":@"Receive acceleration through an older method, including updates with unchanged values."},
        @{@"id":@"gyro", @"title":@"Rotation — updates", @"note":@"Read how quickly the device turns."},
        @{@"id":@"gyro-poll", @"title":@"Rotation — repeated reads", @"note":@"Turn the device while the check reads its latest rotation rate."},
        @{@"id":@"magnetic", @"title":@"Magnetic field", @"note":@"Read the magnetic field around the device."},
        @{@"id":@"motion", @"title":@"Motion and attitude", @"note":@"Read attitude, gravity, and movement together. To compare two readings, switch apps briefly to pause, read the saved reading again, then tap Start."},
        @{@"id":@"motion-repeat-start", @"title":@"Motion — change reference frame", @"note":@"Hold the first motion updates, then start again with a different reference frame. Release the first queue after a reading arrives in the second frame."},
        @{@"id":@"steps", @"title":@"Steps — updates", @"note":@"Receive step counts while this page is open."},
        @{@"id":@"steps-history", @"title":@"Steps — recent history", @"note":@"Read the last hour of step counts."},
        @{@"id":@"steps-events", @"title":@"Walking — pause and resume", @"note":@"Wait for the system to report when walking pauses or resumes. An event may not arrive while this page is open."},
        @{@"id":@"stepcounter", @"title":@"Older step counter — updates", @"note":@"Use the older step-counting method with a 10-step update threshold."},
        @{@"id":@"stepcounter-history", @"title":@"Older step counter — recent history", @"note":@"Read the last hour using the older step-counting method."},
        @{@"id":@"activity", @"title":@"Activity", @"note":@"Read whether the device is still, walking, running, or travelling."},
        @{@"id":@"activity-history", @"title":@"Activity — recent history", @"note":@"Read activity changes from the last hour."},
        @{@"id":@"altitude", @"title":@"Height and air pressure", @"note":@"Read changes in height and the air pressure."},
        @{@"id":@"altitude-absolute", @"title":@"Height above sea level", @"note":@"Read height above sea level when this reading method is available."},
        @{@"id":@"ambient-pressure-raw", @"title":@"Pressure and temperature — raw updates", @"note":@"Wait up to 15 seconds for raw pressure and temperature updates."},
        @{@"id":@"ambient-pressure-raw-poll", @"title":@"Pressure and temperature — raw polling", @"note":@"Read the latest raw pressure and temperature for up to 15 seconds. Repeated timestamps count once."},
        @{@"id":@"ambient-pressure-compensated", @"title":@"Pressure and temperature — compensated updates", @"note":@"Wait up to 15 seconds for compensated pressure and temperature updates."},
        @{@"id":@"ambient-pressure-compensated-poll", @"title":@"Pressure and temperature — compensated polling", @"note":@"Read the latest compensated pressure and temperature for up to 15 seconds. Repeated timestamps count once."},
        @{@"id":@"headphones", @"title":@"Headphone movement — updates", @"note":@"Requires headphones that provide motion readings."},
        @{@"id":@"headphones-poll", @"title":@"Headphone movement — repeated reads", @"note":@"Read the latest headphone motion value repeatedly."},
        @{@"id":@"location", @"title":@"Location — updates", @"note":@"Receive coordinates while this page is open."},
        @{@"id":@"location-legacy", @"title":@"Location — older updates", @"note":@"Use an older location update method to read the current and previous locations."},
        @{@"id":@"location-live", @"title":@"Location — another update method", @"note":@"Receive coordinates through a separate location method. A stationary notice describes possible pauses. Waiting or an empty result does not confirm protection."},
        @{@"id":@"location-once", @"title":@"Location — one reading", @"note":@"Ask for one location reading."},
        @{@"id":@"location-map", @"title":@"Location — map", @"note":@"Allow location access first. Check the position a map receives and the position it reports to the app."},
        @{@"id":@"location-significant", @"title":@"Location — significant changes", @"note":@"Watch for larger location changes while this page is open."},
        @{@"id":@"location-visits", @"title":@"Location — visits", @"note":@"Wait for arrival and departure records. Stop only requests an end to monitoring. Force-quitting can leave monitoring enabled. Returning here requests a stop."},
        @{@"id":@"region-state", @"title":@"Area — state query", @"note":@"Ask whether the app is inside a 500 m circle around the White House. This does not register an area."},
        @{@"id":@"region-monitor", @"title":@"Area — monitoring", @"note":@"Register a 500 m circle around the White House while this page is open. Stop requests removal; leaving the app cannot guarantee immediate removal."},
        @{@"id":@"location-condition", @"title":@"Area — condition monitoring",
            @"note":@"Allow location access first. Start monitors a 500 m circle around the White House. Wait for an area event with original readings, then change the setting and return to read the condition again. Monitoring stays active while you switch apps. Stop requests removal. If the app closes unexpectedly, start this check again to request removal of the previous registration."},
        @{@"id":@"heading", @"title":@"Compass", @"note":@"Read the direction the device is pointing."},
        @{@"id":@"web-sensors", @"title":@"Web page — location and motion",
            @"note":@"Check the location, movement, and direction that a web page receives."},
        @{@"id":@"recorder", @"title":@"Sound — recording", @"note":@"The recording stays on this device and is deleted when the check stops."},
        @{@"id":@"engine", @"title":@"Sound — audio engine", @"note":@"Read sound levels without keeping a recording."},
        @{@"id":@"engine-input", @"title":@"Sound — audio engine input", @"note":@"Compare sound readings from the engine and its input. No recording is kept."},
        @{@"id":@"engine-sink", @"title":@"Sound — audio engine receiver", @"note":@"Silence pauses audio input for this receiver. Switch back to Original Readings and start the check again to resume. This check keeps no recording."},
        @{@"id":@"engine-mixed", @"title":@"Sound — microphone and playback", @"note":@"Allow microphone access and run this 15-second check. A quiet tone may play. For the first run, confirm in Connection that Reverie is not loaded and check that both readings show nonzero samples. Missing playback makes the comparison inconclusive."},
        @{@"id":@"engine-muted-speech", @"title":@"Sound — speech activity", @"note":@"Allow microphone access, then speak and pause during the 15-second check. Compare with an original run that reported speech activity. Only event counts are shown."},
        @{@"id":@"capture-audio", @"title":@"Sound — capture session", @"note":@"Read sound samples and channel levels without keeping a recording. You can also see the levels of the first channel found during this check."},
        @{@"id":@"replaykit-microphone", @"title":@"Sound — screen capture", @"note":@"Allow microphone access first. The system may also ask to start screen capture. Only sample counts and the silence check are shown. No images or audio are kept."},
        @{@"id":@"screencapturekit-microphone", @"title":@"Sound — newer screen capture", @"note":@"Share this app in the system picker and turn on the microphone for the sound check. Only sample counts and the silence check are shown."},
        @{@"id":@"screencapturekit-recording", @"title":@"Sound — screen capture recording", @"note":@"Share only this app and select the microphone in the system picker. The check records about four seconds with app audio off and deletes the temporary recording after checking it."},
        @{@"id":@"screencapturekit-clip", @"title":@"Sound — screen capture clip", @"note":@"Share only this app and select the microphone in the system picker. The check makes a new capture, inspects its last three seconds with app audio off, and deletes the temporary clip."},
        @{@"id":@"replaykit-recording-file", @"title":@"Sound — screen recording file", @"note":@"Allow microphone access first. This check records about four seconds and deletes the app’s copy after checking it. iOS may keep a temporary copy."},
        @{@"id":@"remoteio", @"title":@"Sound — direct input", @"note":@"Read sound through a separate live-input path."},
        @{@"id":@"remoteio-async", @"title":@"Sound — asynchronous direct input", @"note":@"Open the same microphone input asynchronously. Only sample counts and silence results are shown."},
        @{@"id":@"remoteio-notify", @"title":@"Sound — input read notifications", @"note":@"Check the notifications sent before and after reading sound. No recording is kept."},
        @{@"id":@"audio-unit", @"title":@"Sound — another direct input", @"note":@"Read sound through another live-input method. No recording is kept."},
        @{@"id":@"audio-queue", @"title":@"Sound — Audio Queue", @"note":@"Prepare the input queue or start checking sound. The system may ask for microphone permission. No recording is kept."},
        @{@"id":@"audio-queue-dispatch", @"title":@"Sound — Audio Queue dispatch", @"note":@"Prepare the input queue or start checking sound. The system may ask for microphone permission. No recording is kept."},
        @{@"id":@"audio-queue-tap", @"title":@"Sound — Audio Queue processing tap", @"note":@"Check sound as it passes through Audio Queue. No recording is kept."},
        @{@"id":@"audio-queue-siphon", @"title":@"Sound — Audio Queue read-only tap", @"note":@"Check sound through a read-only Audio Queue tap. No recording is kept."},
        @{@"id":@"camera", @"title":@"Camera — video frames", @"note":@"Count camera frames without keeping photos or video."},
        @{@"id":@"camera-bgra", @"title":@"Camera — BGRA video frames", @"note":@"Request BGRA video frames if the camera offers them. No images are saved."},
        @{@"id":@"camera-preview", @"title":@"Camera — live preview", @"note":@"View live camera video without saving it. Change the light or move an object in front of the camera to check the picture and scene change notices."},
        @{@"id":@"camera-pressure", @"title":@"Camera — operating status", @"note":@"Allow camera access, then start with original readings. The first usable status stays in memory. After changing the heat level setting, return to compare the latest and saved readings."},
        @{@"id":@"camera-preview-frames", @"title":@"Camera — preview and video frames", @"note":@"View the preview and check the frames received at the same time. No images are saved."},
        @{@"id":@"camera-movie", @"title":@"Camera — short movie", @"note":@"Record a short video without sound and check one frame. The temporary file is deleted after the check."},
        @{@"id":@"photo", @"title":@"Camera — one photo", @"note":@"Request one JPEG photo and inspect it in memory. Nothing is saved. Waiting does not confirm a photo, and Stop does not cancel a request already sent."},
        @{@"id":@"photo-mattes", @"title":@"Camera — photo depth and masks", @"note":@"Allow camera access, aim the front camera at a nearby subject in good light, and tap Start. One photo stays in memory for rereading depth and masks. No photo is written to a file."},
        @{@"id":@"camera-picker", @"title":@"Camera — system photo", @"note":@"Allow camera access, then tap Start. Take one photo of a well-lit object and tap Use Photo. The check shows the image size and whether sampled pixels are black. No photo is kept."},
        @{@"id":@"camera-picker-video", @"title":@"Camera — system video picker", @"note":@"Allow camera access, then tap Start. When the video camera opens, tap Cancel without recording."},
        @{@"id":@"camera-document", @"title":@"Camera — document scan", @"note":@"Scan one sheet with a bold mark and no personal information, then tap Save in the scanner. You can reread that scan or test exporting it to a temporary destination in this app. The export check deletes its copy."},
        @{@"id":@"live-photo-audio", @"title":@"Camera — Live Photo sound", @"note":@"Allow camera and microphone access before starting. This check counts the video and audio tracks in a Live Photo’s temporary clip, then deletes it."},
        @{@"id":@"photo-legacy", @"title":@"Camera — one photo (older method)", @"note":@"Take one JPEG photo through an older camera method. Nothing is saved. Stop does not cancel a photo already requested."},
        @{@"id":@"photo-legacy-bracket", @"title":@"Camera — exposure bracket (older method)", @"note":@"Allow camera access, then request two photos at different exposures. Only the counts and errors are shown."},
        @{@"id":@"camera-depth", @"title":@"Camera — depth readings", @"note":@"Allow camera access, leave some space in front of the lens, and start with original readings. The first depth map stays in memory. Switch to Settings to pause and change protection, then return to read it again."},
        @{@"id":@"camera-metadata", @"title":@"Camera — detected objects", @"note":@"Subscribe to the detection types offered by this camera. Show only types and counts, without saving images or reading recognized contents. Waiting alone does not confirm a reading."},
        @{@"id":@"camera-metadata-sync", @"title":@"Camera — synchronized detections", @"note":@"Receive video and object detections together. Check image details and a few pixels. The first group with an image or detection is kept in memory for another reading. Nothing is written to a file."},
        @{@"id":@"camera-metadata-sync-no-input", @"title":@"Camera — synchronized output only", @"note":@"Check synchronized output without opening the camera. Start does not request camera access. Original mode may reject this setup or produce no updates. No images are kept."},
        @{@"id":@"camera-metadata-sync-audio-no-input", @"title":@"Camera and sound — synchronized output only", @"note":@"Check video, detected objects, and sound together without opening the camera or microphone. Also look for a depth entry if the session supports it. Original mode may reject this setup or produce no updates. No images or audio are kept."},
        @{@"id":@"camera-metadata-sync-camera-only", @"title":@"Camera and sound — camera input only", @"note":@"Allow camera access before starting. The microphone stays closed. The first group with an image, sound, or detection is kept in memory for another reading. Nothing is written to a file."},
        @{@"id":@"bluetooth", @"title":@"Nearby Bluetooth devices", @"note":@"Scan for nearby devices. Tap Stop to end the scan."},
        @{@"id":@"bluetooth-values", @"title":@"Bluetooth readings", @"note":@"Requires a selected device. This example is not yet available."},
        @{@"id":@"wifi", @"title":@"Current Wi-Fi", @"note":@"Read the current network name if access is allowed."},
        @{@"id":@"wifi-fetch", @"title":@"Current Wi-Fi — network details", @"note":@"Read the network name, access point address, and security type returned to this app."},
        @{@"id":@"cellular", @"title":@"Cellular details", @"note":@"Read carrier, line, and network type information, and wait for changes. This check does not change your connection."},
        @{@"id":@"network", @"title":@"Network connection", @"note":@"See the connection status and network types reported by the system. The latest reading stays on this page for comparison."},
        @{@"id":@"nfc", @"title":@"NFC tag", @"note":@"Requires a supported device and permission to read tags."},
        @{@"id":@"ar", @"title":@"Camera movement and light", @"note":@"Check camera motion, light, and a few image pixels. After starting, you can also look for surfaces or request a map. No images or maps are kept."},
        @{@"id":@"ar-audio", @"title":@"AR — microphone", @"note":@"Allow camera and microphone access. Start the check and speak to see whether sound reaches the AR session. The check keeps only counts and reading details."},
        @{@"id":@"ar-anchors", @"title":@"AR — plane detection", @"note":@"Move the camera slowly over a table or floor. Compare the plane and marker counts in frames and events. You can remove the marker once it appears. No images are kept."},
        @{@"id":@"ar-view-surfaces", @"title":@"AR — surfaces in a view", @"note":@"Move slowly over a nearby surface to see plane events. Aim at the surface and tap Find surfaces or Check preview pixels. Tap Remove check marker after a marker appears under Anchors added. No images are kept."},
        @{@"id":@"ar-face-depth", @"title":@"AR — face depth", @"note":@"Check front-camera depth, its capture time, and directional lighting. A directional light estimate is held in memory for comparison. Images and face geometry are not saved."},
        @{@"id":@"ar-scene-depth", @"title":@"AR — scene depth", @"note":@"Allow camera access, then start with original readings. The first usable depth reading stays in memory. Switch to Settings to pause and change protection, then return to read it again."},
        @{@"id":@"ar-smoothed-scene-depth", @"title":@"AR — smoothed scene depth", @"note":@"Allow camera access, then start with original readings. The first usable depth reading stays in memory. Switch to Settings to pause and change protection, then return to read it again."},
        @{@"id":@"ar-environment", @"title":@"AR — environment textures", @"note":@"Count the lighting probes and how many have a texture. No images are kept."},
        @{@"id":@"ar-reference-object", @"title":@"AR — object scanning", @"note":@"Allow camera access and tap Start. Move slowly around a small textured object. Then aim at it from about 35 cm away and tap Request scan result. No scans are saved."},
        @{@"id":@"controller", @"title":@"Controller movement", @"note":@"Requires a connected controller that provides motion readings."},
        @{@"id":@"home", @"title":@"Home readings", @"note":@"Read available home accessory values without changing accessories."},
        @{@"id":@"health", @"title":@"Heart-rate history", @"note":@"Read the latest saved heart-rate reading if access is allowed."},
        @{@"id":@"recorded-motion", @"title":@"Recorded movement — last five minutes", @"note":@"Read the last five minutes of saved acceleration without starting a recording. New samples can take up to three minutes to appear."},
        @{@"id":@"recorded-motion-request", @"title":@"Movement — recording request", @"note":@"Request 10 seconds of acceleration recording. Stop and leaving this page cannot cancel a submitted request. The system may keep recordings for up to three days."},
        @{@"id":@"research", @"title":@"Research readings", @"note":@"Read one hour of saved ambient light readings from more than a day ago, without starting recording. Research access may be required. Empty results alone do not confirm protection."},
        @{@"id":@"research-devices", @"title":@"Research devices", @"note":@"Count devices with saved ambient light readings."},
        @{@"id":@"nearby", @"title":@"Nearby distance", @"note":@"This example needs a compatible peer and is not yet available."}
    ];
}

typedef struct {
    AudioUnit unit;
    Float32 *samples;
    UInt32 capacity;
    _Atomic(uint64_t) frames;
    _Atomic(uint64_t) peakSample;
    _Atomic(uint64_t) inputCallbacks;
    _Atomic(uint64_t) renderFailures;
    _Atomic(int32_t) lastRenderError;
    _Atomic(BOOL) capacityExceeded;
    _Atomic(uint64_t) remoteIOInterval;
    BOOL renderNotifyRegistered;
    _Atomic(uint64_t) preRenderNotifications;
    _Atomic(uint64_t) postRenderNotifications;
    _Atomic(uint64_t) postRenderInterval;
} SGInputState;

static BOOL SGAudioBytesAreZero(const char *bytes, size_t count) {
    for (size_t i = 0; i < count; i++) if (bytes[i] != 0) return NO;
    return YES;
}

static UInt32 SGAudioQueueTapSampleBytes(AudioStreamBasicDescription format);
static BOOL SGAudioQueueTapSamplesAreZero(const char *data, size_t samples, UInt32 sampleBytes, BOOL floatingPoint);

static UInt32 SGInspectPCMFrames(const AudioStreamBasicDescription *format, UInt32 sampleBytes,
                                const AudioBufferList *buffers, UInt32 frames, BOOL *nonzero) {
    if (!sampleBytes || !buffers) return 0;
    BOOL planar = (format->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    UInt32 expectedBuffers = planar ? format->mChannelsPerFrame : 1;
    UInt32 samplesPerFrame = planar ? 1 : format->mChannelsPerFrame;
    if (buffers->mNumberBuffers != expectedBuffers) return 0;
    for (UInt32 i = 0; frames && i < expectedBuffers; i++) {
        const AudioBuffer *buffer = &buffers->mBuffers[i];
        frames = buffer->mData && buffer->mNumberChannels == samplesPerFrame ?
            MIN(frames, buffer->mDataByteSize / format->mBytesPerFrame) : 0;
    }
    if (!frames) return 0;
    BOOL floatingPoint = (format->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    for (UInt32 i = 0; i < expectedBuffers; i++) {
        if (SGAudioQueueTapSamplesAreZero(buffers->mBuffers[i].mData, (size_t)frames * samplesPerFrame,
            sampleBytes, floatingPoint)) continue;
        *nonzero = YES;
        break;
    }
    return frames;
}

@interface SGAudioCheckStorage : NSObject {
@public
    AudioStreamBasicDescription format;
    UInt32 sampleBytes;
    _Atomic(uint64_t) callbacks, frames, checkedFrames;
    _Atomic(bool) nonzero;
}
@end

@implementation SGAudioCheckStorage
@end

static SGAudioCheckStorage *SGMakeAudioCheckStorage(AVAudioFormat *audioFormat) {
    SGAudioCheckStorage *storage = [SGAudioCheckStorage new];
    const AudioStreamBasicDescription *description = audioFormat.streamDescription;
    if (description) storage->format = *description;
    storage->sampleBytes = SGAudioQueueTapSampleBytes(storage->format);
    atomic_init(&storage->callbacks, 0);
    atomic_init(&storage->frames, 0);
    atomic_init(&storage->checkedFrames, 0);
    atomic_init(&storage->nonzero, false);
    return storage;
}

static void SGCountCheckedAudio(SGAudioCheckStorage *storage, const AudioBufferList *buffers, AVAudioFrameCount frames) {
    atomic_fetch_add_explicit(&storage->callbacks, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&storage->frames, frames, memory_order_relaxed);
    BOOL nonzero = NO;
    UInt32 checked = SGInspectPCMFrames(&storage->format, storage->sampleBytes, buffers, frames, &nonzero);
    if (nonzero) atomic_store_explicit(&storage->nonzero, true, memory_order_relaxed);
    if (checked) atomic_fetch_add_explicit(&storage->checkedFrames, checked, memory_order_release);
}

static NSString *SGMixedAudioReading(SGAudioCheckStorage *storage) {
    uint64_t callbacks = atomic_load_explicit(&storage->callbacks, memory_order_relaxed);
    uint64_t frames = atomic_load_explicit(&storage->frames, memory_order_relaxed);
    uint64_t checked = atomic_load_explicit(&storage->checkedFrames, memory_order_acquire);
    BOOL nonzero = atomic_load_explicit(&storage->nonzero, memory_order_relaxed);
    NSString *result;
    if (checked) result = nonzero ? @"The samples received include a nonzero value." : @"All checked samples are zero.";
    else if (!frames) result = @"No sound samples were returned.";
    else result = @"No audio samples could be checked.";
    return [NSString localizedStringWithFormat:SGL(@"%llu callbacks, %llu frames received, %llu checked\n%@"),
        (unsigned long long)callbacks, (unsigned long long)frames, (unsigned long long)checked, SGL(result)];
}

@interface SGMutedSpeechCounts : NSObject {
@public
    _Atomic(uint64_t) started, ended, other;
}
@end

@implementation SGMutedSpeechCounts
@end

static NSString *SGPCMSilenceText(CMSampleBufferRef sample, const AudioStreamBasicDescription *format, CMItemCount frames) {
    AudioFormatFlags flags = format->mFormatFlags;
    UInt32 sampleBytes = SGAudioQueueTapSampleBytes(*format);
    size_t frameSize = format->mBytesPerFrame;
    if (!sampleBytes || (flags & kAudioFormatFlagIsNonInterleaved)) {
        return SGL(@"Silence check is unavailable for this audio format.");
    }
    CMBlockBufferRef data = CMSampleBufferGetDataBuffer(sample);
    if (!data || frames <= 0 || !CMSampleBufferDataIsReady(sample)) return SGL(@"No audio samples could be checked.");
    char bytes[4096];
    size_t checkedFrames = MIN((size_t)frames, sizeof(bytes) / frameSize);
    size_t byteCount = checkedFrames * frameSize;
    if (!byteCount || CMBlockBufferCopyDataBytes(data, 0, byteCount, bytes) != kCMBlockBufferNoErr) {
        return SGL(@"No audio samples could be checked.");
    }
    BOOL zero = SGAudioQueueTapSamplesAreZero(bytes, byteCount / sampleBytes, sampleBytes, flags & kAudioFormatFlagIsFloat);
    return [NSString stringWithFormat:SGL(zero ?
        @"First %zu audio frames: all samples are zero." : @"First %zu audio frames contain a nonzero sample."), checkedFrames];
}

static UInt32 SGInspectAudioSamplePCM(CMSampleBufferRef sample, const AudioStreamBasicDescription *format,
    UInt32 sampleBytes, UInt32 frames, BOOL *nonzero) {
    const UInt32 bufferCount = format->mFormatFlags & kAudioFormatFlagIsNonInterleaved ? format->mChannelsPerFrame : 1;
    const size_t listSize = offsetof(AudioBufferList, mBuffers) + (size_t)bufferCount * sizeof(AudioBuffer);
    AudioBufferList *buffers = malloc(listSize);
    if (!buffers) return 0;
    CMBlockBufferRef data = NULL;
    OSStatus status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, NULL, buffers, listSize,
        kCFAllocatorDefault, kCFAllocatorDefault, 0, &data);
    UInt32 checked = status == noErr ? SGInspectPCMFrames(format, sampleBytes, buffers, frames, nonzero) : 0;
    if (data) CFRelease(data);
    free(buffers);
    return checked;
}

typedef struct {
    uint64_t callbacks, frames, checkedFrames;
    BOOL nonzero, unsupportedFormat;
} SGARAudioCounts;

static NSString *SGAudioFormatText(const AudioStreamBasicDescription *format) {
    if (format->mFormatID != kAudioFormatLinearPCM)
        return [NSString stringWithFormat:SGL(@"Other audio format (0x%08X)"), format->mFormatID];
    AudioFormatFlags flags = format->mFormatFlags;
    NSString *kind = SGL(flags & kAudioFormatFlagIsFloat ? @"floating point" :
        (flags & kAudioFormatFlagIsSignedInteger ? @"signed integer" : @"unsigned integer"));
    return [NSString localizedStringWithFormat:SGL(@"%u-bit PCM (%@)"), format->mBitsPerChannel, kind];
}

static BOOL SGReadSynchronizedTime(id entry, CMTime *time) {
    IMP method = SGTypedProbeMethod(object_getClass(entry), @selector(timestamp), @encode(CMTime), 0, NULL);
    if (!method) return NO;
    *time = ((CMTime (*)(id, SEL))method)(entry, @selector(timestamp));
    return YES;
}

static NSString *SGSynchronizedTimestampComparison(CMTime video, CMTime audio, CMTime detection) {
    if (!CMTIME_IS_NUMERIC(video) || !CMTIME_IS_NUMERIC(audio) || !CMTIME_IS_NUMERIC(detection))
        return SGL(@"A video, audio, or detection timestamp is missing.");
    BOOL match = !CMTimeCompare(video, audio) && !CMTimeCompare(video, detection);
    return SGL(match ? @"Video, audio, and detection timestamps match." : @"Video, audio, and detection timestamps differ.");
}

static BOOL SGDescribeSynchronizedAudioSample(CMSampleBufferRef sample, NSMutableDictionary<NSString *, NSString *> *details) {
    CMItemCount frames = CMSampleBufferGetNumSamples(sample);
    BOOL hasSamples = frames > 0 && CMSampleBufferDataIsReady(sample);
    details[@"Audio samples in update"] = [@(frames) stringValue];
    CMFormatDescriptionRef description = CMSampleBufferGetFormatDescription(sample);
    const AudioStreamBasicDescription *format = description &&
        CMFormatDescriptionGetMediaType(description) == kCMMediaType_Audio ? CMAudioFormatDescriptionGetStreamBasicDescription(description) : NULL;
    if (!format) {
        details[@"Audio silence check"] = SGL(@"No audio samples could be checked.");
        return hasSamples;
    }
    details[@"Audio format"] = SGAudioFormatText(format);
    if (format->mSampleRate > 0) details[@"Audio sample rate"] = [NSString localizedStringWithFormat:@"%.6g Hz", format->mSampleRate];
    if (format->mChannelsPerFrame) details[@"Audio channels"] = [@(format->mChannelsPerFrame) stringValue];
    details[@"Audio silence check"] = SGPCMSilenceText(sample, format, frames);
    return hasSamples;
}

static BOOL SGDescribeSynchronizedAudio(id entry, CMTime *time, CMSampleBufferRef *buffer,
                                       NSMutableDictionary<NSString *, NSString *> *details) {
    *buffer = NULL;
    for (NSString *key in @[@"Audio capture time", @"Audio samples in update", @"Audio format", @"Audio sample rate", @"Audio channels", @"Audio silence check"]) {
        details[key] = SGL(@"No value");
    }
    details[@"Audio delivery"] = SGL(@"No audio data accompanied this update.");
    if (!entry) return NO;

    Class cls = object_getClass(entry);
    if (SGReadSynchronizedTime(entry, time)) {
        details[@"Audio capture time"] = CMTIME_IS_NUMERIC(*time) ?
            [NSString localizedStringWithFormat:@"%.6f s", CMTimeGetSeconds(*time)] : SGL(@"No numeric capture time was returned.");
    } else details[@"Audio capture time"] = SGL(@"This reading method is not available.");

    IMP droppedMethod = SGTypedProbeMethod(cls, @selector(sampleBufferWasDropped), @encode(BOOL), 0, NULL);
    if (!droppedMethod) {
        details[@"Audio delivery"] = SGL(@"This reading method is not available.");
        return NO;
    }
    BOOL dropped = ((BOOL (*)(id, SEL))droppedMethod)(entry, @selector(sampleBufferWasDropped));
    details[@"Audio delivery"] = SGL(dropped ? @"Dropped" : @"Received");
    if (dropped) return NO;

    IMP sampleMethod = SGTypedProbeMethod(cls, @selector(sampleBuffer), @encode(CMSampleBufferRef), 0, NULL);
    CMSampleBufferRef sample = sampleMethod ? ((CMSampleBufferRef (*)(id, SEL))sampleMethod)(entry, @selector(sampleBuffer)) : NULL;
    if (!sample) {
        details[@"Audio silence check"] = SGL(sampleMethod ? @"No audio samples could be checked." : @"This reading method is not available.");
        return NO;
    }
    *buffer = sample;
    return SGDescribeSynchronizedAudioSample(sample, details);
}

static void SGCountAudio(SGInputState *state, const Float32 *samples, UInt32 frames, NSUInteger stride) {
    float peak = 0;
    for (UInt32 i = 0; i < frames; i++) peak = fmaxf(peak, fabsf(samples[i * stride]));
    uint32_t bits;
    memcpy(&bits, &peak, sizeof(bits));
    // Publish the buffer sequence together with its peak, independent of frame counts.
    uint32_t sequence = (uint32_t)(atomic_load_explicit(&state->peakSample, memory_order_relaxed) >> 32) + 1;
    atomic_store_explicit(&state->peakSample, ((uint64_t)sequence << 32) | bits, memory_order_relaxed);
    atomic_fetch_add_explicit(&state->frames, frames, memory_order_relaxed);
}

static void SGCountRemoteIOSamples(_Atomic(uint64_t) *summary, const AudioBufferList *buffers, UInt32 frames) {
    if (!buffers || buffers->mNumberBuffers != 1) return;
    const AudioBuffer *buffer = &buffers->mBuffers[0];
    if (buffer->mNumberChannels != 1 || !buffer->mData) return;
    UInt32 validFrames = MIN(frames, buffer->mDataByteSize / sizeof(Float32));
    if (!validFrames) return;
    const Float32 *samples = buffer->mData;
    uint64_t nonzero = 0;
    for (UInt32 i = 0; i < validFrames; i++) {
        if (samples[i] == 0.0f) continue;
        nonzero = 1;
        break;
    }
    // Keep the count and nonzero flag together when the display takes its snapshot.
    uint64_t count = (uint64_t)validFrames << 1;
    uint64_t interval = atomic_load_explicit(summary, memory_order_relaxed);
    while (!atomic_compare_exchange_weak_explicit(summary, &interval, (interval + count) | nonzero,
                                                  memory_order_release, memory_order_relaxed)) {}
}

static OSStatus SGRemoteIORenderNotify(void *context, AudioUnitRenderActionFlags *flags,
                                       const AudioTimeStamp *time, UInt32 bus, UInt32 frames,
                                       AudioBufferList *buffers) {
    if (bus != 1 || !flags) return noErr;
    SGInputState *state = context;
    if (*flags & kAudioUnitRenderAction_PreRender)
        atomic_fetch_add_explicit(&state->preRenderNotifications, 1, memory_order_relaxed);
    if (*flags & kAudioUnitRenderAction_PostRender) {
        atomic_fetch_add_explicit(&state->postRenderNotifications, 1, memory_order_relaxed);
        if (!(*flags & kAudioUnitRenderAction_PostRenderError))
            SGCountRemoteIOSamples(&state->postRenderInterval, buffers, frames);
    }
    return noErr;
}

// The audio unit can outlive a replaced handle or hold a callback snapshot.
// A unique token lets those callbacks return without retaining a page or buffer.
static struct {
    _Atomic(uintptr_t) token;
    _Atomic(unsigned int) readers;
    _Atomic(uint64_t) before, after, frames;
    _Atomic(bool) nonzero;
    AudioStreamBasicDescription format;
    UInt32 sampleBytes;
} SGEngineInputCounts;
static uintptr_t SGEngineInputNextToken;

static OSStatus SGEngineInputRenderNotify(void *context, AudioUnitRenderActionFlags *flags,
                                         const AudioTimeStamp *time, UInt32 bus, UInt32 frames,
                                         AudioBufferList *buffers) {
    if (bus != 1 || !flags) return noErr;
    atomic_fetch_add(&SGEngineInputCounts.readers, 1);
    if (atomic_load(&SGEngineInputCounts.token) == (uintptr_t)context) {
        if (*flags & kAudioUnitRenderAction_PreRender)
            atomic_fetch_add_explicit(&SGEngineInputCounts.before, 1, memory_order_relaxed);
        if (*flags & kAudioUnitRenderAction_PostRender) {
            atomic_fetch_add_explicit(&SGEngineInputCounts.after, 1, memory_order_relaxed);
            if (!(*flags & kAudioUnitRenderAction_PostRenderError)) {
                BOOL nonzero = NO;
                UInt32 checked = SGInspectPCMFrames(&SGEngineInputCounts.format, SGEngineInputCounts.sampleBytes, buffers, frames, &nonzero);
                if (nonzero) atomic_store_explicit(&SGEngineInputCounts.nonzero, true, memory_order_relaxed);
                if (checked) atomic_fetch_add_explicit(&SGEngineInputCounts.frames, checked, memory_order_release);
            }
        }
    }
    atomic_fetch_sub(&SGEngineInputCounts.readers, 1);
    return noErr;
}

static OSStatus SGInputCallback(void *context, AudioUnitRenderActionFlags *flags,
                               const AudioTimeStamp *time, UInt32 bus, UInt32 frames,
                               AudioBufferList *ignored) {
    SGInputState *state = context;
    atomic_fetch_add_explicit(&state->inputCallbacks, 1, memory_order_relaxed);
    if (frames > state->capacity) {
        atomic_store_explicit(&state->capacityExceeded, YES, memory_order_relaxed);
        return kAudio_ParamError;
    }
    AudioBufferList buffers = {0};
    buffers.mNumberBuffers = 1;
    buffers.mBuffers[0].mNumberChannels = 1;
    buffers.mBuffers[0].mDataByteSize = frames * sizeof(Float32);
    buffers.mBuffers[0].mData = state->samples;
    OSStatus result = AudioUnitRender(state->unit, flags, time, 1, frames, &buffers);
    if (result != noErr) {
        atomic_store_explicit(&state->lastRenderError, result, memory_order_relaxed);
        atomic_fetch_add_explicit(&state->renderFailures, 1, memory_order_release);
        return result;
    }
    SGCountRemoteIOSamples(&state->remoteIOInterval, &buffers, frames);
    return noErr;
}

@interface SGAudioUnitInputStorage : NSObject {
@public
    SGInputState counters;
    _Atomic(uint64_t) callbacks;
    _Atomic(uint64_t) renderFailures;
    _Atomic(int32_t) lastRenderError;
    _Atomic(BOOL) capacityExceeded;
}
@end

@implementation SGAudioUnitInputStorage
- (void)dealloc { free(counters.samples); }
@end

enum { SGAudioQueueBufferCount = 3, SGAudioQueueBufferFrames = 1024 };
enum {
    SGAudioQueueBufferReturned = 1 << 0,
    SGAudioQueueBufferNonzero = 1 << 1,
    SGAudioQueueBufferFlagBits = 2
};

typedef struct {
    AudioQueueBufferRef ref;
    const void *data;
    UInt32 capacity;
} SGAudioQueueBufferIdentity;

typedef struct {
    _Atomic(BOOL) accepting;
    _Atomic(uint64_t) callbacks;
    _Atomic(uint64_t) samples;
    _Atomic(BOOL) sawNonzero;
    _Atomic(uint64_t) matchingCallbacks;
    _Atomic(UInt32) matchedBuffers;
    _Atomic(uint64_t) lastBuffer;
    _Atomic(int32_t) enqueueError;
    _Atomic(int32_t) tapError;
    BOOL observesTap;
    BOOL tapSamplesAreFloat;
    UInt32 tapSampleBytes;
    SGAudioQueueBufferIdentity buffers[SGAudioQueueBufferCount];
} SGAudioQueueInputState;

typedef NS_ENUM(NSUInteger, SGAudioQueuePreparation) {
    SGAudioQueuePreparationNone,
    SGAudioQueuePreparationAllocate,
    SGAudioQueuePreparationStart
};

@interface SGAudioQueueInputStorage : NSObject {
@public
    AudioQueueRef queue;
    BOOL started;
    SGAudioQueuePreparation preparation;
    NSUInteger bufferCount;
    void *callbackContext;
    dispatch_queue_t callbackQueue;
    SGAudioQueueInputState counters;
}
- (void)releaseCallbackContext;
- (OSStatus)stopAndDispose;
@end

static OSStatus SGAllocateAudioQueueBuffers(SGAudioQueueInputStorage *storage) {
    while (storage->bufferCount < SGAudioQueueBufferCount) {
        AudioQueueBufferRef buffer = NULL;
        OSStatus result = AudioQueueAllocateBuffer(storage->queue, SGAudioQueueBufferFrames * sizeof(SInt16), &buffer);
        if (result != noErr) return result;
        storage->counters.buffers[storage->bufferCount] = (SGAudioQueueBufferIdentity){buffer, buffer->mAudioData, buffer->mAudioDataBytesCapacity};
        storage->bufferCount++;
    }
    return noErr;
}

static OSStatus SGEnqueueAudioQueueBuffers(SGAudioQueueInputStorage *storage) {
    for (NSUInteger i = 0; i < storage->bufferCount; i++) {
        OSStatus result = AudioQueueEnqueueBuffer(storage->queue, storage->counters.buffers[i].ref, 0, NULL);
        if (result != noErr) return result;
    }
    return noErr;
}

static OSStatus SGStartAudioQueueInput(SGAudioQueueInputStorage *storage) {
    atomic_store_explicit(&storage->counters.accepting, YES, memory_order_release);
    OSStatus result = AudioQueueStart(storage->queue, NULL);
    storage->started = result == noErr;
    return result;
}

static void SGCountAudioQueueSamples(SGAudioQueueInputState *state, uint64_t samples, BOOL allZero) {
    if (!allZero) atomic_store_explicit(&state->sawNonzero, YES, memory_order_relaxed);
    atomic_fetch_add_explicit(&state->samples, samples, memory_order_release);
}

static void SGReadAudioQueueBuffer(SGAudioQueueInputState *state, AudioQueueRef queue, AudioQueueBufferRef buffer) {
    if (!atomic_load_explicit(&state->accepting, memory_order_acquire)) return;
    if (!state->observesTap) {
        atomic_fetch_add_explicit(&state->callbacks, 1, memory_order_relaxed);
        // The allocation snapshots are immutable once the queue starts.
        for (NSUInteger i = 0; i < SGAudioQueueBufferCount; i++) {
            const SGAudioQueueBufferIdentity *identity = &state->buffers[i];
            if (identity->ref != buffer || identity->data != buffer->mAudioData || identity->capacity != buffer->mAudioDataBytesCapacity) continue;
            atomic_fetch_or_explicit(&state->matchedBuffers, 1u << i, memory_order_relaxed);
            atomic_fetch_add_explicit(&state->matchingCallbacks, 1, memory_order_release);
            break;
        }
        UInt32 bytes = buffer->mAudioDataByteSize;
        uint64_t lastBuffer = SGAudioQueueBufferReturned;
        if (buffer->mAudioData && bytes && bytes <= buffer->mAudioDataBytesCapacity && bytes % sizeof(SInt16) == 0) {
            uint64_t samples = bytes / sizeof(SInt16);
            BOOL allZero = SGAudioBytesAreZero(buffer->mAudioData, bytes);
            SGCountAudioQueueSamples(state, samples, allZero);
            lastBuffer |= samples << SGAudioQueueBufferFlagBits;
            if (!allZero) lastBuffer |= SGAudioQueueBufferNonzero;
        }
        atomic_store_explicit(&state->lastBuffer, lastBuffer, memory_order_release);
    }
    if (!atomic_load_explicit(&state->accepting, memory_order_acquire)) return;
    OSStatus status = AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
    if (status != noErr && atomic_load_explicit(&state->accepting, memory_order_acquire))
        atomic_store_explicit(&state->enqueueError, status, memory_order_relaxed);
}

static void SGAudioQueueInputCallback(void *context, AudioQueueRef queue, AudioQueueBufferRef buffer,
    __unused const AudioTimeStamp *time, __unused UInt32 packets,
    __unused const AudioStreamPacketDescription *packetDescriptions) {
    SGAudioQueueInputStorage * __unsafe_unretained storage = (__bridge SGAudioQueueInputStorage *)context;
    SGReadAudioQueueBuffer(&storage->counters, queue, buffer);
}

static UInt32 SGAudioQueueTapSampleBytes(AudioStreamBasicDescription format) {
    AudioFormatFlags flags = format.mFormatFlags;
    if (format.mFormatID != kAudioFormatLinearPCM || !(flags & kAudioFormatFlagIsPacked) ||
        !format.mChannelsPerFrame || !format.mBitsPerChannel || format.mBitsPerChannel % 8 != 0) return 0;
    UInt32 bytes = format.mBitsPerChannel / 8;
    UInt32 channels = flags & kAudioFormatFlagIsNonInterleaved ? 1 : format.mChannelsPerFrame;
    if ((uint64_t)bytes * channels != format.mBytesPerFrame) return 0;
    if (!(flags & kAudioFormatFlagIsFloat)) return flags & kAudioFormatFlagIsSignedInteger ? bytes : 0;
    return (flags & kAudioFormatFlagIsBigEndian) == kAudioFormatFlagsNativeEndian &&
        (bytes == sizeof(Float32) || bytes == sizeof(Float64)) ? bytes : 0;
}

static BOOL SGAudioQueueReadOnlyCheckAvailable(void) {
    Dl_info image = {0};
    const void *entry = dlsym(RTLD_DEFAULT, "AudioQueueProcessingTapNew");
    if (!entry || !dladdr(entry, &image)) return NO;
    const struct mach_header_64 *header = image.dli_fbase;
    if (header->magic != MH_MAGIC_64) return YES;
    // The native post-effects input siphon crashed media services twice on
    // this AudioToolbox image. Keep the ordinary processing example available.
    static const uint8_t affectedAudioToolbox[] = {0x1E, 0x00, 0x23, 0xF6, 0xE1, 0x78, 0x3B, 0xAE,
        0xA2, 0x94, 0x75, 0x8E, 0xD5, 0xA1, 0x2C, 0x5F};
    const struct load_command *command = (const void *)(header + 1);
    for (uint32_t i = 0; i < header->ncmds; i++) {
        if (command->cmd == LC_UUID)
            return memcmp(((const struct uuid_command *)command)->uuid, affectedAudioToolbox, sizeof(affectedAudioToolbox)) != 0;
        command = (const void *)((const uint8_t *)command + command->cmdsize);
    }
    return YES;
}

static BOOL SGAudioQueueTapSamplesAreZero(const char *data, size_t samples, UInt32 sampleBytes, BOOL floatingPoint) {
    if (!floatingPoint) return SGAudioBytesAreZero(data, samples * sampleBytes);
    if (sampleBytes == sizeof(Float32)) {
        for (size_t i = 0; i < samples; i++) {
            Float32 value;
            memcpy(&value, data + i * sizeof(value), sizeof(value));
            if (value != 0) return NO;
        }
    } else {
        for (size_t i = 0; i < samples; i++) {
            Float64 value;
            memcpy(&value, data + i * sizeof(value), sizeof(value));
            if (value != 0) return NO;
        }
    }
    return YES;
}

static void SGObserveAudioQueueTap(SGAudioQueueInputState *state, UInt32 frames, const AudioBufferList *data, OSStatus status) {
    if (!atomic_load_explicit(&state->accepting, memory_order_acquire)) return;
    atomic_fetch_add_explicit(&state->callbacks, 1, memory_order_relaxed);
    if (status != noErr) {
        atomic_store_explicit(&state->tapError, status, memory_order_relaxed);
        return;
    }
    UInt32 sampleBytes = state->tapSampleBytes;
    if (!frames || !sampleBytes) return;
    for (UInt32 i = 0; i < data->mNumberBuffers; i++) {
        const AudioBuffer *buffer = &data->mBuffers[i];
        uint64_t samples = (uint64_t)frames * buffer->mNumberChannels;
        if (buffer->mData && samples && samples <= buffer->mDataByteSize / sampleBytes) {
            BOOL allZero = SGAudioQueueTapSamplesAreZero(buffer->mData, (size_t)samples, sampleBytes, state->tapSamplesAreFloat);
            SGCountAudioQueueSamples(state, samples, allZero);
        }
    }
}

static void SGAudioQueueProcessingCallback(void *context, AudioQueueProcessingTapRef tap, UInt32 requested,
    AudioTimeStamp *time, AudioQueueProcessingTapFlags *flags, UInt32 *frames, AudioBufferList *data) {
    SGAudioQueueInputStorage * __unsafe_unretained storage = (__bridge SGAudioQueueInputStorage *)context;
    *frames = 0;
    OSStatus status = AudioQueueProcessingTapGetSourceAudio(tap, requested, time, flags, frames, data);
    if (status != noErr) *frames = 0;
    SGObserveAudioQueueTap(&storage->counters, *frames, data, status);
}

static void SGAudioQueueSiphonCallback(void *context, __unused AudioQueueProcessingTapRef tap, UInt32 frames,
    __unused AudioTimeStamp *time, __unused AudioQueueProcessingTapFlags *flags, __unused UInt32 *output, AudioBufferList *data) {
    SGAudioQueueInputStorage * __unsafe_unretained storage = (__bridge SGAudioQueueInputStorage *)context;
    SGObserveAudioQueueTap(&storage->counters, frames, data, noErr);
}

@implementation SGAudioQueueInputStorage
- (void)releaseCallbackContext {
    void *context = callbackContext;
    callbackContext = NULL;
    (void)CFBridgingRelease(context);
}
- (OSStatus)stopAndDispose {
    if (!queue) return noErr;
    preparation = SGAudioQueuePreparationNone;
    atomic_store_explicit(&counters.accepting, NO, memory_order_release);
    OSStatus stopped = started ? AudioQueueStop(queue, YES) : noErr;
    if (stopped == noErr) started = NO;
    OSStatus disposed = AudioQueueDispose(queue, YES);
    // A failed disposal leaves the native callback's ownership in place.
    if (disposed != noErr) return disposed;
    queue = NULL;
    if (callbackContext) [self releaseCallbackContext];
    callbackQueue = nil;
    return stopped;
}
@end

@interface SGLegacyAccelerationDelegate : NSObject
@property (nonatomic, copy) void (^received)(id accelerometer, id acceleration);
@end

@implementation SGLegacyAccelerationDelegate
- (void)accelerometer:(id)accelerometer didAccelerate:(id)acceleration {
    void (^received)(id, id) = self.received;
    if (received) received(accelerometer, acceleration);
}
@end

static char SGCameraDeviceObservationContext;
static const struct {
    NSString * __unsafe_unretained keyPath;
    NSString * __unsafe_unretained title;
    const char *getterType;
    const char *adjustmentGetter;
    NSString * __unsafe_unretained adjustmentSeenTitle;
} SGCameraDeviceProperties[] = {
    {@"ISO", @"ISO", @encode(float), NULL, nil},
    {@"exposureDuration", @"Exposure duration", @encode(CMTime), NULL, nil},
    {@"exposureTargetOffset", @"Exposure offset", @encode(float), NULL, nil},
    {@"adjustingExposure", @"Adjusting exposure", @encode(BOOL), "isAdjustingExposure", @"Exposure adjustment seen"},
    {@"lensPosition", @"Lens position", @encode(float), NULL, nil},
    {@"focusMode", @"Focus mode", @encode(AVCaptureFocusMode), NULL, nil},
    {@"adjustingFocus", @"Adjusting focus", @encode(BOOL), "isAdjustingFocus", @"Focus adjustment seen"},
    {@"deviceWhiteBalanceGains", @"White balance (RGB)", @encode(AVCaptureWhiteBalanceGains), NULL, nil},
    {@"grayWorldDeviceWhiteBalanceGains", @"Scene white balance (RGB)", @encode(AVCaptureWhiteBalanceGains), NULL, nil},
    {@"adjustingWhiteBalance", @"Adjusting white balance", @encode(BOOL), "isAdjustingWhiteBalance", @"White balance adjustment seen"},
};
enum { SGCameraDevicePropertyCount = sizeof(SGCameraDeviceProperties) / sizeof(SGCameraDeviceProperties[0]) };

@interface SGCameraDeviceObserver : NSObject
- (instancetype)initWithCamera:(AVCaptureDevice *)camera;
- (void)invalidate;
- (void)readAdjustmentsInto:(NSMutableDictionary<NSString *, NSString *> *)readings;
- (NSString *)countsText;
- (NSString *)oneShotFocusLocks;
@end

@implementation SGCameraDeviceObserver {
    AVCaptureDevice *_camera;
    BOOL _observed[SGCameraDevicePropertyCount];
    atomic_ulong _eventCounts[SGCameraDevicePropertyCount];
    atomic_bool _sawAdjustment[SGCameraDevicePropertyCount];
    atomic_ulong _oneShotFocusLocks;
}
- (instancetype)initWithCamera:(AVCaptureDevice *)camera {
    if ((self = [super init])) {
        _camera = camera;
        atomic_init(&_oneShotFocusLocks, 0);
        Class cls = object_getClass(camera);
        for (NSUInteger i = 0; i < SGCameraDevicePropertyCount; i++) {
            atomic_init(&_eventCounts[i], 0);
            atomic_init(&_sawAdjustment[i], NO);
            NSString *keyPath = SGCameraDeviceProperties[i].keyPath;
            const char *adjustmentGetter = SGCameraDeviceProperties[i].adjustmentGetter;
            SEL getter = adjustmentGetter ? sel_registerName(adjustmentGetter) : NSSelectorFromString(keyPath);
            if (!SGTypedProbeMethod(cls, getter, SGCameraDeviceProperties[i].getterType, 0, NULL)) continue;
            // Keep the adjustment state and focus-mode transitions that can occur between polls.
            NSKeyValueObservingOptions options = adjustmentGetter ? NSKeyValueObservingOptionNew : 0;
            if ([keyPath isEqualToString:@"focusMode"]) options = NSKeyValueObservingOptionOld | NSKeyValueObservingOptionNew;
            [camera addObserver:self forKeyPath:keyPath options:options context:&SGCameraDeviceObservationContext];
            _observed[i] = YES;
        }
    }
    return self;
}
- (void)invalidate {
    AVCaptureDevice *camera = _camera;
    if (!camera) return;
    _camera = nil;
    for (NSUInteger i = 0; i < SGCameraDevicePropertyCount; i++) {
        if (_observed[i]) [camera removeObserver:self forKeyPath:SGCameraDeviceProperties[i].keyPath
                                      context:&SGCameraDeviceObservationContext];
    }
}
- (void)dealloc {
    [self invalidate];
}
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (context != &SGCameraDeviceObservationContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    for (NSUInteger i = 0; i < SGCameraDevicePropertyCount; i++) {
        if ([keyPath isEqualToString:SGCameraDeviceProperties[i].keyPath]) {
            if (SGCameraDeviceProperties[i].adjustmentGetter && [change[NSKeyValueChangeNewKey] isEqual:@YES])
                atomic_store_explicit(&_sawAdjustment[i], YES, memory_order_relaxed);
            if ([keyPath isEqualToString:@"focusMode"] &&
                [change[NSKeyValueChangeOldKey] isEqual:@(AVCaptureFocusModeAutoFocus)] &&
                [change[NSKeyValueChangeNewKey] isEqual:@(AVCaptureFocusModeLocked)])
                atomic_fetch_add_explicit(&_oneShotFocusLocks, 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&_eventCounts[i], 1, memory_order_relaxed);
            break;
        }
    }
}
- (void)readAdjustmentsInto:(NSMutableDictionary<NSString *, NSString *> *)readings {
    AVCaptureDevice *camera = _camera;
    Class cls = object_getClass(camera);
    NSString *unavailable = SGL(@"This reading method is not available.");
    for (NSUInteger i = 0; i < SGCameraDevicePropertyCount; i++) {
        const char *name = SGCameraDeviceProperties[i].adjustmentGetter;
        if (!name) continue;
        SEL selector = sel_registerName(name);
        IMP getter = SGTypedProbeMethod(cls, selector, @encode(BOOL), 0, NULL);
        BOOL adjusting = getter && ((BOOL (*)(id, SEL))getter)(camera, selector);
        if (adjusting) atomic_store_explicit(&_sawAdjustment[i], YES, memory_order_relaxed);
        BOOL saw = atomic_load_explicit(&_sawAdjustment[i], memory_order_relaxed);
        readings[SGCameraDeviceProperties[i].title] = getter ? SGL(adjusting ? @"Yes" : @"No") : unavailable;
        readings[SGCameraDeviceProperties[i].adjustmentSeenTitle] = getter ? SGL(saw ? @"Yes" : @"No") : unavailable;
    }
}
- (NSString *)countsText {
    NSMutableArray<NSString *> *lines = [NSMutableArray arrayWithCapacity:SGCameraDevicePropertyCount];
    for (NSUInteger i = 0; i < SGCameraDevicePropertyCount; i++) {
        NSString *count = _observed[i] ? [@(atomic_load_explicit(&_eventCounts[i], memory_order_relaxed)) stringValue] :
            SGL(@"This reading method is not available.");
        [lines addObject:[NSString stringWithFormat:@"%@: %@", SGL(SGCameraDeviceProperties[i].title), count]];
    }
    return [lines componentsJoinedByString:@"\n"];
}
- (NSString *)oneShotFocusLocks {
    return [@(atomic_load_explicit(&_oneShotFocusLocks, memory_order_relaxed)) stringValue];
}
@end

static BOOL SGReadCameraFocusMode(AVCaptureDevice *device, AVCaptureFocusMode *mode) {
    SEL selector = @selector(focusMode);
    IMP getter = SGTypedProbeMethod(object_getClass(device), selector, @encode(AVCaptureFocusMode), 0, NULL);
    if (!getter) return NO;
    *mode = ((AVCaptureFocusMode (*)(id, SEL))getter)(device, selector);
    return YES;
}

static BOOL SGCameraSupportsFocusMode(AVCaptureDevice *device, AVCaptureFocusMode mode) {
    Class cls = object_getClass(device);
    const char *argument[] = {@encode(AVCaptureFocusMode)};
    SEL selector = @selector(isFocusModeSupported:);
    IMP supports = SGTypedProbeMethod(cls, selector, @encode(BOOL), 1, argument);
    return supports && SGTypedProbeMethod(cls, @selector(setFocusMode:), @encode(void), 1, argument) &&
        ((BOOL (*)(id, SEL, AVCaptureFocusMode))supports)(device, selector, mode);
}

static NSString *SGCameraFocusModeText(AVCaptureFocusMode mode) {
    switch ((NSInteger)mode) {
        case AVCaptureFocusModeLocked: return SGL(@"Locked focus");
        case AVCaptureFocusModeAutoFocus: return SGL(@"One-shot autofocus");
        case AVCaptureFocusModeContinuousAutoFocus: return SGL(@"Continuous autofocus");
        case -1: return SGL(@"Unavailable");
        default: return SGL(@"Unknown");
    }
}

static NSString *SGCameraWhiteBalanceReading(Class cls, AVCaptureDevice *device, SEL selector) {
    IMP getter = SGTypedProbeMethod(cls, selector, @encode(AVCaptureWhiteBalanceGains), 0, NULL);
    if (!getter) return SGL(@"This reading method is not available.");
    AVCaptureWhiteBalanceGains gains = ((AVCaptureWhiteBalanceGains (*)(id, SEL))getter)(device, selector);
    return [NSString stringWithFormat:@"%.2f / %.2f / %.2f", gains.redGain, gains.greenGain, gains.blueGain];
}

static NSString *SGCameraPressureLevelText(NSString *level) {
    if ([level isEqualToString:AVCaptureSystemPressureLevelNominal]) return SGL(@"Normal");
    if ([level isEqualToString:AVCaptureSystemPressureLevelFair]) return SGL(@"Elevated");
    if ([level isEqualToString:AVCaptureSystemPressureLevelSerious]) return SGL(@"High");
    if ([level isEqualToString:AVCaptureSystemPressureLevelCritical]) return SGL(@"Critical");
    if ([level isEqualToString:AVCaptureSystemPressureLevelShutdown]) return SGL(@"Capture unavailable");
    return level;
}

static NSString *SGCameraPressureFactorsText(AVCaptureSystemPressureFactors factors) {
    if (factors == AVCaptureSystemPressureFactorNone) return SGL(@"None");
    static const struct { AVCaptureSystemPressureFactors flag; NSString *title; } names[] = {
        {AVCaptureSystemPressureFactorSystemTemperature, @"Device temperature"},
        {AVCaptureSystemPressureFactorPeakPower, @"Peak power demand"},
        {AVCaptureSystemPressureFactorDepthModuleTemperature, @"Depth camera temperature"},
        // AVCaptureSystemPressureFactorCameraTemperature is absent in older SDK headers.
        {1UL << 3, @"Camera temperature"},
    };
    NSMutableArray<NSString *> *labels = [NSMutableArray array];
    for (NSUInteger i = 0; i < sizeof(names) / sizeof(*names); i++) {
        if (factors & names[i].flag) [labels addObject:SGL(names[i].title)];
        factors &= ~names[i].flag;
    }
    if (factors) [labels addObject:SGL(@"Other factors")];
    return [labels componentsJoinedByString:@", "];
}

static NSString *SGCameraPressureText(AVCaptureSystemPressureState *state, BOOL *complete) {
    if (!state) return SGL(@"No value");
    Class cls = object_getClass(state);
    SEL level = @selector(level), factors = @selector(factors);
    IMP levelGetter = SGTypedProbeMethod(cls, level, @encode(id), 0, NULL);
    IMP factorsGetter = SGTypedProbeMethod(cls, factors, @encode(AVCaptureSystemPressureFactors), 0, NULL);
    NSString *unavailable = SGL(@"This reading method is not available.");
    id value = levelGetter ? ((id (*)(id, SEL))levelGetter)(state, level) : nil;
    BOOL hasLevel = [value isKindOfClass:NSString.class] && [value length] > 0;
    if (complete) *complete = hasLevel && factorsGetter;
    NSString *levelText = hasLevel ? SGCameraPressureLevelText(value) : (levelGetter ? SGL(@"No value") : unavailable);
    NSString *factorsText = factorsGetter ?
        SGCameraPressureFactorsText(((AVCaptureSystemPressureFactors (*)(id, SEL))factorsGetter)(state, factors)) : unavailable;
    return [NSString stringWithFormat:@"%@: %@\n%@: %@", SGL(@"Camera load"), levelText, SGL(@"Contributing factors"), factorsText];
}

// Match the public delegate contract without requiring its newer SDK declaration.
@protocol CTTelephonyNetworkInfoDelegate <NSObject>
@optional
- (void)dataServiceIdentifierDidChange:(NSString *)identifier;
@end

@interface SGCellularCheckDelegate : NSObject <CTTelephonyNetworkInfoDelegate>
@property (nonatomic, copy) void (^changed)(NSString *identifier);
@end

@implementation SGCellularCheckDelegate
- (void)dataServiceIdentifierDidChange:(NSString *)identifier {
    if (self.changed) self.changed(identifier);
}
@end

// Use the public delegate ABI without linking the newer framework.
@protocol SGResearchReaderDelegate <NSObject>
@optional
- (BOOL)sensorReader:(id)reader fetchingRequest:(id)request didFetchResult:(id)result;
- (void)sensorReader:(id)reader didCompleteFetch:(id)request;
- (void)sensorReader:(id)reader fetchingRequest:(id)request failedWithError:(NSError *)error;
- (void)sensorReader:(id)reader didChangeAuthorizationStatus:(NSInteger)status;
- (void)sensorReader:(id)reader didFetchDevices:(NSArray *)devices;
- (void)sensorReader:(id)reader fetchDevicesDidFailWithError:(NSError *)error;
@end

@interface SGResearchCheckDelegate : NSObject <SGResearchReaderDelegate>
@property (nonatomic, copy) BOOL (^fetched)(id reader, id request, id result);
@property (nonatomic, copy) void (^completed)(id reader, id request);
@property (nonatomic, copy) void (^failed)(id reader, id request, NSError *error);
@property (nonatomic, copy) void (^authorizationChanged)(id reader, NSInteger status);
@property (nonatomic, copy) void (^devicesFinished)(id reader, NSArray *devices, NSError *error, BOOL failed);
@end

@implementation SGResearchCheckDelegate
- (BOOL)sensorReader:(id)reader fetchingRequest:(id)request didFetchResult:(id)result {
    return self.fetched ? self.fetched(reader, request, result) : NO;
}
- (void)sensorReader:(id)reader didCompleteFetch:(id)request {
    if (self.completed) self.completed(reader, request);
}
- (void)sensorReader:(id)reader fetchingRequest:(id)request failedWithError:(NSError *)error {
    if (self.failed) self.failed(reader, request, error);
}
- (void)sensorReader:(id)reader didChangeAuthorizationStatus:(NSInteger)status {
    if (self.authorizationChanged) self.authorizationChanged(reader, status);
}
- (void)sensorReader:(id)reader didFetchDevices:(NSArray *)devices {
    if (self.devicesFinished) self.devicesFinished(reader, devices, nil, NO);
}
- (void)sensorReader:(id)reader fetchDevicesDidFailWithError:(NSError *)error {
    if (self.devicesFinished) self.devicesFinished(reader, nil, error, YES);
}
@end

static NSString *SGMovieErrorText(NSError *error) {
    return error ? [NSString stringWithFormat:@"%@\n%@ (%ld)", error.localizedDescription, error.domain, (long)error.code] :
        SGL(@"This reading method is not available.");
}

typedef void (^SGReplayKitCheckSampleHandler)(CMSampleBufferRef, RPSampleBufferType, NSError *);
typedef void (^SGReplayKitCheckCompletion)(NSError *);
typedef BOOL (*SGReplayKitCheckGetFlag)(id, SEL);
typedef void (*SGReplayKitCheckSetFlag)(id, SEL, BOOL);
typedef void (*SGReplayKitCheckStop)(id, SEL, SGReplayKitCheckCompletion);
typedef void (*SGReplayKitCheckStopRecording)(id, SEL, NSURL *, SGReplayKitCheckCompletion);

static const int64_t SGReplayKitRecordingSeconds = 4;
static NSDictionary<NSString *, NSString *> *SGInspectReplayKitMovie(NSURL *url);

@interface SGReplayKitCheck : NSObject
@property (nonatomic, strong) id recorder;
@property (nonatomic, strong) NSURL *movie;
@property (nonatomic) SGReplayKitCheckGetFlag microphoneEnabled;
@property (nonatomic) SGReplayKitCheckGetFlag isRecording;
@property (nonatomic) SGReplayKitCheckSetFlag setMicrophoneEnabled;
@property (nonatomic) SGReplayKitCheckStop stopCapture;
@property (nonatomic) SGReplayKitCheckStopRecording stopRecording;
@property (nonatomic, copy) void (^report)(NSString *key, NSString *value);
@property (nonatomic, copy) void (^reportError)(NSError *error);
@property (nonatomic) BOOL changedMicrophone;
@property (nonatomic) BOOL started;
@property (nonatomic) BOOL stopRequested;
@property (nonatomic) BOOL stopping;
- (void)acceptSamples;
- (void)receiveSample:(CMSampleBufferRef)sample type:(RPSampleBufferType)type;
- (NSDictionary<NSString *, NSString *> *)readings;
- (BOOL)canRequestStop;
- (void)requestStop;
- (void)finish;
@end

// ReplayKit supplies one recorder for this app. A pending start remains owned
// until its real completion arrives, even after the user has left the check.
// Ownership and recorder changes are managed on the main queue.
static SGReplayKitCheck *SGActiveReplayKitCheck;

@implementation SGReplayKitCheck {
    BOOL _acceptingSamples;
    NSUInteger _screenFrames;
    NSUInteger _microphoneBuffers;
    uint64_t _microphoneSamples;
    NSString *_lastSilenceCheck;
}

- (void)acceptSamples {
    @synchronized (self) { _acceptingSamples = YES; }
}

- (void)receiveSample:(CMSampleBufferRef)sample type:(RPSampleBufferType)type {
    if (!sample) return;
    @synchronized (self) {
        if (!_acceptingSamples) return;
        if (type == RPSampleBufferTypeVideo) {
            if (CMSampleBufferGetImageBuffer(sample)) _screenFrames++;
        } else if (type == RPSampleBufferTypeAudioMic) {
            _microphoneBuffers++;
            CMItemCount frames = CMSampleBufferGetNumSamples(sample);
            if (frames <= 0 || !CMSampleBufferDataIsReady(sample)) {
                _lastSilenceCheck = SGL(@"No audio samples could be checked.");
                return;
            }
            _microphoneSamples += (uint64_t)frames;
            CMFormatDescriptionRef description = CMSampleBufferGetFormatDescription(sample);
            const AudioStreamBasicDescription *format = description && CMFormatDescriptionGetMediaType(description) == kCMMediaType_Audio ?
                CMAudioFormatDescriptionGetStreamBasicDescription(description) : NULL;
            _lastSilenceCheck = format ? SGPCMSilenceText(sample, format, frames) : SGL(@"No audio samples could be checked.");
        }
    }
}

- (NSDictionary<NSString *, NSString *> *)readings {
    if (self.movie) return @{};
    @synchronized (self) {
        return @{@"Screen frames received": [@(_screenFrames) stringValue],
                 @"Audio buffers received": [@(_microphoneBuffers) stringValue],
                 @"Samples received": [@(_microphoneSamples) stringValue],
                 @"Audio silence check": _lastSilenceCheck ?: SGL(@"No sound samples were returned.")};
    }
}

- (void)restoreMicrophone {
    if (!self.changedMicrophone) return;
    self.changedMicrophone = NO;
    if (self.microphoneEnabled(self.recorder, @selector(isMicrophoneEnabled)))
        self.setMicrophoneEnabled(self.recorder, @selector(setMicrophoneEnabled:), NO);
}

- (void)finish {
    [self restoreMicrophone];
    if (SGActiveReplayKitCheck == self) SGActiveReplayKitCheck = nil;
}

- (BOOL)canRequestStop {
    return SGActiveReplayKitCheck == self && self.started && !self.stopping;
}

- (void)removeTemporaryMovie {
    NSError *error = nil;
    if ([NSFileManager.defaultManager removeItemAtURL:self.movie error:&error]) {
        self.report(@"Temporary file cleanup", SGL(@"Deleted"));
    } else if (!([error.domain isEqualToString:NSCocoaErrorDomain] && error.code == NSFileNoSuchFileError)) {
        self.report(@"Temporary file cleanup", SGMovieErrorText(error));
    }
}

- (void)requestStop {
    self.stopRequested = YES;
    @synchronized (self) { _acceptingSamples = NO; }
    if (!self.started) {
        [self restoreMicrophone];
        return;
    }
    if (![self canRequestStop]) return;
    self.stopping = YES;
    NSString *stopLabel = self.movie ? @"Screen recording stop" : @"Screen capture stop";
    self.report(stopLabel, SGL(@"Stop requested. It may not take effect immediately."));
    SGReplayKitCheckCompletion completion = ^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) {
                self.stopping = NO;
                [self restoreMicrophone];
                if (self.movie) {
                    [self removeTemporaryMovie];
                    // A write failure can arrive after the recorder has stopped.
                    if (!self.isRecording(self.recorder, @selector(isRecording))) [self finish];
                }
                self.report(stopLabel, SGL(@"Failed"));
                self.reportError(error);
                return;
            }
            self.report(stopLabel, SGL(@"Stopped"));
            if (!self.movie) { [self finish]; return; }
            [self restoreMicrophone];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                NSDictionary<NSString *, NSString *> *results;
                @try { results = SGInspectReplayKitMovie(self.movie); }
                @catch (NSException *exception) {
                    results = @{@"Movie inspection error": exception.reason ?: exception.name};
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self removeTemporaryMovie];
                    [self finish];
                    for (NSString *key in results) self.report(key, results[key]);
                });
            });
        });
    };
    if (self.movie) {
        @try { self.stopRecording(self.recorder, @selector(stopRecordingWithOutputURL:completionHandler:), self.movie, completion); }
        @catch (NSException *exception) {
            completion([NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError
                userInfo:@{NSLocalizedDescriptionKey: exception.reason ?: exception.name}]);
        }
    } else self.stopCapture(self.recorder, @selector(stopCaptureWithHandler:), completion);
}
@end

static NSArray<AVAssetTrack *> *SGReadMovieTracks(AVAsset *asset, NSError **error) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSArray<AVAssetTrack *> *tracks = asset.tracks;
    return [asset statusOfValueForKey:@"tracks" error:error] == AVKeyValueStatusLoaded ? tracks : nil;
#pragma clang diagnostic pop
}

static BOOL SGCountScreenMovieSamples(CMSampleBufferRef sample, uint64_t *count, uint64_t *nonzeroCount) {
    CMItemCount frames = CMSampleBufferGetNumSamples(sample);
    if (!frames) return YES;
    CMBlockBufferRef data = CMSampleBufferGetDataBuffer(sample);
    CMFormatDescriptionRef description = CMSampleBufferGetFormatDescription(sample);
    const AudioStreamBasicDescription *format = description ? CMAudioFormatDescriptionGetStreamBasicDescription(description) : NULL;
    if (frames < 0 || !CMSampleBufferDataIsReady(sample) || !data || !format ||
        format->mFormatID != kAudioFormatLinearPCM || format->mBitsPerChannel != 16 ||
        !format->mChannelsPerFrame || format->mBytesPerFrame != (size_t)format->mChannelsPerFrame * sizeof(int16_t) ||
        (size_t)frames > CMBlockBufferGetDataLength(data) / format->mBytesPerFrame) return NO;

    size_t bytes = (size_t)frames * format->mBytesPerFrame;
    for (size_t offset = 0; offset < bytes;) {
        int16_t samples[2048];
        size_t length = MIN(sizeof(samples), bytes - offset);
        if (CMBlockBufferCopyDataBytes(data, offset, length, samples) != kCMBlockBufferNoErr) return NO;
        size_t samplesInBlock = length / sizeof(samples[0]);
        for (size_t index = 0; index < samplesInBlock; index++) *nonzeroCount += samples[index] != 0;
        *count += samplesInBlock;
        offset += length;
    }
    return YES;
}

static NSString *SGCountScreenMovieTrack(AVAsset *asset, AVAssetTrack *track, uint64_t *count, uint64_t *nonzeroCount) {
    NSError *error = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&error];
    if (!reader) return SGMovieErrorText(error);
    CMTime start = track.timeRange.start;
    if (!CMTIME_IS_NUMERIC(start)) return SGL(@"An audio track could not be read.");
    reader.timeRange = CMTimeRangeMake(start, CMTimeMake(10, 1));
    NSDictionary *pcm = @{AVFormatIDKey: @(kAudioFormatLinearPCM), AVLinearPCMBitDepthKey: @16,
        AVLinearPCMIsFloatKey: @NO, AVLinearPCMIsBigEndianKey: @NO, AVLinearPCMIsNonInterleaved: @NO};
    AVAssetReaderTrackOutput *output = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:pcm];
    if (![reader canAddOutput:output]) return SGL(@"An audio track could not be read.");
    output.alwaysCopiesSampleData = NO;
    [reader addOutput:output];
    if (![reader startReading]) return SGMovieErrorText(reader.error);

    CMSampleBufferRef sample;
    while ((sample = [output copyNextSampleBuffer])) {
        BOOL counted = SGCountScreenMovieSamples(sample, count, nonzeroCount);
        CFRelease(sample);
        if (!counted) {
            [reader cancelReading];
            return SGL(@"An audio track could not be read.");
        }
    }
    return reader.status == AVAssetReaderStatusCompleted ? nil : SGMovieErrorText(reader.error);
}

static NSDictionary<NSString *, NSString *> *SGInspectScreenCaptureMovie(NSURL *url) {
    NSError *error = nil;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{AVURLAssetReferenceRestrictionsKey: @(AVAssetReferenceRestrictionForbidAll)}];
    NSArray<AVAssetTrack *> *tracks = SGReadMovieTracks(asset, &error);
    if (!tracks) return @{@"Movie inspection error": SGMovieErrorText(error)};

    NSUInteger videoTracks = 0, audioTracks = 0;
    uint64_t count = 0, nonzeroCount = 0;
    NSString *failure = nil;
    for (AVAssetTrack *track in tracks) {
        if ([track.mediaType isEqualToString:AVMediaTypeVideo]) videoTracks++;
        else if ([track.mediaType isEqualToString:AVMediaTypeAudio]) {
            audioTracks++;
            if (!failure) failure = SGCountScreenMovieTrack(asset, track, &count, &nonzeroCount);
        }
    }
    NSMutableDictionary<NSString *, NSString *> *readings = [@{@"Movie video tracks": @(videoTracks).stringValue,
        @"Movie audio tracks": @(audioTracks).stringValue, @"Checked audio samples": @(count).stringValue,
        @"Nonzero audio samples": @(nonzeroCount).stringValue} mutableCopy];
    if (failure) readings[@"Movie inspection error"] = failure;
    else readings[@"Audio silence check"] = SGL(!audioTracks ? @"No audio track was written." :
        (!count ? @"No audio samples could be checked." : (nonzeroCount ?
            @"The samples received include a nonzero value." : @"All checked samples are zero.")));
    return readings;
}

static NSDictionary<NSString *, NSString *> *SGInspectReplayKitMovie(NSURL *url) {
    NSError *error = nil;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    NSArray<AVAssetTrack *> *tracks = SGReadMovieTracks(asset, &error);
    if (!tracks) return @{@"Movie inspection error": SGMovieErrorText(error)};

    NSUInteger videoTracks = 0;
    NSMutableArray<AVAssetTrack *> *audioTracks = [NSMutableArray array];
    for (AVAssetTrack *track in tracks) {
        if ([track.mediaType isEqualToString:AVMediaTypeVideo]) videoTracks++;
        else if ([track.mediaType isEqualToString:AVMediaTypeAudio]) [audioTracks addObject:track];
    }
    NSMutableDictionary<NSString *, NSString *> *results = [@{@"Movie video tracks": [@(videoTracks) stringValue],
        @"Movie audio tracks": [@(audioTracks.count) stringValue]} mutableCopy];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSTimeInterval duration = CMTimeGetSeconds(asset.duration);
#pragma clang diagnostic pop
    if (isfinite(duration) && duration >= 0) results[@"Duration"] = [NSString stringWithFormat:@"%.2f s", duration];
    size_t checkedFrames = 0;
    BOOL nonzero = NO;
    NSDictionary *pcm = @{AVFormatIDKey: @(kAudioFormatLinearPCM), AVLinearPCMBitDepthKey: @16,
        AVLinearPCMIsFloatKey: @NO, AVLinearPCMIsBigEndianKey: @NO, AVLinearPCMIsNonInterleaved: @NO};
    for (AVAssetTrack *track in audioTracks) {
        AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&error];
        if (!reader) { results[@"Movie inspection error"] = SGMovieErrorText(error); break; }
        reader.timeRange = CMTimeRangeMake(track.timeRange.start, CMTimeMake(SGReplayKitRecordingSeconds, 1));
        AVAssetReaderTrackOutput *output = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:pcm];
        if (![reader canAddOutput:output]) {
            results[@"Movie inspection error"] = SGL(@"An audio track could not be read.");
            break;
        }
        [reader addOutput:output];
        output.alwaysCopiesSampleData = NO;
        if (![reader startReading]) { results[@"Movie inspection error"] = SGMovieErrorText(reader.error); break; }
        CMSampleBufferRef sample;
        while ((sample = [output copyNextSampleBuffer])) {
            CMBlockBufferRef data = CMSampleBufferGetDataBuffer(sample);
            CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
            const AudioStreamBasicDescription *pcmFormat = format ? CMAudioFormatDescriptionGetStreamBasicDescription(format) : NULL;
            size_t frameSize = pcmFormat ? pcmFormat->mBytesPerFrame : 0;
            char bytes[4096];
            if (data && frameSize && CMSampleBufferDataIsReady(sample)) {
                size_t frames = MIN((size_t)CMSampleBufferGetNumSamples(sample), sizeof(bytes) / frameSize);
                size_t byteCount = frames * frameSize;
                if (byteCount && CMBlockBufferCopyDataBytes(data, 0, byteCount, bytes) == kCMBlockBufferNoErr) {
                    checkedFrames += frames;
                    if (!SGAudioBytesAreZero(bytes, byteCount)) nonzero = YES;
                }
            }
            CFRelease(sample);
        }
        if (reader.status != AVAssetReaderStatusCompleted) {
            results[@"Movie inspection error"] = SGMovieErrorText(reader.error);
            break;
        }
    }
    results[@"Audio silence check"] = checkedFrames ? [NSString stringWithFormat:SGL(nonzero ?
        @"Checked %zu audio frames and found a nonzero sample." : @"Checked %zu audio frames: all inspected samples are zero."), checkedFrames] :
        SGL(audioTracks.count ? @"No audio samples could be checked." : @"No sound samples were returned.");
    return results;
}

@interface SGMovieRecording : NSObject <AVCaptureFileOutputRecordingDelegate>
@property (nonatomic, strong) AVCaptureMovieFileOutput *output;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) NSURL *directory;
@property (nonatomic, strong) NSURL *file;
@property (nonatomic, copy) void (^report)(NSString *key, NSString *value);
@property (nonatomic, copy) dispatch_block_t completed;
@property (nonatomic) BOOL submitted;
@property (nonatomic) BOOL stopRequested;
@property (nonatomic) BOOL finished;
- (void)start;
- (void)requestStop;
- (void)finish;
@end

@implementation SGMovieRecording
- (void)removeTemporaryFile {
    NSError *error = nil;
    if (![NSFileManager.defaultManager removeItemAtURL:self.directory error:&error] &&
        !([error.domain isEqualToString:NSCocoaErrorDomain] && error.code == NSFileNoSuchFileError))
        self.report(@"Temporary file cleanup", SGMovieErrorText(error));
}
- (void)finish {
    if (self.finished) return;
    self.finished = YES;
    [self removeTemporaryFile];
    self.completed();
}
- (void)requestStop {
    if (!self.submitted || self.stopRequested || self.finished) return;
    self.stopRequested = YES;
    @try { [self.output stopRecording]; }
    @catch (NSException *exception) {
        self.report(@"Movie recording error", [NSString stringWithFormat:@"%@: %@", exception.name, exception.reason ?: exception.name]);
        [self finish];
    }
}
- (void)start {
    @try {
        [self.output startRecordingToOutputFileURL:self.file recordingDelegate:self];
        self.submitted = YES;
        self.report(@"Movie recording request", SGL(@"Recording request sent"));
        self.report(@"Movie recording callback", SGL(@"Waiting for recording callbacks…"));
    } @catch (NSException *exception) {
        self.report(@"Movie recording request", SGL(@"Could not submit the recording request."));
        self.report(@"Movie recording error", [NSString stringWithFormat:@"%@: %@", exception.name, exception.reason ?: exception.name]);
        [self finish];
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), self.queue, ^{
        if (self.finished) return;
        [self requestStop];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), self.queue, ^{
            if (self.finished) return;
            self.report(@"Movie recording callback", SGL(@"No recording completion was received."));
            [self finish];
        });
    });
}
- (void)inspectFrameFromTrack:(AVAssetTrack *)track inAsset:(AVAsset *)asset {
    NSError *error = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&error];
    if (!reader) { self.report(@"Decoded movie frame", SGMovieErrorText(error)); return; }
    NSDictionary *settings = @{(__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)};
    AVAssetReaderTrackOutput *output = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:settings];
    if (![reader canAddOutput:output]) {
        self.report(@"Decoded movie frame", SGL(@"The video track could not be opened for decoding."));
        return;
    }
    output.alwaysCopiesSampleData = NO;
    [reader addOutput:output];
    if (![reader startReading]) { self.report(@"Decoded movie frame", SGMovieErrorText(reader.error)); return; }
    CMSampleBufferRef sample;
    while ((sample = [output copyNextSampleBuffer])) {
        CVPixelBufferRef image = CMSampleBufferGetImageBuffer(sample);
        if (image) {
            NSString *reading = [NSString stringWithFormat:@"%@: %zu × %zu\n%@: %@\n%@: %@",
                SGL(@"Image size"), CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image),
                SGL(@"Pixel format"), SGPixelFormatText(CVPixelBufferGetPixelFormatType(image)),
                SGL(@"Black-value sample"), SGBlackSampleText(image)];
            CFRelease(sample);
            if (reader.status == AVAssetReaderStatusReading) [reader cancelReading];
            self.report(@"Decoded movie frame", reading);
            return;
        }
        CFRelease(sample);
    }
    self.report(@"Decoded movie frame", reader.error ? SGMovieErrorText(reader.error) : SGL(@"No decoded frame was returned."));
}
- (void)inspectFile {
    NSError *error = nil;
    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:self.file.path error:&error];
    if (!attributes) {
        BOOL missing = [error.domain isEqualToString:NSCocoaErrorDomain] &&
            (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError);
        self.report(@"Movie file", missing ? SGL(@"No movie file was written.") : SGMovieErrorText(error));
        return;
    }
    self.report(@"Movie file", [NSString stringWithFormat:@"%llu %@", [attributes fileSize], SGL(@"bytes")]);
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:self.file options:nil];
    NSArray<AVAssetTrack *> *tracks = SGReadMovieTracks(asset, &error);
    if (!tracks) {
        self.report(@"Movie inspection error", SGMovieErrorText(error));
        return;
    }
    NSMutableArray<AVAssetTrack *> *videoTracks = [NSMutableArray array];
    NSUInteger audioTracks = 0;
    for (AVAssetTrack *track in tracks) {
        if ([track.mediaType isEqualToString:AVMediaTypeVideo]) [videoTracks addObject:track];
        else if ([track.mediaType isEqualToString:AVMediaTypeAudio]) audioTracks++;
    }
    self.report(@"Movie video tracks", [@(videoTracks.count) stringValue]);
    self.report(@"Movie audio tracks", [@(audioTracks) stringValue]);
    if (!videoTracks.count) return;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&error];
    if (!reader) { self.report(@"Movie inspection error", SGMovieErrorText(error)); return; }
    for (AVAssetTrack *track in videoTracks) {
        AVAssetReaderTrackOutput *output = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:nil];
        if (![reader canAddOutput:output]) {
            self.report(@"Movie inspection error", SGL(@"The video track could not be read."));
            return;
        }
        output.alwaysCopiesSampleData = NO;
        [reader addOutput:output];
    }
    if (![reader startReading]) { self.report(@"Movie inspection error", SGMovieErrorText(reader.error)); return; }
    uint64_t sampleCount = 0;
    for (AVAssetReaderOutput *output in reader.outputs) {
        CMSampleBufferRef sample;
        while ((sample = [output copyNextSampleBuffer])) {
            sampleCount += (uint64_t)CMSampleBufferGetNumSamples(sample);
            CFRelease(sample);
        }
    }
    if (reader.status == AVAssetReaderStatusCompleted) self.report(@"Movie video samples", [@(sampleCount) stringValue]);
    else self.report(@"Movie inspection error", SGMovieErrorText(reader.error));
    [self inspectFrameFromTrack:videoTracks.firstObject inAsset:asset];
}
- (void)captureOutput:(AVCaptureFileOutput *)output didStartRecordingToOutputFileAtURL:(NSURL *)fileURL fromConnections:(NSArray<AVCaptureConnection *> *)connections {
    dispatch_async(self.queue, ^{
        if (output != self.output || self.finished) return;
        self.report(@"Movie recording callback", SGL(@"Recording started writing."));
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), self.queue, ^{ [self requestStop]; });
    });
}
- (void)captureOutput:(AVCaptureFileOutput *)output didFinishRecordingToOutputFileAtURL:(NSURL *)fileURL fromConnections:(NSArray<AVCaptureConnection *> *)connections error:(NSError *)error {
    dispatch_async(self.queue, ^{
        if (output != self.output) return;
        if (self.finished) { [self removeTemporaryFile]; return; }
        self.report(@"Movie recording callback", SGL(@"Recording completion received."));
        if (error) self.report(@"Movie recording error", SGMovieErrorText(error));
        @try { [self inspectFile]; }
        @catch (NSException *exception) {
            self.report(@"Movie inspection error", [NSString stringWithFormat:@"%@: %@", exception.name, exception.reason ?: exception.name]);
        } @finally { [self finish]; }
    });
}
@end

@interface SGLivePhotoCapture : NSObject <AVCapturePhotoCaptureDelegate>
@property (nonatomic, strong) AVCaptureSession *session;
@property (nonatomic, weak) AVCapturePhotoOutput *output;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) NSURL *directory;
@property (nonatomic, strong) NSURL *file;
@property (nonatomic, copy) void (^report)(NSString *key, NSString *value);
@property (nonatomic, copy) dispatch_block_t completed;
@property (nonatomic) int64_t requestID;
@property (nonatomic) BOOL movieCallbackReceived;
@property (nonatomic) BOOL movieReady;
@property (nonatomic) BOOL finished;
- (void)submitWithSettings:(AVCapturePhotoSettings *)settings;
- (void)finish;
@end

@implementation SGLivePhotoCapture
- (void)removeTemporaryDirectory {
    if (!self.directory) return;
    NSError *error = nil;
    if (![NSFileManager.defaultManager removeItemAtURL:self.directory error:&error] &&
        !([error.domain isEqualToString:NSCocoaErrorDomain] && error.code == NSFileNoSuchFileError))
        self.report(@"Temporary file cleanup", SGMovieErrorText(error));
}
- (void)finish {
    if (self.finished) return;
    self.finished = YES;
    [self.session stopRunning];
    self.session = nil;
    [self removeTemporaryDirectory];
    self.completed();
}
- (void)submitWithSettings:(AVCapturePhotoSettings *)settings {
    self.requestID = settings.uniqueID;
    self.report(@"Photo request number", [@(self.requestID) stringValue]);
    [self.output capturePhotoWithSettings:settings delegate:self];
    self.report(@"Photo completion", SGL(@"Not received"));
    // Keep this request's delegate alive through Stop and possible late callbacks.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 12 * NSEC_PER_SEC), self.queue, ^{
        if (self.finished) return;
        self.report(@"Photo completion", SGL(@"No photo completion was received."));
        [self finish];
    });
}
- (void)inspectMovieWithTracks:(BOOL)includeTracks {
    NSError *error = nil;
    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:self.file.path error:&error];
    if (!attributes) {
        BOOL missing = [error.domain isEqualToString:NSCocoaErrorDomain] &&
            (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError);
        self.report(@"Movie file", missing ? SGL(@"No movie file was written.") : SGMovieErrorText(error));
        return;
    }
    self.report(@"Movie file", [NSString stringWithFormat:@"%llu %@", [attributes fileSize], SGL(@"bytes")]);
    if (!includeTracks) return;
    @try {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:self.file options:nil];
        NSArray<AVAssetTrack *> *tracks = SGReadMovieTracks(asset, &error);
        if (!tracks) {
            self.report(@"Movie inspection error", SGMovieErrorText(error));
            return;
        }
        NSUInteger videoTracks = 0, audioTracks = 0;
        for (AVAssetTrack *track in tracks) {
            if ([track.mediaType isEqualToString:AVMediaTypeVideo]) videoTracks++;
            else if ([track.mediaType isEqualToString:AVMediaTypeAudio]) audioTracks++;
        }
        self.report(@"Movie video tracks", [@(videoTracks) stringValue]);
        self.report(@"Movie audio tracks", [@(audioTracks) stringValue]);
    } @catch (NSException *exception) {
        self.report(@"Movie inspection error", [NSString stringWithFormat:@"%@: %@", exception.name, exception.reason ?: exception.name]);
    }
}
- (void)captureOutput:(AVCapturePhotoOutput *)output didFinishProcessingPhoto:(AVCapturePhoto *)photo error:(NSError *)error {
    AVCaptureResolvedPhotoSettings *resolved = photo.resolvedSettings;
    dispatch_async(self.queue, ^{
        if (self.finished || output != self.output || (resolved && resolved.uniqueID != self.requestID)) return;
        self.report(@"Photo processing", SGL(error ? @"Not received" : @"Received"));
        if (error) self.report(@"Photo processing error", SGMovieErrorText(error));
    });
}
- (void)captureOutput:(AVCapturePhotoOutput *)output didFinishProcessingLivePhotoToMovieFileAtURL:(NSURL *)fileURL
    duration:(CMTime)duration photoDisplayTime:(CMTime)photoDisplayTime resolvedSettings:(AVCaptureResolvedPhotoSettings *)resolvedSettings error:(NSError *)error {
    dispatch_async(self.queue, ^{
        if (output != self.output || !resolvedSettings || resolvedSettings.uniqueID != self.requestID) return;
        if (self.finished) { [self removeTemporaryDirectory]; return; }
        self.movieCallbackReceived = YES;
        BOOL expectedFile = [fileURL isEqual:self.file];
        self.report(@"Live Photo clip", error ? SGMovieErrorText(error) : SGL(expectedFile ?
            @"Received" : @"The camera returned an unexpected clip location."));
        if (!error && expectedFile) {
            // The movie is fully written here, independently of the final still capture callback.
            self.movieReady = YES;
            [self inspectMovieWithTracks:YES];
        }
    });
}
- (void)captureOutput:(AVCapturePhotoOutput *)output didFinishCaptureForResolvedSettings:(AVCaptureResolvedPhotoSettings *)resolvedSettings error:(NSError *)error {
    dispatch_async(self.queue, ^{
        if (output != self.output || (resolvedSettings && resolvedSettings.uniqueID != self.requestID)) return;
        if (self.finished) { [self removeTemporaryDirectory]; return; }
        self.report(@"Photo completion", SGL(resolvedSettings ? @"Received" : @"No photo details were returned."));
        self.report(@"Photo completion error", error ? SGMovieErrorText(error) : SGL(@"None"));
        if (!self.movieCallbackReceived) self.report(@"Live Photo clip", SGL(@"No Live Photo clip was returned."));
        if (!self.movieReady) [self inspectMovieWithTracks:NO];
        [self finish];
    });
}
@end

@interface SGLegacyLocationCheckDelegate : NSObject <CLLocationManagerDelegate>
@property (nonatomic, weak) SGProbe *probe;
@end

@interface SGProbe () <CLLocationManagerDelegate, MKMapViewDelegate, AVCaptureAudioDataOutputSampleBufferDelegate,
    AVCaptureVideoDataOutputSampleBufferDelegate, AVCapturePhotoCaptureDelegate,
    AVCaptureMetadataOutputObjectsDelegate, AVCaptureDepthDataOutputDelegate, AVCaptureDataOutputSynchronizerDelegate,
    AVAudioRecorderDelegate, CBCentralManagerDelegate, NFCNDEFReaderSessionDelegate,
    ARSessionDelegate, ARSCNViewDelegate, HMHomeManagerDelegate, VNDocumentCameraViewControllerDelegate,
    UIImagePickerControllerDelegate, UINavigationControllerDelegate>
@property (nonatomic, copy, readwrite) NSString *identifier;
@property (atomic, readwrite, getter=isRunning) BOOL running;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *values;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) id processInfoObserver;
@property (nonatomic, strong) id cellularInfo;
@property (nonatomic, strong) SGCellularCheckDelegate *cellularDelegate;
@property (nonatomic, strong) NSMutableArray *cellularObservers;
@property (nonatomic) SGCellularListeners cellularListeners;
@property (nonatomic, strong) id researchReader;
@property (nonatomic, strong) id researchRequest;
@property (nonatomic, strong) SGResearchCheckDelegate *researchDelegate;
@property (nonatomic, strong) CMMotionManager *motionManager;
@property (nonatomic, strong) NSOperationQueue *firstMotionQueue;
@property (nonatomic, strong) CMLogItem *savedMotionSample;
@property (nonatomic, copy) NSArray<CMDeviceMotion *> *savedRepeatMotionSamples;
@property (nonatomic, strong) CMLogItem *previousMotionSampleCopy;
@property (nonatomic, strong) CMAttitude *savedMotionAttitude;
@property (nonatomic, strong) CMAttitude *savedMotionAttitudeCopy;
@property (nonatomic, strong) CMAttitude *lastCalculatedAttitude;
@property (nonatomic, strong) CMLogItem *motionComparisonSample;
@property (nonatomic, strong) CMAttitude *motionComparisonAttitude;
@property (nonatomic, copy) NSString *motionComparisonTime;
@property (nonatomic, copy) NSString *savedMotionAttitudeIssue;
@property (nonatomic, copy) NSString *savedMotionAttitudeCopyIssue;
@property (nonatomic, strong) id savedLegacyAccelerationSample;
@property (nonatomic, strong) id legacyAccelerometer;
@property (nonatomic, strong) SGLegacyAccelerationDelegate *legacyAccelerationDelegate;
@property (nonatomic, weak) id priorAccelerationDelegate;
@property (nonatomic) double priorAccelerationInterval;
@property (nonatomic, strong) CMPedometer *pedometer;
@property (nonatomic, strong) CMPedometerData *savedPedometerSample;
@property (nonatomic, strong) CMPedometer *pedometerEventManager;
@property (nonatomic) BOOL pedometerEventsStarted;
@property (nonatomic, strong) id legacyStepCounter;
@property (nonatomic, strong) CMMotionActivityManager *activityManager;
@property (nonatomic, strong) CMAltimeter *altimeter;
@property (nonatomic, strong) CMMotionManager *ambientPressureManager;
@property (nonatomic) BOOL relativeAltitudeStarted;
@property (nonatomic) BOOL absoluteAltitudeStarted;
@property (nonatomic, strong) id headphoneManager;
@property (nonatomic, strong) CLLocationManager *locationManager;
@property (nonatomic, strong) id locationCacheObserver;
@property (nonatomic, strong) SGLegacyLocationCheckDelegate *legacyLocationDelegate;
@property (nonatomic, copy) NSArray<NSNumber *> *legacyFixedLocationProfile;
@property (nonatomic, strong) NSMutableArray<NSString *> *legacyFixedLocationUpdates;
@property (nonatomic) NSUInteger legacyPreviousLocationCount;
@property (nonatomic, strong) MKMapView *mapLocationView;
@property (nonatomic, strong) id locationUpdater;
@property (nonatomic, strong) id savedLocationUpdate;
@property (nonatomic, strong) NSDate *savedLocationUpdateDate;
@property (nonatomic) NSUInteger validLocationCount;
@property (nonatomic, strong) id locationConditionMonitor;
@property (nonatomic, strong) CLLocation *savedLocationSample;
@property (nonatomic, strong) id savedLocationFloor;
@property (nonatomic, strong) CLFloor *previousLocationFloorCopy;
@property (nonatomic, strong) id savedLocationSource;
@property (nonatomic, copy) NSArray *savedLocationTransforms;
@property (nonatomic, strong) CLHeading *savedHeadingSample;
@property (nonatomic, strong) CLVisit *savedVisitSample;
@property (nonatomic) BOOL significantLocationStarted;
@property (nonatomic) BOOL visitMonitoringRequested;
@property (nonatomic, strong) CLLocationManager *regionObserver;
@property (nonatomic, strong) CLRegion *checkRegion;
@property (nonatomic) BOOL regionStateRequested;
@property (nonatomic) SGProbeRegionRegistrationAction regionRegistrationAction;
@property (nonatomic, strong) NSMutableArray<NSString *> *regionCallbackOrder;
@property (nonatomic, strong) AVAudioRecorder *recorder;
@property (nonatomic, strong) AVAudioEngine *engine;
@property (nonatomic, strong) SGReplayKitCheck *replayKitCheck;
@property (nonatomic, strong) SGScreenCaptureCheck *screenCaptureCheck;
@property (nonatomic) BOOL screenCaptureStopRequested;
@property (nonatomic, strong) AUAudioUnit *audioUnit;
@property (nonatomic, strong) SGAudioUnitInputStorage *audioUnitStorage;
@property (nonatomic, strong) SGAudioQueueInputStorage *audioQueueStorage;
@property (nonatomic) BOOL audioUnitResourcesAllocated;
@property (nonatomic) BOOL audioUnitStartAttempted;
@property (nonatomic, strong) NSURL *recordingURL;
@property (nonatomic, strong) AVCaptureSession *captureSession;
@property (nonatomic, strong) VNDocumentCameraViewController *documentScanner;
@property (nonatomic, strong) VNDocumentCameraScan *savedDocumentScan;
@property (nonatomic) BOOL documentScannerOpening;
@property (nonatomic) NSUInteger documentScanCancellations;
@property (nonatomic, strong) UIImagePickerController *cameraPicker;
@property (nonatomic) BOOL cameraPickerOpening;
@property (nonatomic) NSUInteger cameraPickerCancellations;
@property (nonatomic) NSUInteger cameraPickerCompletions;
@property (nonatomic) NSUInteger cameraPickerPhotos;
@property (nonatomic, strong) AVCaptureOutput *directCaptureOutput;
@property (nonatomic, strong) id savedCaptureAudioChannel;
@property (nonatomic) NSUInteger directCaptureGeneration;
@property (atomic) NSUInteger directCaptureSampleCount;
@property (atomic) NSUInteger droppedVideoFrameCount;
@property (nonatomic, strong) AVCaptureDepthDataOutput *depthCaptureOutput;
@property (nonatomic, strong) AVDepthData *savedDepthSample;
@property (nonatomic, strong) AVCaptureDevice *savedCameraPressureDevice;
@property (nonatomic, strong) AVCaptureSystemPressureState *savedCameraPressure;
@property (nonatomic) NSUInteger depthCaptureGeneration;
@property (nonatomic) SGDepthCheckReadings depthReadings;
@property (nonatomic) BOOL presentationDepthSampleRequested;
@property (nonatomic, copy) NSDictionary<NSString *, id> *pendingDepthPresentation;
@property (nonatomic) uint32_t lastPresentedAudioBuffer;
@property (nonatomic, strong) SGMovieRecording *movieRecording;
@property (nonatomic, strong) SGLivePhotoCapture *livePhotoCapture;
@property (nonatomic, strong) AVCapturePhotoOutput *photoOutput;
@property (nonatomic) NSUInteger photoCaptureGeneration;
@property (nonatomic) int64_t photoRequestID;
@property (nonatomic) BOOL photoRequestPending;
@property (nonatomic) BOOL photoDepthRequested;
@property (nonatomic) BOOL portraitMatteRequested;
@property (nonatomic, copy) NSArray<NSString *> *semanticMatteTypes;
@property (nonatomic, copy) NSDictionary<NSString *, id> *savedPhotoMattes;
@property (nonatomic, strong) AVCapturePhoto *savedDepthPhoto;
@property (nonatomic, strong) AVDepthData *savedPhotoDepth;
@property (nonatomic, strong) id savedPhotoBacking;
@property (atomic, strong) id legacyPhotoOutput;
@property (nonatomic, strong) id metadataOutput;
@property (nonatomic, strong) id metadataVideoOutput;
@property (nonatomic, strong) id metadataAudioOutput;
@property (nonatomic, strong) id metadataDepthOutput;
@property (nonatomic, strong) id metadataSynchronizer;
@property (nonatomic, copy) AVMediaType metadataConnectionMediaType;
@property (nonatomic, strong) AVCaptureConnection *originalDetectionConnection;
@property (nonatomic, copy) NSString *firstBlankDetectionUpdate;
@property (nonatomic) BOOL metadataUninjected;
@property (nonatomic, strong) NSDictionary *savedSynchronizedGroup;
@property (nonatomic) BOOL synchronizedGroupQueued;
@property (nonatomic, strong) id captureErrorObserver;
@property (nonatomic, strong) SGCameraDeviceObserver *cameraDeviceObserver;
@property (nonatomic, copy) void (^cameraFocusOnceAction)(void);
@property (nonatomic, strong) AVCaptureDevice *cameraFocusDeviceToRestore;
@property (nonatomic) AVCaptureFocusMode cameraFocusModeToRestore;
@property (nonatomic, strong) id cameraSceneChangeObserver;
@property (nonatomic, strong) AVCaptureDevice *cameraSceneDeviceToRestore;
@property (nonatomic) NSUInteger cameraSceneChangeCount;
@property (nonatomic) NSUInteger metadataCaptureGeneration;
@property (nonatomic) NSUInteger metadataUpdateCount;
@property (nonatomic) NSUInteger synchronizedVideoFrameCount;
@property (nonatomic) NSUInteger synchronizedAudioBufferCount;
@property (nonatomic, copy) NSString *lastSynchronizedPixelCheck;
@property (nonatomic, copy) NSString *lastSynchronizedSoundCheck;
@property (nonatomic) NSTimeInterval metadataLastDisplayTime;
@property (nonatomic) BOOL metadataDisplayScheduled;
@property (nonatomic, copy) dispatch_block_t metadataPendingDisplay;
@property (nonatomic, strong) CBCentralManager *central;
@property (nonatomic, strong) NFCNDEFReaderSession *tagSession;
@property (nonatomic, strong) ARSession *arSession;
@property (nonatomic) SGARAudioCounts arAudioCounts;
@property (nonatomic, strong) ARSCNView *arSurfaceView;
@property (nonatomic) NSUInteger arViewRenderCount;
@property (nonatomic, readwrite, getter=isARRenderingPaused) BOOL arRenderingPaused;
@property (nonatomic, strong) SCNNode *arRenderedSampleMarker;
@property (nonatomic, strong) ARCamera *savedARCamera;
@property (nonatomic, strong) ARLightEstimate *savedARLightEstimate;
@property (nonatomic, strong) ARLightEstimate *savedARLightCopy;
@property (nonatomic, strong) ARRaycastQuery *savedARRaycastQuery;
@property (nonatomic, strong) ARRaycastQuery *appCreatedARRaycastQuery;
@property (nonatomic, strong) id savedARSceneDepth;
@property (nonatomic, strong) id savedARSmoothedDepth;
@property (nonatomic, strong) ARFrame *savedARDepthFrame;
@property (nonatomic) BOOL checkingPairedSceneDepth;
@property (nonatomic, strong) NSUUID *arCheckAnchorIdentifier;
@property (nonatomic, strong) ARAnchor *arCheckAnchor;
@property (nonatomic) BOOL arCheckAnchorSeen;
@property (nonatomic) SGARAnchorEventCounts arAnchorEvents;
@property (nonatomic) NSUInteger arSessionGeneration;
@property (nonatomic) BOOL arWorldMapPending;
@property (nonatomic) BOOL arReferenceObjectPending;
@property (nonatomic, strong) id arTrackedRaycast;
@property (nonatomic) NSUInteger arSurfaceRequest;
@property (nonatomic, strong) HMHomeManager *homeManager;
@property (nonatomic, strong) HKHealthStore *healthStore;
@property (nonatomic, strong) HKQuery *healthQuery;
@property (nonatomic, strong) NSMutableArray<GCMotion *> *controllerMotions;
@property (nonatomic, strong) NSMutableDictionary<NSValue *, NSNumber *> *controllerPriorActive;
@property (nonatomic, strong) nw_path_monitor_t pathMonitor;
@property (nonatomic, strong) nw_path_t savedNetworkPath;
@property (nonatomic, strong) SGNetworkInterfaceSample *savedNetworkInterfaces;
@property (nonatomic) SGInputState *audioState;
@property (nonatomic, strong) NSMutableData *engineCounterStorage;
@property (nonatomic, strong) SGAudioCheckStorage *audioSinkStorage;
@property (nonatomic, copy) dispatch_block_t finishMixedAudioCheck;
@property (nonatomic, copy) dispatch_block_t restoreMutedSpeechCheck;
@property (nonatomic, strong) AVAudioInputNode *observedEngineInput;
@property (nonatomic, copy) NSArray *engineInputObservers;
@property (nonatomic) AudioUnit observedEngineUnit;
@property (nonatomic) AudioStreamBasicDescription observedEngineFormat;
@property (nonatomic) uintptr_t engineInputToken;
@property (nonatomic) BOOL audioSessionActive;
@property (nonatomic) BOOL hasAudioTap;
@property (nonatomic) BOOL audioFloatSamples;
@property (nonatomic) BOOL remoteIOHasNonzeroSamples;
@property (nonatomic) uint64_t remoteIOPostRenderSamples;
@property (nonatomic) BOOL remoteIOPostRenderHasNonzeroSamples;
@property (nonatomic, copy) NSArray *batteryObservers;
@property (nonatomic) BOOL priorBatteryMonitoring;
@property (nonatomic, strong) id brightnessObserver;
@property (nonatomic, strong) id orientationObserver;
@property (nonatomic, strong) id proximityObserver;
@property (nonatomic, copy) dispatch_block_t restoreProximityMonitoring;
@property (nonatomic) BOOL ownsDeviceMonitoring;
@property (atomic) NSUInteger generation;
@property (atomic) NSUInteger sampleCount;
@property (nonatomic, strong) dispatch_queue_t captureQueue;
@property (nonatomic, strong) dispatch_queue_t recordedMotionQueue;
- (void)recordLegacyLocation:(CLLocation *)location previous:(CLLocation *)previous manager:(CLLocationManager *)manager;
- (void)stopKeepingLocationManager:(BOOL)keepLocationManager;
@end

@implementation SGLegacyLocationCheckDelegate
- (void)locationManager:(CLLocationManager *)manager didUpdateToLocation:(CLLocation *)location fromLocation:(CLLocation *)previous {
    [self.probe recordLegacyLocation:location previous:previous manager:manager];
}
- (void)locationManager:(CLLocationManager *)manager didFailWithError:(NSError *)error {
    [self.probe locationManager:manager didFailWithError:error];
}
- (void)locationManager:(CLLocationManager *)manager didChangeAuthorizationStatus:(CLAuthorizationStatus)status {
    [self.probe readPermission];
}
- (void)locationManagerDidChangeAuthorization:(CLLocationManager *)manager {
    [self.probe readPermission];
}
@end

@implementation SGProbe
- (instancetype)initWithIdentifier:(NSString *)identifier {
    if ((self = [super init])) {
        _identifier = [identifier copy];
        _values = [NSMutableDictionary dictionary];
        _captureQueue = [identifier isEqualToString:@"camera-preview"] || [identifier isEqualToString:@"camera-depth"] ?
            SGPreviewCaptureQueue() : dispatch_queue_create("dev.torrekie.reverie.check.capture", DISPATCH_QUEUE_SERIAL);
        _recordedMotionQueue = dispatch_queue_create("dev.torrekie.reverie.check.recorded-motion", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}
- (void)dealloc {
    [_audioQueueStorage stopAndDispose];
    _savedNetworkInterfaces = nil;
    if (_locationCacheObserver) [NSNotificationCenter.defaultCenter removeObserver:_locationCacheObserver];
    if (_processInfoObserver) [NSNotificationCenter.defaultCenter removeObserver:_processInfoObserver];
    for (id observer in _batteryObservers) [NSNotificationCenter.defaultCenter removeObserver:observer];
    if (_brightnessObserver) [NSNotificationCenter.defaultCenter removeObserver:_brightnessObserver];
    if (_orientationObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:_orientationObserver];
        [UIDevice.currentDevice endGeneratingDeviceOrientationNotifications];
    }
    if (_proximityObserver) [NSNotificationCenter.defaultCenter removeObserver:_proximityObserver];
    for (id observer in _engineInputObservers) [NSNotificationCenter.defaultCenter removeObserver:observer];
    if (_engineInputToken) atomic_store(&SGEngineInputCounts.token, 0);
    if (_cameraSceneChangeObserver) [NSNotificationCenter.defaultCenter removeObserver:_cameraSceneChangeObserver];
    for (id observer in _cellularObservers) [NSNotificationCenter.defaultCenter removeObserver:observer];
    SGClearCellularListeners(_cellularInfo, _cellularListeners);
}
- (void)show:(NSString *)key value:(NSString *)value {
    if (![NSThread isMainThread]) {
        NSUInteger generation = self.generation;
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (weakSelf.generation == generation) [weakSelf show:key value:value];
        });
        return;
    }
    self.values[key] = value ?: SGL(@"No value");
    if (self.updated) self.updated([self.values copy]);
}
- (void)received:(NSString *)value {
    if (!self.running) return;
    NSUInteger generation = self.generation;
    if (![NSThread isMainThread]) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (weakSelf.running && weakSelf.generation == generation) [weakSelf received:value];
        });
        return;
    }
    [self show:@"Value" value:value];
    [self show:@"Last update" value:[NSDateFormatter localizedStringFromDate:[NSDate date] dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle]];
}
- (void)error:(NSError *)error {
    if (!error) return;
    [self show:@"Error" value:[NSString stringWithFormat:@"%@\n%@ (%ld)", error.localizedDescription, error.domain, (long)error.code]];
}
- (void)presentSample:(NSDictionary<NSString *, id> *)sample {
    void (^update)(NSDictionary *) = self.presentationUpdated;
    if (self.running && update) update(sample);
}
- (void)presentVectorX:(double)x y:(double)y z:(double)z {
    if (self.presentationUpdated) [self presentSample:isfinite(x) && isfinite(y) && isfinite(z) ?
        @{@"x": @(x), @"y": @(y), @"z": @(z)} : nil];
}
- (BOOL)presentationAvailable {
    NSString *identifier = self.identifier;
    if ([identifier isEqualToString:@"heading"]) return CLLocationManager.headingAvailable;
    if ([identifier isEqualToString:@"camera-preview"]) return [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo] != nil;
    if ([identifier isEqualToString:@"camera-depth"]) {
        const char *delegateAndQueue[] = {@encode(id), @encode(dispatch_queue_t)};
        return SGTypedProbeMethod(NSClassFromString(@"AVCaptureDepthDataOutput"), @selector(setDelegate:callbackQueue:), @encode(void), 2, delegateAndQueue) &&
            SGDepthCaptureFormat(NULL) != nil;
    }
    if ([identifier isEqualToString:@"engine"]) return AVAudioSession.sharedInstance.inputAvailable;
    if ([identifier isEqualToString:@"steps"]) {
        Class manager = NSClassFromString(@"CMPedometer");
        return [manager respondsToSelector:@selector(isStepCountingAvailable)] && [manager isStepCountingAvailable] &&
            [manager instancesRespondToSelector:@selector(startPedometerUpdatesFromDate:withHandler:)] &&
            [manager instancesRespondToSelector:@selector(stopPedometerUpdates)];
    }
    if ([identifier isEqualToString:@"altitude"]) {
        Class manager = NSClassFromString(@"CMAltimeter");
        return [manager respondsToSelector:@selector(isRelativeAltitudeAvailable)] && [manager isRelativeAltitudeAvailable] &&
            [manager instancesRespondToSelector:@selector(startRelativeAltitudeUpdatesToQueue:withHandler:)] &&
            [manager instancesRespondToSelector:@selector(stopRelativeAltitudeUpdates)];
    }
    if ([identifier isEqualToString:@"brightness"]) {
        return SGTypedProbeMethod(object_getClass(UIScreen.mainScreen), @selector(brightness), @encode(CGFloat), 0, NULL) != NULL;
    }
    CMMotionManager *manager = self.presentationMotionManager;
    if ([identifier isEqualToString:@"accel"]) return (manager ?: [CMMotionManager new]).accelerometerAvailable;
    if ([identifier isEqualToString:@"gyro"]) return (manager ?: [CMMotionManager new]).gyroAvailable;
    if ([identifier isEqualToString:@"magnetic"]) return (manager ?: [CMMotionManager new]).magnetometerAvailable;
    if ([identifier isEqualToString:@"motion"]) return (manager ?: [CMMotionManager new]).deviceMotionAvailable;
    return YES;
}
- (SGProbePresentationPermission)presentationPermission {
    NSString *identifier = self.identifier;
    if ([identifier isEqualToString:@"location"]) {
        switch ([self currentLocationAuthorization]) {
            case kCLAuthorizationStatusNotDetermined: return SGProbePresentationPermissionNotDetermined;
            case kCLAuthorizationStatusAuthorizedAlways:
            case kCLAuthorizationStatusAuthorizedWhenInUse: return SGProbePresentationPermissionAuthorized;
            case kCLAuthorizationStatusDenied: return SGProbePresentationPermissionDenied;
            case kCLAuthorizationStatusRestricted: return SGProbePresentationPermissionRestricted;
        }
        return SGProbePresentationPermissionRestricted;
    }
    BOOL steps = [identifier isEqualToString:@"steps"];
    if (steps || [identifier isEqualToString:@"altitude"]) {
        Class manager = NSClassFromString(steps ? @"CMPedometer" : @"CMAltimeter");
        SEL selector = @selector(authorizationStatus);
        IMP authorization = SGTypedProbeMethod(object_getClass(manager), selector, @encode(CMAuthorizationStatus), 0, NULL);
        // These APIs can ask on Start, even when the runtime cannot report authorization.
        if (!authorization) return SGProbePresentationPermissionNotDetermined;
        switch (((CMAuthorizationStatus (*)(id, SEL))authorization)(manager, selector)) {
            case CMAuthorizationStatusNotDetermined: return SGProbePresentationPermissionNotDetermined;
            case CMAuthorizationStatusAuthorized: return SGProbePresentationPermissionAuthorized;
            case CMAuthorizationStatusDenied: return SGProbePresentationPermissionDenied;
            case CMAuthorizationStatusRestricted: return SGProbePresentationPermissionRestricted;
        }
        return SGProbePresentationPermissionRestricted;
    }
    if ([identifier isEqualToString:@"engine"]) {
        switch (AVAudioSession.sharedInstance.recordPermission) {
            case AVAudioSessionRecordPermissionUndetermined: return SGProbePresentationPermissionNotDetermined;
            case AVAudioSessionRecordPermissionGranted: return SGProbePresentationPermissionAuthorized;
            case AVAudioSessionRecordPermissionDenied:
                return [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusRestricted ?
                    SGProbePresentationPermissionRestricted : SGProbePresentationPermissionDenied;
        }
        return SGProbePresentationPermissionRestricted;
    }
    if ([identifier isEqualToString:@"camera-preview"] || [identifier isEqualToString:@"camera-depth"]) {
        switch ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo]) {
            case AVAuthorizationStatusNotDetermined: return SGProbePresentationPermissionNotDetermined;
            case AVAuthorizationStatusAuthorized: return SGProbePresentationPermissionAuthorized;
            case AVAuthorizationStatusDenied: return SGProbePresentationPermissionDenied;
            case AVAuthorizationStatusRestricted: return SGProbePresentationPermissionRestricted;
        }
        return SGProbePresentationPermissionRestricted;
    }
    return SGProbePresentationPermissionNotRequired;
}
- (BOOL)isLocation {
    return [@[@"location", @"location-legacy", @"location-live", @"location-once", @"location-map", @"location-significant", @"location-visits", @"region-state", @"region-monitor", @"location-condition", @"heading", @"wifi", @"wifi-fetch"] containsObject:self.identifier];
}
- (BOOL)isResearchCheck {
    return [self.identifier isEqualToString:@"research"] || [self.identifier isEqualToString:@"research-devices"];
}
- (BOOL)isPhotoMatteCheck { return [self.identifier isEqualToString:@"photo-mattes"]; }
- (SEL)arSceneDepthSelector {
    if ([self.identifier isEqualToString:@"ar-scene-depth"]) return @selector(sceneDepth);
    if ([self.identifier isEqualToString:@"ar-smoothed-scene-depth"]) return @selector(smoothedSceneDepth);
    return NULL;
}
- (BOOL)supportsSavedSample {
    if ([self isCameraOnlySynchronization] || [self.identifier isEqualToString:@"camera-metadata-sync"] || [self isAmbientPressureCheck] ||
        [self arSceneDepthSelector] || [self.identifier isEqualToString:@"ar-face-depth"] || [self.identifier isEqualToString:@"camera-pressure"] || [self.identifier isEqualToString:@"camera-document"] ||
        [self.identifier isEqualToString:@"network"] || [self.identifier isEqualToString:@"motion-repeat-start"] || [self isPhotoMatteCheck]) return YES;
    return [@[@"location", @"location-legacy", @"location-live", @"location-once", @"location-significant", @"location-visits", @"location-condition", @"heading", @"accel", @"accel-poll", @"gyro", @"gyro-poll", @"magnetic", @"motion", @"legacy-acceleration", @"steps", @"steps-history", @"activity", @"activity-history", @"altitude", @"altitude-absolute", @"ar", @"camera-depth"] containsObject:self.identifier];
}
- (BOOL)hasSavedSample {
    return self.savedLocationSample != nil || self.savedLocationUpdate != nil || self.savedHeadingSample != nil || self.savedVisitSample != nil ||
        self.savedMotionSample != nil || self.savedRepeatMotionSamples != nil || self.savedLegacyAccelerationSample != nil || self.savedPedometerSample != nil ||
        self.savedARCamera != nil || self.savedARLightEstimate != nil ||
        self.savedSynchronizedGroup != nil || self.savedARRaycastQuery != nil || self.savedDepthSample != nil ||
        self.savedARSceneDepth != nil || self.savedCameraPressure != nil || self.savedDocumentScan != nil ||
        self.savedDepthPhoto != nil || self.savedPhotoMattes.count > 0 ||
        self.savedNetworkPath != nil || [self.savedNetworkInterfaces hasRetainedLists] || self.locationConditionMonitor != nil;
}
- (BOOL)canStop {
    if (self.screenCaptureStopRequested) return NO;
    return self.running || [self.replayKitCheck canRequestStop] || self.audioQueueStorage != nil || [self hasSavedSample];
}

- (void)requestStop {
    SGScreenCaptureCheck *check = self.screenCaptureCheck;
    if (!check) {
        [self stop];
        return;
    }
    if (!self.screenCaptureStopRequested) {
        self.screenCaptureStopRequested = YES;
        [self show:@"Status" value:SGL(@"Stopping…")];
        [check stop];
    }
}
- (NSString *)audioQueuePreparationAction {
    if (![@[@"audio-queue", @"audio-queue-dispatch"] containsObject:self.identifier]) return nil;
    SGAudioQueueInputStorage *storage = self.audioQueueStorage;
    if (storage && storage->preparation == SGAudioQueuePreparationAllocate) return @"Allocate input buffers";
    if (storage && storage->preparation == SGAudioQueuePreparationStart) return @"Start prepared queue";
    return @"Prepare input queue";
}
- (BOOL)canPrepareAudioQueue {
    SGAudioQueueInputStorage *storage = self.audioQueueStorage;
    return !self.running && self.audioQueuePreparationAction && (!storage || storage->preparation != SGAudioQueuePreparationNone);
}
- (NSString *)audioQueueInputMethod {
    return [self.identifier isEqualToString:@"audio-queue-dispatch"] ? @"AudioQueueNewInputWithDispatchQueue" : @"AudioQueueNewInput";
}
- (void)clearSavedSample {
    self.savedLocationSample = nil;
    self.savedLocationUpdate = nil;
    self.savedLocationUpdateDate = nil;
    self.savedLocationFloor = nil;
    self.previousLocationFloorCopy = nil;
    self.savedLocationSource = nil;
    self.savedLocationTransforms = nil;
    self.savedHeadingSample = nil;
    self.savedVisitSample = nil;
    self.savedMotionSample = nil;
    self.savedRepeatMotionSamples = nil;
    self.previousMotionSampleCopy = nil;
    self.savedMotionAttitude = nil;
    self.savedMotionAttitudeCopy = nil;
    self.lastCalculatedAttitude = nil;
    self.savedMotionAttitudeIssue = nil;
    self.savedMotionAttitudeCopyIssue = nil;
    self.savedLegacyAccelerationSample = nil;
    self.savedPedometerSample = nil;
    self.savedARCamera = nil;
    self.savedARLightEstimate = nil;
    self.savedARLightCopy = nil;
    self.savedARRaycastQuery = nil;
    self.appCreatedARRaycastQuery = nil;
    self.savedARSceneDepth = nil;
    self.savedARSmoothedDepth = nil;
    self.savedARDepthFrame = nil;
    self.savedSynchronizedGroup = nil;
    self.savedDepthSample = nil;
    self.savedCameraPressureDevice = nil;
    self.savedCameraPressure = nil;
    self.savedDocumentScan = nil;
    self.savedPhotoMattes = nil;
    self.savedPhotoBacking = nil;
    self.savedPhotoDepth = nil;
    self.savedDepthPhoto = nil;
    self.savedNetworkPath = nil;
    self.savedNetworkInterfaces = nil;
    [self.values removeObjectsForKeys:@[@"Saved sample", @"Saved sample values", @"Additional location details", @"Saved floor and source",
        @"Location resolution request (1,000 m)", @"Location projection request (+10 seconds)",
        @"Copied sample", @"Copy from last reread", @"Sample description", @"Sample debug description", @"In-memory archive", @"Decoded sample",
        @"Dates compared with the saved visit", @"Scan export result", @"Export destination", @"Export error parameter", @"Scan export cleanup",
        @"Additional barometer readings", @"Other height readings", @"Other step readings",
        @"Saved attitude values", @"Copied attitude", @"Attitude description", @"Attitude archive", @"Attitude from archive", @"Earlier attitude copy",
        @"Relative rotation", @"Reverse relative rotation", @"Attitude after calculations", @"Last calculated attitude", @"Saved ray geometry",
        @"App-created ray (origin 1, 2, 3)",
        @"Saved motion and copy", @"Saved attitude and copy", @"Attitude still in set after rotation",
        @"Retained interface addresses", @"Retained interface indices", @"Retained interface list release"]];
}
- (void)discardLocationManager {
    self.locationManager.delegate = nil;
    self.locationManager = nil;
    self.legacyLocationDelegate = nil;
}
- (void)pauseForSavedSample {
    if (!self.running && self.savedARDepthFrame) return;
    if ([self.identifier isEqualToString:@"camera-document"]) {
        // A scan has already finished by the time its result can be kept.
        if (self.running) [self stop];
        else self.documentScanner.delegate = nil;
        return;
    }
    if (self.locationConditionMonitor) {
        [self.timer invalidate];
        self.timer = nil;
        return;
    }
    CLLocation *location = self.savedLocationSample;
    id locationUpdate = self.savedLocationUpdate;
    NSDate *locationUpdateDate = self.savedLocationUpdateDate;
    id floor = self.savedLocationFloor;
    CLFloor *floorCopy = self.previousLocationFloorCopy;
    id source = self.savedLocationSource;
    NSArray *locationTransforms = self.savedLocationTransforms;
    CLHeading *heading = self.savedHeadingSample;
    CLVisit *visit = self.savedVisitSample;
    CMLogItem *motion = self.savedMotionSample;
    NSArray<CMDeviceMotion *> *repeatMotionSamples = self.savedRepeatMotionSamples;
    CMLogItem *motionCopy = self.previousMotionSampleCopy;
    CMAttitude *attitude = self.savedMotionAttitude;
    CMAttitude *attitudeCopy = self.savedMotionAttitudeCopy;
    CMAttitude *calculatedAttitude = self.lastCalculatedAttitude;
    CMLogItem *comparisonSample = self.motionComparisonSample;
    CMAttitude *comparisonAttitude = self.motionComparisonAttitude;
    NSString *comparisonTime = self.motionComparisonTime;
    NSString *comparisonText = self.values[@"Next sample comparison"];
    NSString *attitudeIssue = self.savedMotionAttitudeIssue;
    NSString *attitudeCopyIssue = self.savedMotionAttitudeCopyIssue;
    id legacyAcceleration = self.savedLegacyAccelerationSample;
    CMPedometerData *steps = self.savedPedometerSample;
    ARCamera *camera = self.savedARCamera;
    ARLightEstimate *lightEstimate = self.savedARLightEstimate;
    ARLightEstimate *lightCopy = self.savedARLightCopy;
    ARRaycastQuery *ray = self.savedARRaycastQuery;
    ARRaycastQuery *appRay = self.appCreatedARRaycastQuery;
    id arDepth = self.savedARSceneDepth;
    id smoothedDepth = self.savedARSmoothedDepth;
    ARFrame *depthFrame = self.savedARDepthFrame;
    NSDictionary *synchronizedGroup = self.savedSynchronizedGroup;
    AVDepthData *depth = self.savedDepthSample;
    AVCaptureDevice *pressureDevice = self.savedCameraPressureDevice;
    AVCaptureSystemPressureState *pressure = self.savedCameraPressure;
    NSDictionary<NSString *, id> *photoMattes = self.savedPhotoMattes;
    AVCapturePhoto *depthPhoto = self.savedDepthPhoto;
    AVDepthData *photoDepth = self.savedPhotoDepth;
    id photoBacking = self.savedPhotoBacking;
    nw_path_t networkPath = self.savedNetworkPath;
    SGNetworkInterfaceSample *networkInterfaces = self.savedNetworkInterfaces;
    // Keep the originating manager listening for system authorization events.
    [self stopKeepingLocationManager:location != nil];
    self.savedLocationSample = location;
    self.savedLocationUpdate = locationUpdate;
    self.savedLocationUpdateDate = locationUpdateDate;
    self.savedLocationFloor = floor;
    self.previousLocationFloorCopy = floorCopy;
    self.savedLocationSource = source;
    self.savedLocationTransforms = locationTransforms;
    self.savedHeadingSample = heading;
    self.savedVisitSample = visit;
    self.savedMotionSample = motion;
    self.savedRepeatMotionSamples = repeatMotionSamples;
    self.previousMotionSampleCopy = motionCopy;
    self.savedMotionAttitude = attitude;
    self.savedMotionAttitudeCopy = attitudeCopy;
    self.lastCalculatedAttitude = calculatedAttitude;
    self.motionComparisonSample = comparisonSample;
    self.motionComparisonAttitude = comparisonAttitude;
    self.motionComparisonTime = comparisonTime;
    self.values[@"Next sample comparison"] = comparisonText;
    self.savedMotionAttitudeIssue = attitudeIssue;
    self.savedMotionAttitudeCopyIssue = attitudeCopyIssue;
    self.savedLegacyAccelerationSample = legacyAcceleration;
    self.savedPedometerSample = steps;
    self.savedARCamera = camera;
    self.savedARLightEstimate = lightEstimate;
    self.savedARLightCopy = lightCopy;
    self.savedARRaycastQuery = ray;
    self.appCreatedARRaycastQuery = appRay;
    self.savedARSceneDepth = arDepth;
    self.savedARSmoothedDepth = smoothedDepth;
    self.savedARDepthFrame = depthFrame;
    self.savedSynchronizedGroup = synchronizedGroup;
    self.savedDepthSample = depth;
    self.savedCameraPressureDevice = pressureDevice;
    self.savedCameraPressure = pressure;
    self.savedPhotoMattes = photoMattes;
    self.savedDepthPhoto = depthPhoto;
    self.savedPhotoDepth = photoDepth;
    self.savedPhotoBacking = photoBacking;
    self.savedNetworkPath = networkPath;
    self.savedNetworkInterfaces = networkInterfaces;
    if (networkInterfaces) [self.values addEntriesFromDictionary:[networkInterfaces readingsRereading:NO]];
    if ([self hasSavedSample]) {
        [self show:@"Saved sample" value:SGL(@"A sample is ready to read again.")];
        [self show:@"Status" value:SGL(@"Collection paused; the saved sample is kept.")];
    }
}
- (void)readSavedSynchronizedGroup {
    NSDictionary *group = self.savedSynchronizedGroup;
    AVCaptureSynchronizedDataCollection *collection = group[@"collection"];
    NSDictionary<NSString *, AVCaptureOutput *> *outputs = group[@"outputs"];
    Class cls = object_getClass(collection);
    const char *key[] = {@encode(id)};
    const char *enumeration[] = {@encode(NSFastEnumerationState *), @encode(id __unsafe_unretained *), @encode(NSUInteger)};
    if (!SGTypedProbeMethod(cls, @selector(count), @encode(NSUInteger), 0, NULL) ||
        !SGTypedProbeMethod(cls, @selector(synchronizedDataForCaptureOutput:), @encode(id), 1, key) ||
        !SGTypedProbeMethod(cls, @selector(objectForKeyedSubscript:), @encode(id), 1, key) ||
        !SGTypedProbeMethod(cls, @selector(countByEnumeratingWithState:objects:count:), @encode(NSUInteger), 3, enumeration)) {
        [self show:@"Saved sample values" value:SGL(@"This reading method is not available.")];
        return;
    }
    NSMutableArray<NSString *> *lines = [NSMutableArray arrayWithObject:
        [NSString stringWithFormat:SGL(@"%@: %lu"), SGL(@"Entries in update"), (unsigned long)collection.count]];
    NSMutableArray<AVCaptureOutput *> *listed = [NSMutableArray array];
    for (AVCaptureOutput *output in collection) [listed addObject:output];
    [lines addObject:[NSString stringWithFormat:SGL(@"%@: %lu"), SGL(@"Outputs listed"), (unsigned long)listed.count]];
    NSMutableDictionary *entries = [NSMutableDictionary dictionary];
    for (NSString *label in @[@"Video delivery", @"Audio delivery", @"Detection entry", @"Depth delivery"]) {
        AVCaptureOutput *output = outputs[label];
        if (!output) continue;
        id methodResult = [collection synchronizedDataForCaptureOutput:output];
        id subscriptResult = collection[output];
        entries[label] = methodResult;
        NSUInteger count = 0;
        for (AVCaptureOutput *key in listed) if (key == output) count++;
        NSString *same = methodResult || subscriptResult ? SGL(methodResult == subscriptResult ? @"Yes" : @"No") : SGL(@"No value");
        [lines addObject:[NSString stringWithFormat:SGL(@"%@: listed %lu times, method %@, subscript %@, same entry %@"),
            SGL(label), (unsigned long)count, SGL(methodResult ? @"Received" : @"None"), SGL(subscriptResult ? @"Received" : @"None"), same]];
    }
    if (outputs[@"Audio delivery"] && outputs[@"Detection entry"]) {
        CMTime videoTime = kCMTimeInvalid, audioTime = kCMTimeInvalid, detectionTime = kCMTimeInvalid;
        SGReadSynchronizedTime(entries[@"Video delivery"], &videoTime);
        SGReadSynchronizedTime(entries[@"Audio delivery"], &audioTime);
        SGReadSynchronizedTime(entries[@"Detection entry"], &detectionTime);
        [lines addObject:SGSynchronizedTimestampComparison(videoTime, audioTime, detectionTime)];
    }
    // The collection can hide an entry that the App already retained.
    CMSampleBufferRef firstVideo = (__bridge CMSampleBufferRef)group[@"videoSample"];
    CMSampleBufferRef firstAudio = (__bridge CMSampleBufferRef)group[@"audioSample"];
    if (outputs[@"Video delivery"]) {
        id entry = group[@"videoEntry"];
        SEL selector = @selector(sampleBuffer);
        IMP getter = SGTypedProbeMethod(object_getClass(entry), selector, @encode(CMSampleBufferRef), 0, NULL);
        CMSampleBufferRef sample = getter ? ((CMSampleBufferRef (*)(id, SEL))getter)(entry, selector) : NULL;
        CVPixelBufferRef image = sample ? CMSampleBufferGetImageBuffer(sample) : NULL;
        NSString *result = image ? SGBlackSampleText(image) :
            SGL(!entry ? @"None" : getter ? @"No image pixels to check." : @"This reading method is not available.");
        [lines addObject:[NSString stringWithFormat:SGL(@"%@: %@"), SGL(@"Reread saved video entry"), result]];
        if (sample && firstVideo)
            [lines addObject:[NSString stringWithFormat:SGL(@"%@: %@"), SGL(@"Same buffer as the first read"),
                SGL(sample == firstVideo ? @"Yes" : @"No")]];
    }
    if (outputs[@"Audio delivery"]) {
        CMTime time = kCMTimeInvalid;
        CMSampleBufferRef buffer = NULL;
        NSMutableDictionary *details = [NSMutableDictionary new];
        SGDescribeSynchronizedAudio(group[@"audioEntry"], &time, &buffer, details);
        NSString *check = details[@"Audio silence check"];
        if (buffer) {
            [lines addObject:[NSString stringWithFormat:SGL(@"%@: sample count %@\n%@"), SGL(@"Reread saved audio entry"),
                details[@"Audio samples in update"], check]];
            if (firstAudio)
                [lines addObject:[NSString stringWithFormat:SGL(@"%@: %@"), SGL(@"Same buffer as the first read"),
                    SGL(buffer == firstAudio ? @"Yes" : @"No")]];
        } else {
            [lines addObject:[NSString stringWithFormat:SGL(@"%@: %@"), SGL(@"Reread saved audio entry"),
                [check isEqualToString:SGL(@"No value")] ? details[@"Audio delivery"] : check]];
        }
    }

    // A buffer already handed to the App can outlive its visibility in the collection.
    if (firstVideo) {
        CVPixelBufferRef image = CMSampleBufferGetImageBuffer(firstVideo);
        [lines addObject:[NSString stringWithFormat:SGL(@"%@: %@"), SGL(@"Video buffer retained from the first read"),
            image ? SGBlackSampleText(image) : SGL(@"No image pixels to check.")]];
    }
    if (firstAudio) {
        NSMutableDictionary *details = [NSMutableDictionary new];
        SGDescribeSynchronizedAudioSample(firstAudio, details);
        [lines addObject:[NSString stringWithFormat:SGL(@"%@: sample count %@\n%@"), SGL(@"Audio buffer retained from the first read"),
            details[@"Audio samples in update"], details[@"Audio silence check"]]];
    }
    [self show:@"Saved sample values" value:[lines componentsJoinedByString:@"\n"]];
}
- (void)readSavedLocationTransforms:(CLLocation *)location {
    SEL methods[] = {sel_registerName("snapToResolution:"), sel_registerName("propagateLocationToTime:")};
    double values[] = {1000.0, 10.0};
    NSArray<NSString *> *labels = @[@"Location resolution request (1,000 m)", @"Location projection request (+10 seconds)"];
    NSMutableArray *firstResults = self.savedLocationTransforms ? nil : [NSMutableArray arrayWithCapacity:labels.count];
    const char *argument[] = {@encode(double)};
    Class cls = object_getClass(location);
    for (NSUInteger i = 0; i < labels.count; i++) {
        CLLocation *newLocation = nil;
        NSString *newText = SGL(@"This reading method is not available.");
        NSString *firstText = nil;
        @try {
            if (!firstResults) {
                id saved = self.savedLocationTransforms[i];
                firstText = [saved isKindOfClass:NSString.class] ? saved : SGDerivedLocationText(saved);
            }
            IMP transform = SGTypedProbeMethod(cls, methods[i], @encode(id), 1, argument);
            if (transform) {
                id result = ((id (*)(id, SEL, double))transform)(location, methods[i], values[i]);
                if (!result || [result isKindOfClass:CLLocation.class]) {
                    newText = SGDerivedLocationText(result);
                    newLocation = result;
                } else newText = SGL(@"The result was not a location.");
            }
        } @catch (NSException *exception) {
            newText = [NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name];
        }
        [firstResults addObject:newLocation ?: (id)newText];
        [self show:labels[i] value:[NSString stringWithFormat:@"%@\n%@\n\n%@\n%@", SGL(@"First result"), firstText ?: newText,
            SGL(@"New result"), newText]];
    }
    if (firstResults) self.savedLocationTransforms = firstResults;
}
- (void)readSavedSample {
    if (self.savedRepeatMotionSamples) {
        [self show:@"Saved sample values" value:[NSString stringWithFormat:@"%@: %@\n%@: %@",
            SGL(@"Heading from first queue"), SGDeviceMotionHeadingText(self.savedRepeatMotionSamples[0]),
            SGL(@"Heading from second queue"), SGDeviceMotionHeadingText(self.savedRepeatMotionSamples[1])]];
        return;
    }
    if (self.locationConditionMonitor) {
        [self readPermission];
        [self readLocationCondition];
        return;
    }
    if (self.savedLocationUpdate) {
        NSString *notice, *availability;
        NSString *reading = SGLocationUpdateReadingText(self.savedLocationUpdate, NULL, &notice, &availability);
        [self show:@"Saved sample values" value:[NSString stringWithFormat:@"%@: %@\n%@: %@\n%@: %@\n%@",
            SGL(@"Update received at"), SGDateText(self.savedLocationUpdateDate),
            SGL(@"Update notice"), notice, SGL(@"Location unavailable"), availability, reading]];
        return;
    }
    if (self.savedSynchronizedGroup) { [self readSavedSynchronizedGroup]; return; }
    if (self.savedNetworkPath || self.savedNetworkInterfaces) {
        nw_path_t path = self.savedNetworkPath;
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        if (path) {
            NSDictionary<NSString *, NSString *> *readings = SGNetworkPathReadings(path, nw_path_get_status(path));
            for (NSString *label in SGNetworkPathReadingLabels())
                [lines addObject:[NSString stringWithFormat:SGL(@"%@: %@"), SGL(label), readings[label]]];
        }
        if (self.savedNetworkInterfaces) {
            NSDictionary<NSString *, NSString *> *readings = [self.savedNetworkInterfaces readingsRereading:YES];
            [self.values addEntriesFromDictionary:readings];
            self.savedNetworkInterfaces = nil;
            for (NSString *label in @[@"Retained interface addresses", @"Retained interface indices", @"Retained interface list release"])
                [lines addObject:[NSString stringWithFormat:SGL(@"%@: %@"), SGL(label), readings[label]]];
        }
        self.values[@"Current local tunnel interfaces"] = SGLocalTunnelInterfaceCount();
        self.values[@"Tunnel interfaces in index list"] = SGLocalTunnelIndexCount();
        [self show:@"Saved sample values" value:[lines componentsJoinedByString:@"\n"]];
        return;
    }
    if (self.savedCameraPressure) {
        [self readCurrentCameraPressure:self.savedCameraPressureDevice];
        [self show:@"Saved sample values" value:SGCameraPressureText(self.savedCameraPressure, NULL)];
        return;
    }
    if (self.savedDepthPhoto || self.savedPhotoMattes.count) {
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        if (self.savedDepthPhoto) {
            __attribute__((objc_precise_lifetime)) AVCapturePhoto *photo = self.savedDepthPhoto;
            AVDepthData *savedDepth = self.savedPhotoDepth;
            id savedBacking = self.savedPhotoBacking;
            BOOL getterAvailable, backingDefined, depthFieldDefined = NO;
            AVDepthData *depth = SGPhotoReadDepth(photo, &getterAvailable);
            id backing = SGPhotoReadBacking(photo, &backingDefined);
            // Read the previously returned backing even when the owner getter
            // hides it. Keep the photo alive throughout this native field read.
            id backingDepth = savedBacking ? SGProbeReadField(savedBacking, @"depthData", &depthFieldDefined) : nil;
            NSString *depthText = getterAvailable ? SGProbeFieldStatus(depth, YES, savedDepth) :
                SGL(@"This reading method is not available.");
            NSString *backingText = SGProbeFieldStatus(backing, backingDefined, savedBacking);
            NSString *backingDepthText = savedBacking ? SGProbeFieldStatus(backingDepth, depthFieldDefined, savedDepth) :
                SGL(@"No saved reading was returned.");
            [lines addObject:[NSString stringWithFormat:@"%@: %@\n%@: %@\n%@: %@",
                SGL(@"Depth image"), depthText, SGL(@"Photo backing"), backingText, SGL(@"Depth in saved photo backing"), backingDepthText]];
            CVPixelBufferRef map = savedDepth.depthDataMap;
            SGDepthPixelCounts pixels = SGSampleDepthPixels(map, 8);
            NSString *size = map ? [NSString stringWithFormat:@"%zu × %zu", CVPixelBufferGetWidth(map), CVPixelBufferGetHeight(map)] : SGL(@"No value");
            NSString *unreadable = SGL(map ? @"These depth pixels could not be checked." : @"No value");
            NSString *valid = pixels.sampled ? [NSString stringWithFormat:@"%zu / %zu", pixels.valid, pixels.sampled] : unreadable;
            NSString *undefined = pixels.sampled ? [NSString stringWithFormat:@"%zu / %zu", pixels.undefined, pixels.sampled] : unreadable;
            [lines addObject:[NSString stringWithFormat:@"%@: %@\n%@: %@\n%@: %@",
                SGL(@"Depth map"), size, SGL(@"Valid depth samples"), valid, SGL(@"Undefined depth samples"), undefined]];
        }
        for (NSString *label in [self.savedPhotoMattes.allKeys sortedArrayUsingSelector:@selector(localizedStandardCompare:)])
            [lines addObject:[NSString stringWithFormat:@"%@\n%@", label, SGPhotoMatteText(self.savedPhotoMattes[label], NULL)]];
        [self show:@"Saved sample values" value:[lines componentsJoinedByString:@"\n\n"]];
        return;
    }
    if (self.savedDocumentScan) {
        VNDocumentCameraScan *scan = self.savedDocumentScan;
        NSNumber *pages = SGDocumentScanPageCount(scan);
        // Index 0 was readable when the scan arrived. Test it independently
        // of the page count returned on this read.
        __attribute__((objc_precise_lifetime)) UIImage *page = SGDocumentScanFirstPage(scan);
        CGImageRef image = page.CGImage;
        NSString *size = image ? [NSString stringWithFormat:@"%zu × %zu", CGImageGetWidth(image), CGImageGetHeight(image)] : SGL(@"No value");
        NSString *pixels = image ? SGPhotoSampleText(image, YES, NULL) : SGL(@"No image pixels to check.");
        NSString *summary = [NSString stringWithFormat:SGL(@"%@: %@\n%@: %@\n%@\n%@"),
            SGL(@"Page count"), pages.stringValue ?: SGL(@"No value"), SGL(@"Image size"), size, SGL(@"First page pixels"), pixels];
        if (pages) {
            NSString *result;
            @try {
                UIImage *outside = [scan imageOfPageAtIndex:pages.unsignedIntegerValue];
                result = outside ? SGL(@"An image was returned.") : SGL(@"No image was returned.");
            } @catch (NSException *exception) {
                result = exception.name;
            }
            summary = [summary stringByAppendingFormat:@"\n%@: %@", SGL(@"Reading past the last page"), result];
        }
        [self show:@"Saved sample values" value:summary];
        return;
    }
    if (self.savedARDepthFrame) {
        [self readPairedSceneDepthInFrame:self.savedARDepthFrame publish:YES];
        return;
    }
    if (self.savedARSceneDepth) {
        id depth = self.savedARSceneDepth;
        CVPixelBufferRef map = SGARSceneDepthMap(depth);
        [self show:@"Saved sample values" value:SGARSceneDepthText(depth, map, SGSampleDepthPixels(map, 8))];
        return;
    }
    if (self.savedDepthSample) {
        AVDepthData *sample = self.savedDepthSample;
        @autoreleasepool {
            CVPixelBufferRef map = sample.depthDataMap;
            NSString *size = map ? [NSString stringWithFormat:@"%zu × %zu", CVPixelBufferGetWidth(map), CVPixelBufferGetHeight(map)] : SGL(@"No value");
            NSString *pixels = SGDepthPixelCheck(map);
            BOOL auxiliary = [sample dictionaryRepresentationForAuxiliaryDataType:NULL].count > 0;
            [self show:@"Saved sample values" value:[NSString stringWithFormat:@"%@: %@\n%@: %@\n%@: %@\n%@: %@",
                SGL(@"Depth map"), size, SGL(@"Sampled depth values"), pixels,
                SGL(@"Auxiliary depth information"), SGL(auxiliary ? @"Available" : @"No value"),
                SGL(@"Camera calibration"), SGL(sample.cameraCalibrationData ? @"Available" : @"No value")]];
        }
        return;
    }
    if (([self.identifier isEqualToString:@"ar"] || [self.identifier isEqualToString:@"ar-face-depth"]) && [self hasSavedSample]) {
        if (self.savedARCamera) [self showARExposure:self.savedARCamera];
        ARLightEstimate *light = self.savedARLightEstimate;
        if (light) {
            [self show:@"Saved sample values" value:SGARLightText(light)];
            const char *copyArguments[] = {@encode(NSZone *)};
            NSString *copyText = SGL(@"This reading method is not available.");
            if (SGTypedProbeMethod(object_getClass(light), @selector(copyWithZone:), @encode(id), 1, copyArguments)) {
                @try {
                    if (!self.savedARLightCopy) self.savedARLightCopy = [light copy];
                    copyText = self.savedARLightCopy == light ? SGL(@"Same object") : SGARLightText(self.savedARLightCopy);
                } @catch (NSException *exception) {
                    copyText = [NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name];
                }
            }
            [self show:@"Copied sample" value:copyText];
        }
        if (self.savedARRaycastQuery) {
            [self show:@"Saved ray geometry" value:SGARRayText(self.savedARRaycastQuery)];
            Class cls = NSClassFromString(@"ARRaycastQuery");
            NSString *appRay = SGL(@"This reading method is not available.");
            if ([cls instancesRespondToSelector:@selector(initWithOrigin:direction:allowingTarget:alignment:)]) {
                if (!self.appCreatedARRaycastQuery) {
                    self.appCreatedARRaycastQuery = [[cls alloc] initWithOrigin:(simd_float3){1, 2, 3}
                        direction:(simd_float3){0, 0, -1} allowingTarget:ARRaycastTargetEstimatedPlane alignment:ARRaycastTargetAlignmentAny];
                }
                appRay = SGARRayText(self.appCreatedARRaycastQuery);
            }
            [self show:@"App-created ray (origin 1, 2, 3)" value:appRay];
        }
        return;
    }
    id sample = self.savedHeadingSample;
    if (!sample) sample = self.savedLocationSample;
    if (!sample) sample = self.savedVisitSample;
    if (!sample) sample = self.savedMotionSample;
    if (!sample) sample = self.savedLegacyAccelerationSample;
    if (!sample) sample = self.savedPedometerSample;
    if (!sample) { [self show:@"Saved sample" value:SGL(@"No sample has been received in this check.")]; return; }
    if ([self.identifier isEqualToString:@"legacy-acceleration"]) {
        @try { [self show:@"Saved sample values" value:SGSavedSampleValues(sample, self.identifier)]; }
        @catch (NSException *exception) { [self show:@"Saved sample values" value:[NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name]]; }
        for (NSArray<NSString *> *field in @[@[@"description", @"Sample description"], @[@"debugDescription", @"Sample debug description"]]) {
            @try {
                SEL selector = NSSelectorFromString(field[0]);
                IMP getter = SGTypedProbeMethod(object_getClass(sample), selector, @encode(id), 0, NULL);
                [self show:field[1] value:getter ? ((id (*)(id, SEL))getter)(sample, selector) : SGL(@"This reading method is not available.")];
            } @catch (NSException *exception) { [self show:field[1] value:[NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name]]; }
        }
        return;
    }
    if (sample == self.savedLocationSample) {
        [self readSavedLocationTransforms:self.savedLocationSample];
        @try { [self show:@"Additional location details" value:SGAdditionalLocationDetails(self.savedLocationSample)]; }
        @catch (NSException *exception) { [self show:@"Additional location details" value:SGL(@"Error")]; }
        @try {
            CLFloor *copy = nil;
            NSString *floorText = SGSavedFloorText(self.savedLocationFloor, self.savedLocationSample,
                                                   self.previousLocationFloorCopy, &copy);
            self.previousLocationFloorCopy = copy;
            [self show:@"Saved floor and source" value:[NSString stringWithFormat:@"%@: %@\n%@: %@",
                SGL(@"Floor"), floorText, SGL(@"Reading source"), SGLocationSourceText(self.savedLocationSource)]];
        } @catch (NSException *exception) { [self show:@"Saved floor and source" value:SGL(@"Error")]; }
    }
    if ([self.identifier isEqualToString:@"altitude"]) {
        @try {
            NSString *first = SGRelativeAltitudeDetails(sample, @"internal", @"internalLogItem");
            NSString *second = SGRelativeAltitudeDetails(sample, @"_internal", @"_internalLogItem");
            [self show:@"Other height readings" value:[NSString stringWithFormat:@"%@\n%@\n\n%@\n%@",
                SGL(@"First method"), first, SGL(@"Second method"), second]];
        } @catch (NSException *exception) {
            [self show:@"Other height readings" value:[NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name]];
        }
    }
    if ([self isAmbientPressureCheck]) {
        @try {
            NSString *first = SGAmbientPressureDetails(sample, @"internal", @"internalLogItem");
            NSString *second = SGAmbientPressureDetails(sample, @"_internal", @"_internalLogItem");
            [self show:@"Additional barometer readings" value:[NSString stringWithFormat:@"%@\n%@\n\n%@\n%@",
                SGL(@"First method"), first, SGL(@"Second method"), second]];
        } @catch (NSException *exception) {
            [self show:@"Additional barometer readings" value:[NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name]];
        }
    }
    if (sample == self.savedPedometerSample) {
        @try { [self show:@"Other step readings" value:SGPedometerBackingDetails(sample)]; }
        @catch (NSException *exception) { [self show:@"Other step readings" value:[NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name]]; }
    }
    BOOL keepsRereadCopy = [self isAmbientPressureCheck] || [@[@"accel", @"accel-poll", @"gyro", @"gyro-poll", @"magnetic"] containsObject:self.identifier];
    if (keepsRereadCopy) {
        @try { [self show:@"Copy from last reread" value:SGSavedSampleValues(self.previousMotionSampleCopy, self.identifier)]; }
        @catch (NSException *exception) {
            [self show:@"Copy from last reread" value:[NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name]];
        }
        self.previousMotionSampleCopy = nil;
    }
    BOOL fused = [self.identifier isEqualToString:@"motion"];
    id samples[] = {sample, self.savedMotionAttitude};
    NSArray<NSString *> *keys[] = {
        @[@"Saved sample values", @"Copied sample", @"Sample description", @"In-memory archive", @"Decoded sample"],
        @[@"Saved attitude values", @"Copied attitude", @"Attitude description", @"Attitude archive", @"Attitude from archive"]
    };
    for (NSUInteger i = 0; i < (fused ? 2 : 1); i++) @autoreleasepool {
        id reading = samples[i];
        NSString *identifier = i ? @"attitude" : self.identifier;
        NSArray<NSString *> *labels = keys[i];
        NSString *comparisonLabel = i ? @"Saved attitude and copy" : @"Saved motion and copy";
        if (!reading) {
            NSString *value = i && self.savedMotionAttitudeIssue ? self.savedMotionAttitudeIssue : SGL(@"No value");
            for (NSString *label in labels) [self show:label value:value];
            if (fused) [self show:comparisonLabel value:value];
            continue;
        }
        SGVisitDates originalDates = {}, copyDates = {}, decodedDates = {};
        @try { [self show:labels[0] value:SGSavedSampleValuesWithVisitDates(reading, identifier, &originalDates)]; }
        @catch (NSException *exception) { [self show:labels[0] value:[NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name]]; }
        NSString *archiveStage = labels[3];
        id copied = nil;
        @try {
            const char *zone[] = {@encode(NSZone *)};
            IMP copy = SGTypedProbeMethod(object_getClass(reading), @selector(copyWithZone:), @encode(id), 1, zone);
            copied = copy ? ((SGSavedSampleCopy)copy)(reading, @selector(copyWithZone:), NULL) : nil;
            if (keepsRereadCopy && copied != reading) self.previousMotionSampleCopy = copied;
            [self show:labels[1] value:copy ? SGSavedSampleValuesWithVisitDates(copied, identifier, &copyDates) : SGL(@"This reading method is not available.")];
        } @catch (NSException *exception) { [self show:labels[1] value:[NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name]]; }
        if (fused) {
            @try { [self show:comparisonLabel value:SGMotionEqualityText(reading, copied, SGL(@"Saved sample"), SGL(@"Copy"))]; }
            @catch (NSException *exception) { [self show:comparisonLabel value:[NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name]]; }
        }
        @try {
            IMP description = SGTypedProbeMethod(object_getClass(reading), @selector(description), @encode(id), 0, NULL);
            [self show:labels[2] value:description ? ((id (*)(id, SEL))description)(reading, @selector(description)) : SGL(@"This reading method is not available.")];
        } @catch (NSException *exception) { [self show:labels[2] value:[NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name]]; }
        if ([identifier isEqualToString:@"altitude"] || SGSavedSampleClass(identifier) == CMMotionActivity.class ||
            SGSavedSampleClass(identifier) == CMPedometerData.class) {
            @try {
                IMP debugDescription = SGTypedProbeMethod(object_getClass(reading), @selector(debugDescription), @encode(id), 0, NULL);
                [self show:@"Sample debug description" value:debugDescription ? ((id (*)(id, SEL))debugDescription)(reading, @selector(debugDescription)) : SGL(@"This reading method is not available.")];
            } @catch (NSException *exception) { [self show:@"Sample debug description" value:[NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name]]; }
        }
        @try {
            const char *encode[] = {@encode(id), @encode(BOOL), @encode(NSError * __autoreleasing *)};
            const char *decode[] = {@encode(Class), @encode(id), @encode(NSError * __autoreleasing *)};
            SEL archive = @selector(archivedDataWithRootObject:requiringSecureCoding:error:);
            SEL unarchive = @selector(unarchivedObjectOfClass:fromData:error:);
            [self.values removeObjectForKey:labels[4]];
            const char *object[] = {@encode(id)};
            if (!SGTypedProbeMethod(object_getClass(reading), @selector(encodeWithCoder:), @encode(void), 1, object) ||
                !SGTypedProbeMethod(object_getClass(NSKeyedArchiver.class), archive, @encode(id), 3, encode)) {
                [self show:labels[3] value:SGL(@"This reading method is not available.")];
            } else {
                NSError *error = nil;
                NSData *data = [NSKeyedArchiver archivedDataWithRootObject:reading requiringSecureCoding:YES error:&error];
                NSString *value = data ? [NSString stringWithFormat:@"%lu %@", (unsigned long)data.length, SGL(@"bytes")] : SGL(@"No value");
                if (error) value = [NSString stringWithFormat:@"%@: %@ (%@ %ld)", SGL(@"Error"), error.localizedDescription, error.domain, (long)error.code];
                [self show:labels[3] value:value];
                if (data && SGTypedProbeMethod(object_getClass(NSKeyedUnarchiver.class), unarchive, @encode(id), 3, decode)) {
                    archiveStage = labels[4];
                    error = nil;
                    id decoded = [NSKeyedUnarchiver unarchivedObjectOfClass:SGSavedSampleClass(identifier) fromData:data error:&error];
                    NSString *decodedValue = error ? [NSString stringWithFormat:@"%@: %@ (%@ %ld)", SGL(@"Error"), error.localizedDescription, error.domain, (long)error.code] : SGSavedSampleValuesWithVisitDates(decoded, identifier, &decodedDates);
                    [self show:labels[4] value:decodedValue];
                } else if (data) [self show:labels[4] value:SGL(@"This reading method is not available.")];
            }
        } @catch (NSException *exception) { [self show:archiveStage value:[NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name]]; }
        if ([identifier isEqualToString:@"location-visits"]) {
            [self show:@"Dates compared with the saved visit" value:[NSString stringWithFormat:
                SGL(@"Copy arrival: %@\nCopy departure: %@\nDecoded arrival: %@\nDecoded departure: %@"),
                SGVisitDateMatch(originalDates.arrival, copyDates.arrival), SGVisitDateMatch(originalDates.departure, copyDates.departure),
                SGVisitDateMatch(originalDates.arrival, decodedDates.arrival), SGVisitDateMatch(originalDates.departure, decodedDates.departure)]];
        }
    }
    if (fused) @autoreleasepool {
        @try { [self show:@"Last calculated attitude" value:SGSavedSampleValues(self.lastCalculatedAttitude, @"attitude")]; }
        @catch (NSException *exception) { [self show:@"Last calculated attitude" value:[NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name]]; }
        const char *zone[] = {@encode(NSZone *)}, *object[] = {@encode(id)};
        CMAttitude *attitudes[] = {self.savedMotionAttitude, self.savedMotionAttitudeCopy};
        CMAttitude *calculatedAttitude = nil;
        NSString *setMembership = SGL(@"No value");
        for (NSUInteger i = 0; i < 2; i++) {
            NSString *label = i ? @"Reverse relative rotation" : @"Relative rotation";
            @try {
                id first = attitudes[i], second = attitudes[1 - i];
                if (!first || !second) {
                    [self show:label value:self.savedMotionAttitudeIssue ?: self.savedMotionAttitudeCopyIssue ?: SGL(@"No value")]; continue;
                }
                IMP copyFirst = SGTypedProbeMethod(object_getClass(first), @selector(copyWithZone:), @encode(id), 1, zone);
                IMP copySecond = SGTypedProbeMethod(object_getClass(second), @selector(copyWithZone:), @encode(id), 1, zone);
                if (!copyFirst || !copySecond) { [self show:label value:SGL(@"This reading method is not available.")]; continue; }
                id receiver = ((SGSavedSampleCopy)copyFirst)(first, @selector(copyWithZone:), NULL);
                id argument = ((SGSavedSampleCopy)copySecond)(second, @selector(copyWithZone:), NULL);
                if (!receiver || !argument) { [self show:label value:SGL(@"No value")]; continue; }
                if (receiver == first || receiver == second || receiver == argument) {
                    [self show:label value:SGL(@"A separate attitude copy was not returned.")]; continue;
                }
                IMP multiply = SGTypedProbeMethod(object_getClass(receiver), @selector(multiplyByInverseOfAttitude:), @encode(void), 1, object);
                if (!multiply) { [self show:label value:SGL(@"This reading method is not available.")]; continue; }
                // The stored objects stay untouched. Each direction starts with fresh copies.
                NSMutableSet *set = i == 0 ? [NSMutableSet setWithObject:receiver] : nil;
                ((void (*)(id, SEL, id))multiply)(receiver, @selector(multiplyByInverseOfAttitude:), argument);
                if (set) setMembership = SGL([set containsObject:receiver] ? @"Yes" : @"No");
                if (!calculatedAttitude) calculatedAttitude = receiver;
                [self show:label value:SGSavedSampleValues(receiver, @"attitude")];
            } @catch (NSException *exception) { [self show:label value:[NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name]]; }
        }
        [self show:@"Attitude still in set after rotation" value:setMembership];
        for (NSUInteger i = 0; i < 2; i++) {
            NSString *label = i ? @"Earlier attitude copy" : @"Attitude after calculations";
            NSString *issue = i ? self.savedMotionAttitudeCopyIssue : self.savedMotionAttitudeIssue;
            @try { [self show:label value:issue ?: SGSavedSampleValues(attitudes[i], @"attitude")]; }
            @catch (NSException *exception) { [self show:label value:[NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name]]; }
        }
        if (calculatedAttitude) self.lastCalculatedAttitude = calculatedAttitude;
        if (!self.running) {
            self.motionComparisonSample = sample;
            self.motionComparisonAttitude = self.savedMotionAttitude;
            self.motionComparisonTime = SGMotionComparisonTime(sample);
            if (!self.values[@"Next sample comparison"])
                [self show:@"Next sample comparison" value:SGL(@"Start to compare the next reading with this one.")];
        }
    }
}
- (BOOL)isRegionCheck { return [@[@"region-state", @"region-monitor"] containsObject:self.identifier]; }
- (BOOL)isMotionRepeatCheck { return [self.identifier hasSuffix:@"-repeat-start"]; }
- (BOOL)isMotionManagerCheck { return [@[@"accel", @"accel-poll", @"gyro", @"gyro-poll", @"magnetic", @"motion"] containsObject:self.identifier]; }
- (BOOL)isAmbientPressureCheck { return [self.identifier hasPrefix:@"ambient-pressure-"]; }
- (BOOL)isAudioQueueCheck {
    return self.audioQueuePreparationAction || [@[@"audio-queue-tap", @"audio-queue-siphon"] containsObject:self.identifier];
}
- (BOOL)isReplayKitCheck {
    return [self.identifier isEqualToString:@"replaykit-microphone"] || [self.identifier isEqualToString:@"replaykit-recording-file"];
}
- (BOOL)isScreenCaptureKitCheck { return [self.identifier hasPrefix:@"screencapturekit-"]; }
- (SGScreenCaptureCheckOutput)screenCaptureCheckOutput {
    if ([self.identifier isEqualToString:@"screencapturekit-recording"]) return SGScreenCaptureCheckRecording;
    if ([self.identifier isEqualToString:@"screencapturekit-clip"]) return SGScreenCaptureCheckClip;
    return SGScreenCaptureCheckSamples;
}
- (BOOL)canStart {
    return !self.running && (![self isScreenCaptureKitCheck] || [SGScreenCaptureCheck isAvailableForOutput:[self screenCaptureCheckOutput]]);
}
- (BOOL)presentingScreenCapturePicker { return self.screenCaptureCheck.picking; }
- (BOOL)isAudio {
    return [self isAudioQueueCheck] || [self isReplayKitCheck] ||
        [@[@"recorder", @"engine", @"engine-input", @"engine-sink", @"engine-mixed", @"engine-muted-speech", @"capture-audio", @"remoteio", @"remoteio-async", @"remoteio-notify", @"audio-unit"] containsObject:self.identifier];
}
- (BOOL)isDirectVideoCheck {
    return [@[@"camera", @"camera-bgra", @"camera-preview-frames"] containsObject:self.identifier];
}
- (BOOL)showsCameraPreview {
    return [@[@"camera-preview", @"camera-preview-frames"] containsObject:self.identifier];
}
- (BOOL)canFocusCameraOnce { return self.running && self.cameraFocusOnceAction != nil; }
- (void)focusCameraOnce {
    if (self.canFocusCameraOnce) self.cameraFocusOnceAction();
}
- (BOOL)showsARSurfaceView { return [self.identifier isEqualToString:@"ar-view-surfaces"]; }
- (BOOL)presentingCameraCheck { return self.documentScanner != nil || self.cameraPicker != nil; }
- (BOOL)isCameraPickerCheck {
    return [self.identifier isEqualToString:@"camera-picker"] || [self.identifier isEqualToString:@"camera-picker-video"];
}
- (BOOL)isLivePhotoCheck { return [self.identifier isEqualToString:@"live-photo-audio"]; }
- (BOOL)isARAudioCheck { return [self.identifier isEqualToString:@"ar-audio"]; }
- (BOOL)isARReferenceObjectCheck { return [self.identifier isEqualToString:@"ar-reference-object"]; }
- (BOOL)isLegacyPhotoCheck { return [self.identifier hasPrefix:@"photo-legacy"]; }
- (BOOL)isCamera {
    return [self isCameraOnlySynchronization] || [self isDirectVideoCheck] || self.showsCameraPreview || self.showsARSurfaceView || [self isLivePhotoCheck] || [self isPhotoMatteCheck] ||
        [self arSceneDepthSelector] || [self isCameraPickerCheck] || [self isLegacyPhotoCheck] || [self isARReferenceObjectCheck] ||
        [@[@"camera-movie", @"photo", @"camera-document", @"camera-depth", @"camera-pressure", @"camera-metadata", @"camera-metadata-sync", @"camera-metadata-sync-no-input", @"ar", @"ar-anchors", @"ar-face-depth", @"ar-environment"] containsObject:self.identifier];
}
- (BOOL)isCameraOnlySynchronization { return [self.identifier isEqualToString:@"camera-metadata-sync-camera-only"]; }
- (void)ensureLocationManager {
    if (!self.locationManager) {
        self.locationManager = [CLLocationManager new];
        if ([self.identifier isEqualToString:@"location-legacy"]) {
            // Core Location only calls the legacy method when the delegate omits the newer method.
            self.legacyLocationDelegate = [SGLegacyLocationCheckDelegate new];
            self.legacyLocationDelegate.probe = self;
            self.locationManager.delegate = self.legacyLocationDelegate;
        } else self.locationManager.delegate = self;
    }
}
- (NSString *)authorizationText:(NSInteger)value {
    switch (value) {
        case 0: return SGL(@"Not requested");
        case 1: return SGL(@"Restricted");
        case 2: return SGL(@"Not allowed");
        case 3: return SGL(@"Allowed");
        default: return [NSString stringWithFormat:@"%ld", (long)value];
    }
}
- (BOOL)readCameraAndMicrophonePermissions {
    AVAuthorizationStatus camera = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    AVAuthorizationStatus microphone = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    [self show:@"Camera access" value:[self authorizationText:camera]];
    [self show:@"Microphone access" value:[self authorizationText:microphone]];
    return camera == AVAuthorizationStatusAuthorized && microphone == AVAuthorizationStatusAuthorized;
}
- (CLAuthorizationStatus)locationAuthorization {
    [self ensureLocationManager];
    return [self currentLocationAuthorization];
}
- (CLAuthorizationStatus)currentLocationAuthorization {
    SEL selector = @selector(authorizationStatus);
    IMP getter = SGTypedProbeMethod(object_getClass(self.locationManager), selector, @encode(CLAuthorizationStatus), 0, NULL);
    if (getter) return ((CLAuthorizationStatus (*)(id, SEL))getter)(self.locationManager, selector);
    // Older runtimes expose only the class query.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return [CLLocationManager authorizationStatus];
#pragma clang diagnostic pop
}
- (void)readPermission {
    NSString *identifier = self.identifier;
    if ([self isScreenCaptureKitCheck]) {
        NSString *message = [SGScreenCaptureCheck isAvailableForOutput:[self screenCaptureCheckOutput]] ?
            @"Tap Start and choose whether to include the microphone in the system sharing picker." :
            @"Not available on this device.";
        [self show:@"Permission" value:SGL(message)];
    } else if ([self isLocation]) {
        CLAuthorizationStatus status = [self locationAuthorization];
        NSString *text = status == kCLAuthorizationStatusAuthorizedWhenInUse ? SGL(@"Allowed while using the app") : [self authorizationText:status];
        [self show:@"Permission" value:text];
        SEL accuracySelector = NSSelectorFromString(@"accuracyAuthorization");
        IMP accuracy = SGTypedProbeMethod(object_getClass(self.locationManager), accuracySelector, @encode(NSInteger), 0, NULL);
        if (accuracy) {
            // CLAccuracyAuthorization uses NSInteger: full = 0, reduced = 1.
            NSInteger detail = ((NSInteger (*)(id, SEL))accuracy)(self.locationManager, accuracySelector);
            NSString *detailText = detail == 0 ? SGL(@"Precise") : (detail == 1 ? SGL(@"Approximate") : [@(detail) stringValue]);
            [self show:@"Location detail" value:detailText];
        }
    } else if ([self isAudio]) {
        AVAudioSessionRecordPermission permission = AVAudioSession.sharedInstance.recordPermission;
        [self show:@"Permission" value:SGL(permission == AVAudioSessionRecordPermissionGranted ? @"Allowed" : (permission == AVAudioSessionRecordPermissionDenied ? @"Not allowed" : @"Not requested"))];
    } else if ([self isLivePhotoCheck] || [self isARAudioCheck]) {
        [self readCameraAndMicrophonePermissions];
    } else if ([self isCamera]) {
        [self show:@"Permission" value:[self authorizationText:[AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo]]];
    } else if ([identifier isEqualToString:@"camera-metadata-sync-audio-no-input"]) {
        [self show:@"Permission" value:SGL(@"This output-only check needs no permission.")];
    } else if ([identifier isEqualToString:@"cellular"]) {
        [self show:@"Permission" value:SGL(@"This example has no separate permission request.")];
    } else if ([self isResearchCheck]) {
        [self readResearchPermission];
    } else if ([self isMotionManagerCheck] || [self isMotionRepeatCheck] || [self isAmbientPressureCheck]) {
        Class managerClass = CMMotionManager.class;
        SEL query = @selector(authorizationStatus);
        IMP authorization = SGTypedProbeMethod(object_getClass(managerClass), query, @encode(CMAuthorizationStatus), 0, NULL);
        NSString *status = authorization ? [self authorizationText:((CMAuthorizationStatus (*)(id, SEL))authorization)(managerClass, query)] :
            SGL(@"No separate permission status is available for this check.");
        [self show:@"Permission" value:status];
    } else if ([identifier isEqualToString:@"legacy-acceleration"]) {
        [self show:@"Permission" value:SGL(@"This reading method has no separate permission status.")];
    } else if ([identifier hasPrefix:@"recorded-motion"]) {
        Class managerClass = NSClassFromString(@"CMSensorRecorder");
        SEL query = @selector(authorizationStatus);
        IMP authorization = SGTypedProbeMethod(object_getClass(managerClass), query, @encode(CMAuthorizationStatus), 0, NULL);
        [self show:@"Permission" value:authorization ? [self authorizationText:((CMAuthorizationStatus (*)(id, SEL))authorization)(managerClass, query)] : SGL(@"No separate permission status is available for this check.")];
    } else if ([identifier isEqualToString:@"steps-events"]) {
        Class managerClass = NSClassFromString(@"CMPedometer");
        SEL query = @selector(authorizationStatus);
        IMP authorization = SGTypedProbeMethod(object_getClass(managerClass), query, @encode(CMAuthorizationStatus), 0, NULL);
        [self show:@"Permission" value:authorization ? [self authorizationText:((CMAuthorizationStatus (*)(id, SEL))authorization)(managerClass, query)] : SGL(@"No separate permission status is available for this check.")];
    } else if ([identifier hasPrefix:@"steps"]) {
        Class managerClass = NSClassFromString(@"CMPedometer");
        [self show:@"Permission" value:[managerClass respondsToSelector:@selector(authorizationStatus)] ? [self authorizationText:[managerClass authorizationStatus]] : SGL(@"No separate permission status is available for this check.")];
    } else if ([identifier hasPrefix:@"stepcounter"]) {
        [self show:@"Permission" value:SGL(@"No separate permission status is available for this check.")];
    } else if ([identifier hasPrefix:@"activity"]) {
        Class managerClass = NSClassFromString(@"CMMotionActivityManager");
        [self show:@"Permission" value:[managerClass respondsToSelector:@selector(authorizationStatus)] ? [self authorizationText:[managerClass authorizationStatus]] : SGL(@"No separate permission status is available for this check.")];
    } else if ([identifier hasPrefix:@"altitude"]) {
        Class managerClass = NSClassFromString(@"CMAltimeter");
        SEL query = @selector(authorizationStatus);
        IMP authorization = SGProbeMethod(object_getClass(managerClass), query, @encode(CMAuthorizationStatus), 2);
        [self show:@"Permission" value:authorization ? [self authorizationText:((CMAuthorizationStatus (*)(id, SEL))authorization)(managerClass, query)] : SGL(@"No separate permission status is available for this check.")];
    } else if ([identifier hasPrefix:@"headphones"]) {
        Class managerClass = NSClassFromString(@"CMHeadphoneMotionManager");
        if ([managerClass respondsToSelector:@selector(authorizationStatus)]) {
            [self show:@"Permission" value:[self authorizationText:[managerClass authorizationStatus]]];
        } else [self show:@"Permission" value:SGL(@"No separate permission status is available for this check.")];
    } else if ([identifier isEqualToString:@"bluetooth"]) {
        if ([CBManager respondsToSelector:@selector(authorization)]) {
            [self show:@"Permission" value:[self authorizationText:CBManager.authorization]];
        } else {
            [self show:@"Permission" value:SGL(@"No separate permission status is available for this check.")];
        }
    } else if ([identifier isEqualToString:@"health"]) {
        [self show:@"Permission" value:SGL(@"Reading access is private. An empty result does not say whether access was denied.")];
    } else if ([identifier isEqualToString:@"home"]) {
        if ([self.homeManager respondsToSelector:@selector(authorizationStatus)]) {
            [self show:@"Permission" value:[NSString stringWithFormat:@"%lu", (unsigned long)self.homeManager.authorizationStatus]];
        } else [self show:@"Permission" value:SGL(@"Start this check to see the access result.")];
    } else {
        [self show:@"Permission" value:SGL(@"This example has no separate permission request.")];
    }
}
- (void)requestPermission {
    __weak typeof(self) weakSelf = self;
    if ([self isLocation]) {
        [self ensureLocationManager];
        BOOL visits = [self.identifier isEqualToString:@"location-visits"];
        BOOL always = [self isRegionCheck] || [self.identifier isEqualToString:@"location-significant"] || visits;
        SEL request = always ? @selector(requestAlwaysAuthorization) : @selector(requestWhenInUseAuthorization);
        IMP method = SGTypedProbeMethod(object_getClass(self.locationManager), request, @encode(void), 0, NULL);
        if (!method) { [self show:@"Permission" value:SGL(@"No separate permission request is available for this check.")]; return; }
        if (visits) [self show:@"Permission request" value:SGL(@"This check may need Always location access. The system decides which permission choices to offer. Leaving this page requests a stop, which may not take effect immediately.")];
        else if (always) [self show:@"Permission request" value:SGL(@"This check may need Always location access. The system decides which permission choices to offer. The check ends when you leave this page.")];
        ((void (*)(id, SEL))method)(self.locationManager, request);
    } else if ([self isAudio]) {
        [AVAudioSession.sharedInstance requestRecordPermission:^(BOOL granted) { [weakSelf readPermission]; }];
    } else if ([self isARAudioCheck]) {
        AVMediaType pending = nil;
        if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo] == AVAuthorizationStatusNotDetermined)
            pending = AVMediaTypeVideo;
        else if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusNotDetermined)
            pending = AVMediaTypeAudio;
        if (pending) [AVCaptureDevice requestAccessForMediaType:pending completionHandler:^(BOOL granted) { [weakSelf readPermission]; }];
        else [self readPermission];
    } else if ([self isLivePhotoCheck]) {
        [self readCameraAndMicrophonePermissions];
        [self show:@"Permission" value:SGL(@"Use the camera and sound checks to request access, then return here.")];
    } else if ([self isCamera]) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) { [weakSelf readPermission]; }];
    } else if ([self.identifier isEqualToString:@"cellular"]) {
        [self readPermission];
    } else if ([self isResearchCheck]) {
        [self requestResearchPermission];
    } else if ([self isMotionManagerCheck] || [self isMotionRepeatCheck] || [self isAmbientPressureCheck]) {
        [self show:@"Permission request" value:SGL(@"No separate permission request is available for this check.")];
    } else if ([self.identifier isEqualToString:@"legacy-acceleration"]) {
        [self show:@"Permission" value:SGL(@"This reading method has no separate permission request. Tap Start to receive readings.")];
    } else if ([self.identifier hasPrefix:@"recorded-motion"]) {
        [self show:@"Permission" value:SGL(@"This check has no separate permission request. The system may ask when you start it.")];
    } else if ([self.identifier hasPrefix:@"steps"] || [self.identifier hasPrefix:@"stepcounter"] || [self.identifier hasPrefix:@"activity"] || [self.identifier hasPrefix:@"altitude"] || [self.identifier hasPrefix:@"headphones"] || [@[@"bluetooth", @"home", @"nfc"] containsObject:self.identifier]) {
        [self show:@"Permission" value:SGL(@"This permission is requested by its reading API. Tap Start when you are ready.")];
    } else if ([self.identifier isEqualToString:@"health"]) {
        if (![HKHealthStore isHealthDataAvailable]) {
            [self show:@"Permission" value:SGL(@"Not available on this device.")];
            return;
        }
        self.healthStore = self.healthStore ?: [HKHealthStore new];
        HKQuantityType *type = [HKObjectType quantityTypeForIdentifier:HKQuantityTypeIdentifierHeartRate];
        @try {
            [self.healthStore requestAuthorizationToShareTypes:[NSSet set] readTypes:[NSSet setWithObject:type] completion:^(BOOL success, NSError *error) {
                [weakSelf error:error];
                [weakSelf readPermission];
            }];
        } @catch (NSException *exception) {
            [self show:@"Error" value:exception.reason];
        }
    } else {
        [self readPermission];
    }
}
- (void)startTimer:(void (^)(void))action {
    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) { action(); }];
    action();
}
- (void)start {
    [self startWithMetadataOutputOnly:NO pairedSceneDepth:NO];
}
- (void)startPairedSceneDepth {
    if ([self.identifier isEqualToString:@"ar-scene-depth"]) [self startWithMetadataOutputOnly:NO pairedSceneDepth:YES];
}
- (void)startMetadataOutputOnly {
    if ([self.identifier isEqualToString:@"camera-metadata"]) [self startWithMetadataOutputOnly:YES pairedSceneDepth:NO];
}
- (void)startWithMetadataOutputOnly:(BOOL)metadataOutputOnly pairedSceneDepth:(BOOL)pairedSceneDepth {
    if (!self.canStart || self.presentingCameraCheck) return;
    if ([self isReplayKitCheck] && SGActiveReplayKitCheck) {
        [self show:@"Error" value:SGL(@"A screen capture is already starting, running, or stopping.")];
        return;
    }
    if (![self finishAudioQueueInput]) {
        [self show:@"Started" value:SGL(@"No")];
        return;
    }
    if (self.savedLocationSample) [self discardLocationManager];
    [self clearSavedSample];
    self.checkingPairedSceneDepth = pairedSceneDepth;
    if ([self.identifier isEqualToString:@"motion"]) {
        [self.values removeObjectForKey:@"Next sample comparison"];
        if (self.motionComparisonSample) self.values[@"Next sample comparison"] = SGL(@"Waiting for the next motion reading.");
    }
    self.running = YES;
    self.generation++;
    self.sampleCount = 0;
    [self.values removeObjectsForKeys:@[@"Error", @"Error details", @"Value", @"Last update", @"Started", @"Finished", @"Latest reading", @"Available", @"Requested period", @"Records returned", @"Update threshold", @"Network name", @"Access point address", @"Security", @"Active", @"Update interval", @"Reading source", @"Time since restart", @"Area state", @"Last area event", @"Registration result", @"Event time", @"Samples shown", @"Request time", @"Requested duration", @"Available detection types", @"Subscribed detection types", @"Updates received", @"Objects found", @"Detected types", @"Video delivery", @"Video contents", @"Drop reason", @"Video capture time", @"Dropped video frames", @"Video connection", @"Samples in update", @"Photo request number", @"Photo processing", @"Photo processing error", @"Photo completion error", @"Photo format", @"Photo size", @"Image size", @"Reported image size", @"Photo completion", @"Pixel format", @"Black-value sample", @"Optional image data"]];
    if ([self.identifier isEqualToString:@"camera-metadata"]) {
        [self.values removeObjectsForKeys:@[@"Camera input", @"Detection callback connection", @"First update with blank picture reported"]];
        self.values[@"Updates received"] = @"0";
        if (metadataOutputOnly) self.values[@"Camera input"] = SGL(@"None");
    }
    if ([self.identifier isEqualToString:@"cellular"]) [self.values removeObjectsForKeys:@[@"Carrier — older method", @"Carriers by line", @"Network type — older method", @"Network types by line", @"Data line", @"Carrier updates — older method", @"Carrier updates", @"Network type changes — older method", @"Network type changes", @"Data line changes"]];
    if ([self.identifier isEqualToString:@"network"]) {
        [self.values removeObjectsForKeys:SGNetworkPathReadingLabels()];
        [self.values removeObjectForKey:@"Current local tunnel interfaces"];
        [self.values removeObjectForKey:@"Tunnel interfaces in index list"];
    }
    if ([self.identifier isEqualToString:@"research"]) [self.values removeObjectsForKeys:@[@"Research query completion"]];
    if ([self.identifier isEqualToString:@"region-monitor"]) [self.values removeObjectForKey:@"Area callback order"];
    if ([self.identifier isEqualToString:@"research-devices"]) [self.values removeObjectsForKeys:@[@"Device query", @"Devices returned"]];
    if ([self.identifier isEqualToString:@"recorder"]) [self.values removeObjectForKey:@"Recorder time after stopping"];
    if ([self.identifier isEqualToString:@"audio-unit"]) [self.values removeObjectsForKeys:@[@"Input callbacks", @"Input errors", @"Last input error"]];
    if ([self.identifier hasPrefix:@"remoteio"]) {
        [self.values removeObjectsForKeys:@[@"Input callbacks", @"Samples received", @"Audio silence check", @"Input errors", @"Last input error", @"Sound input failure stage"]];
    }
    if ([self.identifier isEqualToString:@"remoteio-notify"]) {
        [self.values removeObjectsForKeys:@[@"Notifications before reading", @"Notifications after reading", @"Samples after reading", @"Latest samples after reading"]];
    }
    [self.values removeObjectsForKeys:@[@"Sample delegate matches", @"Sample callback queue matches", @"Video output callbacks"]];
    if ([self.identifier isEqualToString:@"photo"]) [self.values removeObjectForKey:@"Photo contents"];
    if ([self.identifier isEqualToString:@"photo-legacy-bracket"])
        [self.values removeObjectsForKeys:@[@"Photos requested", @"Photo callbacks", @"Photos received", @"Photo callbacks with errors"]];
    if ([self isPhotoMatteCheck]) [self.values removeObjectsForKeys:@[@"Photo depth requested", @"Depth image", @"Photo masks", @"Portrait mask requested", @"Segmentation masks requested"]];
    if ([self.identifier isEqualToString:@"camera-depth"]) {
        [self.values removeObjectsForKeys:@[@"Camera", @"Depth output", @"Depth connection", @"Depth delivery",
            @"Depth callbacks", @"Depth maps received", @"Dropped depth readings", @"Depth capture time"]];
    }
    if ([self.identifier isEqualToString:@"camera-movie"]) {
        [self.values removeObjectsForKeys:@[@"Movie session running", @"Movie session error", @"Movie recording request", @"Movie recording callback",
            @"Movie recording error", @"Movie file", @"Movie video tracks", @"Movie audio tracks", @"Movie video samples", @"Movie inspection error",
            @"Decoded movie frame", @"Temporary file cleanup"]];
    }
    if ([self isLivePhotoCheck])
        [self.values removeObjectsForKeys:@[@"Live Photo clip", @"Movie file", @"Movie video tracks", @"Movie audio tracks", @"Movie inspection error", @"Temporary file cleanup"]];
    if ([self.identifier isEqualToString:@"location-live"]) [self.values removeObjectsForKeys:@[@"Update callbacks", @"Valid location readings", @"Update notice", @"Location unavailable"]];
    if ([self.identifier isEqualToString:@"location-condition"]) {
        [self.values removeObjectsForKeys:@[@"Condition listed", @"Saved condition record", @"Saved area state",
            @"Saved event time", @"Condition events received", @"Location access denied in event", @"Removal"]];
    }
    if ([self isCameraOnlySynchronization]) {
        [self.values removeObjectsForKeys:@[@"Video frames received", @"Audio buffers received", @"Last pixel check", @"Last sound check", @"Detection output", @"Entries in update", @"Synchronized timestamps",
            @"Audio delivery", @"Audio capture time", @"Audio samples in update", @"Audio format", @"Audio sample rate", @"Audio channels"]];
    }
    [self show:@"Status" value:SGL(@"Running")];
    NSString *identifier = self.identifier;
    NSUInteger generation = self.generation;
    __weak typeof(self) weakSelf = self;
    if ([identifier isEqualToString:@"battery"] || [identifier isEqualToString:@"orientation"]) {
        UIDevice *device = UIDevice.currentDevice;
        self.ownsDeviceMonitoring = YES;
        self.priorBatteryMonitoring = device.batteryMonitoringEnabled;
        if ([identifier isEqualToString:@"battery"]) {
            NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
            __block NSUInteger notices = 0;
            void (^changed)(NSNotification *) = ^(NSNotification *note) {
                SGProbe *probe = weakSelf;
                if (!probe.running || probe.generation != generation) return;
                [probe show:@"Battery change notices" value:[@(++notices) stringValue]];
            };
            self.batteryObservers = @[
                [center addObserverForName:UIDeviceBatteryLevelDidChangeNotification object:device queue:NSOperationQueue.mainQueue usingBlock:changed],
                [center addObserverForName:UIDeviceBatteryStateDidChangeNotification object:device queue:NSOperationQueue.mainQueue usingBlock:changed]
            ];
            [self show:@"Battery change notices" value:@"0"];
            device.batteryMonitoringEnabled = YES;
        } else {
            [self show:@"Orientation change notices" value:@"0"];
            __block NSUInteger notices = 0;
            self.orientationObserver = [NSNotificationCenter.defaultCenter addObserverForName:UIDeviceOrientationDidChangeNotification
                object:device queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
                SGProbe *probe = weakSelf;
                if (!probe.running || probe.generation != generation) return;
                [probe show:@"Orientation change notices" value:[@(++notices) stringValue]];
            }];
            [device beginGeneratingDeviceOrientationNotifications];
        }
        [self startTimer:^{ [weakSelf readDevice]; }];
    } else if ([identifier isEqualToString:@"brightness"]) {
        [self startBrightness];
    } else if ([identifier isEqualToString:@"proximity"] || [identifier isEqualToString:@"proximity-legacy"]) {
        [self startProximity];
    } else if ([identifier isEqualToString:@"thermal"] || [identifier isEqualToString:@"lowPower"]) {
        [self startProcessInfo];
    } else if ([self isMotionManagerCheck]) {
        [self startMotion];
    } else if ([self isMotionRepeatCheck]) {
        [self startMotionRepeatCheck];
    } else if ([identifier isEqualToString:@"legacy-acceleration"]) {
        [self startLegacyAcceleration];
    } else if ([identifier hasPrefix:@"recorded-motion"]) {
        [self startRecordedMotion];
    } else if ([identifier isEqualToString:@"steps-events"]) {
        [self startPedometerEvents];
    } else if ([identifier hasPrefix:@"steps"]) {
        [self startSteps];
    } else if ([identifier hasPrefix:@"stepcounter"]) {
        [self startLegacySteps];
    } else if ([identifier hasPrefix:@"activity"]) {
        [self startActivity];
    } else if ([identifier hasPrefix:@"altitude"]) {
        [self startAltitude];
    } else if ([self isAmbientPressureCheck]) {
        [self startAmbientPressure];
    } else if ([identifier hasPrefix:@"headphones"]) {
        [self startHeadphones];
    } else if ([identifier isEqualToString:@"location-live"]) {
        [self startLocationUpdater];
    } else if ([identifier isEqualToString:@"location-map"]) {
        [self startMapLocation];
    } else if ([identifier isEqualToString:@"location-condition"]) {
        [self startLocationCondition];
    } else if ([identifier isEqualToString:@"location-significant"]) {
        [self startSignificantLocation];
    } else if ([identifier isEqualToString:@"location-legacy"]) {
        [self ensureLocationManager];
        self.validLocationCount = 0;
        self.legacyPreviousLocationCount = 0;
        self.legacyFixedLocationProfile = nil;
        self.legacyFixedLocationUpdates = nil;
        [self.values removeObjectsForKeys:@[@"Previous location", @"First two updates after changing fixed location"]];
        [self show:@"Update callbacks" value:@"0"];
        [self show:@"Valid location readings" value:@"0"];
        [self show:@"Updates with a valid previous location" value:@"0"];
        [self.locationManager startUpdatingLocation];
    } else if ([identifier isEqualToString:@"location-visits"]) {
        [self startVisits];
    } else if ([self isRegionCheck]) {
        [self startRegionCheck];
    } else if ([identifier isEqualToString:@"location"] || [identifier isEqualToString:@"location-once"] || [identifier isEqualToString:@"heading"]) {
        [self ensureLocationManager];
        if (![identifier isEqualToString:@"location-once"] && !self.presentationUpdated) [self observeFixedLocationCache];
        if ([identifier isEqualToString:@"heading"]) {
            [self show:@"Available" value:SGL(CLLocationManager.headingAvailable ? @"Yes" : @"No")];
            [self.locationManager startUpdatingHeading];
        } else if ([identifier isEqualToString:@"location-once"]) [self.locationManager requestLocation];
        else [self.locationManager startUpdatingLocation];
        [self startTimer:^{ [weakSelf readLocationCache]; }];
    } else if ([self isReplayKitCheck]) {
        [self startReplayKitCheck];
    } else if ([self isScreenCaptureKitCheck]) {
        [self startScreenCaptureKitCheck];
    } else if ([self isAudio]) {
        [self startAudio];
    } else if ([identifier isEqualToString:@"camera-depth"]) {
        [self startDepthCapture];
    } else if ([identifier isEqualToString:@"camera-pressure"]) {
        [self startCameraPressure];
    } else if ([identifier isEqualToString:@"camera-document"]) {
        [self startDocumentScanner];
    } else if ([self isCameraPickerCheck]) {
        [self startCameraPicker];
    } else if ([self isDirectVideoCheck] || self.showsCameraPreview || [self isLivePhotoCheck] || [self isPhotoMatteCheck] || [identifier isEqualToString:@"camera-movie"] || [identifier isEqualToString:@"photo"] || [self isLegacyPhotoCheck] || [identifier hasPrefix:@"camera-metadata"]) {
        [self startCaptureWithMetadataOutputOnly:metadataOutputOnly];
    } else if ([identifier isEqualToString:@"bluetooth"]) {
        self.central = [[CBCentralManager alloc] initWithDelegate:self queue:dispatch_get_main_queue() options:@{CBCentralManagerOptionShowPowerAlertKey:@NO}];
    } else if ([identifier isEqualToString:@"wifi"]) {
        [self readWiFi];
    } else if ([identifier isEqualToString:@"wifi-fetch"]) {
        [self readWiFiNetwork];
    } else if ([identifier isEqualToString:@"cellular"]) {
        [self startCellular];
    } else if ([identifier isEqualToString:@"research"]) {
        [self startResearch];
    } else if ([identifier isEqualToString:@"research-devices"]) {
        [self startResearchDevices];
    } else if ([identifier isEqualToString:@"network"]) {
        self.savedNetworkInterfaces = [SGNetworkInterfaceSample new];
        [self.values addEntriesFromDictionary:[self.savedNetworkInterfaces readingsRereading:NO]];
        [self show:@"Saved sample" value:SGL([self.savedNetworkInterfaces hasRetainedLists] ?
            @"A sample is ready to read again." : @"No interface lists were retained.")];
        self.pathMonitor = nw_path_monitor_create();
        nw_path_monitor_set_queue(self.pathMonitor, dispatch_get_main_queue());
        nw_path_monitor_set_update_handler(self.pathMonitor, ^(nw_path_t path) {
            SGProbe *probe = weakSelf;
            if (!probe.running || probe.generation != generation) return;
            probe.savedNetworkPath = path;
            probe.values[@"Saved sample"] = SGL(@"A sample is ready to read again.");
            nw_path_status_t status = nw_path_get_status(path);
            [probe.values addEntriesFromDictionary:SGNetworkPathReadings(path, status)];
            probe.values[@"Current local tunnel interfaces"] = SGLocalTunnelInterfaceCount();
            probe.values[@"Tunnel interfaces in index list"] = SGLocalTunnelIndexCount();
            if (probe.presentationUpdated) {
                BOOL known = status == nw_path_status_satisfied || status == nw_path_status_unsatisfied || status == nw_path_status_satisfiable;
                [probe presentSample:known ? @{@"online": @(status == nw_path_status_satisfied),
                    @"requiresConnection": @(status == nw_path_status_satisfiable)} : nil];
            }
            [probe show:@"Last update" value:SGDateText([NSDate date])];
        });
        nw_path_monitor_start(self.pathMonitor);
    } else if ([identifier isEqualToString:@"nfc"]) [self startNFC];
    else if (self.showsARSurfaceView) [self startARSurfaceView];
    else if ([self isARAudioCheck] || [self isARReferenceObjectCheck] || [self arSceneDepthSelector] || [@[@"ar", @"ar-anchors", @"ar-face-depth", @"ar-environment"] containsObject:identifier]) [self startAR];
    else if ([identifier isEqualToString:@"controller"]) [self startControllers];
    else if ([identifier isEqualToString:@"home"]) {
        if (!NSClassFromString(@"HMHomeManager")) { [self show:@"Value" value:SGL(@"Not available on this device.")]; [self stop]; return; }
        @try { self.homeManager = [HMHomeManager new]; self.homeManager.delegate = self; }
        @catch (NSException *exception) { [self show:@"Error" value:exception.reason]; [self stop]; }
    } else if ([identifier isEqualToString:@"health"]) [self startHealth];
    else {
        self.running = NO;
        [self show:@"Status" value:SGL(@"This example is not yet available.")];
    }
}
- (void)readDevice {
    UIDevice *device = UIDevice.currentDevice;
    if ([self.identifier isEqualToString:@"battery"]) {
        [self show:@"Monitoring" value:SGL(device.batteryMonitoringEnabled ? @"On" : @"Off")];
        NSArray *states = @[@"Unknown", @"Not charging", @"Charging", @"Full"];
        NSInteger state = device.batteryState;
        NSString *stateText = state < (NSInteger)states.count ? SGL(states[state]) : [@(state) stringValue];
        float level = device.batteryLevel;
        NSString *levelText = level < 0 ? SGL(@"Unknown") : [NSString stringWithFormat:@"%.1f%%", level * 100];
        if (self.presentationUpdated) {
            NSDictionary *sample = nil;
            if (state >= UIDeviceBatteryStateUnplugged && state <= UIDeviceBatteryStateFull) {
                sample = isfinite(level) && level >= 0 && level <= 1 ? @{@"level": @(level), @"state": @(state)} : @{@"state": @(state)};
            }
            [self presentSample:sample];
        }
        [self received:[NSString stringWithFormat:@"%@\n%@", levelText, stateText]];
    } else {
        [self show:@"Orientation notices enabled" value:SGL(device.generatesDeviceOrientationNotifications ? @"On" : @"Off")];
        NSArray *positions = @[@"Unknown", @"Portrait", @"Upside down", @"Landscape left", @"Landscape right", @"Face up", @"Face down"];
        NSInteger value = device.orientation;
        [self received:value < (NSInteger)positions.count ? SGL(positions[value]) : [@(value) stringValue]];
    }
}
- (void)startBrightness {
    UIScreen *screen = UIScreen.mainScreen;
    if (!SGTypedProbeMethod(object_getClass(screen), @selector(brightness), @encode(CGFloat), 0, NULL)) {
        [self readingUnavailable];
        return;
    }
    NSUInteger generation = self.generation;
    __weak typeof(self) weakSelf = self;
    void (^refresh)(void) = ^{
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation) return;
        CGFloat brightness = screen.brightness;
        if (probe.presentationUpdated) [probe presentSample:isfinite(brightness) && brightness >= 0 && brightness <= 1 ?
            @{@"level": @(brightness)} : nil];
        [probe received:[NSString stringWithFormat:@"%.1f%%", (double)brightness * 100.0]];
    };
    __block NSUInteger notices = 0;
    self.brightnessObserver = [NSNotificationCenter.defaultCenter addObserverForName:UIScreenBrightnessDidChangeNotification
        object:screen queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation) return;
        [probe show:@"Brightness change notices" value:[@(++notices) stringValue]];
        refresh();
    }];
    [self show:@"Brightness change notices" value:@"0"];
    [self startTimer:refresh];
}
- (void)startProximity {
    UIDevice *device = UIDevice.currentDevice;
    BOOL legacy = [self.identifier isEqualToString:@"proximity-legacy"];
    id monitor = legacy ? (id)UIApplication.sharedApplication : device;
    SEL read = legacy ? NSSelectorFromString(@"isProximitySensingEnabled") : @selector(isProximityMonitoringEnabled);
    SEL write = legacy ? NSSelectorFromString(@"setProximitySensingEnabled:") : @selector(setProximityMonitoringEnabled:);
    const char *arguments[] = {@encode(BOOL)};
    Class cls = object_getClass(monitor);
    BOOL (*getMonitoring)(id, SEL) = (BOOL (*)(id, SEL))SGTypedProbeMethod(cls, read, @encode(BOOL), 0, NULL);
    void (*setMonitoring)(id, SEL, BOOL) = (void (*)(id, SEL, BOOL))SGTypedProbeMethod(cls, write, @encode(void), 1, arguments);
    SEL proximity = @selector(proximityState);
    BOOL (*getProximity)(id, SEL) = (BOOL (*)(id, SEL))SGTypedProbeMethod(object_getClass(device), proximity, @encode(BOOL), 0, NULL);
    [self.values removeObjectsForKeys:@[@"Monitoring", @"Proximity change notices", @"Readings with monitoring on", @"Nearby object reported"]];
    if (!getMonitoring || !setMonitoring || !getProximity) { [self readingUnavailable]; return; }

    BOOL prior = getMonitoring(monitor, read);
    self.restoreProximityMonitoring = ^{ setMonitoring(monitor, write, prior); };
    NSUInteger generation = self.generation;
    __weak typeof(self) weakSelf = self;
    __block NSUInteger notices = 0;
    self.proximityObserver = [NSNotificationCenter.defaultCenter addObserverForName:UIDeviceProximityStateDidChangeNotification
        object:device queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation) return;
        [probe show:@"Proximity change notices" value:[@(++notices) stringValue]];
    }];
    [self show:@"Proximity change notices" value:@"0"];
    setMonitoring(monitor, write, YES);
    [self startTimer:^{
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation) return;
        BOOL monitoring = getMonitoring(monitor, read);
        BOOL near = getProximity(device, proximity);
        probe.values[@"Monitoring"] = SGL(monitoring ? @"On" : @"Off");
        if (monitoring) probe.sampleCount++;
        probe.values[@"Readings with monitoring on"] = [@(probe.sampleCount) stringValue];
        if (monitoring) {
            [probe.values removeObjectForKey:@"Nearby object reported"];
            [probe received:SGL(near ? @"Near" : @"Far")];
        } else {
            probe.values[@"Nearby object reported"] = SGL(near ? @"Yes" : @"No");
            [probe.values removeObjectForKey:@"Last update"];
            [probe show:@"Value" value:SGL(@"The check requested monitoring, and it is currently off. No proximity reading is available.")];
        }
    }];
}
- (void)readProcessInfo {
    NSProcessInfo *processInfo = NSProcessInfo.processInfo;
    if ([self.identifier isEqualToString:@"thermal"]) {
        NSArray *levels = @[@"Normal", @"Warm", @"Hot", @"Very hot"];
        NSInteger level = processInfo.thermalState;
        [self received:level >= 0 && level < (NSInteger)levels.count ? SGL(levels[level]) : [@(level) stringValue]];
    } else {
        [self received:SGL(processInfo.lowPowerModeEnabled ? @"On" : @"Off")];
    }
}
- (void)startProcessInfo {
    NSProcessInfo *processInfo = NSProcessInfo.processInfo;
    BOOL thermal = [self.identifier isEqualToString:@"thermal"];
    SEL getter = thermal ? @selector(thermalState) : @selector(isLowPowerModeEnabled);
    if (![processInfo respondsToSelector:getter]) {
        [self show:@"Value" value:SGL(@"Not available on this device.")];
        [self stop];
        return;
    }
    // Thermal notifications require reading the property before registering.
    if (thermal) (void)processInfo.thermalState;
    NSNotificationName notification = thermal ? NSProcessInfoThermalStateDidChangeNotification : NSProcessInfoPowerStateDidChangeNotification;
    NSUInteger generation = self.generation;
    __weak typeof(self) weakSelf = self;
    self.processInfoObserver = [NSNotificationCenter.defaultCenter addObserverForName:notification object:processInfo queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        (void)note;
        if (!weakSelf.running || weakSelf.generation != generation) return;
        [weakSelf readProcessInfo];
    }];
    [self readProcessInfo];
}
- (void)startLegacyAcceleration {
    Class cls = NSClassFromString(@"UIAccelerometer");
    SEL sharedSelector = @selector(sharedAccelerometer);
    IMP shared = SGTypedProbeMethod(object_getClass(cls), sharedSelector, @encode(id), 0, NULL);
    if (!shared) { [self readingUnavailable]; return; }
    @try {
        id accelerometer = ((id (*)(id, SEL))shared)(cls, sharedSelector);
        if (!accelerometer) {
            [self stop];
            [self show:@"Status" value:SGL(@"Unavailable")];
            [self show:@"Value" value:SGL(@"This acceleration check could not start.")];
            return;
        }
        Class instanceClass = object_getClass(accelerometer);
        const char *delegateArguments[] = {@encode(id)};
        const char *intervalArguments[] = {@encode(double)};
        IMP delegate = SGTypedProbeMethod(instanceClass, @selector(delegate), @encode(id), 0, NULL);
        IMP interval = SGTypedProbeMethod(instanceClass, @selector(updateInterval), @encode(double), 0, NULL);
        IMP setDelegate = SGTypedProbeMethod(instanceClass, @selector(setDelegate:), @encode(void), 1, delegateArguments);
        IMP setInterval = SGTypedProbeMethod(instanceClass, @selector(setUpdateInterval:), @encode(void), 1, intervalArguments);
        if (!delegate || !interval || !setDelegate || !setInterval) { [self readingUnavailable]; return; }
        self.priorAccelerationDelegate = ((id (*)(id, SEL))delegate)(accelerometer, @selector(delegate));
        self.priorAccelerationInterval = ((double (*)(id, SEL))interval)(accelerometer, @selector(updateInterval));
        self.legacyAccelerometer = accelerometer;
        SGLegacyAccelerationDelegate *proxy = [SGLegacyAccelerationDelegate new];
        self.legacyAccelerationDelegate = proxy;
        NSUInteger generation = self.generation;
        __weak typeof(self) weakSelf = self;
        proxy.received = ^(id source, id acceleration) {
            SGProbe *probe = weakSelf;
            if (!probe.running || probe.generation != generation || source != probe.legacyAccelerometer) return;
            @try {
                [probe show:@"Status" value:SGL(@"Running")];
                probe.sampleCount++;
                [probe show:@"Updates received" value:[@(probe.sampleCount) stringValue]];
                if (!acceleration) {
                    [probe received:SGL(@"No acceleration reading was returned.")];
                    return;
                }
                Class expectedClass = NSClassFromString(@"UIAcceleration");
                if (!expectedClass || ![acceleration isKindOfClass:expectedClass]) {
                    [probe stop];
                    [probe show:@"Value" value:SGL(@"The returned reading is not an acceleration sample.")];
                    return;
                }
                Class sampleClass = object_getClass(acceleration);
                IMP x = SGTypedProbeMethod(sampleClass, @selector(x), @encode(double), 0, NULL);
                IMP y = SGTypedProbeMethod(sampleClass, @selector(y), @encode(double), 0, NULL);
                IMP z = SGTypedProbeMethod(sampleClass, @selector(z), @encode(double), 0, NULL);
                IMP timestamp = SGTypedProbeMethod(sampleClass, @selector(timestamp), @encode(double), 0, NULL);
                if (!x || !y || !z || !timestamp) {
                    [probe stop];
                    [probe show:@"Value" value:SGL(@"The returned acceleration reading could not be read.")];
                    return;
                }
                [probe clearSavedSample];
                probe.savedLegacyAccelerationSample = acceleration;
                [probe show:@"Saved sample" value:SGL(@"A sample is ready to read again.")];
                [probe received:[NSString stringWithFormat:@"x %.5f g\ny %.5f g\nz %.5f g\n%@: %.3f s",
                    ((double (*)(id, SEL))x)(acceleration, @selector(x)),
                    ((double (*)(id, SEL))y)(acceleration, @selector(y)),
                    ((double (*)(id, SEL))z)(acceleration, @selector(z)),
                    SGL(@"Sample timestamp"), ((double (*)(id, SEL))timestamp)(acceleration, @selector(timestamp))]];
            } @catch (NSException *exception) {
                [probe show:@"Error" value:exception.reason];
                [probe stop];
            }
        };
        [self show:@"Status" value:SGL(@"Waiting for an acceleration reading…")];
        ((void (*)(id, SEL, id))setDelegate)(accelerometer, @selector(setDelegate:), proxy);
        if (!self.running || self.generation != generation) return;
        ((void (*)(id, SEL, double))setInterval)(accelerometer, @selector(setUpdateInterval:), 0.25);
        [self show:@"Update interval" value:[NSString stringWithFormat:@"%.3f s", ((double (*)(id, SEL))interval)(accelerometer, @selector(updateInterval))]];
    } @catch (NSException *exception) {
        [self show:@"Error" value:exception.reason];
        [self stop];
    }
}
- (void)stopLegacyAcceleration {
    id accelerometer = self.legacyAccelerometer;
    SGLegacyAccelerationDelegate *proxy = self.legacyAccelerationDelegate;
    proxy.received = nil;
    if (accelerometer && proxy) {
        @try {
            Class instanceClass = object_getClass(accelerometer);
            const char *delegateArguments[] = {@encode(id)};
            const char *intervalArguments[] = {@encode(double)};
            IMP delegate = SGTypedProbeMethod(instanceClass, @selector(delegate), @encode(id), 0, NULL);
            IMP setDelegate = SGTypedProbeMethod(instanceClass, @selector(setDelegate:), @encode(void), 1, delegateArguments);
            IMP setInterval = SGTypedProbeMethod(instanceClass, @selector(setUpdateInterval:), @encode(void), 1, intervalArguments);
            if (!delegate || !setDelegate || !setInterval) {
                [self show:@"Error" value:SGL(@"The previous acceleration settings could not be restored.")];
            } else if (((id (*)(id, SEL))delegate)(accelerometer, @selector(delegate)) == proxy) {
                // Restoring the original weak delegate can resume its earlier collection.
                @try {
                    ((void (*)(id, SEL, double))setInterval)(accelerometer, @selector(setUpdateInterval:), self.priorAccelerationInterval);
                } @catch (NSException *exception) {
                    [self show:@"Error" value:exception.reason];
                }
                ((void (*)(id, SEL, id))setDelegate)(accelerometer, @selector(setDelegate:), self.priorAccelerationDelegate);
            }
        } @catch (NSException *exception) {
            [self show:@"Error" value:exception.reason];
        }
    }
    self.legacyAccelerationDelegate = nil;
    self.legacyAccelerometer = nil;
    self.priorAccelerationDelegate = nil;
}
- (void)rememberMotionSample:(CMLogItem *)sample {
    if (!sample) return;
    [self clearSavedSample];
    self.savedMotionSample = sample;
    if ([self.identifier isEqualToString:@"motion"]) {
        BOOL copying = NO;
        @try {
            IMP attitude = SGTypedProbeMethod(object_getClass(sample), @selector(attitude), @encode(id), 0, NULL);
            if (attitude) {
                // Keep the actual child before settings can change while this app is away.
                self.savedMotionAttitude = ((id (*)(id, SEL))attitude)(sample, @selector(attitude));
                if (self.savedMotionAttitude) {
                    copying = YES;
                    const char *zone[] = {@encode(NSZone *)};
                    IMP copy = SGTypedProbeMethod(object_getClass(self.savedMotionAttitude), @selector(copyWithZone:), @encode(id), 1, zone);
                    if (copy) {
                        id result = ((SGSavedSampleCopy)copy)(self.savedMotionAttitude, @selector(copyWithZone:), NULL);
                        if (result != self.savedMotionAttitude) self.savedMotionAttitudeCopy = result;
                        else self.savedMotionAttitudeCopyIssue = SGL(@"A separate attitude copy was not returned.");
                    } else self.savedMotionAttitudeCopyIssue = SGL(@"This reading method is not available.");
                }
            } else self.savedMotionAttitudeIssue = SGL(@"This reading method is not available.");
        } @catch (NSException *exception) {
            NSString *issue = [NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name];
            if (copying) self.savedMotionAttitudeCopyIssue = issue; else self.savedMotionAttitudeIssue = issue;
        }
        CMLogItem *earlierSample = self.motionComparisonSample;
        if (earlierSample) {
            CMAttitude *earlierAttitude = self.motionComparisonAttitude;
            NSString *earlierTime = self.motionComparisonTime;
            self.motionComparisonSample = nil;
            self.motionComparisonAttitude = nil;
            self.motionComparisonTime = nil;
            @try {
                NSString *earlier = SGL(@"Earlier sample"), *next = SGL(@"Next sample");
                [self show:@"Next sample comparison" value:[NSString stringWithFormat:@"%@: %@\n%@: %@\n\n%@\n%@\n\n%@\n%@",
                    SGL(@"Earlier sample time"), earlierTime, SGL(@"Next sample time"), SGMotionComparisonTime(sample),
                    SGL(@"Motion reading"), SGMotionEqualityText(earlierSample, sample, earlier, next),
                    SGL(@"Attitude"), SGMotionEqualityText(earlierAttitude, self.savedMotionAttitude, earlier, next)]];
            } @catch (NSException *exception) {
                [self show:@"Next sample comparison" value:[NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name]];
            }
        }
    }
    [self show:@"Saved sample" value:SGL(@"A sample is ready to read again.")];
}
- (void)startMotion {
    self.motionManager = self.presentationMotionManager ?: [CMMotionManager new];
    BOOL shared = self.presentationMotionManager != nil;
    if (!shared || [self.identifier isEqualToString:@"accel"]) self.motionManager.accelerometerUpdateInterval = 0.25;
    if (!shared || [self.identifier isEqualToString:@"gyro"]) self.motionManager.gyroUpdateInterval = 0.25;
    if (!shared || [self.identifier isEqualToString:@"magnetic"]) self.motionManager.magnetometerUpdateInterval = 0.25;
    if (!shared || [self.identifier isEqualToString:@"motion"]) self.motionManager.deviceMotionUpdateInterval = 0.25;
    __weak typeof(self) weakSelf = self;
    __weak CMMotionManager *weakManager = self.motionManager;
    NSUInteger generation = self.generation;
    if ([self.identifier hasPrefix:@"accel"]) {
        [self show:@"Available" value:SGL(self.motionManager.accelerometerAvailable ? @"Yes" : @"No")];
        if ([self.identifier isEqualToString:@"accel-poll"]) {
            [self.motionManager startAccelerometerUpdates];
            [self startTimer:^{
                SGProbe *probe = weakSelf;
                CMMotionManager *manager = weakManager;
                if (!probe.running || probe.generation != generation || !manager || probe.motionManager != manager) return;
                CMAccelerometerData *data = manager.accelerometerData;
                [probe rememberMotionSample:data];
                [probe received:data ? [NSString stringWithFormat:@"x %.5f\ny %.5f\nz %.5f", data.acceleration.x, data.acceleration.y, data.acceleration.z] : SGL(@"No value")];
            }];
        } else [self.motionManager startAccelerometerUpdatesToQueue:NSOperationQueue.mainQueue withHandler:^(CMAccelerometerData *data, NSError *error) {
            SGProbe *probe = weakSelf;
            CMMotionManager *manager = weakManager;
            if (!probe.running || probe.generation != generation || !manager || probe.motionManager != manager) return;
            [probe error:error];
            [probe rememberMotionSample:data];
            if (data) {
                CMAcceleration acceleration = data.acceleration;
                [probe presentVectorX:acceleration.x y:acceleration.y z:acceleration.z];
                [probe received:[NSString stringWithFormat:@"x %.5f\ny %.5f\nz %.5f", acceleration.x, acceleration.y, acceleration.z]];
            } else {
                [probe presentSample:nil];
                [probe received:SGL(@"No value")];
            }
        }];
    } else if ([self.identifier isEqualToString:@"gyro-poll"]) {
        self.values[@"Polling attempts"] = @"0";
        self.values[@"Samples received"] = @"0";
        self.values[@"Value"] = SGL(@"No value");
        [self show:@"Available" value:SGL(self.motionManager.gyroAvailable ? @"Yes" : @"No")];
        [self.motionManager startGyroUpdates];
        __block NSUInteger attempts = 0;
        __block NSUInteger samples = 0;
        __block NSTimeInterval lastTimestamp = 0;
        [self startTimer:^{
            SGProbe *probe = weakSelf;
            CMMotionManager *manager = weakManager;
            if (!probe.running || probe.generation != generation || !manager || probe.motionManager != manager) return;
            CMGyroData *data = manager.gyroData;
            [probe show:@"Polling attempts" value:[@(++attempts) stringValue]];
            if (!data) return;
            NSTimeInterval timestamp = data.timestamp;
            if (!isfinite(timestamp) || (samples && timestamp == lastTimestamp)) return;
            CMRotationRate rate = data.rotationRate;
            if (!isfinite(rate.x) || !isfinite(rate.y) || !isfinite(rate.z)) return;
            lastTimestamp = timestamp;
            [probe show:@"Samples received" value:[@(++samples) stringValue]];
            [probe rememberMotionSample:data];
            [probe received:[NSString stringWithFormat:@"x %.5f rad/s\ny %.5f rad/s\nz %.5f rad/s\n%@: %.5f s",
                rate.x, rate.y, rate.z, SGL(@"Sample timestamp"), timestamp]];
        }];
    } else if ([self.identifier isEqualToString:@"gyro"]) {
        [self show:@"Available" value:SGL(self.motionManager.gyroAvailable ? @"Yes" : @"No")];
        [self.motionManager startGyroUpdatesToQueue:NSOperationQueue.mainQueue withHandler:^(CMGyroData *data, NSError *error) {
            SGProbe *probe = weakSelf;
            CMMotionManager *manager = weakManager;
            if (!probe.running || probe.generation != generation || !manager || probe.motionManager != manager) return;
            [probe error:error];
            [probe rememberMotionSample:data];
            if (data) {
                CMRotationRate rate = data.rotationRate;
                [probe presentVectorX:rate.x y:rate.y z:rate.z];
                [probe received:[NSString stringWithFormat:@"x %.5f\ny %.5f\nz %.5f", rate.x, rate.y, rate.z]];
            } else {
                [probe presentSample:nil];
                [probe received:SGL(@"No value")];
            }
        }];
    } else if ([self.identifier isEqualToString:@"magnetic"]) {
        [self show:@"Available" value:SGL(self.motionManager.magnetometerAvailable ? @"Yes" : @"No")];
        [self.motionManager startMagnetometerUpdatesToQueue:NSOperationQueue.mainQueue withHandler:^(CMMagnetometerData *data, NSError *error) {
            SGProbe *probe = weakSelf;
            CMMotionManager *manager = weakManager;
            if (!probe.running || probe.generation != generation || !manager || probe.motionManager != manager) return;
            [probe error:error];
            [probe rememberMotionSample:data];
            if (data) {
                CMMagneticField field = data.magneticField;
                [probe presentVectorX:field.x y:field.y z:field.z];
                [probe received:[NSString stringWithFormat:@"x %.5f\ny %.5f\nz %.5f", field.x, field.y, field.z]];
            } else {
                [probe presentSample:nil];
                [probe received:SGL(@"No value")];
            }
        }];
    } else {
        [self show:@"Available" value:SGL(self.motionManager.deviceMotionAvailable ? @"Yes" : @"No")];
        [self.motionManager startDeviceMotionUpdatesToQueue:NSOperationQueue.mainQueue withHandler:^(CMDeviceMotion *data, NSError *error) {
            SGProbe *probe = weakSelf;
            CMMotionManager *manager = weakManager;
            if (!probe.running || probe.generation != generation || !manager || probe.motionManager != manager) return;
            [probe error:error];
            [probe rememberMotionSample:data];
            if (probe.presentationUpdated) {
                CMAttitude *attitude = data ? probe.savedMotionAttitude : nil;
                NSDictionary *presentation = nil;
                if (attitude) {
                    CMQuaternion q = attitude.quaternion;
                    double magnitude = sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w);
                    if (isfinite(magnitude) && magnitude > 0) presentation = @{
                        @"x": @(q.x / magnitude), @"y": @(q.y / magnitude), @"z": @(q.z / magnitude), @"w": @(q.w / magnitude)};
                }
                [probe presentSample:presentation];
            }
            [probe received:SGSavedSampleValues(data, @"motion")];
        }];
    }
}
- (void)showMotionRepeatFrame:(CMAttitudeReferenceFrame)actual requested:(CMAttitudeReferenceFrame)requested first:(BOOL)first {
    NSString *(^name)(CMAttitudeReferenceFrame) = ^NSString *(CMAttitudeReferenceFrame frame) {
        switch (frame) {
            case CMAttitudeReferenceFrameXArbitraryZVertical: return SGL(@"Arbitrary horizontal direction");
            case CMAttitudeReferenceFrameXArbitraryCorrectedZVertical: return SGL(@"Corrected horizontal direction");
            case CMAttitudeReferenceFrameXMagneticNorthZVertical: return SGL(@"Magnetic north");
            case CMAttitudeReferenceFrameXTrueNorthZVertical: return SGL(@"True north");
            default: return frame ? [@(frame) stringValue] : SGL(@"No value");
        }
    };
    NSString *key = first ? @"First reference frame" : @"Second reference frame";
    NSString *text = [NSString stringWithFormat:SGL(@"Requested %@\nReported %@"), name(requested), name(actual)];
    if (![self.values[key] isEqualToString:text]) [self show:key value:text];
}
- (void)startMotionRepeatCheck {
    BOOL fusion = [self.identifier isEqualToString:@"motion-repeat-start"];
    CMMotionManager *manager = [CMMotionManager new];
    [self.values removeObjectsForKeys:@[@"Queued operations before repeat start", @"First queue resumed",
        @"Valid callbacks on first queue", @"Valid callbacks on second queue", @"First reference frame", @"Second reference frame"]];
    [self show:@"Available" value:SGL((fusion ? manager.deviceMotionAvailable : manager.accelerometerAvailable) ? @"Yes" : @"No")];

    CMAttitudeReferenceFrame firstFrame = 0, secondFrame = 0;
    if (fusion) {
        CMAttitudeReferenceFrame available = [CMMotionManager availableAttitudeReferenceFrames];
        const CMAttitudeReferenceFrame preferred[] = {CMAttitudeReferenceFrameXArbitraryZVertical, CMAttitudeReferenceFrameXArbitraryCorrectedZVertical,
            CMAttitudeReferenceFrameXMagneticNorthZVertical, CMAttitudeReferenceFrameXTrueNorthZVertical};
        for (NSUInteger i = 0; i < sizeof(preferred) / sizeof(preferred[0]); i++) {
            if (!(available & preferred[i])) continue;
            if (!firstFrame) firstFrame = preferred[i];
            else {
                if (preferred[i] == CMAttitudeReferenceFrameXArbitraryCorrectedZVertical &&
                    (available & (CMAttitudeReferenceFrameXMagneticNorthZVertical | CMAttitudeReferenceFrameXTrueNorthZVertical))) continue;
                secondFrame = preferred[i];
                break;
            }
        }
        if (!secondFrame) {
            [self stop];
            [self show:@"Status" value:SGL(@"Two different reference frames are unavailable.")];
            return;
        }
        manager.deviceMotionUpdateInterval = 0.1;
    } else manager.accelerometerUpdateInterval = 0.1;

    [self show:@"Queued operations before repeat start" value:@"0"];
    [self show:@"Valid callbacks on first queue" value:@"0"];
    [self show:@"Valid callbacks on second queue" value:@"0"];
    [self show:@"First queue resumed" value:SGL(@"No")];
    NSOperationQueue *firstQueue = [NSOperationQueue new];
    firstQueue.maxConcurrentOperationCount = 1;
    firstQueue.suspended = YES;
    self.firstMotionQueue = firstQueue;
    self.motionManager = manager;
    __weak typeof(self) weakSelf = self;
    __weak CMMotionManager *weakManager = manager;
    NSUInteger generation = self.generation;
    __block BOOL startedAgain = NO;
    __block NSTimeInterval resumedAt = 0;
    __block CMAttitudeReferenceFrame reportedFirstFrame = 0;
    __block CMDeviceMotion *secondQueueSample = nil;
    __block NSUInteger firstValid = 0, secondValid = 0;
    void (^record)(CMLogItem *, NSError *, BOOL) = ^(CMLogItem *sample, NSError *error, BOOL first) {
        SGProbe *probe = weakSelf;
        CMMotionManager *manager = weakManager;
        if (!probe.running || probe.generation != generation || probe.motionManager != manager) return;
        [probe error:error];
        if (!sample || error || !isfinite(sample.timestamp)) return;
        if (fusion) {
            CMAttitude *attitude = [(CMDeviceMotion *)sample attitude];
            if (!attitude || !isfinite(attitude.roll) || !isfinite(attitude.pitch) || !isfinite(attitude.yaw)) return;
        } else {
            CMAcceleration value = [(CMAccelerometerData *)sample acceleration];
            if (!isfinite(value.x) || !isfinite(value.y) || !isfinite(value.z)) return;
        }
        if (first) {
            if (fusion && !firstValid) {
                // The first queue stays suspended until the second has delivered a valid reading.
                probe.savedRepeatMotionSamples = @[(CMDeviceMotion *)sample, secondQueueSample];
                [probe show:@"Saved sample" value:SGL(@"A sample is ready to read again.")];
            }
            [probe show:@"Valid callbacks on first queue" value:[@(++firstValid) stringValue]];
            return;
        }
        [probe show:@"Valid callbacks on second queue" value:[@(++secondValid) stringValue]];
        if (resumedAt) return;
        if (fusion) {
            CMAttitudeReferenceFrame reported = manager.attitudeReferenceFrame;
            [probe showMotionRepeatFrame:reported requested:secondFrame first:NO];
            if (reported != secondFrame) return;
            secondQueueSample = (CMDeviceMotion *)sample;
        }
        resumedAt = NSProcessInfo.processInfo.systemUptime;
        probe.firstMotionQueue.suspended = NO;
        [probe show:@"First queue resumed" value:SGL(@"Yes")];
    };
    void (^start)(CMMotionManager *, NSOperationQueue *, BOOL) = ^(CMMotionManager *manager, NSOperationQueue *queue, BOOL first) {
        void (^deliver)(CMLogItem *, NSError *) = ^(CMLogItem *sample, NSError *error) {
            if (first) dispatch_async(dispatch_get_main_queue(), ^{ record(sample, error, YES); });
            else record(sample, error, NO);
        };
        if (fusion) {
            [manager startDeviceMotionUpdatesUsingReferenceFrame:(first ? firstFrame : secondFrame) toQueue:queue
                withHandler:^(CMDeviceMotion *sample, NSError *error) { deliver(sample, error); }];
        } else {
            [manager startAccelerometerUpdatesToQueue:queue
                withHandler:^(CMAccelerometerData *sample, NSError *error) { deliver(sample, error); }];
        }
    };
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 6.0;
    start(manager, firstQueue, YES);
    [self startTimer:^{
        SGProbe *probe = weakSelf;
        CMMotionManager *manager = weakManager;
        if (!probe.running || probe.generation != generation || probe.motionManager != manager) return;
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        if (!startedAgain) {
            if (fusion) {
                reportedFirstFrame = manager.attitudeReferenceFrame;
                [probe showMotionRepeatFrame:reportedFirstFrame requested:firstFrame first:YES];
            }
            NSUInteger queued = probe.firstMotionQueue.operationCount;
            if (now < deadline && queued && (!fusion || reportedFirstFrame == firstFrame)) {
                [probe show:@"Queued operations before repeat start" value:[@(queued) stringValue]];
                startedAgain = YES;
                start(manager, NSOperationQueue.mainQueue, NO);
            }
        }
        if (fusion && startedAgain && !resumedAt) {
            [probe showMotionRepeatFrame:manager.attitudeReferenceFrame requested:secondFrame first:NO];
        }
        if (resumedAt ? now - resumedAt < 1.0 : now < deadline) return;
        NSString *status = @"Repeat-start check finished.";
        if (!startedAgain) {
            status = fusion && reportedFirstFrame != firstFrame ? @"The first requested reference frame was not observed." :
                @"No operations were queued before the repeat start.";
        } else if (!resumedAt) {
            status = fusion && secondValid ? @"The second queue did not receive a reading in its requested frame." :
                @"The second queue did not receive a usable reading.";
        }
        if (probe.savedRepeatMotionSamples) [probe pauseForSavedSample];
        else [probe stop];
        [probe show:@"Status" value:SGL(status)];
    }];
}
- (void)startSteps {
    Class managerClass = NSClassFromString(@"CMPedometer");
    BOOL history = [self.identifier isEqualToString:@"steps-history"];
    SEL operation = history ? @selector(queryPedometerDataFromDate:toDate:withHandler:) : @selector(startPedometerUpdatesFromDate:withHandler:);
    if (!managerClass || ![managerClass instancesRespondToSelector:operation] ||
        (!history && ![managerClass instancesRespondToSelector:@selector(stopPedometerUpdates)])) {
        [self readingUnavailable];
        return;
    }
    self.pedometer = [managerClass new];
    if ([managerClass respondsToSelector:@selector(isStepCountingAvailable)])
        [self show:@"Available" value:SGL([managerClass isStepCountingAvailable] ? @"Yes" : @"No")];
    __weak typeof(self) weakSelf = self;
    NSUInteger generation = self.generation;
    CMPedometerHandler handler = ^(CMPedometerData *data, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGProbe *probe = weakSelf;
            if (!probe.running || probe.generation != generation) return;
            [probe error:error];
            if (probe.presentationUpdated) {
                NSNumber *steps = data.numberOfSteps;
                [probe presentSample:steps && steps.longLongValue >= 0 ? @{@"steps": steps} : nil];
            }
            if (!data) { [probe received:SGL(@"No value")]; return; }
            [probe clearSavedSample];
            probe.savedPedometerSample = data;
            [probe show:@"Saved sample" value:SGL(@"A sample is ready to read again.")];
            [probe received:SGPedometerReadingText(data)];
        });
    };
    NSDate *end = [NSDate date];
    if (history) {
        NSDate *start = [end dateByAddingTimeInterval:-3600];
        [self show:@"Requested period" value:[NSString stringWithFormat:@"%@ — %@", SGDateText(start), SGDateText(end)]];
        [self.pedometer queryPedometerDataFromDate:start toDate:end withHandler:handler];
    } else [self.pedometer startPedometerUpdatesFromDate:end withHandler:handler];
}
- (void)startPedometerEvents {
    Class managerClass = NSClassFromString(@"CMPedometer");
    Class eventClass = NSClassFromString(@"CMPedometerEvent");
    if (!managerClass || !eventClass ||
        !SGTypedProbeMethod(eventClass, @selector(date), @encode(id), 0, NULL) ||
        !SGTypedProbeMethod(eventClass, @selector(type), @encode(CMPedometerEventType), 0, NULL)) {
        [self readingUnavailable];
        return;
    }
    self.pedometerEventManager = [managerClass new];
    Class instanceClass = object_getClass(self.pedometerEventManager);
    SEL operation = @selector(startPedometerEventUpdatesWithHandler:);
    const char *arguments[] = {"@?"};
    IMP begin = SGTypedProbeMethod(instanceClass, operation, @encode(void), 1, arguments);
    IMP finish = SGTypedProbeMethod(instanceClass, @selector(stopPedometerEventUpdates), @encode(void), 0, NULL);
    if (!begin || !finish) {
        [self readingUnavailable];
        return;
    }
    SEL available = @selector(isPedometerEventTrackingAvailable);
    IMP availability = SGTypedProbeMethod(object_getClass(managerClass), available, @encode(BOOL), 0, NULL);
    if (availability) [self show:@"Available" value:SGL(((BOOL (*)(id, SEL))availability)(managerClass, available) ? @"Yes" : @"No")];
    [self show:@"Status" value:SGL(@"Started; waiting for a pause or resume event.")];
    NSUInteger generation = self.generation;
    __weak typeof(self) weakSelf = self;
    CMPedometerEventHandler handler = ^(CMPedometerEvent *event, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!weakSelf.running || weakSelf.generation != generation) return;
            [weakSelf error:error];
            if (!event) {
                [weakSelf show:@"Value" value:SGL(@"No event was returned.")];
                return;
            }
            Class actualClass = object_getClass(event);
            IMP date = SGTypedProbeMethod(actualClass, @selector(date), @encode(id), 0, NULL);
            IMP type = SGTypedProbeMethod(actualClass, @selector(type), @encode(CMPedometerEventType), 0, NULL);
            if (!date || !type) { [weakSelf readingUnavailable]; return; }
            CMPedometerEventType eventType = ((CMPedometerEventType (*)(id, SEL))type)(event, @selector(type));
            NSString *text;
            switch (eventType) {
                case CMPedometerEventTypePause: text = SGL(@"Walking paused"); break;
                case CMPedometerEventTypeResume: text = SGL(@"Walking resumed"); break;
                default: text = [NSString stringWithFormat:SGL(@"Other event (%ld)"), (long)eventType]; break;
            }
            [weakSelf show:@"Event time" value:SGDateText(((NSDate *(*)(id, SEL))date)(event, @selector(date)))];
            [weakSelf show:@"Status" value:SGL(@"Running")];
            [weakSelf received:text];
        });
    };
    self.pedometerEventsStarted = YES;
    ((void (*)(id, SEL, CMPedometerEventHandler))begin)(self.pedometerEventManager, operation, handler);
}
- (void)readingUnavailable {
    [self stop];
    [self show:@"Available" value:SGL(@"No")];
    [self show:@"Status" value:SGL(@"Unavailable")];
    [self show:@"Value" value:SGL(@"This reading method is not available.")];
}
- (void)startLegacySteps {
    Class managerClass = NSClassFromString(@"CMStepCounter");
    BOOL history = [self.identifier isEqualToString:@"stepcounter-history"];
    SEL operation = history ? @selector(queryStepCountStartingFrom:to:toQueue:withHandler:) : @selector(startStepCountingUpdatesToQueue:updateOn:withHandler:);
    if (!managerClass || ![managerClass instancesRespondToSelector:operation] ||
        (!history && ![managerClass instancesRespondToSelector:@selector(stopStepCountingUpdates)])) {
        [self readingUnavailable];
        return;
    }
    self.legacyStepCounter = [managerClass new];
    if ([managerClass respondsToSelector:@selector(isStepCountingAvailable)])
        [self show:@"Available" value:SGL([managerClass isStepCountingAvailable] ? @"Yes" : @"No")];
    __weak typeof(self) weakSelf = self;
    NSUInteger generation = self.generation;
    if (history) {
        NSDate *end = [NSDate date];
        NSDate *start = [end dateByAddingTimeInterval:-3600];
        [self show:@"Requested period" value:[NSString stringWithFormat:@"%@ — %@", SGDateText(start), SGDateText(end)]];
        [self.legacyStepCounter queryStepCountStartingFrom:start to:end toQueue:NSOperationQueue.mainQueue withHandler:^(NSInteger numberOfSteps, NSError *error) {
            if (!weakSelf.running || weakSelf.generation != generation) return;
            [weakSelf error:error];
            [weakSelf received:[NSString stringWithFormat:@"%@: %ld", SGL(@"Steps"), (long)numberOfSteps]];
        }];
    } else {
        [self show:@"Update threshold" value:[NSString stringWithFormat:SGL(@"%ld steps"), (long)SGLegacyStepUpdateThreshold]];
        [self.legacyStepCounter startStepCountingUpdatesToQueue:NSOperationQueue.mainQueue updateOn:SGLegacyStepUpdateThreshold withHandler:^(NSInteger numberOfSteps, NSDate *timestamp, NSError *error) {
            if (!weakSelf.running || weakSelf.generation != generation) return;
            [weakSelf error:error];
            [weakSelf received:[NSString stringWithFormat:@"%@: %ld\n%@: %@", SGL(@"Steps"), (long)numberOfSteps, SGL(@"Step count time"), SGDateText(timestamp)]];
        }];
    }
}
- (void)startRecordedMotion {
    Class managerClass = NSClassFromString(@"CMSensorRecorder");
    BOOL recording = [self.identifier isEqualToString:@"recorded-motion-request"];
    SEL operation = recording ? @selector(recordAccelerometerForDuration:) : @selector(accelerometerDataFromDate:toDate:);
    const char *recordArguments[] = {@encode(NSTimeInterval)};
    const char *queryArguments[] = {@encode(id), @encode(id)};
    IMP perform = SGTypedProbeMethod(managerClass, operation, recording ? @encode(void) : @encode(id), recording ? 1 : 2, recording ? recordArguments : queryArguments);
    if (!managerClass || !perform) { [self readingUnavailable]; return; }
    id manager = [managerClass new];
    SEL available = @selector(isAccelerometerRecordingAvailable);
    IMP availability = SGTypedProbeMethod(object_getClass(managerClass), available, @encode(BOOL), 0, NULL);
    if (availability) [self show:@"Available" value:SGL(((BOOL (*)(id, SEL))availability)(managerClass, available) ? @"Yes" : @"No")];
    NSDate *end = [NSDate date];
    NSDate *start = [end dateByAddingTimeInterval:-300];
    if (recording) {
        [self show:@"Request time" value:SGDateText(end)];
        [self show:@"Requested duration" value:SGL(@"10 seconds")];
        [self show:@"Status" value:SGL(@"Sending recording request…")];
    } else {
        [self show:@"Requested period" value:[NSString stringWithFormat:@"%@ — %@", SGDateText(start), SGDateText(end)]];
        [self show:@"Status" value:SGL(@"Reading saved movement…")];
    }
    NSUInteger generation = self.generation;
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.recordedMotionQueue, ^{
        @autoreleasepool {
            if (!weakSelf.running || weakSelf.generation != generation) return;
            NSString *value = nil;
            NSString *summary = nil;
            NSString *failure = nil;
            BOOL incompatible = NO;
            @try {
                if (recording) {
                    ((void (*)(id, SEL, NSTimeInterval))perform)(manager, operation, 10);
                    value = SGL(@"The system call returned. This does not confirm that samples were saved.");
                } else {
                    id list = ((id (*)(id, SEL, NSDate *, NSDate *))perform)(manager, operation, start, end);
                    if (!list) {
                        value = SGL(@"No recorded movement list was returned.");
                    } else {
                        const char *enumerationArguments[] = {@encode(NSFastEnumerationState *), @encode(id __unsafe_unretained *), @encode(NSUInteger)};
                        SEL enumerate = @selector(countByEnumeratingWithState:objects:count:);
                        if (!SGTypedProbeMethod(object_getClass(list), enumerate, @encode(NSUInteger), 3, enumerationArguments)) {
                            incompatible = YES;
                        } else {
                            NSMutableArray<NSString *> *samples = [NSMutableArray array];
                            BOOL truncated = NO;
                            for (id sample in (id<NSFastEnumeration>)list) {
                                if (!weakSelf.running || weakSelf.generation != generation) return;
                                if (samples.count == SGRecordedMotionDisplayLimit) { truncated = YES; break; }
                                Class cls = object_getClass(sample);
                                IMP date = SGTypedProbeMethod(cls, @selector(startDate), @encode(id), 0, NULL);
                                IMP timestamp = SGTypedProbeMethod(cls, @selector(timestamp), @encode(NSTimeInterval), 0, NULL);
                                IMP identifier = SGTypedProbeMethod(cls, @selector(identifier), @encode(uint64_t), 0, NULL);
                                IMP acceleration = SGTypedProbeMethod(cls, @selector(acceleration), @encode(CMAcceleration), 0, NULL);
                                if (!date || !timestamp || !identifier || !acceleration) { incompatible = YES; break; }
                                NSDate *sampleDate = ((NSDate *(*)(id, SEL))date)(sample, @selector(startDate));
                                NSTimeInterval sampleTime = ((NSTimeInterval (*)(id, SEL))timestamp)(sample, @selector(timestamp));
                                uint64_t batch = ((uint64_t (*)(id, SEL))identifier)(sample, @selector(identifier));
                                CMAcceleration vector = ((CMAcceleration (*)(id, SEL))acceleration)(sample, @selector(acceleration));
                                [samples addObject:[NSString stringWithFormat:@"%@ %lu\n%@: %@\n%@: %.3f s\n%@: %llu\n%@: %.6f, %.6f, %.6f g", SGL(@"Sample"), (unsigned long)samples.count + 1, SGL(@"Reading time"), SGDateText(sampleDate), SGL(@"Time since restart"), sampleTime, SGL(@"Batch identifier"), (unsigned long long)batch, SGL(@"Acceleration"), vector.x, vector.y, vector.z]];
                            }
                            summary = truncated ? SGL(@"First 100 samples; list truncated. Total not counted.") : [NSString stringWithFormat:SGL(@"%lu samples shown."), (unsigned long)samples.count];
                            value = samples.count ? [samples componentsJoinedByString:@"\n\n"] : SGL(@"No recorded movement samples were returned.");
                        }
                    }
                }
            } @catch (NSException *exception) {
                failure = [NSString stringWithFormat:@"%@\n%@", exception.name, exception.reason ?: SGL(@"No value")];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                SGProbe *probe = weakSelf;
                if (!probe.running || probe.generation != generation) return;
                if (incompatible) { [probe readingUnavailable]; return; }
                if (failure) {
                    [probe show:@"Error" value:failure];
                    [probe stop];
                    return;
                }
                if (summary) [probe show:@"Samples shown" value:summary];
                [probe show:@"Status" value:SGL(recording ? @"Recording request sent" : @"Query finished")];
                [probe received:value];
            });
        }
    });
}
- (void)startActivity {
    Class managerClass = NSClassFromString(@"CMMotionActivityManager");
    BOOL history = [self.identifier isEqualToString:@"activity-history"];
    SEL operation = history ? @selector(queryActivityStartingFromDate:toDate:toQueue:withHandler:) : @selector(startActivityUpdatesToQueue:withHandler:);
    if (!managerClass || ![managerClass instancesRespondToSelector:operation] ||
        (!history && ![managerClass instancesRespondToSelector:@selector(stopActivityUpdates)])) {
        [self readingUnavailable];
        return;
    }
    self.activityManager = [managerClass new];
    if ([managerClass respondsToSelector:@selector(isActivityAvailable)])
        [self show:@"Available" value:SGL([managerClass isActivityAvailable] ? @"Yes" : @"No")];
    __weak typeof(self) weakSelf = self;
    NSUInteger generation = self.generation;
    if (history) {
        NSDate *end = [NSDate date];
        NSDate *start = [end dateByAddingTimeInterval:-3600];
        [self show:@"Requested period" value:[NSString stringWithFormat:@"%@ — %@", SGDateText(start), SGDateText(end)]];
        [self.activityManager queryActivityStartingFromDate:start toDate:end toQueue:NSOperationQueue.mainQueue withHandler:^(NSArray<CMMotionActivity *> *activities, NSError *error) {
            SGProbe *probe = weakSelf;
            if (!probe.running || probe.generation != generation) return;
            [probe error:error];
            if (!activities) { [probe received:SGL(@"No value")]; return; }
            [probe show:@"Records returned" value:[NSString stringWithFormat:@"%lu", (unsigned long)activities.count]];
            if (activities.firstObject) {
                probe.savedMotionSample = activities.firstObject;
                [probe show:@"Saved sample" value:SGL(@"A sample is ready to read again.")];
            }
            NSMutableArray<NSString *> *results = [NSMutableArray array];
            for (CMMotionActivity *activity in activities) [results addObject:SGActivityText(activity)];
            [probe received:results.count ? [results componentsJoinedByString:@"\n\n"] : SGL(@"No activity records were returned.")];
        }];
    } else {
        [self.activityManager startActivityUpdatesToQueue:NSOperationQueue.mainQueue withHandler:^(CMMotionActivity *activity) {
            SGProbe *probe = weakSelf;
            if (!probe.running || probe.generation != generation) return;
            if (activity) {
                probe.savedMotionSample = activity;
                [probe show:@"Saved sample" value:SGL(@"A sample is ready to read again.")];
            }
            [probe received:SGActivityText(activity)];
        }];
    }
}
- (void)startAltitude {
    Class managerClass = NSClassFromString(@"CMAltimeter");
    BOOL absolute = [self.identifier isEqualToString:@"altitude-absolute"];
    Class dataClass = NSClassFromString(absolute ? @"CMAbsoluteAltitudeData" : @"CMAltitudeData");
    SEL operation = absolute ? NSSelectorFromString(@"startAbsoluteAltitudeUpdatesToQueue:withHandler:") : @selector(startRelativeAltitudeUpdatesToQueue:withHandler:);
    SEL stop = absolute ? NSSelectorFromString(@"stopAbsoluteAltitudeUpdates") : @selector(stopRelativeAltitudeUpdates);
    if (!managerClass || !dataClass ||
        !SGTypedProbeMethod(object_getClass(managerClass), @selector(new), @encode(id), 0, NULL) ||
        !SGTypedProbeMethod(dataClass, @selector(timestamp), @encode(NSTimeInterval), 0, NULL)) {
        [self readingUnavailable];
        return;
    }
    NSArray<NSString *> *valueGetters = absolute ? @[@"altitude", @"accuracy", @"precision"] : @[@"relativeAltitude", @"pressure"];
    for (NSString *getter in valueGetters) {
        if (!SGTypedProbeMethod(dataClass, NSSelectorFromString(getter), absolute ? @encode(double) : @encode(id), 0, NULL)) {
            [self readingUnavailable];
            return;
        }
    }
    CMAltimeter *manager = [managerClass new];
    Class instanceClass = object_getClass(manager);
    const char *startArguments[] = {@encode(id), "@?"};
    IMP start = SGTypedProbeMethod(instanceClass, operation, @encode(void), 2, startArguments);
    IMP finish = SGTypedProbeMethod(instanceClass, stop, @encode(void), 0, NULL);
    if (!start || !finish) {
        [self readingUnavailable];
        return;
    }
    SEL available = absolute ? @selector(isAbsoluteAltitudeAvailable) : @selector(isRelativeAltitudeAvailable);
    if ([managerClass respondsToSelector:available]) {
        IMP availability = SGTypedProbeMethod(object_getClass(managerClass), available, @encode(BOOL), 0, NULL);
        if (!availability) {
            [self readingUnavailable];
            return;
        }
        [self show:@"Available" value:SGL(((BOOL (*)(id, SEL))availability)(managerClass, available) ? @"Yes" : @"No")];
    }
    self.altimeter = manager;
    __weak typeof(self) weakSelf = self;
    __weak CMAltimeter *weakManager = manager;
    NSUInteger generation = self.generation;
    if (absolute) {
        self.absoluteAltitudeStarted = YES;
        typedef void (^SGAbsoluteAltitudeHandler)(CMAbsoluteAltitudeData *, NSError *);
        SGAbsoluteAltitudeHandler handler = ^(CMAbsoluteAltitudeData *sample, NSError *error) {
            SGProbe *probe = weakSelf;
            CMAltimeter *manager = weakManager;
            if (!probe.running || probe.generation != generation || !manager || probe.altimeter != manager) return;
            [probe error:error];
            CMLogItem *data = (CMLogItem *)sample;
            if (!data) { [probe received:SGL(@"No value")]; return; }
            Class sampleClass = object_getClass(data);
            if (![data isKindOfClass:dataClass] ||
                !SGTypedProbeMethod(sampleClass, @selector(altitude), @encode(double), 0, NULL) ||
                !SGTypedProbeMethod(sampleClass, @selector(accuracy), @encode(double), 0, NULL) ||
                !SGTypedProbeMethod(sampleClass, @selector(precision), @encode(double), 0, NULL) ||
                !SGTypedProbeMethod(sampleClass, @selector(timestamp), @encode(NSTimeInterval), 0, NULL)) {
                [probe readingUnavailable];
                return;
            }
            [probe rememberMotionSample:data];
            [probe received:SGSavedSampleValues(data, @"altitude-absolute")];
        };
        ((void (*)(id, SEL, NSOperationQueue *, SGAbsoluteAltitudeHandler))start)(manager, operation, NSOperationQueue.mainQueue, handler);
    } else {
        self.relativeAltitudeStarted = YES;
        [self.altimeter startRelativeAltitudeUpdatesToQueue:NSOperationQueue.mainQueue withHandler:^(CMAltitudeData *data, NSError *error) {
            SGProbe *probe = weakSelf;
            CMAltimeter *manager = weakManager;
            if (!probe.running || probe.generation != generation || !manager || probe.altimeter != manager) return;
            [probe error:error];
            if (!data) { [probe presentSample:nil]; [probe received:SGL(@"No value")]; return; }
            Class sampleClass = object_getClass(data);
            if (![data isKindOfClass:dataClass] ||
                !SGTypedProbeMethod(sampleClass, @selector(relativeAltitude), @encode(id), 0, NULL) ||
                !SGTypedProbeMethod(sampleClass, @selector(pressure), @encode(id), 0, NULL) ||
                !SGTypedProbeMethod(sampleClass, @selector(timestamp), @encode(NSTimeInterval), 0, NULL)) {
                [probe readingUnavailable];
                return;
            }
            if (probe.presentationUpdated) {
                NSNumber *altitude = data.relativeAltitude;
                [probe presentSample:altitude && isfinite(altitude.doubleValue) ? @{@"altitude": altitude} : nil];
            }
            [probe rememberMotionSample:data];
            [probe received:SGSavedSampleValues(data, @"altitude")];
        }];
    }
}
- (void)showAmbientPressureSample:(id)sample seen:(NSMutableSet<NSNumber *> *)seen {
    NSTimeInterval timestamp;
    NSString *text = SGAmbientPressureText(sample, &timestamp);
    if (!text) {
        [self show:@"Sample details" value:SGL(@"The pressure sample could not be read.")];
        return;
    }
    NSNumber *timeKey = @(timestamp);
    if ([seen containsObject:timeKey]) return;
    [seen addObject:timeKey];
    if (!self.savedMotionSample) [self rememberMotionSample:sample];
    [self show:@"Samples received" value:[@(seen.count) stringValue]];
    [self received:text];
}
- (void)startAmbientPressure {
    BOOL compensated = [self.identifier hasPrefix:@"ambient-pressure-compensated"];
    BOOL polling = [self.identifier hasSuffix:@"-poll"];
    NSString *stream = compensated ? @"CompensatedAmbientPressure" : @"AmbientPressure";
    SEL startSelector = NSSelectorFromString([NSString stringWithFormat:@"start%@Updates%@", stream, polling ? @"" : @"ToQueue:withHandler:"]);
    SEL stopSelector = NSSelectorFromString([NSString stringWithFormat:@"stop%@Updates", stream]);
    SEL availableSelector = NSSelectorFromString([NSString stringWithFormat:@"is%@Available", stream]);
    SEL activeSelector = NSSelectorFromString([NSString stringWithFormat:@"is%@Active", stream]);
    SEL latestSelector = NSSelectorFromString(compensated ? @"compensatedAmbientPressureData" : @"ambientPressureData");
    SEL intervalSelector = NSSelectorFromString(compensated ? @"compensatedAmbientPressureUpdateInterval" : @"ambientPressureUpdateInterval");
    SEL setIntervalSelector = NSSelectorFromString([NSString stringWithFormat:@"set%@UpdateInterval:", stream]);
    [self.values removeObjectsForKeys:@[@"Unavailable methods", @"Shared pressure availability", @"Active during check",
        @"Sample details", @"Polling attempts", @"Update callbacks", @"Samples received"]];
    CMMotionManager *manager = [CMMotionManager new];
    Class cls = object_getClass(manager);
    const char *handlerArguments[] = {@encode(id), "@?"};
    const char *intervalArguments[] = {@encode(NSTimeInterval)};
    IMP start = SGTypedProbeMethod(cls, startSelector, @encode(void), polling ? 0 : 2, handlerArguments);
    IMP stop = SGTypedProbeMethod(cls, stopSelector, @encode(void), 0, NULL);
    IMP latest = polling ? SGTypedProbeMethod(cls, latestSelector, @encode(id), 0, NULL) : NULL;
    IMP active = SGTypedProbeMethod(cls, activeSelector, @encode(BOOL), 0, NULL);
    IMP interval = SGTypedProbeMethod(cls, intervalSelector, @encode(NSTimeInterval), 0, NULL);
    IMP setInterval = SGTypedProbeMethod(cls, setIntervalSelector, @encode(void), 1, intervalArguments);
    NSMutableArray<NSString *> *missing = [NSMutableArray array];
    if (!start) [missing addObject:NSStringFromSelector(startSelector)];
    if (!stop) [missing addObject:NSStringFromSelector(stopSelector)];
    if (polling && !latest) [missing addObject:NSStringFromSelector(latestSelector)];
    if (!active) [missing addObject:NSStringFromSelector(activeSelector)];
    if (!interval) [missing addObject:NSStringFromSelector(intervalSelector)];
    if (!setInterval) [missing addObject:NSStringFromSelector(setIntervalSelector)];

    // The compensated start uses the shared hardware check on runtimes without a variant getter.
    BOOL sharedAvailability = compensated && !class_getInstanceMethod(cls, availableSelector);
    if (sharedAvailability) availableSelector = NSSelectorFromString(@"isAmbientPressureAvailable");
    IMP available = SGTypedProbeMethod(cls, availableSelector, @encode(BOOL), 0, NULL);
    if (!available) [missing addObject:NSStringFromSelector(availableSelector)];
    if (missing.count) [self show:@"Unavailable methods" value:[missing componentsJoinedByString:@"\n"]];
    NSString *availabilityKey = sharedAvailability ? @"Shared pressure availability" : @"Available";
    [self show:availabilityKey value:available ?
        SGL(((BOOL (*)(id, SEL))available)(manager, availableSelector) ? @"Yes" : @"No") : SGL(@"Not supported")];
    if (!start || !stop || (polling && !latest)) {
        [self stop];
        [self show:@"Status" value:SGL(@"Unavailable")];
        [self show:@"Value" value:SGL(@"This reading method is not available.")];
        return;
    }
    [self show:@"Value" value:SGL(@"No value")];
    if (setInterval) ((void (*)(id, SEL, NSTimeInterval))setInterval)(manager, setIntervalSelector, 0.25);
    if (interval) {
        NSTimeInterval actual = ((NSTimeInterval (*)(id, SEL))interval)(manager, intervalSelector);
        [self show:@"Update interval" value:[NSString stringWithFormat:@"%.3f s", actual]];
    }

    NSString *attemptKey = polling ? @"Polling attempts" : @"Update callbacks";
    [self show:attemptKey value:@"0"];
    [self show:@"Samples received" value:@"0"];
    self.ambientPressureManager = manager;
    NSUInteger generation = self.generation;
    __weak typeof(self) weakSelf = self;
    __weak CMMotionManager *weakManager = manager;
    NSMutableSet<NSNumber *> *seen = [NSMutableSet set];
    __block NSUInteger attempts = 0;
    typedef void (^SGAmbientPressureHandler)(id, NSError *);
    SGAmbientPressureHandler read = ^(id sample, NSError *error) {
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation || probe.ambientPressureManager != weakManager) return;
        [probe show:attemptKey value:[@(++attempts) stringValue]];
        [probe error:error];
        if (sample) [probe showAmbientPressureSample:sample seen:seen];
    };
    if (polling) ((void (*)(id, SEL))start)(manager, startSelector);
    else ((void (*)(id, SEL, NSOperationQueue *, SGAmbientPressureHandler))start)(manager, startSelector, NSOperationQueue.mainQueue, read);

    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 15.0;
    [self startTimer:^{
        SGProbe *probe = weakSelf;
        CMMotionManager *manager = weakManager;
        if (!probe.running || probe.generation != generation || probe.ambientPressureManager != manager) return;
        if (NSProcessInfo.processInfo.systemUptime >= deadline) {
            [probe pauseForSavedSample];
            [probe show:@"Status" value:SGL(seen.count ? @"Pressure check finished." : @"No readable pressure samples were received.")];
            return;
        }
        NSString *activity = active ? SGL(((BOOL (*)(id, SEL))active)(manager, activeSelector) ? @"Yes" : @"No") : SGL(@"Not supported");
        if (![probe.values[@"Active during check"] isEqualToString:activity]) [probe show:@"Active during check" value:activity];
        if (polling) read(((id (*)(id, SEL))latest)(manager, latestSelector), nil);
    }];
}
- (void)stopAmbientPressure {
    CMMotionManager *manager = self.ambientPressureManager;
    if (!manager) return;
    BOOL compensated = [self.identifier hasPrefix:@"ambient-pressure-compensated"];
    SEL stop = NSSelectorFromString(compensated ? @"stopCompensatedAmbientPressureUpdates" : @"stopAmbientPressureUpdates");
    IMP finish = SGTypedProbeMethod(object_getClass(manager), stop, @encode(void), 0, NULL);
    if (finish) ((void (*)(id, SEL))finish)(manager, stop);
    self.ambientPressureManager = nil;
}
- (void)readHeadphoneStatus {
    id manager = self.headphoneManager;
    Class cls = object_getClass(manager);
    SEL available = @selector(isDeviceMotionAvailable);
    IMP availability = SGProbeMethod(cls, available, @encode(BOOL), 2);
    [self show:@"Available" value:availability ? SGL(((BOOL (*)(id, SEL))availability)(manager, available) ? @"Yes" : @"No") : SGL(@"Not supported")];
    SEL active = @selector(isDeviceMotionActive);
    IMP activity = SGProbeMethod(cls, active, @encode(BOOL), 2);
    [self show:@"Active" value:activity ? SGL(((BOOL (*)(id, SEL))activity)(manager, active) ? @"Yes" : @"No") : SGL(@"Not supported")];
    SEL interval = NSSelectorFromString(@"deviceMotionUpdateInterval");
    IMP updateInterval = SGProbeMethod(cls, interval, @encode(NSTimeInterval), 2);
    if (updateInterval) [self show:@"Update interval" value:[NSString stringWithFormat:@"%.4f s", ((NSTimeInterval (*)(id, SEL))updateInterval)(manager, interval)]];
}
- (void)showHeadphoneMotion:(CMDeviceMotion *)motion {
    if (!motion) {
        [self.values removeObjectsForKeys:@[@"Reading source", @"Time since restart"]];
        [self received:SGL(@"No current reading is available.")];
        return;
    }
    SEL source = NSSelectorFromString(@"sensorLocation");
    IMP sensorLocation = SGTypedProbeMethod(object_getClass(motion), source, @encode(SGDeviceMotionSensorLocation), 0, NULL);
    if (sensorLocation) {
        SGDeviceMotionSensorLocation location = ((SGDeviceMotionSensorLocation (*)(id, SEL))sensorLocation)(motion, source);
        NSString *text;
        switch (location) {
            case SGDeviceMotionSensorLocationDefault: text = SGL(@"Default"); break;
            case SGDeviceMotionSensorLocationHeadphoneLeft: text = SGL(@"Left headphone"); break;
            case SGDeviceMotionSensorLocationHeadphoneRight: text = SGL(@"Right headphone"); break;
            default: text = [NSString stringWithFormat:@"%@ (%ld)", SGL(@"Unknown"), (long)location]; break;
        }
        [self show:@"Reading source" value:text];
    } else [self.values removeObjectForKey:@"Reading source"];
    [self show:@"Time since restart" value:[NSString stringWithFormat:@"%.3f s", motion.timestamp]];
    [self received:[NSString stringWithFormat:@"%@: %.4f, %.4f, %.4f", SGL(@"Attitude"), motion.attitude.roll, motion.attitude.pitch, motion.attitude.yaw]];
}
- (void)startHeadphones {
    Class managerClass = NSClassFromString(@"CMHeadphoneMotionManager");
    BOOL polling = [self.identifier isEqualToString:@"headphones-poll"];
    SEL operation = polling ? @selector(startDeviceMotionUpdates) : @selector(startDeviceMotionUpdatesToQueue:withHandler:);
    const char *streamArguments[] = {@encode(id), "@?"};
    IMP start = SGTypedProbeMethod(managerClass, operation, @encode(void), polling ? 0 : 2, streamArguments);
    IMP stop = SGTypedProbeMethod(managerClass, @selector(stopDeviceMotionUpdates), @encode(void), 0, NULL);
    SEL reading = @selector(deviceMotion);
    IMP latestMotion = SGTypedProbeMethod(managerClass, reading, @encode(id), 0, NULL);
    if (!managerClass || !start || !stop || (polling && !latestMotion)) {
        [self readingUnavailable];
        return;
    }
    id manager = [managerClass new];
    self.headphoneManager = manager;
    [self show:@"Value" value:SGL(@"No current reading is available.")];
    __weak typeof(self) weakSelf = self;
    NSUInteger generation = self.generation;
    if (polling) {
        ((void (*)(id, SEL))start)(manager, operation);
    } else {
        CMDeviceMotionHandler handler = ^(CMDeviceMotion *data, NSError *error) {
            if (!weakSelf.running || weakSelf.generation != generation) return;
            [weakSelf error:error];
            [weakSelf showHeadphoneMotion:data];
        };
        ((void (*)(id, SEL, NSOperationQueue *, CMDeviceMotionHandler))start)(manager, operation, NSOperationQueue.mainQueue, handler);
    }
    [self startTimer:^{
        if (!weakSelf.running || weakSelf.generation != generation) return;
        [weakSelf readHeadphoneStatus];
        if (polling) [weakSelf showHeadphoneMotion:((id (*)(id, SEL))latestMotion)(weakSelf.headphoneManager, reading)];
    }];
}
- (void)startLocationUpdater {
    Class updaterClass = NSClassFromString(@"CLLocationUpdater");
    Class updateClass = NSClassFromString(@"CLUpdate");
    SEL factorySelector = NSSelectorFromString(@"liveUpdaterWithQueue:handler:");
    SEL resumeSelector = NSSelectorFromString(@"resume");
    SEL pauseSelector = NSSelectorFromString(@"pause");
    SEL invalidateSelector = NSSelectorFromString(@"invalidate");
    SEL locationSelector = NSSelectorFromString(@"location");
    const char *factoryArguments[] = {@encode(dispatch_queue_t), "@?"};
    IMP factory = SGTypedProbeMethod(object_getClass(updaterClass), factorySelector, @encode(id), 2, factoryArguments);
    if (!factory || !SGTypedProbeMethod(updaterClass, resumeSelector, @encode(void), 0, NULL) ||
        !SGTypedProbeMethod(updaterClass, pauseSelector, @encode(void), 0, NULL) ||
        !SGTypedProbeMethod(updaterClass, invalidateSelector, @encode(void), 0, NULL) ||
        !SGTypedProbeMethod(updateClass, locationSelector, @encode(id), 0, NULL)) {
        [self readingUnavailable];
        return;
    }
    NSUInteger generation = self.generation;
    __weak typeof(self) weakSelf = self;
    __block __weak id weakUpdater;
    void (^handler)(id) = ^(id update) {
        SGProbe *probe = weakSelf;
        id updater = weakUpdater;
        if (!probe.running || probe.generation != generation || !updater || probe.locationUpdater != updater) return;
        probe.sampleCount++;
        probe.values[@"Update callbacks"] = [NSString stringWithFormat:@"%lu", (unsigned long)probe.sampleCount];
        if (!update) {
            probe.values[@"Update notice"] = SGL(@"No value");
            probe.values[@"Location unavailable"] = SGL(@"No value");
            [probe received:SGL(@"The callback contained no update.")];
            return;
        }
        probe.savedLocationUpdate = update;
        probe.savedLocationUpdateDate = NSDate.date;
        [probe.values removeObjectForKey:@"Saved sample values"];
        probe.values[@"Saved sample"] = SGL(@"A sample is ready to read again.");
        NSString *notice, *availability;
        BOOL valid;
        NSString *reading = SGLocationUpdateReadingText(update, &valid, &notice, &availability);
        probe.values[@"Update notice"] = notice;
        probe.values[@"Location unavailable"] = availability;
        if (valid) probe.values[@"Valid location readings"] = [@(++probe.validLocationCount) stringValue];
        [probe received:reading];
    };
    @try {
        id updater = ((id (*)(id, SEL, dispatch_queue_t, void (^)(id)))factory)(updaterClass, factorySelector,
            dispatch_get_main_queue(), handler);
        if (!updater) {
            [self show:@"Value" value:SGL(@"No location updater was returned.")];
            [self stop];
            return;
        }
        self.locationUpdater = updater;
        weakUpdater = updater;
        Class actualClass = object_getClass(updater);
        IMP resume = SGTypedProbeMethod(actualClass, resumeSelector, @encode(void), 0, NULL);
        if (!resume || !SGTypedProbeMethod(actualClass, pauseSelector, @encode(void), 0, NULL) ||
            !SGTypedProbeMethod(actualClass, invalidateSelector, @encode(void), 0, NULL)) {
            [self readingUnavailable];
            return;
        }
        [self show:@"Available" value:SGL(@"Yes")];
        self.validLocationCount = 0;
        self.values[@"Update callbacks"] = @"0";
        self.values[@"Valid location readings"] = @"0";
        [self show:@"Value" value:SGL(@"Waiting for a location update…")];
        ((void (*)(id, SEL))resume)(updater, resumeSelector);
    } @catch (NSException *exception) {
        [self show:@"Error" value:exception.reason];
        [self stop];
    }
}

- (void)stopLocationUpdater {
    id updater = self.locationUpdater;
    self.locationUpdater = nil;
    if (!updater) return;
    // This check uses the main queue for delivery, so pausing here also closes
    // the public queue-specific delivery boundary before invalidation.
    for (NSString *name in @[@"pause", @"invalidate"]) {
        SEL operation = NSSelectorFromString(name);
        IMP finish = SGTypedProbeMethod(object_getClass(updater), operation, @encode(void), 0, NULL);
        if (finish) ((void (*)(id, SEL))finish)(updater, operation);
    }
}

- (void)readLocationCondition {
    id monitor = self.locationConditionMonitor;
    NSArray *identifiers = SGConditionIdentifiers(monitor);
    [self show:@"Condition listed" value:SGL(identifiers ? ([identifiers containsObject:SGCheckConditionIdentifier] ? @"Yes" : @"No") : @"No value")];
    SEL selector = NSSelectorFromString(@"monitoringRecordForIdentifier:");
    const char *arguments[] = {@encode(id)};
    IMP getter = SGTypedProbeMethod(object_getClass(monitor), selector, @encode(id), 1, arguments);
    id record = getter ? ((id (*)(id, SEL, id))getter)(monitor, selector, SGCheckConditionIdentifier) : nil;
    [self show:@"Saved condition record" value:SGL(getter ? (record ? @"Present" : @"No") : @"No value")];
    id event = SGConditionObject(record, NSSelectorFromString(@"lastEvent"));
    id date = SGConditionObject(event, @selector(date));
    [self show:@"Saved area state" value:SGConditionEventState(event)];
    [self show:@"Saved event time" value:SGDateText([date isKindOfClass:NSDate.class] ? date : nil)];
}

- (void)startLocationCondition {
    Class monitorClass = NSClassFromString(@"CLMonitor");
    Class configClass = NSClassFromString(@"CLMonitorConfiguration");
    Class circleClass = NSClassFromString(@"CLCircularGeographicCondition");
    SEL configure = NSSelectorFromString(@"configWithMonitorName:queue:eventHandler:");
    SEL request = NSSelectorFromString(@"requestMonitorWithConfiguration:completion:");
    SEL initialize = NSSelectorFromString(@"initWithCenter:radius:");
    SEL add = NSSelectorFromString(@"addConditionForMonitoring:identifier:");
    SEL remove = NSSelectorFromString(@"removeConditionFromMonitoringWithIdentifier:");
    SEL record = NSSelectorFromString(@"monitoringRecordForIdentifier:");
    const char *configureArguments[] = {@encode(id), @encode(dispatch_queue_t), "@?"};
    const char *requestArguments[] = {@encode(id), "@?"};
    const char *circleArguments[] = {@encode(CLLocationCoordinate2D), @encode(CLLocationDistance)};
    const char *objects[] = {@encode(id), @encode(id)};
    IMP configurationFactory = SGTypedProbeMethod(object_getClass(configClass), configure, @encode(id), 3, configureArguments);
    IMP openMonitor = SGTypedProbeMethod(object_getClass(monitorClass), request, @encode(void), 2, requestArguments);
    IMP initCircle = SGTypedProbeMethod(circleClass, initialize, @encode(id), 2, circleArguments);
    if (!configurationFactory || !openMonitor || !initCircle ||
        !SGTypedProbeMethod(monitorClass, add, @encode(void), 2, objects) ||
        !SGTypedProbeMethod(monitorClass, remove, @encode(void), 1, objects) ||
        !SGTypedProbeMethod(monitorClass, record, @encode(id), 1, objects) ||
        !SGTypedProbeMethod(monitorClass, @selector(name), @encode(id), 0, NULL) ||
        !SGTypedProbeMethod(monitorClass, NSSelectorFromString(@"monitoredIdentifiers"), @encode(id), 0, NULL)) {
        [self readingUnavailable];
        return;
    }
    [self show:@"Available" value:SGL(@"Yes")];
    CLAuthorizationStatus authorization = [self locationAuthorization];
    [self readPermission];
    if (authorization != kCLAuthorizationStatusAuthorizedAlways && authorization != kCLAuthorizationStatusAuthorizedWhenInUse) {
        [self stop];
        [self show:@"Value" value:SGL(@"Allow location access before starting this check.")];
        return;
    }
    if (!UIApplication.sharedApplication.protectedDataAvailable) {
        [self stop];
        [self show:@"Value" value:SGL(@"Unlock your device before starting this check.")];
        return;
    }
    if (SGCheckMonitorOpening) {
        [self stop];
        [self show:@"Value" value:SGL(@"The previous monitoring request is still opening. Try again shortly.")];
        return;
    }

    NSUInteger generation = self.generation;
    __weak typeof(self) weakSelf = self;
    // The main queue is serial and also owns the probe and its Stop action.
    // All CLMonitor operations, including late completion cleanup, use it.
    void (^eventHandler)(id, id) = ^(id monitor, id event) {
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation || probe.locationConditionMonitor != monitor ||
            ![SGConditionObject(event, @selector(identifier)) isEqual:SGCheckConditionIdentifier]) return;
        probe.sampleCount++;
        [probe show:@"Condition events received" value:[@(probe.sampleCount) stringValue]];
        id date = SGConditionObject(event, @selector(date));
        [probe show:@"Event time" value:SGDateText([date isKindOfClass:NSDate.class] ? date : nil)];
        SEL deniedSelector = NSSelectorFromString(@"authorizationDenied");
        IMP denied = SGTypedProbeMethod(object_getClass(event), deniedSelector, @encode(BOOL), 0, NULL);
        if (denied) [probe show:@"Location access denied in event"
            value:SGL(((BOOL (*)(id, SEL))denied)(event, deniedSelector) ? @"Yes" : @"No")];
        [probe received:SGConditionEventState(event)];
    };
    @try {
        id condition = ((SGConditionInitFunction)initCircle)([circleClass alloc], initialize,
            CLLocationCoordinate2DMake(38.8977, -77.0365), 500);
        id configuration = ((id (*)(id, SEL, id, dispatch_queue_t, void (^)(id, id)))configurationFactory)(
            configClass, configure, SGCheckMonitorName, dispatch_get_main_queue(), eventHandler);
        if (!condition || !configuration) { [self readingUnavailable]; return; }
        [self show:@"Value" value:SGL(@"Opening the location monitor…")];
        SGCheckMonitorOpening = YES;
        ((void (*)(id, SEL, id, void (^)(id)))openMonitor)(monitorClass, request, configuration, ^(id monitor) {
            SGCheckMonitorOpening = NO;
            SGProbe *probe = weakSelf;
            BOOL current = probe.running && probe.generation == generation;
            if (![SGConditionObject(monitor, @selector(name)) isEqual:SGCheckMonitorName]) {
                if (current) {
                    [probe stop];
                    [probe show:@"Value" value:SGL(@"The system did not open this location monitor.")];
                }
                return;
            }
            @try {
                // A protected read can omit a still-registered condition.
                BOOL removalRequested = SGRequestCheckConditionRemoval(monitor);
                if (!current) return;
                if (!removalRequested) {
                    [probe stop];
                    [probe show:@"Removal" value:SGL(@"Could not request removal of the previous area.")];
                    return;
                }
                Class actualClass = object_getClass(monitor);
                const char *arguments[] = {@encode(id), @encode(id)};
                IMP registerCondition = SGTypedProbeMethod(actualClass, add, @encode(void), 2, arguments);
                if (!registerCondition || !SGTypedProbeMethod(actualClass, remove, @encode(void), 1, arguments) ||
                    !SGTypedProbeMethod(actualClass, record, @encode(id), 1, arguments)) {
                    [probe readingUnavailable];
                    return;
                }
                probe.locationConditionMonitor = monitor;
                [probe show:@"Condition events received" value:@"0"];
                [probe show:@"Registration result" value:SGL(@"Registration requested")];
                [probe show:@"Value" value:SGL(@"Waiting for a condition event…")];
                ((void (*)(id, SEL, id, id))registerCondition)(monitor, add, condition, SGCheckConditionIdentifier);
                [probe startTimer:^{ [weakSelf readLocationCondition]; }];
            } @catch (NSException *exception) {
                if (current) {
                    [probe stop];
                    [probe show:@"Error" value:exception.reason];
                }
            }
        });
    } @catch (NSException *exception) {
        SGCheckMonitorOpening = NO;
        [self stop];
        [self show:@"Error" value:exception.reason];
    }
}

- (void)stopLocationCondition {
    id monitor = self.locationConditionMonitor;
    self.locationConditionMonitor = nil;
    if (!monitor) return;
    @try {
        BOOL requested = SGRequestCheckConditionRemoval(monitor);
        [self show:@"Removal" value:SGL(requested ? @"Removal requested" : @"Could not request area removal.")];
    } @catch (NSException *exception) {
        [self show:@"Removal" value:SGL(@"Could not request area removal.")];
        [self show:@"Error" value:exception.reason];
    }
}

- (void)startSignificantLocation {
    [self ensureLocationManager];
    Class managerClass = object_getClass(self.locationManager);
    SEL available = @selector(significantLocationChangeMonitoringAvailable);
    IMP availability = SGProbeMethod(object_getClass(managerClass), available, @encode(BOOL), 2);
    if (!SGProbeMethod(managerClass, @selector(startMonitoringSignificantLocationChanges), @encode(void), 2) ||
        !SGProbeMethod(managerClass, @selector(stopMonitoringSignificantLocationChanges), @encode(void), 2) ||
        !SGProbeMethod(managerClass, @selector(location), @encode(id), 2) || !availability) {
        [self readingUnavailable];
        return;
    }
    [self show:@"Available" value:SGL(((BOOL (*)(id, SEL))availability)(managerClass, available) ? @"Yes" : @"No")];
    self.significantLocationStarted = YES;
    [self.locationManager startMonitoringSignificantLocationChanges];
    __weak typeof(self) weakSelf = self;
    [self startTimer:^{ [weakSelf readLocationCache]; }];
}

- (void)requestOwnedVisitStop {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (!self.visitMonitoringRequested && ![defaults boolForKey:SGOwnedVisitMonitoringKey]) return;
    [self ensureLocationManager];
    SEL operation = @selector(stopMonitoringVisits);
    IMP finish = SGTypedProbeMethod(object_getClass(self.locationManager), operation, @encode(void), 0, NULL);
    if (!finish) {
        [self show:@"Visit monitoring" value:SGL(@"A stop request could not be sent on this device. Return to this check to try again.")];
        return;
    }
    ((void (*)(id, SEL))finish)(self.locationManager, operation);
    self.visitMonitoringRequested = NO;
    // This records a matching stop call, not confirmation from the visit service.
    [defaults removeObjectForKey:SGOwnedVisitMonitoringKey];
    if (![defaults synchronize]) [self show:@"Error" value:SGL(@"The stop request was sent, but could not be saved. This page may request it again.")];
    [self show:@"Visit monitoring" value:SGL(@"Stop requested. It may not take effect immediately.")];
}

- (void)startVisits {
    [self ensureLocationManager];
    Class cls = object_getClass(self.locationManager);
    SEL operation = @selector(startMonitoringVisits);
    IMP begin = SGTypedProbeMethod(cls, operation, @encode(void), 0, NULL);
    if (!begin || !SGTypedProbeMethod(cls, @selector(stopMonitoringVisits), @encode(void), 0, NULL) ||
        !SGVisitDataMethodsAvailable(NSClassFromString(@"CLVisit"))) {
        [self readingUnavailable];
        return;
    }
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setBool:YES forKey:SGOwnedVisitMonitoringKey];
    if (![defaults synchronize]) {
        [defaults removeObjectForKey:SGOwnedVisitMonitoringKey];
        [self show:@"Error" value:SGL(@"Could not save the information needed to stop this check later. Monitoring was not requested.")];
        [self stop];
        return;
    }
    self.visitMonitoringRequested = YES;
    [self show:@"Visit monitoring" value:SGL(@"Requested; waiting for an arrival or departure record.")];
    ((void (*)(id, SEL))begin)(self.locationManager, operation);
}

- (void)locationManager:(CLLocationManager *)manager didVisit:(CLVisit *)visit {
    if (!self.running || !self.visitMonitoringRequested || manager != self.locationManager ||
        ![self.identifier isEqualToString:@"location-visits"]) return;
    NSString *value = SGVisitReadingText(visit, NULL);
    if (!value) { [self readingUnavailable]; return; }
    [self clearSavedSample];
    self.savedVisitSample = visit;
    [self show:@"Saved sample" value:SGL(@"A sample is ready to read again.")];
    [self received:value];
}

- (BOOL)regionMethodsAvailable {
    Class cls = object_getClass(self.locationManager);
    const char *object[] = {@encode(id)};
    return SGTypedProbeMethod(cls, @selector(requestStateForRegion:), @encode(void), 1, object) &&
        SGTypedProbeMethod(cls, @selector(stopMonitoringForRegion:), @encode(void), 1, object) &&
        SGTypedProbeMethod(cls, @selector(monitoredRegions), @encode(id), 0, NULL) &&
        SGTypedProbeMethod(NSClassFromString(@"CLRegion"), @selector(identifier), @encode(id), 0, NULL);
}

- (void)ensureRegionObserver {
    if (self.regionObserver || ![self.identifier isEqualToString:@"region-monitor"]) return;
    CLLocationManager *observer = [CLLocationManager new];
    Class cls = object_getClass(observer);
    const char *object[] = {@encode(id)};
    if (SGTypedProbeMethod(cls, @selector(monitoredRegions), @encode(id), 0, NULL) &&
        SGTypedProbeMethod(cls, @selector(stopMonitoringForRegion:), @encode(void), 1, object)) {
        self.regionObserver = observer;
    } else [self show:@"Area listed by a second manager" value:SGL(@"This reading method is not available.")];
}

- (NSArray<CLRegion *> *)readRegisteredRegionsShowingPreviousRun:(BOOL)showPreviousRun {
    NSSet<CLRegion *> *regions = self.locationManager.monitoredRegions;
    NSSet<CLRegion *> *observed = self.regionObserver ? self.regionObserver.monitoredRegions : regions;
    NSArray<CLRegion *> *combined = regions.allObjects;
    if (self.regionObserver) combined = [(combined ?: @[]) arrayByAddingObjectsFromArray:observed.allObjects ?: @[]];
    NSMutableArray<NSString *> *identifiers = [NSMutableArray array];
    for (CLRegion *region in regions) [identifiers addObject:region.identifier];
    [self show:@"Registered areas" value:regions ?
        (identifiers.count ? [identifiers componentsJoinedByString:@"\n"] : SGL(@"No registered areas")) : SGL(@"No value")];
    if (self.regionObserver && self.checkRegion) {
        BOOL listed = NO;
        for (CLRegion *region in observed) {
            if ([region.identifier isEqualToString:self.checkRegion.identifier]) { listed = YES; break; }
        }
        [self show:@"Area listed by a second manager" value:SGL(observed ? (listed ? @"Yes" : @"No") : @"No value")];
    }

    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *owned = [[defaults dictionaryForKey:SGOwnedRegionsKey] mutableCopy];
    if (showPreviousRun && [owned.allValues containsObject:@YES]) {
        NSString *value = SGL(@"Could not compare both lists");
        if (self.regionObserver && regions && observed) {
            NSMutableSet<NSString *> *firstIdentifiers = [NSMutableSet set];
            NSMutableSet<NSString *> *secondIdentifiers = [NSMutableSet set];
            for (CLRegion *region in regions) if ([owned[region.identifier] boolValue]) [firstIdentifiers addObject:region.identifier];
            for (CLRegion *region in observed) if ([owned[region.identifier] boolValue]) [secondIdentifiers addObject:region.identifier];
            BOOL listed = firstIdentifiers.count || secondIdentifiers.count;
            [firstIdentifiers intersectSet:secondIdentifiers];
            if (firstIdentifiers.count) {
                NSArray *shared = [firstIdentifiers.allObjects sortedArrayUsingSelector:@selector(compare:)];
                value = [NSString stringWithFormat:@"%@\n%@", SGL(@"Listed by both managers"), [shared componentsJoinedByString:@"\n"]];
            } else value = SGL(listed ? @"The managers listed different previous areas" : @"Absent from both lists");
        }
        [self show:@"Previous registrations before cleanup" value:value];
    }
    BOOL changed = NO;
    for (CLRegion *region in combined) {
        NSString *identifier = region.identifier;
        if (owned[identifier] && ![owned[identifier] boolValue]) { owned[identifier] = @YES; changed = YES; }
    }
    if (changed) { [defaults setObject:owned forKey:SGOwnedRegionsKey]; [defaults synchronize]; }
    // A missing list cannot confirm that an area is absent from that manager.
    return regions && observed ? combined : nil;
}

- (void)removeOwnedRegionsShowingPreviousRun:(BOOL)showPreviousRun {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSArray<CLRegion *> *before = [self readRegisteredRegionsShowingPreviousRun:showPreviousRun];
    NSDictionary *owned = [defaults dictionaryForKey:SGOwnedRegionsKey];
    if (!owned.count) { [self show:@"Pending cleanup" value:@"0"]; return; }
    CLLocationManager *manager = self.regionObserver ?: self.locationManager;
    BOOL requested = NO;
    for (NSString *identifier in owned) {
        CLRegion *match = nil;
        for (CLRegion *region in before) if ([region.identifier isEqualToString:identifier]) { match = region; break; }
        // Keep the original identifier even if registration is still pending.
        match = match ?: SGCheckRegion(identifier, SGCheckRegionRadius);
        if (match) { [manager stopMonitoringForRegion:match]; requested = YES; }
    }
    if (requested) [self show:@"Removal" value:SGL(self.regionObserver ? @"Removal requested by the second manager" : @"Removal requested")];
    NSArray<CLRegion *> *after = [self readRegisteredRegionsShowingPreviousRun:NO];
    NSMutableSet<NSString *> *present = [NSMutableSet set];
    for (CLRegion *region in after) [present addObject:region.identifier];
    NSMutableDictionary *pending = [[defaults dictionaryForKey:SGOwnedRegionsKey] mutableCopy];
    for (NSString *identifier in owned) {
        // Absence before the first observation cannot settle an in-flight start.
        if (after && [pending[identifier] boolValue] && ![present containsObject:identifier]) [pending removeObjectForKey:identifier];
    }
    [defaults setObject:pending forKey:SGOwnedRegionsKey];
    [defaults synchronize];
    [self show:@"Pending cleanup" value:[NSString stringWithFormat:@"%lu", (unsigned long)pending.count]];
    if (!pending.count) [self show:@"Removal" value:SGL(self.regionObserver ? @"Area absent from both managers" : @"Removal confirmed")];
}

- (void)prepareForDisplay {
    if ([self isScreenCaptureKitCheck]) {
        if (![SGScreenCaptureCheck isAvailableForOutput:[self screenCaptureCheckOutput]]) [self readingUnavailable];
        return;
    }
    if ([self.identifier isEqualToString:@"location-visits"]) { [self requestOwnedVisitStop]; return; }
    if (![self isRegionCheck]) return;
    [self ensureLocationManager];
    if (![self regionMethodsAvailable]) { [self show:@"Status" value:SGL(@"Not available on this device.")]; return; }
    [self ensureRegionObserver];
    [self removeOwnedRegionsShowingPreviousRun:[self.identifier isEqualToString:@"region-monitor"]];
}

- (BOOL)rememberRegionCleanup:(NSString *)identifier {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *owned = [[defaults dictionaryForKey:SGOwnedRegionsKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    owned[identifier] = @NO;
    [defaults setObject:owned forKey:SGOwnedRegionsKey];
    return [defaults synchronize];
}

- (void)startWithRegionRegistrationAction:(SGProbeRegionRegistrationAction)action {
    if (self.running || ![self.identifier isEqualToString:@"region-monitor"]) return;
    self.regionRegistrationAction = action;
    [self start];
    if (!self.running) self.regionRegistrationAction = 0;
}

- (void)startRegionCheck {
    [self ensureLocationManager];
    if (![self regionMethodsAvailable]) { [self readingUnavailable]; return; }
    BOOL monitoring = [self.identifier isEqualToString:@"region-monitor"];
    const char *object[] = {@encode(id)};
    if (monitoring && !SGTypedProbeMethod(object_getClass(self.locationManager), @selector(startMonitoringForRegion:), @encode(void), 1, object)) {
        [self readingUnavailable]; return;
    }
    [self ensureRegionObserver];
    [self removeOwnedRegionsShowingPreviousRun:NO];
    self.checkRegion = SGCheckRegion(NSUUID.UUID.UUIDString, SGCheckRegionRadius);
    if (!self.checkRegion) { [self readingUnavailable]; return; }
    [self show:@"Area" value:[NSString stringWithFormat:@"%@\n38.8977, −77.0365\n500 m", SGL(@"White House vicinity")]];
    [self show:@"Area identifier" value:self.checkRegion.identifier];
    Class cls = NSClassFromString(@"CLLocationManager");
    const char *regionClass[] = {@encode(Class)};
    SEL available = @selector(isMonitoringAvailableForClass:);
    IMP availability = SGTypedProbeMethod(object_getClass(cls), available, @encode(BOOL), 1, regionClass);
    if (availability) [self show:@"Available" value:SGL(((BOOL (*)(id, SEL, Class))availability)(cls, available, NSClassFromString(@"CLCircularRegion")) ? @"Yes" : @"No")];
    self.regionStateRequested = !monitoring;
    if (monitoring) {
        if (self.regionRegistrationAction == SGProbeRegionRegistrationEnableEntryInReply) self.checkRegion.notifyOnEntry = NO;
        [self show:@"Entry alerts at registration" value:SGL(self.checkRegion.notifyOnEntry ? @"On" : @"Off")];
        self.regionCallbackOrder = [NSMutableArray array];
        [self show:@"Area callback order" value:SGL(@"Waiting for area callbacks…")];
        if (![self rememberRegionCleanup:self.checkRegion.identifier]) {
            [self show:@"Error" value:SGL(@"Could not save the area cleanup record. Monitoring was not started.")];
            [self stop];
            return;
        }
        [self show:@"Registration result" value:SGL(@"Registration requested")];
        [self.locationManager startMonitoringForRegion:self.checkRegion];
    } else [self.locationManager requestStateForRegion:self.checkRegion];
    __weak typeof(self) weakSelf = self;
    [self startTimer:^{ [weakSelf readRegisteredRegionsShowingPreviousRun:NO]; }];
}

- (BOOL)acceptsCheckRegion:(CLRegion *)region manager:(CLLocationManager *)manager {
    return self.running && manager == self.locationManager && self.checkRegion && [region.identifier isEqualToString:self.checkRegion.identifier];
}
- (void)appendRegionCallback:(NSString *)event forRegion:(CLRegion *)region {
    if (!self.regionCallbackOrder) return;
    NSString *label = SGL(@"Unidentified registration");
    if ([region isKindOfClass:CLCircularRegion.class]) {
        CLLocationDistance radius = ((CLCircularRegion *)region).radius;
        if (radius == SGCheckRegionRadius) label = SGL(@"Original area (500 m)");
        else if (radius == SGCheckReplacementRegionRadius) label = SGL(@"Replacement area (750 m)");
        else label = [NSString stringWithFormat:SGL(@"Reported radius %.0f m"), radius];
    }
    [self.regionCallbackOrder addObject:[NSString stringWithFormat:SGL(@"%@: %@"), label, SGL(event)]];
    [self show:@"Area callback order" value:[self.regionCallbackOrder componentsJoinedByString:@"\n"]];
}
- (void)locationManager:(CLLocationManager *)manager didDetermineState:(CLRegionState)state forRegion:(CLRegion *)region {
    if (![self acceptsCheckRegion:region manager:manager]) return;
    NSString *value = state == CLRegionStateInside ? SGL(@"Inside the area") : (state == CLRegionStateOutside ? SGL(@"Outside the area") : SGL(@"Area state unknown"));
    [self show:@"Area state" value:value];
    [self received:value];
}
- (void)locationManager:(CLLocationManager *)manager didStartMonitoringForRegion:(CLRegion *)region {
    if (![self.identifier isEqualToString:@"region-monitor"] || ![self acceptsCheckRegion:region manager:manager]) return;
    [self appendRegionCallback:@"Registration confirmed" forRegion:region];
    [self show:@"Registration result" value:SGL(@"Registration confirmed")];
    [self readRegisteredRegionsShowingPreviousRun:NO];
    SGProbeRegionRegistrationAction action = self.regionRegistrationAction;
    self.regionRegistrationAction = 0;
    if (action == SGProbeRegionRegistrationStop) {
        [self appendRegionCallback:@"Stop requested during registration" forRegion:region];
        [manager stopMonitoringForRegion:region];
        return;
    }
    if (action == SGProbeRegionRegistrationReplace) {
        CLRegion *replacement = SGCheckRegion(region.identifier, SGCheckReplacementRegionRadius);
        if (!replacement) { [self readingUnavailable]; return; }
        if (![self rememberRegionCleanup:region.identifier]) {
            [self show:@"Error" value:SGL(@"Could not save the area cleanup record.")];
            return;
        }
        self.checkRegion = replacement;
        [self appendRegionCallback:@"Replacement requested during registration" forRegion:replacement];
        [manager startMonitoringForRegion:replacement];
        return;
    }
    if (action == SGProbeRegionRegistrationDisableEntryInReply || action == SGProbeRegionRegistrationEnableEntryInReply) {
        region.notifyOnEntry = action == SGProbeRegionRegistrationEnableEntryInReply;
        [self appendRegionCallback:region.notifyOnEntry ? @"Entry alerts switched on in reply" : @"Entry alerts switched off in reply"
                         forRegion:region];
    }
    if (!self.regionStateRequested) { self.regionStateRequested = YES; [manager requestStateForRegion:region]; }
}
- (void)locationManager:(CLLocationManager *)manager didEnterRegion:(CLRegion *)region {
    if (![self acceptsCheckRegion:region manager:manager]) return;
    [self appendRegionCallback:@"Entered the area" forRegion:region];
    [self show:@"Last area event" value:SGL(@"Entered the area")];
    [self received:SGL(@"Entered the area")];
}
- (void)locationManager:(CLLocationManager *)manager didExitRegion:(CLRegion *)region {
    if (![self acceptsCheckRegion:region manager:manager]) return;
    [self appendRegionCallback:@"Left the area" forRegion:region];
    [self show:@"Last area event" value:SGL(@"Left the area")];
    [self received:SGL(@"Left the area")];
}
- (void)locationManager:(CLLocationManager *)manager monitoringDidFailForRegion:(CLRegion *)region withError:(NSError *)error {
    if (!self.running || manager != self.locationManager || ![self.identifier isEqualToString:@"region-monitor"]) return;
    if (region && ![self acceptsCheckRegion:region manager:manager]) return;
    [self appendRegionCallback:@"Monitoring error" forRegion:region];
    [self show:@"Registration result" value:SGL(@"Monitoring error")];
    [self error:error];
    [self readRegisteredRegionsShowingPreviousRun:NO];
}
- (void)startMapLocation {
    [self.values removeObjectsForKeys:@[@"Update callbacks", @"Map location requested", @"Latest map update", @"Current map readings"]];
    [self readPermission];
    CLAuthorizationStatus status = [self locationAuthorization];
    if (status != kCLAuthorizationStatusAuthorizedWhenInUse && status != kCLAuthorizationStatusAuthorizedAlways) {
        [self stop];
        [self show:@"Error" value:SGL(@"Allow location access before starting this check.")];
        return;
    }

    Class cls = NSClassFromString(@"MKMapView");
    const char *delegate[] = {@encode(id)}, *flag[] = {@encode(BOOL)};
    if (!SGTypedProbeMethod(object_getClass(cls), @selector(new), @encode(id), 0, NULL) ||
        !SGTypedProbeMethod(cls, @selector(setDelegate:), @encode(void), 1, delegate) ||
        !SGTypedProbeMethod(cls, @selector(setShowsUserLocation:), @encode(void), 1, flag) ||
        !SGTypedProbeMethod(cls, @selector(showsUserLocation), @encode(BOOL), 0, NULL) ||
        !SGTypedProbeMethod(cls, @selector(userLocation), @encode(id), 0, NULL)) {
        [self readingUnavailable];
        return;
    }

    // On the inspected runtime, VectorKit requires a Metal device even when
    // the map is offscreen. The API can return nil in this process.
    __typeof__(&MTLCreateSystemDefaultDevice) defaultDevice = dlsym(RTLD_DEFAULT, "MTLCreateSystemDefaultDevice");
    if (!defaultDevice) {
        static void *metal;
        if (!metal) metal = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY | RTLD_LOCAL);
        if (metal) defaultDevice = dlsym(metal, "MTLCreateSystemDefaultDevice");
    }
    if (defaultDevice && !defaultDevice()) {
        [self stop];
        [self show:@"Error" value:SGL(@"The map cannot access a graphics device.")];
        return;
    }

    MKMapView *mapView = [cls new];
    if (!mapView) { [self readingUnavailable]; return; }
    self.mapLocationView = mapView;
    self.values[@"Update callbacks"] = @"0";
    self.values[@"Latest map update"] = SGL(@"Waiting for a location update…");
    mapView.delegate = self;
    mapView.showsUserLocation = YES;
    const char *tracking[] = {@encode(MKUserTrackingMode), @encode(BOOL)};
    if (SGTypedProbeMethod(cls, @selector(setUserTrackingMode:animated:), @encode(void), 2, tracking))
        [mapView setUserTrackingMode:MKUserTrackingModeFollowWithHeading animated:NO];
    [self show:@"Map location requested" value:SGL(mapView.showsUserLocation ? @"Yes" : @"No")];
    __weak typeof(self) weakSelf = self;
    [self startTimer:^{
        SGProbe *probe = weakSelf;
        if (probe.running) [probe show:@"Current map readings" value:SGMapUserLocationText(probe.mapLocationView.userLocation)];
    }];
}
- (void)mapView:(MKMapView *)mapView didUpdateUserLocation:(MKUserLocation *)userLocation {
    if (!self.running || mapView != self.mapLocationView) return;
    self.values[@"Update callbacks"] = [@(++self.sampleCount) stringValue];
    [self show:@"Latest map update" value:SGMapUserLocationText(userLocation)];
}
- (void)mapView:(MKMapView *)mapView didFailToLocateUserWithError:(NSError *)error {
    if (self.running && mapView == self.mapLocationView) [self error:error];
}
static NSArray<NSNumber *> *SGCheckFixedLocationValues(BOOL heading) {
    NSDictionary *(*readRule)(NSString *) = dlsym(RTLD_DEFAULT, "SGRule");
    void *loader = NULL;
    if (!readRule) {
        for (uint32_t index = 0; index < _dyld_image_count(); index++) {
            const char *path = _dyld_get_image_name(index);
            const char *name = path ? strrchr(path, '/') : NULL;
            if (!name || strcmp(name + 1, "Reverie.dylib")) continue;
            loader = dlopen(path, RTLD_NOLOAD | RTLD_LAZY);
            if (loader) readRule = dlsym(loader, "SGRule");
            break;
        }
    }
    NSDictionary *rule = readRule ? readRule(@"location") : nil;
    if (loader) dlclose(loader);
    if (![rule[@"mode"] isEqual:@"spoof"]) return nil;
    if (heading) return @[@([rule[@"heading"] doubleValue])];
    return @[@([rule[@"latitude"] doubleValue]), @([rule[@"longitude"] doubleValue]),
             @([rule[@"altitude"] doubleValue]), @([rule[@"accuracy"] doubleValue])];
}
static NSArray<NSNumber *> *SGCheckLocationValues(CLLocation *sample) {
    if (!sample) return nil;
    CLLocationCoordinate2D coordinate = sample.coordinate;
    return @[@(coordinate.latitude), @(coordinate.longitude), @(sample.altitude), @(sample.horizontalAccuracy)];
}
- (void)observeFixedLocationCache {
    [self.values removeObjectForKey:@"Cache at fixed reading change"];
    BOOL heading = [self.identifier isEqualToString:@"heading"];
    __block NSArray<NSNumber *> *lastValues = SGCheckFixedLocationValues(heading);
    if (!lastValues) return;
    __weak typeof(self) weakSelf = self;
    NSUInteger generation = self.generation;
    self.locationCacheObserver = [NSNotificationCenter.defaultCenter addObserverForName:@"SGConfigurationDidChange"
        object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
        SGProbe *probe = weakSelf;
        if (!NSThread.isMainThread || !probe.running || probe.generation != generation) return;
        NSArray<NSNumber *> *previous = lastValues;
        lastValues = SGCheckFixedLocationValues(heading);
        if (!previous || !lastValues || [previous isEqualToArray:lastValues]) return;

        CLHeading *lastHeading = probe.savedHeadingSample;
        CLLocation *lastLocation = probe.savedLocationSample;
        NSArray<NSNumber *> *delivered = heading
            ? (lastHeading ? @[@(lastHeading.magneticHeading)] : nil)
            : SGCheckLocationValues(lastLocation);
        NSString *result = @"Switch not observed";
        if ([previous isEqualToArray:delivered]) {
            // Read synchronously before the manager applies the change on its run loop.
            BOOL present = heading ? probe.locationManager.heading != nil : probe.locationManager.location != nil;
            result = present ? @"Received" : @"No value";
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            SGProbe *active = weakSelf;
            if (active.running && active.generation == generation) {
                [active show:@"Cache at fixed reading change" value:SGL(result)];
            }
        });
    }];
}
- (void)readLocationCache {
    if ([self.identifier isEqualToString:@"heading"]) {
        CLHeading *heading = self.locationManager.heading;
        [self show:@"Latest reading" value:heading ? [NSString stringWithFormat:@"%.3f° / %.3f°", heading.magneticHeading, heading.trueHeading] : SGL(@"No value")];
    } else {
        CLLocation *location = self.locationManager.location;
        [self show:@"Latest reading" value:location ? [NSString stringWithFormat:@"%.7f, %.7f", location.coordinate.latitude, location.coordinate.longitude] : SGL(@"No value")];
    }
}
- (void)showLocationSample:(CLLocation *)location valid:(BOOL *)valid {
    id floor, source;
    NSDictionary *presentation = nil;
    BOOL presents = self.presentationUpdated != nil;
    NSString *reading;
    if (presents) reading = SGLocationReadingText(location, valid, &floor, &source, &presentation);
    else reading = SGLocationReadingText(location, valid, &floor, &source, NULL);
    if ([self supportsSavedSample]) {
        [self clearSavedSample];
        self.savedLocationSample = location;
        self.savedLocationFloor = floor;
        self.savedLocationSource = source;
        [self show:@"Saved sample" value:SGL(@"A sample is ready to read again.")];
    }
    if (presents) [self presentSample:presentation];
    [self received:reading];
}
- (void)recordLegacyLocation:(CLLocation *)location previous:(CLLocation *)previous manager:(CLLocationManager *)manager {
    if (!self.running || manager != self.locationManager) return;
    NSArray<NSNumber *> *profile = SGCheckFixedLocationValues(NO);
    if (profile && self.legacyFixedLocationProfile && ![profile isEqualToArray:self.legacyFixedLocationProfile])
        self.legacyFixedLocationUpdates = [NSMutableArray new];
    self.legacyFixedLocationProfile = profile;
    if (!profile) self.legacyFixedLocationUpdates = nil;
    NSMutableArray<NSString *> *updates = self.legacyFixedLocationUpdates;
    if (updates && updates.count < 2) {
        // Keep the first two callbacks in delivery order, including any unexpected values.
        NSString *result;
        if (![profile isEqualToArray:SGCheckLocationValues(location)]) result = @"Current location differs from the fixed reading.";
        else if (!previous) result = @"No previous location was returned.";
        else result = [profile isEqualToArray:SGCheckLocationValues(previous)]
            ? @"Previous location matches the fixed reading." : @"Previous location differs from the fixed reading.";
        [updates addObject:SGL(result)];
        [self show:@"First two updates after changing fixed location" value:[updates componentsJoinedByString:@"\n"]];
    }
    [self show:@"Update callbacks" value:[@(++self.sampleCount) stringValue]];
    BOOL valid = NO;
    if (location) [self showLocationSample:location valid:&valid];
    else [self received:SGL(@"No value")];
    if (valid) [self show:@"Valid location readings" value:[@(++self.validLocationCount) stringValue]];

    NSString *previousReading = SGL(@"No previous location was returned.");
    if (previous) {
        BOOL previousValid;
        previousReading = SGLocationReadingText(previous, &previousValid, NULL, NULL, NULL);
        if (previousValid) [self show:@"Updates with a valid previous location" value:[@(++self.legacyPreviousLocationCount) stringValue]];
        else previousReading = SGL(@"The previous location has no usable reading.");
    }
    [self show:@"Previous location" value:previousReading];
}
- (void)locationManager:(CLLocationManager *)manager didUpdateLocations:(NSArray<CLLocation *> *)locations {
    if (!self.running || manager != self.locationManager) return;
    CLLocation *location = locations.lastObject;
    if (location) [self showLocationSample:location valid:NULL];
    else [self presentSample:nil];
}
- (void)locationManager:(CLLocationManager *)manager didUpdateHeading:(CLHeading *)heading {
    if (!self.running || manager != self.locationManager) return;
    if ([self.identifier isEqualToString:@"heading"] && heading) {
        [self clearSavedSample];
        self.savedHeadingSample = heading;
        [self show:@"Saved sample" value:SGL(@"A sample is ready to read again.")];
    }
    CLLocationDirection magnetic = heading.magneticHeading;
    CLLocationDirection accuracy = heading.headingAccuracy;
    if (self.presentationUpdated) [self presentSample:heading && isfinite(magnetic) && magnetic >= 0 && magnetic < 360 &&
        isfinite(accuracy) && accuracy >= 0 ? @{@"degrees": @(magnetic), @"accuracy": @(accuracy)} : nil];
    [self received:[NSString stringWithFormat:@"%@: %.3f°\n%@: %.3f°\n%@: %.3f°", SGL(@"Magnetic north"), magnetic, SGL(@"True north"), heading.trueHeading, SGL(@"Accuracy"), accuracy]];
}
- (void)locationManager:(CLLocationManager *)manager didFailWithError:(NSError *)error {
    if (!self.running || manager != self.locationManager) return;
    [self presentSample:nil];
    [self error:error];
}
- (void)locationManager:(CLLocationManager *)manager didChangeAuthorizationStatus:(CLAuthorizationStatus)status { [self readPermission]; }
- (void)locationManagerDidChangeAuthorization:(CLLocationManager *)manager { [self readPermission]; }

- (BOOL)prepareAudio {
    NSError *error = nil;
    AVAudioSession *session = AVAudioSession.sharedInstance;
    if (![session setCategory:AVAudioSessionCategoryPlayAndRecord mode:AVAudioSessionModeDefault options:AVAudioSessionCategoryOptionDefaultToSpeaker error:&error] || ![session setActive:YES error:&error]) {
        [self error:error];
        return NO;
    }
    self.audioSessionActive = YES;
    return YES;
}
- (void)showAudioCountersForState:(SGInputState *)state {
    if (!state) return;
    uint64_t frames = atomic_load_explicit(&state->frames, memory_order_relaxed);
    uint64_t sample = atomic_load_explicit(&state->peakSample, memory_order_relaxed);
    uint32_t bits = (uint32_t)sample;
    uint32_t buffer = (uint32_t)(sample >> 32);
    float peak;
    memcpy(&peak, &bits, sizeof(peak));
    NSString *level = self.audioFloatSamples ? [NSString stringWithFormat:@"%.6f", peak] : SGL(@"No value");
    if (self.presentationUpdated && self.audioFloatSamples && buffer) {
        BOOL newReading = buffer != self.lastPresentedAudioBuffer;
        self.lastPresentedAudioBuffer = buffer;
        [self presentSample:newReading && isfinite(peak) && peak >= 0 ? @{@"peak": @(peak)} : nil];
    }
    [self received:[NSString stringWithFormat:@"%@: %llu\n%@: %@", SGL(@"Samples received"), (unsigned long long)frames, SGL(@"Sound level"), level]];
}
- (void)showAudioCounters { [self showAudioCountersForState:self.audioState]; }
- (void)showAudioSinkCounters {
    SGAudioCheckStorage *storage = self.audioSinkStorage;
    uint64_t callbacks = atomic_load_explicit(&storage->callbacks, memory_order_relaxed);
    uint64_t frames = atomic_load_explicit(&storage->frames, memory_order_relaxed);
    uint64_t checked = atomic_load_explicit(&storage->checkedFrames, memory_order_acquire);
    BOOL nonzero = atomic_load_explicit(&storage->nonzero, memory_order_relaxed);
    NSString *silence;
    if (checked) silence = SGL(nonzero ? @"The samples received include a nonzero value." : @"All checked samples are zero.");
    else if (!frames) silence = SGL(@"No sound samples were returned.");
    else silence = SGL(storage->sampleBytes ? @"No audio samples could be checked." : @"Silence check is unavailable for this audio format.");
    self.values[@"Engine running"] = SGL(self.engine.running ? @"On" : @"Off");
    self.values[@"Receiver callbacks"] = [@(callbacks) stringValue];
    self.values[@"Input frames received"] = [@(frames) stringValue];
    self.values[@"Input frames checked"] = [@(checked) stringValue];
    [self show:@"Audio silence check" value:silence];
}
- (void)startAudioSinkCheck {
    [self.values removeObjectsForKeys:@[@"Engine running", @"Receiver callbacks", @"Input frames received",
        @"Input frames checked", @"Audio silence check", @"Sound input failure stage", @"Audio format",
        @"Audio sample rate", @"Audio channels"]];
    Class sinkClass = NSClassFromString(@"AVAudioSinkNode");
    AVAudioEngine *engine = [AVAudioEngine new];
    Class engineClass = object_getClass(engine);
    const char *receiverArgument[] = {@encode(AVAudioSinkNodeReceiverBlock)};
    const char *nodeArgument[] = {@encode(id)};
    const char *connectionArguments[] = {@encode(id), @encode(id), @encode(id)};
    const char *errorArgument[] = {@encode(NSError * __autoreleasing *)};
    if (!SGTypedProbeMethod(sinkClass, @selector(initWithReceiverBlock:), @encode(id), 1, receiverArgument) ||
        !SGTypedProbeMethod(engineClass, @selector(inputNode), @encode(id), 0, NULL) ||
        !SGTypedProbeMethod(engineClass, @selector(attachNode:), @encode(void), 1, nodeArgument) ||
        !SGTypedProbeMethod(engineClass, @selector(connect:to:format:), @encode(void), 3, connectionArguments) ||
        !SGTypedProbeMethod(engineClass, @selector(prepare), @encode(void), 0, NULL) ||
        !SGTypedProbeMethod(engineClass, @selector(startAndReturnError:), @encode(BOOL), 1, errorArgument) ||
        !SGTypedProbeMethod(engineClass, @selector(stop), @encode(void), 0, NULL) ||
        !SGTypedProbeMethod(engineClass, @selector(isRunning), @encode(BOOL), 0, NULL)) {
        [self readingUnavailable];
        return;
    }
    [self show:@"Available" value:SGL(@"Yes")];
    [self readPermission];
    if (![self prepareAudio]) {
        [self show:@"Started" value:SGL(@"No")];
        [self show:@"Sound input failure stage" value:SGL(@"Initialize sound input")];
        [self stop];
        return;
    }
    self.engine = engine;
    NSString *stage = @"Audio format";
    @try {
        AVAudioInputNode *input = engine.inputNode;
        const char *busArgument[] = {@encode(AVAudioNodeBus)};
        if (!SGTypedProbeMethod(object_getClass(input), @selector(outputFormatForBus:), @encode(id), 1, busArgument)) {
            [self readingUnavailable];
            return;
        }
        AVAudioFormat *format = [input outputFormatForBus:0];
        const AudioStreamBasicDescription *stream = format.streamDescription;
        if (!stream || !format.channelCount || format.sampleRate <= 0) {
            [self failDirectAudioAtStage:stage message:SGL(@"No sound input is available.")];
            return;
        }
        stage = @"Create the sound receiver";
        SGAudioCheckStorage *storage = SGMakeAudioCheckStorage(format);
        // The copied receiver owns its counters, even if the engine is stopped
        // while a callback is in flight. It never holds the audio buffers.
        AVAudioSinkNodeReceiverBlock receiver = ^OSStatus(const AudioTimeStamp *timestamp, AVAudioFrameCount frames,
                                                         const AudioBufferList *buffers) {
            SGCountCheckedAudio(storage, buffers, frames);
            return noErr;
        };
        AVAudioSinkNode *sink = [(AVAudioSinkNode *)[sinkClass alloc] initWithReceiverBlock:receiver];
        if (!sink) {
            [self failDirectAudioAtStage:stage message:SGL(@"Sound input could not be created.")];
            return;
        }
        self.audioSinkStorage = storage;
        stage = @"Connect sound input";
        [engine attachNode:sink];
        self.values[@"Audio format"] = SGAudioFormatText(&storage->format);
        self.values[@"Audio sample rate"] = [NSString localizedStringWithFormat:@"%.6g Hz", storage->format.mSampleRate];
        self.values[@"Audio channels"] = [@(storage->format.mChannelsPerFrame) stringValue];
        [engine connect:input to:sink format:format];
        stage = @"Initialize sound input";
        [engine prepare];
        stage = @"Start sound input";
        NSError *error = nil;
        BOOL started = [engine startAndReturnError:&error];
        [self show:@"Started" value:SGL(started ? @"Yes" : @"No")];
        [self error:error];
        if (!started) {
            [self show:@"Sound input failure stage" value:SGL(stage)];
            if (!error) [self show:@"Error" value:SGL(@"Sound input could not start.")];
            [self stop];
            return;
        }
        __weak typeof(self) weakSelf = self;
        [self startTimer:^{ [weakSelf showAudioSinkCounters]; }];
    } @catch (NSException *exception) {
        NSString *message = exception.reason.length ?
            [NSString stringWithFormat:@"%@\n%@", exception.name, exception.reason] : exception.name;
        [self failDirectAudioAtStage:stage message:message];
    }
}
- (void)engineInputChanged {
    // Route or graph replacement invalidates the borrowed handle.
    self.observedEngineUnit = NULL;
    [self stop];
    [self show:@"Engine input observation" value:SGL(@"The audio input changed. Start the check again.")];
}
- (void)checkObservedEngineInputFormat {
    AudioUnit unit = self.observedEngineInput.audioUnit;
    if (!unit || unit != self.observedEngineUnit || self.observedEngineInput.engine != self.engine) {
        [self engineInputChanged];
        return;
    }
    AudioStreamBasicDescription actual = {0}, previous = self.observedEngineFormat;
    UInt32 size = sizeof(actual);
    if (AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &actual, &size) != noErr ||
        size != sizeof(actual) || actual.mSampleRate != previous.mSampleRate || actual.mFormatID != previous.mFormatID ||
        actual.mFormatFlags != previous.mFormatFlags || actual.mBytesPerFrame != previous.mBytesPerFrame ||
        actual.mChannelsPerFrame != previous.mChannelsPerFrame || actual.mBitsPerChannel != previous.mBitsPerChannel)
        [self engineInputChanged];
}
- (void)showEngineInputCounters {
    if (!self.engineInputToken) return;
    if (self.observedEngineInput.engine != self.engine || self.observedEngineInput.audioUnit != self.observedEngineUnit) {
        [self engineInputChanged];
        return;
    }
    [self show:@"Notifications before reading" value:[@(atomic_load_explicit(&SGEngineInputCounts.before, memory_order_relaxed)) stringValue]];
    [self show:@"Notifications after reading" value:[@(atomic_load_explicit(&SGEngineInputCounts.after, memory_order_relaxed)) stringValue]];
    uint64_t frames = atomic_load_explicit(&SGEngineInputCounts.frames, memory_order_acquire);
    BOOL nonzero = atomic_load_explicit(&SGEngineInputCounts.nonzero, memory_order_relaxed);
    NSString *result = !frames ? SGL(@"No sound samples were returned.") :
        SGL(nonzero ? @"The samples received include a nonzero value." : @"All samples received are zero.");
    [self show:@"Input frames checked" value:[NSString stringWithFormat:@"%llu\n%@", (unsigned long long)frames, result]];
}
- (void)startEngineInputObservation:(AVAudioInputNode *)input {
    [self show:@"Engine input observation" value:SGL(@"Unavailable")];
    if (atomic_load(&SGEngineInputCounts.token) || atomic_load(&SGEngineInputCounts.readers)) return;
    AudioUnit unit = input.audioUnit;
    AudioComponent component = unit ? AudioComponentInstanceGetComponent(unit) : NULL;
    AudioComponentDescription description;
    if (!component || AudioComponentGetDescription(component, &description) != noErr ||
        description.componentType != kAudioUnitType_Output || description.componentManufacturer != kAudioUnitManufacturer_Apple ||
        (description.componentSubType != kAudioUnitSubType_RemoteIO && description.componentSubType != kAudioUnitSubType_VoiceProcessingIO))
        return;
    AudioStreamBasicDescription format;
    UInt32 size = sizeof(format);
    if (AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &format, &size) != noErr ||
        size != sizeof(format) || input.audioUnit != unit) return;
    UInt32 sampleBytes = SGAudioQueueTapSampleBytes(format);
    if (!sampleBytes) return;

    SGEngineInputCounts.sampleBytes = sampleBytes;
    SGEngineInputCounts.format = format;
    atomic_store_explicit(&SGEngineInputCounts.before, 0, memory_order_relaxed);
    atomic_store_explicit(&SGEngineInputCounts.after, 0, memory_order_relaxed);
    atomic_store_explicit(&SGEngineInputCounts.frames, 0, memory_order_relaxed);
    atomic_store_explicit(&SGEngineInputCounts.nonzero, false, memory_order_relaxed);
    uintptr_t token = ++SGEngineInputNextToken;
    atomic_store(&SGEngineInputCounts.token, token);
    OSStatus status = AudioUnitAddRenderNotify(unit, SGEngineInputRenderNotify, (void *)token);
    if (status != noErr) {
        atomic_store(&SGEngineInputCounts.token, 0);
        [self show:@"Error details" value:[NSString stringWithFormat:@"%@: %d", SGL(@"Register read notifications"), (int)status]];
        return;
    }
    self.engineInputToken = token;
    self.observedEngineUnit = unit;
    self.observedEngineInput = input;
    self.observedEngineFormat = format;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    __weak typeof(self) weakSelf = self;
    void (^changed)(NSNotification *) = ^(NSNotification *note) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGProbe *probe = weakSelf;
            if (probe.engineInputToken == token) [probe checkObservedEngineInputFormat];
        });
    };
    self.engineInputObservers = @[
        [center addObserverForName:AVAudioEngineConfigurationChangeNotification object:self.engine queue:nil usingBlock:changed],
        [center addObserverForName:AVAudioSessionRouteChangeNotification object:AVAudioSession.sharedInstance queue:nil usingBlock:changed]
    ];
    [self show:@"Engine input observation" value:SGL(@"On")];
}
- (void)stopEngineInputObservation {
    for (id observer in self.engineInputObservers) [NSNotificationCenter.defaultCenter removeObserver:observer];
    self.engineInputObservers = nil;
    uintptr_t token = self.engineInputToken;
    if (!token) return;
    self.engineInputToken = 0;
    atomic_store(&SGEngineInputCounts.token, 0);
    AudioUnit unit = self.observedEngineUnit;
    if (unit && self.observedEngineInput.engine == self.engine && self.observedEngineInput.audioUnit == unit) {
        OSStatus status = AudioUnitRemoveRenderNotify(unit, SGEngineInputRenderNotify, (void *)token);
        if (status != noErr)
            [self show:@"Error details" value:[NSString stringWithFormat:SGL(@"Could not stop read notifications (%d)."), (int)status]];
    }
    self.observedEngineUnit = NULL;
    self.observedEngineInput = nil;
    [self show:@"Engine input observation" value:SGL(@"Stopped")];
}
- (void)startScreenCaptureKitCheck {
    [self.values removeObjectsForKeys:@[@"Screen frames received", @"Audio buffers received", @"Samples received",
        @"Audio silence check", @"Microphone selected", @"App audio", @"Movie video tracks", @"Movie audio tracks",
        @"Checked audio samples", @"Nonzero audio samples", @"Movie inspection error", @"Temporary file cleanup"]];
    [self readPermission];
    [self show:@"Status" value:SGL(@"Waiting for the system sharing picker…")];

    SGScreenCaptureCheck *check = [SGScreenCaptureCheck new];
    check.output = [self screenCaptureCheckOutput];
    BOOL writesMovie = check.output != SGScreenCaptureCheckSamples;
    if (writesMovie) check.inspectMovie = ^NSDictionary<NSString *, NSString *> *(NSURL *movie) {
        return SGInspectScreenCaptureMovie(movie);
    };
    self.screenCaptureCheck = check;
    __weak SGScreenCaptureCheck *weakCheck = check;
    NSUInteger generation = self.generation;
    __weak typeof(self) weakSelf = self;
    __block NSUInteger screenFrames = 0, audioBuffers = 0;
    __block uint64_t audioFrames = 0, checkedFrames = 0;
    __block BOOL nonzero = NO;
    void (^publish)(void) = ^{
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation) return;
        [probe.values addEntriesFromDictionary:@{@"Screen frames received": @(screenFrames).stringValue,
            @"Audio buffers received": @(audioBuffers).stringValue,
            @"Samples received": @(audioFrames).stringValue,
            @"Audio silence check": SGL(checkedFrames ? (nonzero ? @"The samples received include a nonzero value." : @"All checked samples are zero.") :
                @"No audio samples could be checked.")}];
        if (probe.updated) probe.updated([probe.values copy]);
    };
    if (!writesMovie) check.sample = ^(CMSampleBufferRef sample, NSInteger type) {
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation || !sample || !CMSampleBufferDataIsReady(sample)) return;
        if (type == 0) {
            if (CMSampleBufferGetImageBuffer(sample)) screenFrames++;
        } else if (type == 2) {
            audioBuffers++;
            CMItemCount count = CMSampleBufferGetNumSamples(sample);
            if (count <= 0 || count > UINT32_MAX) return;
            audioFrames += (uint64_t)count;
            CMFormatDescriptionRef description = CMSampleBufferGetFormatDescription(sample);
            const AudioStreamBasicDescription *format = description ? CMAudioFormatDescriptionGetStreamBasicDescription(description) : NULL;
            UInt32 sampleBytes = format ? SGAudioQueueTapSampleBytes(*format) : 0;
            if (sampleBytes) checkedFrames += SGInspectAudioSamplePCM(sample, format, sampleBytes, (UInt32)count, &nonzero);
        }
    };
    check.started = ^(BOOL microphoneSelected) {
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation) return;
        [probe show:@"Microphone selected" value:SGL(microphoneSelected ? @"Yes" : @"No")];
        [probe show:@"Started" value:SGL(@"Yes")];
        [probe show:@"Status" value:SGL(@"Running")];
        if (writesMovie) [probe show:@"App audio" value:SGL(@"Off")];
        else [probe startTimer:publish];
    };
    check.finished = ^(NSError *error, BOOL cancelled) {
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation) return;
        NSDictionary<NSString *, NSString *> *readings = weakCheck.movieReadings;
        if (readings) [probe.values addEntriesFromDictionary:readings];
        NSString *status = !writesMovie && probe.screenCaptureStopRequested ? @"Stopped" : @"Finished";
        if (cancelled) status = @"Cancelled";
        else if (error || readings[@"Movie inspection error"]) status = @"Failed";
        if (!writesMovie && !probe.timer) publish();
        [probe stop];
        [probe show:@"Status" value:SGL(status)];
        [probe error:error];
    };
    [check start];
}

- (void)startReplayKitCheck {
    BOOL fileRecording = [self.identifier isEqualToString:@"replaykit-recording-file"];
    [self.values removeObjectsForKeys:@[@"Screen frames received", @"Audio buffers received", @"Samples received",
        @"Audio silence check", @"Screen capture stop", @"Screen recording stop", @"Movie video tracks", @"Movie audio tracks", @"Duration",
        @"Movie inspection error", @"Temporary file cleanup"]];
    [self readPermission];
    if (AVAudioSession.sharedInstance.recordPermission != AVAudioSessionRecordPermissionGranted) {
        [self show:@"Started" value:SGL(@"No")];
        [self show:@"Error" value:SGL(@"Allow microphone access before starting this check.")];
        [self stop];
        return;
    }

    Class recorderClass = NSClassFromString(@"RPScreenRecorder");
    if (!recorderClass) {
        dlopen("/System/Library/Frameworks/ReplayKit.framework/ReplayKit", RTLD_LAZY | RTLD_LOCAL);
        recorderClass = NSClassFromString(@"RPScreenRecorder");
    }
    SEL sharedSelector = @selector(sharedRecorder);
    IMP shared = SGTypedProbeMethod(object_getClass(recorderClass), sharedSelector, @encode(id), 0, NULL);
    id recorder = shared ? ((id (*)(id, SEL))shared)(recorderClass, sharedSelector) : nil;
    Class cls = object_getClass(recorder);
    SEL startSelector = fileRecording ? @selector(startRecordingWithHandler:) : @selector(startCaptureWithHandler:completionHandler:);
    SEL stopSelector = fileRecording ? @selector(stopRecordingWithOutputURL:completionHandler:) : @selector(stopCaptureWithHandler:);
    const char *capture[] = {@encode(SGReplayKitCheckSampleHandler), @encode(SGReplayKitCheckCompletion)};
    const char *completionOnly[] = {@encode(SGReplayKitCheckCompletion)};
    const char *output[] = {@encode(id), @encode(SGReplayKitCheckCompletion)};
    const char *flag[] = {@encode(BOOL)};
    IMP start = fileRecording ? SGTypedProbeMethod(cls, startSelector, @encode(void), 1, completionOnly) :
        SGTypedProbeMethod(cls, startSelector, @encode(void), 2, capture);
    IMP stop = fileRecording ? SGTypedProbeMethod(cls, stopSelector, @encode(void), 2, output) :
        SGTypedProbeMethod(cls, stopSelector, @encode(void), 1, completionOnly);
    IMP microphoneEnabled = SGTypedProbeMethod(cls, @selector(isMicrophoneEnabled), @encode(BOOL), 0, NULL);
    IMP setMicrophoneEnabled = SGTypedProbeMethod(cls, @selector(setMicrophoneEnabled:), @encode(void), 1, flag);
    SGReplayKitCheckGetFlag available = (SGReplayKitCheckGetFlag)SGTypedProbeMethod(cls, @selector(isAvailable), @encode(BOOL), 0, NULL);
    SGReplayKitCheckGetFlag recording = (SGReplayKitCheckGetFlag)SGTypedProbeMethod(cls, @selector(isRecording), @encode(BOOL), 0, NULL);
    if (!start || !stop || !microphoneEnabled || !setMicrophoneEnabled || !available || !recording) {
        [self show:@"Started" value:SGL(@"No")];
        [self show:@"Error" value:SGL(@"This reading method is not available.")];
        [self stop];
        return;
    }
    BOOL canCapture = available(recorder, @selector(isAvailable));
    [self show:@"Available" value:SGL(canCapture ? @"Yes" : @"No")];
    if (recording(recorder, @selector(isRecording)) || !canCapture) {
        [self show:@"Started" value:SGL(@"No")];
        [self show:@"Error" value:SGL(canCapture ? @"A screen capture is already starting, running, or stopping." : @"Screen capture is unavailable right now.")];
        [self stop];
        return;
    }

    SGReplayKitCheck *check = [SGReplayKitCheck new];
    check.recorder = recorder;
    check.isRecording = recording;
    check.microphoneEnabled = (SGReplayKitCheckGetFlag)microphoneEnabled;
    check.setMicrophoneEnabled = (SGReplayKitCheckSetFlag)setMicrophoneEnabled;
    if (fileRecording) {
        NSURL *temporary = [NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES];
        check.movie = [temporary URLByAppendingPathComponent:[NSString stringWithFormat:@"replaykit-%@.mp4", NSUUID.UUID.UUIDString]];
        check.stopRecording = (SGReplayKitCheckStopRecording)stop;
    } else check.stopCapture = (SGReplayKitCheckStop)stop;
    self.replayKitCheck = check;
    SGActiveReplayKitCheck = check;
    __weak typeof(self) weakSelf = self;
    __weak SGReplayKitCheck *weakCheck = check;
    check.report = ^(NSString *key, NSString *value) {
        SGProbe *probe = weakSelf;
        if (probe.replayKitCheck == weakCheck) [probe show:key value:value];
    };
    check.reportError = ^(NSError *error) {
        SGProbe *probe = weakSelf;
        if (probe.replayKitCheck == weakCheck) [probe error:error];
    };
    [self.values addEntriesFromDictionary:check.readings];
    [self show:@"Status" value:SGL(fileRecording ? @"Waiting for screen recording to start…" : @"Waiting for screen capture to start…")];

    SGReplayKitCheckSampleHandler samples = ^(CMSampleBufferRef sample, RPSampleBufferType type, NSError *error) {
        [weakCheck receiveSample:sample type:type];
        if (error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                SGReplayKitCheck *active = weakCheck;
                if (active && active == SGActiveReplayKitCheck) active.reportError(error);
            });
        }
    };
    SGReplayKitCheckCompletion completion = ^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (SGActiveReplayKitCheck != check) return;
            SGProbe *probe = weakSelf;
            if (error) {
                [check finish];
                check.report(@"Started", SGL(@"No"));
                check.reportError(error);
                if (probe.running && probe.replayKitCheck == check) [probe stop];
                return;
            }
            check.started = YES;
            if (check.stopRequested || !probe.running || probe.replayKitCheck != check) {
                [check requestStop];
                return;
            }
            if (!fileRecording) [check acceptSamples];
            check.report(@"Started", SGL(@"Yes"));
            check.report(@"Status", SGL(@"Running"));
            int64_t seconds = fileRecording ? SGReplayKitRecordingSeconds : 10;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, seconds * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                if (SGActiveReplayKitCheck != check) return;
                SGProbe *owner = weakSelf;
                if (owner.running && owner.replayKitCheck == check) [owner stop];
                else if (!check.stopRequested) [check requestStop];
            });
            if (fileRecording) return;
            [probe startTimer:^{
                SGProbe *owner = weakSelf;
                SGReplayKitCheck *active = weakCheck;
                if (!active || owner.replayKitCheck != active) return;
                [owner.values addEntriesFromDictionary:active.readings];
                if (owner.updated) owner.updated([owner.values copy]);
            }];
        });
    };
    @try {
        check.changedMicrophone = !check.microphoneEnabled(recorder, @selector(isMicrophoneEnabled));
        if (check.changedMicrophone) check.setMicrophoneEnabled(recorder, @selector(setMicrophoneEnabled:), YES);
        if (fileRecording) ((void (*)(id, SEL, SGReplayKitCheckCompletion))start)(recorder, startSelector, completion);
        else ((void (*)(id, SEL, SGReplayKitCheckSampleHandler, SGReplayKitCheckCompletion))start)(recorder, startSelector, samples, completion);
    } @catch (NSException *exception) {
        [check finish];
        [self show:@"Started" value:SGL(@"No")];
        [self show:@"Error" value:[NSString stringWithFormat:@"%@: %@", exception.name, exception.reason ?: exception.name]];
        [self stop];
    }
}
- (void)startMixedAudioCheck {
    [self.values removeObjectsForKeys:@[@"Engine running", @"Microphone branch", @"App playback", @"Sound input failure stage"]];
    [self readPermission];
    if (AVAudioSession.sharedInstance.recordPermission != AVAudioSessionRecordPermissionGranted) {
        [self failDirectAudioAtStage:@"Start sound input" message:SGL(@"Allow microphone access before starting this check.")];
        return;
    }
    if (![self prepareAudio]) {
        [self show:@"Started" value:SGL(@"No")];
        [self show:@"Sound input failure stage" value:SGL(@"Initialize sound input")];
        [self stop];
        return;
    }
    NSString *stage = @"Audio format";
    @try {
        AVAudioEngine *engine = [AVAudioEngine new];
        self.engine = engine;
        AVAudioInputNode *input = engine.inputNode;
        AVAudioFormat *inputFormat = [input outputFormatForBus:0];
        if (!inputFormat.channelCount || inputFormat.sampleRate <= 0) {
            [self failDirectAudioAtStage:stage message:SGL(@"No sound input is available.")];
            return;
        }
        AVAudioFormat *toneFormat = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000 channels:1];
        AVAudioPCMBuffer *tone = [[AVAudioPCMBuffer alloc] initWithPCMFormat:toneFormat frameCapacity:4800];
        if (!tone) {
            [self failDirectAudioAtStage:stage message:SGL(@"The check could not create the playback tone.")];
            return;
        }
        tone.frameLength = tone.frameCapacity;
        float *samples = tone.floatChannelData[0];
        for (AVAudioFrameCount frame = 0; frame < tone.frameLength; frame++)
            samples[frame] = 0.005f * sinf(2.0f * (float)M_PI * 440.0f * frame / 48000.0f);

        stage = @"Connect sound input";
        AVAudioMixerNode *inputMixer = [AVAudioMixerNode new];
        AVAudioMixerNode *muteMixer = [AVAudioMixerNode new];
        AVAudioMixerNode *toneMixer = [AVAudioMixerNode new];
        AVAudioPlayerNode *player = [AVAudioPlayerNode new];
        for (AVAudioNode *node in @[inputMixer, muteMixer, toneMixer, player]) [engine attachNode:node];
        AVAudioMixerNode *mainMixer = engine.mainMixerNode;
        [engine connect:input to:inputMixer format:inputFormat];
        [engine connect:inputMixer to:muteMixer format:nil];
        [engine connect:muteMixer to:mainMixer format:nil];
        [engine connect:player to:toneMixer format:toneFormat];
        [engine connect:toneMixer to:mainMixer format:nil];

        // Meter before combining the branches. The muted mixer is the only
        // path from microphone input to the engine's output.
        muteMixer.outputVolume = 0;
        if (muteMixer.outputVolume != 0) {
            [self failDirectAudioAtStage:stage message:SGL(@"The check could not mute the microphone output.")];
            return;
        }
        SGAudioCheckStorage *microphone = SGMakeAudioCheckStorage([inputMixer outputFormatForBus:0]);
        SGAudioCheckStorage *playback = SGMakeAudioCheckStorage([toneMixer outputFormatForBus:0]);
        __weak typeof(self) weakSelf = self;
        dispatch_block_t readCounts = ^{
            SGProbe *probe = weakSelf;
            probe.values[@"Engine running"] = SGL(probe.engine.running ? @"On" : @"Off");
            probe.values[@"Microphone branch"] = SGMixedAudioReading(microphone);
            [probe show:@"App playback" value:SGMixedAudioReading(playback)];
        };
        __block BOOL microphoneTapInstalled = NO, playbackTapInstalled = NO;
        self.finishMixedAudioCheck = ^{
            [player stop];
            if (microphoneTapInstalled) [inputMixer removeTapOnBus:0];
            if (playbackTapInstalled) [toneMixer removeTapOnBus:0];
            readCounts();
        };
        [inputMixer installTapOnBus:0 bufferSize:1024 format:nil block:^(AVAudioPCMBuffer *buffer, AVAudioTime *time) {
            SGCountCheckedAudio(microphone, buffer.audioBufferList, buffer.frameLength);
        }];
        microphoneTapInstalled = YES;
        [toneMixer installTapOnBus:0 bufferSize:1024 format:nil block:^(AVAudioPCMBuffer *buffer, AVAudioTime *time) {
            SGCountCheckedAudio(playback, buffer.audioBufferList, buffer.frameLength);
        }];
        playbackTapInstalled = YES;

        stage = @"Initialize sound input";
        [engine prepare];
        stage = @"Start sound input";
        NSError *error = nil;
        if (![engine startAndReturnError:&error]) {
            [self failDirectAudioAtStage:stage message:SGL(@"Sound input could not start.")];
            if (error) [self error:error];
            return;
        }
        [player scheduleBuffer:tone atTime:nil options:AVAudioPlayerNodeBufferLoops completionHandler:nil];
        [player play];
        [self show:@"Started" value:SGL(@"Yes")];
        [self startTimer:readCounts];

        NSUInteger generation = self.generation;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            SGProbe *probe = weakSelf;
            if (probe.running && probe.generation == generation) [probe stop];
        });
    } @catch (NSException *exception) {
        [self failDirectAudioAtStage:stage message:exception.reason ?: exception.name];
    }
}
- (void)startMutedSpeechCheck {
    [self.values removeObjectsForKeys:@[@"Engine running", @"Speech starts", @"Speech ends", @"Speech events",
        @"Input muted during check", @"Sound input failure stage"]];
    SEL listenSelector = sel_registerName("setMutedSpeechActivityEventListener:");
    const char *listenerArguments[] = {"@?"};
    Class inputClass = NSClassFromString(@"AVAudioInputNode");
    if (!SGTypedProbeMethod(inputClass, listenSelector, @encode(BOOL), 1, listenerArguments)) {
        [self readingUnavailable];
        return;
    }
    [self readPermission];
    if (AVAudioSession.sharedInstance.recordPermission != AVAudioSessionRecordPermissionGranted) {
        [self show:@"Started" value:SGL(@"No")];
        [self show:@"Error" value:SGL(@"Allow microphone access before starting this check.")];
        [self stop];
        return;
    }
    if (![self prepareAudio]) {
        [self show:@"Started" value:SGL(@"No")];
        [self show:@"Sound input failure stage" value:SGL(@"Initialize sound input")];
        [self stop];
        return;
    }

    NSString *stage = @"Enable voice processing";
    @try {
        AVAudioEngine *engine = [AVAudioEngine new];
        self.engine = engine;
        AVAudioInputNode *input = engine.inputNode;
        Class actualClass = object_getClass(input);
        SEL processingSelector = sel_registerName("setVoiceProcessingEnabled:error:");
        SEL processingGetter = sel_registerName("isVoiceProcessingEnabled");
        SEL muteSelector = sel_registerName("setVoiceProcessingInputMuted:");
        SEL muteGetter = sel_registerName("isVoiceProcessingInputMuted");
        const char *processingArguments[] = {@encode(BOOL), @encode(NSError * __autoreleasing *)};
        const char *muteArguments[] = {@encode(BOOL)};
        typedef void (^SpeechListener)(NSInteger);
        BOOL (*listen)(id, SEL, SpeechListener) = (BOOL (*)(id, SEL, SpeechListener))
            SGTypedProbeMethod(actualClass, listenSelector, @encode(BOOL), 1, listenerArguments);
        BOOL (*processing)(id, SEL) = (BOOL (*)(id, SEL))
            SGTypedProbeMethod(actualClass, processingGetter, @encode(BOOL), 0, NULL);
        BOOL (*setProcessing)(id, SEL, BOOL, NSError * __autoreleasing *) =
            (BOOL (*)(id, SEL, BOOL, NSError * __autoreleasing *))
            SGTypedProbeMethod(actualClass, processingSelector, @encode(BOOL), 2, processingArguments);
        BOOL (*muted)(id, SEL) = (BOOL (*)(id, SEL))
            SGTypedProbeMethod(actualClass, muteGetter, @encode(BOOL), 0, NULL);
        void (*setMute)(id, SEL, BOOL) = (void (*)(id, SEL, BOOL))
            SGTypedProbeMethod(actualClass, muteSelector, @encode(void), 1, muteArguments);
        if (!listen || !processing || !setProcessing || !muted || !setMute) {
            [self readingUnavailable];
            return;
        }
        [self show:@"Available" value:SGL(@"Yes")];

        __block BOOL changedProcessing = NO, changedMute = NO, registered = NO;
        self.restoreMutedSpeechCheck = ^{
            if (registered) listen(input, listenSelector, nil);
            if (changedMute) setMute(input, muteSelector, NO);
            if (changedProcessing) setProcessing(input, processingSelector, NO, NULL);
        };
        NSError *error = nil;
        if (!processing(input, processingGetter)) {
            if (!setProcessing(input, processingSelector, YES, &error)) {
                [self failDirectAudioAtStage:stage message:SGL(@"Voice processing could not be enabled.")];
                [self error:error];
                return;
            }
            changedProcessing = YES;
        }

        stage = @"Listen for speech events";
        SGMutedSpeechCounts *counts = [SGMutedSpeechCounts new];
        atomic_init(&counts->started, 0);
        atomic_init(&counts->ended, 0);
        atomic_init(&counts->other, 0);
        registered = listen(input, listenSelector, ^(NSInteger event) {
            // AVAudioVoiceProcessingSpeechActivityEvent uses NSInteger.
            if (event == 0) atomic_fetch_add_explicit(&counts->started, 1, memory_order_relaxed);
            else if (event == 1) atomic_fetch_add_explicit(&counts->ended, 1, memory_order_relaxed);
            else atomic_fetch_add_explicit(&counts->other, 1, memory_order_relaxed);
        });
        if (!registered) {
            [self failDirectAudioAtStage:stage message:SGL(@"The system could not register for speech events.")];
            return;
        }

        stage = @"Mute sound input";
        if (!muted(input, muteGetter)) {
            setMute(input, muteSelector, YES);
            changedMute = YES;
        }
        BOOL inputMuted = muted(input, muteGetter);
        [self show:@"Input muted during check" value:SGL(inputMuted ? @"Yes" : @"No")];
        if (!inputMuted) {
            [self failDirectAudioAtStage:stage message:SGL(@"The system did not mute this input.")];
            return;
        }

        stage = @"Connect sound input";
        AVAudioFormat *format = [input outputFormatForBus:0];
        if (!format.channelCount || format.sampleRate <= 0) {
            [self failDirectAudioAtStage:stage message:SGL(@"No sound input is available.")];
            return;
        }
        // A tap causes the engine to pull input without routing the microphone to a speaker.
        [input installTapOnBus:0 bufferSize:1024 format:format block:^(AVAudioPCMBuffer *buffer, AVAudioTime *time) {}];
        self.hasAudioTap = YES;
        stage = @"Initialize sound input";
        [engine prepare];
        stage = @"Start sound input";
        error = nil;
        if (![engine startAndReturnError:&error]) {
            [self failDirectAudioAtStage:stage message:SGL(@"Sound input could not start.")];
            [self error:error];
            return;
        }

        [self show:@"Started" value:SGL(@"Yes")];
        NSUInteger generation = self.generation;
        __weak typeof(self) weakSelf = self;
        dispatch_block_t readCounts = ^{
            SGProbe *probe = weakSelf;
            uint64_t started = atomic_load_explicit(&counts->started, memory_order_relaxed);
            uint64_t ended = atomic_load_explicit(&counts->ended, memory_order_relaxed);
            uint64_t total = started + ended + atomic_load_explicit(&counts->other, memory_order_relaxed);
            probe.values[@"Engine running"] = SGL(probe.engine.running ? @"On" : @"Off");
            probe.values[@"Speech starts"] = [@(started) stringValue];
            probe.values[@"Speech ends"] = [@(ended) stringValue];
            probe.values[@"Speech events"] = [@(total) stringValue];
            [probe show:@"Value" value:SGL(total ? @"The system reported speech activity." : @"No speech events received.")];
        };
        [self startTimer:readCounts];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            SGProbe *probe = weakSelf;
            if (!probe.running || probe.generation != generation) return;
            readCounts();
            [probe stop];
        });
    } @catch (NSException *exception) {
        [self failDirectAudioAtStage:stage message:exception.reason ?: exception.name];
    }
}
- (void)startAudio {
    if ([self.identifier isEqualToString:@"engine-sink"]) {
        [self startAudioSinkCheck];
        return;
    }
    if ([self.identifier isEqualToString:@"engine-mixed"]) {
        [self startMixedAudioCheck];
        return;
    }
    if ([self.identifier isEqualToString:@"engine-muted-speech"]) {
        [self startMutedSpeechCheck];
        return;
    }
    BOOL usesAudioQueue = [self isAudioQueueCheck];
    BOOL observesEngineInput = [self.identifier isEqualToString:@"engine-input"];
    if (observesEngineInput) [self.values removeObjectsForKeys:@[@"Engine input observation", @"Notifications before reading",
        @"Notifications after reading", @"Input frames checked"]];
    if (usesAudioQueue) [self.values removeObjectsForKeys:@[@"Input callbacks", @"Audio tap callbacks", @"Samples received", @"Audio silence check", @"Audio format",
        @"Matched input buffers", @"Callbacks with matching buffers", @"Queue running", @"Last input callback", @"Audio Queue input method", @"Audio Queue creation result",
        @"Audio Queue buffer result", @"Audio Queue enqueue result", @"Audio Queue start result"]];
    if (self.audioQueuePreparationAction) [self show:@"Audio Queue input method" value:[self audioQueueInputMethod]];
    if ([self.identifier isEqualToString:@"audio-queue-siphon"] && !SGAudioQueueReadOnlyCheckAvailable()) {
        [self show:@"Started" value:SGL(@"No")];
        [self show:@"Status" value:SGL(@"This read-only sound check is unavailable on this device.")];
        return;
    }
    if (![self prepareAudio]) { [self stop]; return; }
    __weak typeof(self) weakSelf = self;
    NSError *error = nil;
    if ([self.identifier isEqualToString:@"recorder"]) {
        self.recordingURL = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES] URLByAppendingPathComponent:[NSString stringWithFormat:@"check-%@.caf", NSUUID.UUID.UUIDString]];
        self.recorder = [[AVAudioRecorder alloc] initWithURL:self.recordingURL settings:@{AVFormatIDKey:@(kAudioFormatLinearPCM), AVSampleRateKey:@44100, AVNumberOfChannelsKey:@1, AVLinearPCMBitDepthKey:@16, AVLinearPCMIsFloatKey:@NO, AVLinearPCMIsBigEndianKey:@NO} error:&error];
        self.recorder.delegate = self;
        self.recorder.meteringEnabled = YES;
        BOOL started = [self.recorder record];
        [self show:@"Started" value:SGL(started ? @"Yes" : @"No")];
        [self error:error];
        if (!started) { [self stop]; return; }
        [self startTimer:^{
            [weakSelf.recorder updateMeters];
            [weakSelf received:[NSString stringWithFormat:@"%@: %.2f s\n%@: %.2f dB", SGL(@"Duration"), weakSelf.recorder.currentTime, SGL(@"Sound level"), [weakSelf.recorder averagePowerForChannel:0]]];
        }];
    } else if ([self.identifier isEqualToString:@"engine"] || observesEngineInput) {
        self.lastPresentedAudioBuffer = 0;
        self.engine = [AVAudioEngine new];
        AVAudioInputNode *input = self.engine.inputNode;
        AVAudioFormat *format = [input outputFormatForBus:0];
        if (format.channelCount == 0 || format.sampleRate == 0) {
            [self show:@"Error" value:SGL(@"No sound input is available.")];
            [self stop];
            return;
        }
        NSMutableData *storage = [NSMutableData dataWithLength:sizeof(SGInputState)];
        self.engineCounterStorage = storage;
        self.audioState = storage.mutableBytes;
        self.audioFloatSamples = format.commonFormat == AVAudioPCMFormatFloat32;
        [input installTapOnBus:0 bufferSize:1024 format:format block:^(AVAudioPCMBuffer *buffer, AVAudioTime *time) {
            SGInputState *state = storage.mutableBytes;
            if (buffer.floatChannelData && buffer.frameLength) SGCountAudio(state, buffer.floatChannelData[0], buffer.frameLength, buffer.stride);
            else atomic_fetch_add_explicit(&state->frames, buffer.frameLength, memory_order_relaxed);
        }];
        self.hasAudioTap = YES;
        [self.engine prepare];
        BOOL started = [self.engine startAndReturnError:&error];
        [self show:@"Started" value:SGL(started ? @"Yes" : @"No")];
        [self error:error];
        if (!started) { [self stop]; return; }
        if (observesEngineInput) [self startEngineInputObservation:input];
        [self startTimer:^{
            [weakSelf showAudioCounters];
            if (observesEngineInput) [weakSelf showEngineInputCounters];
        }];
    } else if ([self.identifier isEqualToString:@"capture-audio"]) {
        [self startCaptureWithMetadataOutputOnly:NO];
    } else if ([self.identifier isEqualToString:@"audio-unit"]) {
        [self startAudioUnitInput];
    } else if (usesAudioQueue) {
        [self startAudioQueueInput];
    } else {
        [self startDirectAudio];
    }
}
- (void)showAudioQueueCounters {
    SGAudioQueueInputStorage *storage = self.audioQueueStorage;
    if (!storage) return;
    SGAudioQueueInputState *state = &storage->counters;
    uint64_t lastBuffer = atomic_load_explicit(&state->lastBuffer, memory_order_acquire);
    uint64_t samples = atomic_load_explicit(&state->samples, memory_order_acquire);
    uint64_t matches = atomic_load_explicit(&state->matchingCallbacks, memory_order_acquire);
    uint64_t callbacks = atomic_load_explicit(&state->callbacks, memory_order_relaxed);
    if (!state->observesTap) {
        UInt32 mask = atomic_load_explicit(&state->matchedBuffers, memory_order_relaxed);
        [self show:@"Matched input buffers" value:[NSString stringWithFormat:@"%d / %lu", __builtin_popcount(mask), (unsigned long)storage->bufferCount]];
        [self show:@"Callbacks with matching buffers" value:[@(matches) stringValue]];

        UInt32 running = 0, size = sizeof(running);
        OSStatus result = AudioQueueGetProperty(storage->queue, kAudioQueueProperty_IsRunning, &running, &size);
        NSString *runningText;
        if (result != noErr) runningText = [NSString stringWithFormat:@"%@: %d", SGL(@"Error"), (int)result];
        else if (size != sizeof(running)) runningText = SGL(@"This reading method is not available.");
        else runningText = SGL(running ? @"Yes" : @"No");
        [self show:@"Queue running" value:runningText];

        uint64_t lastSamples = lastBuffer >> SGAudioQueueBufferFlagBits;
        NSString *lastText = SGL(@"Waiting for sound input…");
        if (lastBuffer & SGAudioQueueBufferReturned) {
            NSString *lastResult = lastSamples ? SGL(lastBuffer & SGAudioQueueBufferNonzero ?
                @"This input buffer includes a nonzero sample." : @"All samples in this input buffer are zero.") : SGL(@"No sound samples were returned.");
            lastText = [NSString stringWithFormat:@"%@: %llu\n%@", SGL(@"Audio samples in update"), (unsigned long long)lastSamples, lastResult];
        }
        [self show:@"Last input callback" value:lastText];
    }
    [self show:state->observesTap ? @"Audio tap callbacks" : @"Input callbacks" value:[@(callbacks) stringValue]];
    [self show:@"Samples received" value:[@(samples) stringValue]];
    NSString *silence;
    if (samples) silence = SGL(atomic_load_explicit(&state->sawNonzero, memory_order_relaxed) ?
        @"The samples received include a nonzero value." : @"All samples received are zero.");
    else if (callbacks && state->observesTap && !state->tapSampleBytes) silence = SGL(@"This sound format could not be checked.");
    else silence = SGL(callbacks ? @"No sound samples were returned." : @"Waiting for sound input…");
    [self show:@"Audio silence check" value:silence];
    OSStatus status = atomic_load_explicit(&state->enqueueError, memory_order_relaxed);
    if (status != noErr) [self show:@"Error" value:[NSString stringWithFormat:@"%@: %d", SGL(@"Returning a sound buffer failed"), (int)status]];
    else {
        status = atomic_load_explicit(&state->tapError, memory_order_relaxed);
        if (status != noErr) [self show:@"Error" value:[NSString stringWithFormat:@"%@: %d", SGL(@"Reading sound from the tap failed"), (int)status]];
    }
}
- (OSStatus)createAudioQueueInputAtSampleRate:(Float64)sampleRate {
    AudioStreamBasicDescription format = {
        .mSampleRate = sampleRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = sizeof(SInt16), .mFramesPerPacket = 1,
        .mBytesPerFrame = sizeof(SInt16), .mChannelsPerFrame = 1, .mBitsPerChannel = 16
    };
    SGAudioQueueInputStorage *storage = [SGAudioQueueInputStorage new];
    atomic_init(&storage->counters.accepting, NO);
    atomic_init(&storage->counters.callbacks, 0);
    atomic_init(&storage->counters.samples, 0);
    atomic_init(&storage->counters.sawNonzero, NO);
    atomic_init(&storage->counters.matchingCallbacks, 0);
    atomic_init(&storage->counters.matchedBuffers, 0);
    atomic_init(&storage->counters.lastBuffer, 0);
    atomic_init(&storage->counters.enqueueError, noErr);
    atomic_init(&storage->counters.tapError, noErr);
    storage->counters.observesTap = self.audioQueuePreparationAction == nil;
    self.audioQueueStorage = storage;
    if ([self.identifier isEqualToString:@"audio-queue-dispatch"]) {
        storage->callbackQueue = dispatch_queue_create("dev.torrekie.reverie.check.audio-queue", DISPATCH_QUEUE_SERIAL);
        return AudioQueueNewInputWithDispatchQueue(&storage->queue, &format, 0, storage->callbackQueue,
            ^(AudioQueueRef queue, AudioQueueBufferRef buffer, __unused const AudioTimeStamp *time,
                __unused UInt32 packets, __unused const AudioStreamPacketDescription *packetDescriptions) {
                SGReadAudioQueueBuffer(&storage->counters, queue, buffer);
            });
    }
    storage->callbackContext = (__bridge_retained void *)storage;
    OSStatus result = AudioQueueNewInput(&format, SGAudioQueueInputCallback, storage->callbackContext, NULL, NULL, 0, &storage->queue);
    if (result != noErr && !storage->queue) [storage releaseCallbackContext];
    return result;
}
- (void)prepareAudioQueue {
    if (!self.canPrepareAudioQueue) return;
    SGAudioQueueInputStorage *storage = self.audioQueueStorage;
    if (storage && storage->preparation == SGAudioQueuePreparationStart) {
        storage->preparation = SGAudioQueuePreparationNone;
        self.running = YES;
        self.generation++;
        [self show:@"Status" value:SGL(@"Running")];
        OSStatus result = SGEnqueueAudioQueueBuffers(storage);
        [self show:@"Audio Queue enqueue result" value:[@(result) stringValue]];
        if (result == noErr) {
            result = SGStartAudioQueueInput(storage);
            [self show:@"Audio Queue start result" value:[@(result) stringValue]];
        }
        [self reportAudioQueueStartupResult:result failure:@"Sound input failed"];
        return;
    }
    if (storage) {
        OSStatus result = SGAllocateAudioQueueBuffers(storage);
        if (result == noErr) storage->preparation = SGAudioQueuePreparationStart;
        [self show:@"Audio Queue buffer result" value:[@(result) stringValue]];
        [self show:@"Status" value:SGL(result == noErr ? @"Input buffers ready. Recording has not started." : @"Could not prepare the input buffers.")];
        return;
    }
    [self.values removeObjectsForKeys:@[@"Error", @"Started", @"Input callbacks", @"Samples received", @"Audio silence check", @"Matched input buffers",
        @"Callbacks with matching buffers", @"Queue running", @"Last input callback", @"Audio Queue creation result", @"Audio Queue buffer result",
        @"Audio Queue enqueue result", @"Audio Queue start result"]];
    [self show:@"Audio Queue input method" value:[self audioQueueInputMethod]];
    OSStatus result = [self createAudioQueueInputAtSampleRate:48000];
    [self show:@"Audio Queue creation result" value:[@(result) stringValue]];
    storage = self.audioQueueStorage;
    if (result == noErr) storage->preparation = SGAudioQueuePreparationAllocate;
    else [self finishAudioQueueInput];
    [self show:@"Status" value:SGL(result == noErr ? @"Input queue ready. Recording has not started." : @"Could not prepare an input queue.")];
}
- (void)startAudioQueueInput {
    BOOL showsResults = self.audioQueuePreparationAction != nil;
    BOOL siphon = [self.identifier isEqualToString:@"audio-queue-siphon"];
    OSStatus result = [self createAudioQueueInputAtSampleRate:AVAudioSession.sharedInstance.sampleRate];
    SGAudioQueueInputStorage *storage = self.audioQueueStorage;
    if (showsResults) [self show:@"Audio Queue creation result" value:[@(result) stringValue]];
    NSString *failure = @"Sound input failed";
    if (result == noErr && storage->counters.observesTap) {
        AudioQueueProcessingTapRef tap = NULL;
        AudioQueueProcessingTapFlags flags = siphon ? kAudioQueueProcessingTap_PostEffects | kAudioQueueProcessingTap_Siphon : kAudioQueueProcessingTap_PreEffects;
        AudioStreamBasicDescription tapFormat = {0};
        UInt32 maximumFrames = 0;
        result = AudioQueueProcessingTapNew(storage->queue, siphon ? SGAudioQueueSiphonCallback : SGAudioQueueProcessingCallback,
            storage->callbackContext, flags, &maximumFrames, &tapFormat, &tap);
        if (result == noErr) {
            storage->counters.tapSampleBytes = SGAudioQueueTapSampleBytes(tapFormat);
            storage->counters.tapSamplesAreFloat = (tapFormat.mFormatFlags & kAudioFormatFlagIsFloat) != 0;
            if (tapFormat.mFormatID == kAudioFormatLinearPCM) {
                NSString *kind = SGL(storage->counters.tapSamplesAreFloat ? @"floating point" :
                    (tapFormat.mFormatFlags & kAudioFormatFlagIsSignedInteger ? @"signed integer" : @"unsigned integer"));
                [self show:@"Audio format" value:[NSString localizedStringWithFormat:SGL(@"%u-bit PCM (%@)"), tapFormat.mBitsPerChannel, kind]];
            } else [self show:@"Audio format" value:[NSString stringWithFormat:SGL(@"Other audio format (0x%08X)"), tapFormat.mFormatID]];
        } else failure = @"The audio tap could not be created";
    }
    if (result == noErr) {
        result = SGAllocateAudioQueueBuffers(storage);
        if (showsResults) [self show:@"Audio Queue buffer result" value:[@(result) stringValue]];
    }
    if (result == noErr) {
        result = SGEnqueueAudioQueueBuffers(storage);
        if (showsResults) [self show:@"Audio Queue enqueue result" value:[@(result) stringValue]];
    }
    if (result == noErr) {
        result = SGStartAudioQueueInput(storage);
        if (showsResults) [self show:@"Audio Queue start result" value:[@(result) stringValue]];
    }
    [self reportAudioQueueStartupResult:result failure:failure];
}
- (void)reportAudioQueueStartupResult:(OSStatus)result failure:(NSString *)failure {
    [self show:@"Started" value:SGL(result == noErr ? @"Yes" : @"No")];
    if (result != noErr) {
        [self show:@"Error" value:[NSString stringWithFormat:@"%@: %d", SGL(failure), (int)result]];
        [self stop];
        return;
    }
    __weak typeof(self) weakSelf = self;
    [self startTimer:^{ [weakSelf showAudioQueueCounters]; }];
}
- (BOOL)finishAudioQueueInput {
    SGAudioQueueInputStorage *storage = self.audioQueueStorage;
    if (!storage) return YES;
    [self.values removeObjectForKey:@"Queue running"];
    OSStatus status = [storage stopAndDispose];
    BOOL released = storage->queue == NULL;
    if (released) self.audioQueueStorage = nil;
    if (status != noErr) [self show:@"Error" value:[NSString stringWithFormat:@"%@: %d", SGL(@"Sound input could not be stopped"), (int)status]];
    return released;
}
- (void)showAudioUnitCounters {
    SGAudioUnitInputStorage *storage = self.audioUnitStorage;
    if (!storage) return;
    uint64_t callbacks = atomic_load_explicit(&storage->callbacks, memory_order_relaxed);
    uint64_t failures = atomic_load_explicit(&storage->renderFailures, memory_order_acquire);
    [self show:@"Input callbacks" value:[@(callbacks) stringValue]];
    [self show:@"Input errors" value:[@(failures) stringValue]];
    if (failures) [self show:@"Last input error" value:[@(atomic_load_explicit(&storage->lastRenderError, memory_order_relaxed)) stringValue]];
    if (atomic_load_explicit(&storage->capacityExceeded, memory_order_relaxed)) {
        [self show:@"Error" value:SGL(@"Sound input exceeded the prepared buffer size.")];
    } else if (failures) {
        int32_t status = atomic_load_explicit(&storage->lastRenderError, memory_order_relaxed);
        [self show:@"Error" value:[NSString stringWithFormat:@"%@: %d", SGL(@"Sound input failed"), (int)status]];
    }
    uint64_t frames = atomic_load_explicit(&storage->counters.frames, memory_order_relaxed);
    if (frames) {
        if (frames != self.sampleCount) {
            self.sampleCount = (NSUInteger)frames;
            [self showAudioCountersForState:&storage->counters];
        }
    } else {
        [self show:@"Value" value:SGL(callbacks ? @"No sound samples were returned." : @"Waiting for sound input…")];
    }
}
- (void)startAudioUnitInput {
    Class unitClass = NSClassFromString(@"AUAudioUnit");
    SEL initialize = @selector(initWithComponentDescription:options:error:);
    const char *initializeArguments[] = {@encode(AudioComponentDescription), @encode(AudioComponentInstantiationOptions), @encode(NSError * __autoreleasing *)};
    if (!SGTypedProbeMethod(unitClass, initialize, @encode(id), 3, initializeArguments)) {
        [self show:@"Error" value:SGL(@"This sound input method is not available on this device.")];
        [self stop];
        return;
    }
    AudioComponentDescription description = {0};
    description.componentType = kAudioUnitType_Output;
    description.componentSubType = kAudioUnitSubType_RemoteIO;
    description.componentManufacturer = kAudioUnitManufacturer_Apple;
    NSError *error = nil;
    AUAudioUnit *unit = [[unitClass alloc] initWithComponentDescription:description options:0 error:&error];
    if (!unit) {
        [self show:@"Started" value:SGL(@"No")];
        if (error) [self error:error];
        else [self show:@"Error" value:SGL(@"Sound input could not be created.")];
        [self stop];
        return;
    }
    Class actualClass = object_getClass(unit);
    const char *enabledArguments[] = {@encode(BOOL)};
    const char *handlerArguments[] = {@encode(AUInputHandler)};
    const char *errorArguments[] = {@encode(NSError * __autoreleasing *)};
    SEL maximumFrames = @selector(maximumFramesToRender);
    IMP frames32 = SGTypedProbeMethod(actualClass, maximumFrames, @encode(AUAudioFrameCount), 0, NULL);
    IMP framesWord = frames32 ? NULL : SGTypedProbeMethod(actualClass, maximumFrames, @encode(NSUInteger), 0, NULL);
    if (!SGTypedProbeMethod(actualClass, @selector(setInputEnabled:), @encode(void), 1, enabledArguments) ||
        !SGTypedProbeMethod(actualClass, @selector(setOutputEnabled:), @encode(void), 1, enabledArguments) ||
        !SGTypedProbeMethod(actualClass, @selector(outputBusses), @encode(id), 0, NULL) ||
        (!frames32 && !framesWord) ||
        !SGTypedProbeMethod(actualClass, @selector(renderBlock), @encode(AURenderBlock), 0, NULL) ||
        !SGTypedProbeMethod(actualClass, @selector(setInputHandler:), @encode(void), 1, handlerArguments) ||
        !SGTypedProbeMethod(actualClass, @selector(allocateRenderResourcesAndReturnError:), @encode(BOOL), 1, errorArguments) ||
        !SGTypedProbeMethod(actualClass, @selector(startHardwareAndReturnError:), @encode(BOOL), 1, errorArguments) ||
        !SGTypedProbeMethod(actualClass, @selector(stopHardware), @encode(void), 0, NULL) ||
        !SGTypedProbeMethod(actualClass, @selector(deallocateRenderResources), @encode(void), 0, NULL)) {
        [self show:@"Error" value:SGL(@"This sound input method is not available on this device.")];
        [self stop];
        return;
    }
    self.audioUnit = unit;
    unit.inputEnabled = YES;
    unit.outputEnabled = NO;
    AUAudioUnitBusArray *busses = unit.outputBusses;
    const char *indexArguments[] = {@encode(NSUInteger)};
    if (!SGTypedProbeMethod(object_getClass(busses), @selector(count), @encode(NSUInteger), 0, NULL) ||
        !SGTypedProbeMethod(object_getClass(busses), @selector(objectAtIndexedSubscript:), @encode(id), 1, indexArguments) || busses.count <= 1) {
        [self show:@"Error" value:SGL(@"No sound input is available.")];
        [self stop];
        return;
    }
    AUAudioUnitBus *inputBus = busses[1];
    const char *formatArguments[] = {@encode(id), @encode(NSError * __autoreleasing *)};
    const char *formatInitializeArguments[] = {@encode(double), @encode(AVAudioChannelCount)};
    if (!SGTypedProbeMethod(object_getClass(inputBus), @selector(setFormat:error:), @encode(BOOL), 2, formatArguments) ||
        !SGTypedProbeMethod(AVAudioFormat.class, @selector(initStandardFormatWithSampleRate:channels:), @encode(id), 2, formatInitializeArguments)) {
        [self show:@"Error" value:SGL(@"This sound input method is not available on this device.")];
        [self stop];
        return;
    }
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:AVAudioSession.sharedInstance.sampleRate channels:1];
    if (!format || ![inputBus setFormat:format error:&error]) {
        if (error) [self error:error];
        else [self show:@"Error" value:SGL(@"The sound input format could not be prepared.")];
        [self stop];
        return;
    }
    SGAudioUnitInputStorage *storage = [SGAudioUnitInputStorage new];
    if (!storage) {
        [self show:@"Error" value:SGL(@"Not enough memory to start sound input.")];
        [self stop];
        return;
    }
    // Older V2 bridges expose a machine-word getter even with a UInt32 SDK declaration.
    NSUInteger capacity = frames32 ? ((AUAudioFrameCount (*)(id, SEL))frames32)(unit, maximumFrames) :
        ((NSUInteger (*)(id, SEL))framesWord)(unit, maximumFrames);
    if (!capacity || capacity > UINT32_MAX) {
        [self show:@"Error" value:SGL(@"The sound input buffer size is unavailable.")];
        [self stop];
        return;
    }
    storage->counters.capacity = (AUAudioFrameCount)capacity;
    storage->counters.samples = calloc(storage->counters.capacity, sizeof(Float32));
    if (!storage->counters.samples) {
        [self show:@"Error" value:SGL(@"Not enough memory to start sound input.")];
        [self stop];
        return;
    }
    atomic_init(&storage->counters.frames, 0);
    atomic_init(&storage->counters.peakSample, 0);
    atomic_init(&storage->callbacks, 0);
    atomic_init(&storage->renderFailures, 0);
    atomic_init(&storage->lastRenderError, noErr);
    atomic_init(&storage->capacityExceeded, NO);
    AURenderBlock render = unit.renderBlock;
    if (!render) {
        [self show:@"Error" value:SGL(@"This sound input method did not provide a reader.")];
        [self stop];
        return;
    }
    self.audioUnitStorage = storage;
    self.audioFloatSamples = YES;
    // The copied handler owns storage and the cached render block. Its body uses only C data.
    unit.inputHandler = ^(AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, AUAudioFrameCount frames, __unused NSInteger bus) {
        atomic_fetch_add_explicit(&storage->callbacks, 1, memory_order_relaxed);
        SGInputState *state = &storage->counters;
        if (frames > state->capacity) {
            atomic_store_explicit(&storage->capacityExceeded, YES, memory_order_relaxed);
            return;
        }
        AudioBufferList buffers = {0};
        buffers.mNumberBuffers = 1;
        buffers.mBuffers[0].mNumberChannels = 1;
        buffers.mBuffers[0].mDataByteSize = frames * sizeof(Float32);
        buffers.mBuffers[0].mData = state->samples;
        AUAudioUnitStatus status = render(flags, time, frames, 1, &buffers, nil);
        if (status == noErr) SGCountAudio(state, state->samples, frames, 1);
        else {
            atomic_store_explicit(&storage->lastRenderError, status, memory_order_relaxed);
            atomic_fetch_add_explicit(&storage->renderFailures, 1, memory_order_release);
        }
    };
    self.audioUnitResourcesAllocated = [unit allocateRenderResourcesAndReturnError:&error];
    if (!self.audioUnitResourcesAllocated) {
        [self show:@"Started" value:SGL(@"No")];
        if (error) [self error:error];
        else [self show:@"Error" value:SGL(@"Sound input could not be prepared.")];
        [self stop];
        return;
    }
    self.audioUnitStartAttempted = YES;
    BOOL started = [unit startHardwareAndReturnError:&error];
    [self show:@"Started" value:SGL(started ? @"Yes" : @"No")];
    if (!started) {
        if (error) [self error:error];
        else [self show:@"Error" value:SGL(@"Sound input could not start.")];
        [self stop];
        return;
    }
    __weak typeof(self) weakSelf = self;
    [self startTimer:^{ [weakSelf showAudioUnitCounters]; }];
}
- (void)stopAudioUnitInput {
    AUAudioUnit *unit = self.audioUnit;
    if (!unit) return;
    if (self.audioUnitStartAttempted) [unit stopHardware];
    unit.inputHandler = nil;
    if (self.audioUnitResourcesAllocated) [unit deallocateRenderResources];
    self.audioUnitStartAttempted = NO;
    self.audioUnitResourcesAllocated = NO;
    self.audioUnit = nil;
    self.audioUnitStorage = nil;
}
- (NSString *)remoteIOIntervalText:(uint64_t)interval {
    uint64_t frames = interval >> 1;
    NSString *silence = frames ? SGL((interval & 1) ?
        @"The samples received include a nonzero value." : @"All samples received are zero.") : SGL(@"No sound samples were returned.");
    return [NSString stringWithFormat:@"%@: %@\n%@", SGL(@"Samples in update"), @(frames), silence];
}
- (void)showRemoteIOCounters {
    SGInputState *state = self.audioState;
    uint64_t interval = atomic_exchange_explicit(&state->remoteIOInterval, 0, memory_order_acquire);
    uint64_t recentFrames = interval >> 1;
    BOOL recentHasNonzero = (interval & 1) != 0;
    self.sampleCount += (NSUInteger)recentFrames;
    self.remoteIOHasNonzeroSamples |= recentHasNonzero;
    uint64_t failures = atomic_load_explicit(&state->renderFailures, memory_order_acquire);
    uint64_t callbacks = atomic_load_explicit(&state->inputCallbacks, memory_order_relaxed);
    [self show:@"Input callbacks" value:[@(callbacks) stringValue]];
    [self show:@"Samples received" value:[@(self.sampleCount) stringValue]];
    NSString *silence;
    if (self.sampleCount) silence = SGL(self.remoteIOHasNonzeroSamples ?
        @"The samples received include a nonzero value." : @"All samples received are zero.");
    else silence = SGL(callbacks ? @"No sound samples were returned." : @"Waiting for sound input…");
    [self show:@"Audio silence check" value:silence];
    [self show:@"Latest reading" value:[self remoteIOIntervalText:interval]];
    if (state->renderNotifyRegistered) {
        uint64_t postRenderInterval = atomic_exchange_explicit(&state->postRenderInterval, 0, memory_order_acquire);
        self.remoteIOPostRenderSamples += postRenderInterval >> 1;
        self.remoteIOPostRenderHasNonzeroSamples |= (postRenderInterval & 1) != 0;
        uint64_t preRenderCount = atomic_load_explicit(&state->preRenderNotifications, memory_order_relaxed);
        uint64_t postRenderCount = atomic_load_explicit(&state->postRenderNotifications, memory_order_relaxed);
        [self show:@"Notifications before reading" value:[@(preRenderCount) stringValue]];
        [self show:@"Notifications after reading" value:[@(postRenderCount) stringValue]];
        NSString *postRenderSilence = self.remoteIOPostRenderSamples ? SGL(self.remoteIOPostRenderHasNonzeroSamples ?
            @"The samples received include a nonzero value." : @"All samples received are zero.") : SGL(@"No sound samples were returned.");
        [self show:@"Samples after reading" value:[NSString stringWithFormat:@"%@\n%@", @(self.remoteIOPostRenderSamples), postRenderSilence]];
        [self show:@"Latest samples after reading" value:[self remoteIOIntervalText:postRenderInterval]];
    }
    [self show:@"Input errors" value:[@(failures) stringValue]];
    if (failures) [self show:@"Last input error" value:[@(atomic_load_explicit(&state->lastRenderError, memory_order_relaxed)) stringValue]];
    if (atomic_load_explicit(&state->capacityExceeded, memory_order_relaxed)) {
        [self show:@"Error" value:SGL(@"Sound input exceeded the prepared buffer size.")];
    }
}
- (void)failDirectAudioAtStage:(NSString *)stage message:(NSString *)message {
    [self show:@"Started" value:SGL(@"No")];
    [self show:@"Sound input failure stage" value:SGL(stage)];
    [self show:@"Error" value:message];
    [self stop];
}
- (void)startDirectAudio {
    AudioComponentDescription description = {0};
    description.componentType = kAudioUnitType_Output;
    description.componentSubType = kAudioUnitSubType_RemoteIO;
    description.componentManufacturer = kAudioUnitManufacturer_Apple;
    AudioComponent component = AudioComponentFindNext(NULL, &description);
    if (!component) {
        [self failDirectAudioAtStage:@"Find the audio unit" message:SGL(@"No sound input is available.")];
        return;
    }
    if ([self.identifier isEqualToString:@"remoteio-async"]) {
        __typeof__(&AudioComponentInstantiate) instantiate = dlsym(RTLD_DEFAULT, "AudioComponentInstantiate");
        if (!instantiate) {
            [self failDirectAudioAtStage:@"Create the audio unit" message:SGL(@"This reading method is not available.")];
            return;
        }
        __weak typeof(self) weakSelf = self;
        NSUInteger generation = self.generation;
        instantiate(component, 0, ^(AudioComponentInstance unit, OSStatus result) {
            dispatch_async(dispatch_get_main_queue(), ^{
                SGProbe *probe = weakSelf;
                if (probe.running && probe.generation == generation) [probe startDirectAudioUnit:unit result:result];
                else if (!result && unit) AudioComponentInstanceDispose(unit);
            });
        });
        return;
    }
    AudioUnit unit = NULL;
    OSStatus result = AudioComponentInstanceNew(component, &unit);
    [self startDirectAudioUnit:unit result:result];
}
- (void)startDirectAudioUnit:(AudioUnit)unit result:(OSStatus)result {
    if (result) {
        [self failDirectAudioAtStage:@"Create the audio unit"
                            message:[NSString stringWithFormat:@"%@: %d", SGL(@"Sound input failed"), (int)result]];
        return;
    }
    self.audioState = calloc(1, sizeof(SGInputState));
    if (!self.audioState) {
        AudioComponentInstanceDispose(unit);
        [self failDirectAudioAtStage:@"Allocate input buffers" message:SGL(@"Not enough memory to start sound input.")];
        return;
    }
    SGInputState *state = self.audioState;
    state->unit = unit;
    atomic_init(&state->remoteIOInterval, 0);
    atomic_init(&state->inputCallbacks, 0);
    atomic_init(&state->renderFailures, 0);
    atomic_init(&state->lastRenderError, noErr);
    atomic_init(&state->capacityExceeded, NO);
    self.remoteIOHasNonzeroSamples = NO;
    NSString *stage = @"Enable microphone input";
    UInt32 enabled = 1;
    result = AudioUnitSetProperty(state->unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enabled, sizeof(enabled));
    UInt32 disabled = 0;
    if (!result) {
        stage = @"Disable playback";
        result = AudioUnitSetProperty(state->unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disabled, sizeof(disabled));
    }
    AudioStreamBasicDescription format = {0};
    format.mSampleRate = AVAudioSession.sharedInstance.sampleRate;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    format.mBytesPerPacket = sizeof(Float32);
    format.mFramesPerPacket = 1;
    format.mBytesPerFrame = sizeof(Float32);
    format.mChannelsPerFrame = 1;
    format.mBitsPerChannel = 32;
    if (!result) {
        stage = @"Set the input format";
        result = AudioUnitSetProperty(state->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &format, sizeof(format));
    }
    UInt32 size = sizeof(state->capacity);
    if (!result) {
        stage = @"Read the input buffer size";
        result = AudioUnitGetProperty(state->unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &state->capacity, &size);
        if (!result && !state->capacity) result = kAudio_ParamError;
    }
    if (!result) {
        stage = @"Allocate input buffers";
        state->samples = calloc(state->capacity, sizeof(Float32));
        if (!state->samples) result = kAudio_MemFullError;
    }
    AURenderCallbackStruct callback = {SGInputCallback, state};
    if (!result) {
        stage = @"Register input notifications";
        result = AudioUnitSetProperty(state->unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &callback, sizeof(callback));
    }
    if (!result && [self.identifier isEqualToString:@"remoteio-notify"]) {
        self.remoteIOPostRenderSamples = 0;
        self.remoteIOPostRenderHasNonzeroSamples = NO;
        atomic_init(&state->preRenderNotifications, 0);
        atomic_init(&state->postRenderNotifications, 0);
        atomic_init(&state->postRenderInterval, 0);
        stage = @"Register read notifications";
        result = AudioUnitAddRenderNotify(state->unit, SGRemoteIORenderNotify, state);
        state->renderNotifyRegistered = result == noErr;
    }
    if (!result) {
        stage = @"Initialize sound input";
        result = AudioUnitInitialize(state->unit);
    }
    if (!result) {
        stage = @"Start sound input";
        result = AudioOutputUnitStart(state->unit);
    }
    if (result) {
        if (atomic_load_explicit(&state->inputCallbacks, memory_order_relaxed)) [self showRemoteIOCounters];
        [self failDirectAudioAtStage:stage message:[NSString stringWithFormat:@"%@: %d", SGL(@"Sound input failed"), (int)result]];
        return;
    }
    [self show:@"Started" value:SGL(@"Yes")];
    __weak typeof(self) weakSelf = self;
    [self startTimer:^{ [weakSelf showRemoteIOCounters]; }];
}
- (void)observeCaptureErrorsForSession:(AVCaptureSession *)session generation:(NSUInteger)generation stopOnError:(BOOL)stopOnError {
    __weak typeof(self) weakSelf = self;
    self.captureErrorObserver = [NSNotificationCenter.defaultCenter addObserverForName:AVCaptureSessionRuntimeErrorNotification object:session queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation) return;
        [probe error:notification.userInfo[AVCaptureSessionErrorKey]];
        if (stopOnError) [probe stop];
    }];
}
- (void)readCurrentCameraPressure:(AVCaptureDevice *)device {
    SEL selector = @selector(systemPressureState);
    IMP getter = SGTypedProbeMethod(object_getClass(device), selector, @encode(id), 0, NULL);
    AVCaptureSystemPressureState *state = getter ? ((id (*)(id, SEL))getter)(device, selector) : nil;
    BOOL complete = NO;
    NSString *reading = getter ? SGCameraPressureText(state, &complete) : SGL(@"This reading method is not available.");
    if (![self.values[@"Latest camera status"] isEqualToString:reading])
        [self show:@"Latest camera status" value:reading];
    if (complete && self.running && !self.savedCameraPressure) {
        self.savedCameraPressureDevice = device;
        self.savedCameraPressure = state;
        [self show:@"Saved sample" value:SGL(@"A sample is ready to read again.")];
    }
}
- (void)startCameraPressure {
    [self.values removeObjectsForKeys:@[@"Camera", @"Latest camera status"]];
    AVAuthorizationStatus permission = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    [self show:@"Permission" value:[self authorizationText:permission]];
    if (permission != AVAuthorizationStatusAuthorized) {
        [self show:@"Error" value:SGL(@"Allow camera access before starting this check.")];
        [self stop];
        return;
    }
    Class deviceClass = NSClassFromString(@"AVCaptureDevice");
    SEL selector = @selector(defaultDeviceWithMediaType:);
    const char *argument[] = {@encode(id)};
    IMP defaultCamera = SGTypedProbeMethod(object_getClass(deviceClass), selector, @encode(id), 1, argument);
    if (!defaultCamera) { [self readingUnavailable]; return; }
    AVCaptureDevice *device = ((id (*)(id, SEL, id))defaultCamera)(deviceClass, selector, AVMediaTypeVideo);
    if (!device) {
        [self show:@"Available" value:SGL(@"No camera is available.")];
        [self stop];
        return;
    }
    if (!SGTypedProbeMethod(object_getClass(device), @selector(systemPressureState), @encode(id), 0, NULL)) {
        [self readingUnavailable];
        return;
    }
    [self show:@"Camera" value:device.localizedName];
    [self show:@"Available" value:SGL(@"Yes")];
    __weak typeof(self) weakSelf = self;
    [self startTimer:^{ [weakSelf readCurrentCameraPressure:device]; }];
}
- (UIViewController *)availableCameraCheckPresenter {
    UIViewController *presenter = self.cameraCheckPresenter;
    if (!presenter.viewIfLoaded.window || presenter.presentedViewController || presenter.navigationController.presentedViewController ||
        UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return nil;
    return presenter;
}
static NSURL *SGDocumentScanExportDirectory(void) {
    return [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
        URLByAppendingPathComponent:@"ReverieDocumentScanExport" isDirectory:YES];
}

+ (void)discardInterruptedDocumentScanExport {
    [NSFileManager.defaultManager removeItemAtURL:SGDocumentScanExportDirectory() error:NULL];
}

static NSString *SGScanExportedImage(NSURL *file) {
    UIImage *image = [UIImage imageWithContentsOfFile:file.path];
    if (!image.CGImage) return nil;
    return [NSString stringWithFormat:SGL(@"Readable image (%zu × %zu)."),
            CGImageGetWidth(image.CGImage), CGImageGetHeight(image.CGImage)];
}

static NSString *SGScanExportDestination(NSURL *destination, NSData *marker) {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSError *error = nil;
    NSDictionary *attributes = [manager attributesOfItemAtPath:destination.path error:&error];
    if (!attributes) return error.localizedDescription;
    if ([attributes.fileType isEqualToString:NSFileTypeDirectory]) {
        NSDirectoryEnumerator *entries = [manager enumeratorAtPath:destination.path];
        for (NSString *name in entries) {
            if (![entries.fileAttributes.fileType isEqualToString:NSFileTypeRegular]) continue;
            NSString *image = SGScanExportedImage([destination URLByAppendingPathComponent:name]);
            if (image) return image;
        }
    } else if ([attributes.fileType isEqualToString:NSFileTypeRegular]) {
        if (attributes.fileSize == marker.length) {
            NSData *data = [NSData dataWithContentsOfURL:destination options:0 error:&error];
            if (!data) return error.localizedDescription;
            if ([data isEqualToData:marker]) return SGL(@"Original test data unchanged.");
        }
        NSString *image = SGScanExportedImage(destination);
        if (image) return image;
    }
    return SGL(@"Destination changed. No readable image was found.");
}

- (void)checkDocumentScanExport {
    VNDocumentCameraScan *scan = self.savedDocumentScan;
    if (!scan) return;
    SEL selector = NSSelectorFromString(@"saveToURL:error:");
    const char *arguments[] = {@encode(id), @encode(NSError * __autoreleasing *)};
    BOOL (*save)(id, SEL, NSURL *, NSError * __autoreleasing *) =
        (BOOL (*)(id, SEL, NSURL *, NSError * __autoreleasing *))
        SGTypedProbeMethod(object_getClass(scan), selector, @encode(BOOL), 2, arguments);
    [self.values removeObjectsForKeys:@[@"Export destination", @"Export error parameter", @"Scan export cleanup"]];
    if (!save) {
        [self show:@"Scan export result" value:SGL(@"This reading method is not available.")];
        return;
    }

    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *directory = SGDocumentScanExportDirectory();
    NSError *error = nil;
    if (([manager fileExistsAtPath:directory.path] && ![manager removeItemAtURL:directory error:&error]) ||
        ![manager createDirectoryAtURL:directory withIntermediateDirectories:NO attributes:nil error:&error]) {
        [self show:@"Scan export result" value:error.localizedDescription];
        return;
    }
    NSURL *destination = [directory URLByAppendingPathComponent:@"scan"];
    NSData *marker = [@"Reverie scan export check" dataUsingEncoding:NSUTF8StringEncoding];
    @try {
        if (![marker writeToURL:destination options:NSDataWritingWithoutOverwriting error:&error]) {
            [self show:@"Scan export result" value:error.localizedDescription];
            return;
        }
        NSError *sentinel = [NSError errorWithDomain:@"dev.torrekie.reverie.check.scan-export" code:1 userInfo:nil];
        NSError * __autoreleasing outputError = sentinel;
        NSString *result;
        @try {
            BOOL saved = save(scan, selector, destination, &outputError);
            result = SGL(saved ? @"Completed successfully" : @"Failed");
        } @catch (NSException *exception) {
            result = exception.name;
        }
        [self show:@"Scan export result" value:result];
        [self show:@"Export destination" value:SGScanExportDestination(destination, marker)];
        NSString *errorValue = SGL(@"Unchanged");
        if (outputError != sentinel)
            errorValue = outputError ? [NSString stringWithFormat:@"%@ (%ld)", outputError.domain, (long)outputError.code] : SGL(@"No value");
        [self show:@"Export error parameter" value:errorValue];
    } @finally {
        BOOL removed = [manager removeItemAtURL:directory error:&error];
        [self show:@"Scan export cleanup" value:removed ? SGL(@"Deleted") : error.localizedDescription];
    }
}

- (void)dismissDocumentScanner {
    VNDocumentCameraViewController *scanner = self.documentScanner;
    if (!scanner || self.documentScannerOpening || scanner.isBeingDismissed) return;
    if (!scanner.presentingViewController) {
        scanner.delegate = nil;
        self.documentScanner = nil;
        return;
    }
    __weak typeof(self) weakSelf = self;
    BOOL animated = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    [scanner dismissViewControllerAnimated:animated completion:^{
        scanner.delegate = nil;
        SGProbe *probe = weakSelf;
        if (probe.documentScanner == scanner) probe.documentScanner = nil;
    }];
}
- (void)finishDocumentScanWithStatus:(NSString *)status {
    self.running = NO;
    self.generation++;
    [self show:@"Status" value:SGL(status)];
    [self dismissDocumentScanner];
}
- (void)startDocumentScanner {
    [self.values removeObjectsForKeys:@[@"Scanner opened", @"Pages received", @"Scan cancellations", @"First page pixels"]];
    AVAuthorizationStatus permission = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    [self show:@"Permission" value:[self authorizationText:permission]];
    if (permission != AVAuthorizationStatusAuthorized) {
        [self show:@"Error" value:SGL(@"Allow camera access before starting this check.")];
        [self stop];
        return;
    }
    Class scannerClass = SGDocumentCameraClass(@"VNDocumentCameraViewController");
    Class scanClass = SGDocumentCameraClass(@"VNDocumentCameraScan");
    const char *delegateArgument[] = {@encode(id)};
    const char *indexArgument[] = {@encode(NSUInteger)};
    IMP supported = SGTypedProbeMethod(object_getClass(scannerClass), @selector(isSupported), @encode(BOOL), 0, NULL);
    if (!supported || !SGTypedProbeMethod(scannerClass, @selector(init), @encode(id), 0, NULL) ||
        !SGTypedProbeMethod(scannerClass, @selector(setDelegate:), @encode(void), 1, delegateArgument) ||
        !SGTypedProbeMethod(scanClass, @selector(pageCount), @encode(NSUInteger), 0, NULL) ||
        !SGTypedProbeMethod(scanClass, @selector(imageOfPageAtIndex:), @encode(id), 1, indexArgument) ||
        !((BOOL (*)(id, SEL))supported)(scannerClass, @selector(isSupported))) {
        [self readingUnavailable];
        return;
    }
    static void *metal;
    if (!metal) metal = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY | RTLD_LOCAL);
    __typeof__(&MTLCreateSystemDefaultDevice) defaultDevice = metal ? dlsym(metal, "MTLCreateSystemDefaultDevice") : NULL;
    if (!defaultDevice || !defaultDevice()) {
        [self stop];
        [self show:@"Error" value:SGL(@"The document scanner cannot access a graphics device.")];
        return;
    }
    UIViewController *presenter = [self availableCameraCheckPresenter];
    if (!presenter) {
        [self show:@"Error" value:SGL(@"Return to this check to start scanning.")];
        [self stop];
        return;
    }
    VNDocumentCameraViewController *scanner = [[scannerClass alloc] init];
    if (!scanner) {
        [self readingUnavailable];
        return;
    }
    self.documentScanner = scanner;
    self.documentScannerOpening = YES;
    self.documentScanCancellations = 0;
    self.values[@"Available"] = SGL(@"Yes");
    self.values[@"Scanner opened"] = SGL(@"No");
    self.values[@"Pages received"] = @"0";
    self.values[@"Scan cancellations"] = @"0";
    scanner.delegate = self;
    scanner.modalPresentationStyle = UIModalPresentationFullScreen;
    [self show:@"Status" value:SGL(@"Opening document scanner…")];
    __weak typeof(self) weakSelf = self;
    [presenter presentViewController:scanner animated:YES completion:^{
        SGProbe *probe = weakSelf;
        if (probe.documentScanner != scanner) return;
        probe.documentScannerOpening = NO;
        [probe show:@"Scanner opened" value:SGL(@"Yes")];
        // A cancellation can arrive while UIKit is still presenting the scanner.
        if (!probe.running) [probe dismissDocumentScanner];
        else [probe show:@"Status" value:SGL(@"Scanning")];
    }];
}
- (void)documentCameraViewController:(VNDocumentCameraViewController *)controller didFinishWithScan:(VNDocumentCameraScan *)scan {
    if (controller != self.documentScanner) return;
    NSNumber *pages = SGDocumentScanPageCount(scan);
    [self show:@"Pages received" value:pages.stringValue ?: SGL(@"No value")];
    if (pages.unsignedIntegerValue) {
        __attribute__((objc_precise_lifetime)) UIImage *page = SGDocumentScanFirstPage(scan);
        CGImageRef image = page.CGImage;
        BOOL readable = NO;
        NSString *pixels = image ? SGPhotoSampleText(image, YES, &readable) : SGL(@"No image pixels to check.");
        if (image) [self show:@"Image size" value:[NSString stringWithFormat:@"%zu × %zu", CGImageGetWidth(image), CGImageGetHeight(image)]];
        [self show:@"First page pixels" value:pixels];
        if (readable && self.running && !self.savedDocumentScan) {
            self.savedDocumentScan = scan;
            [self show:@"Saved sample" value:SGL(@"A sample is ready to read again.")];
        }
    }
    if (self.running) [self finishDocumentScanWithStatus:@"Finished"];
}
- (void)documentCameraViewControllerDidCancel:(VNDocumentCameraViewController *)controller {
    if (controller != self.documentScanner) return;
    [self show:@"Scan cancellations" value:[@(++self.documentScanCancellations) stringValue]];
    if (self.running) [self finishDocumentScanWithStatus:@"Cancelled"];
}
- (void)documentCameraViewController:(VNDocumentCameraViewController *)controller didFailWithError:(NSError *)error {
    if (controller != self.documentScanner) return;
    [self error:error];
    if (self.running) [self finishDocumentScanWithStatus:@"Failed"];
}
- (void)dismissCameraPicker {
    UIImagePickerController *picker = self.cameraPicker;
    if (!picker || self.cameraPickerOpening || picker.isBeingDismissed) return;
    if (!picker.presentingViewController) {
        picker.delegate = nil;
        self.cameraPicker = nil;
        return;
    }
    __weak typeof(self) weakSelf = self;
    BOOL animated = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    [picker dismissViewControllerAnimated:animated completion:^{
        picker.delegate = nil;
        SGProbe *probe = weakSelf;
        if (probe.cameraPicker == picker) probe.cameraPicker = nil;
    }];
}
- (void)finishCameraPickerWithStatus:(NSString *)status {
    self.running = NO;
    self.generation++;
    [self show:@"Status" value:SGL(status)];
    [self dismissCameraPicker];
}
- (void)startCameraPicker {
    BOOL video = [self.identifier isEqualToString:@"camera-picker-video"];
    NSString *availability = video ? @"Video capture available" : @"Photo capture available";
    [self.values removeObjectsForKeys:@[@"Camera source available", availability]];
    self.cameraPickerCancellations = 0;
    self.cameraPickerCompletions = 0;
    self.cameraPickerPhotos = 0;
    [self.values addEntriesFromDictionary:@{@"Camera presentations": @"0", @"Camera cancellations": @"0"}];
    self.values[video ? @"Video completions" : @"Photo completions"] = @"0";
    if (!video) self.values[@"Photos received"] = @"0";
    AVAuthorizationStatus permission = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    [self show:@"Permission" value:[self authorizationText:permission]];

    Class pickerClass = UIImagePickerController.class;
    Class classMethods = object_getClass(pickerClass);
    const char *sourceArgument[] = {@encode(UIImagePickerControllerSourceType)};
    SEL sourceCheck = @selector(isSourceTypeAvailable:);
    SEL mediaCheck = @selector(availableMediaTypesForSourceType:);
    IMP sourceAvailable = SGTypedProbeMethod(classMethods, sourceCheck, @encode(BOOL), 1, sourceArgument);
    IMP mediaTypes = SGTypedProbeMethod(classMethods, mediaCheck, @encode(id), 1, sourceArgument);
    if (!sourceAvailable || !mediaTypes) { [self readingUnavailable]; return; }
    UIImagePickerControllerSourceType source = UIImagePickerControllerSourceTypeCamera;
    BOOL hasCamera = ((BOOL (*)(id, SEL, UIImagePickerControllerSourceType))sourceAvailable)(pickerClass, sourceCheck, source);
    [self show:@"Camera source available" value:SGL(hasCamera ? @"Yes" : @"No")];
    NSArray<NSString *> *supportedTypes = hasCamera ?
        ((id (*)(id, SEL, UIImagePickerControllerSourceType))mediaTypes)(pickerClass, mediaCheck, source) : nil;
    NSString *mediaType = video ? @"public.movie" : @"public.image";
    BOOL canCapture = [supportedTypes containsObject:mediaType];
    [self show:availability value:SGL(canCapture ? @"Yes" : @"No")];
    if (permission != AVAuthorizationStatusAuthorized) {
        [self show:@"Error" value:SGL(@"Allow camera access before starting this check.")];
        [self stop];
        return;
    }
    if (!canCapture) { [self readingUnavailable]; return; }
    UIViewController *presenter = [self availableCameraCheckPresenter];
    if (!presenter) {
        [self show:@"Error" value:SGL(@"Return to this check to open the camera.")];
        [self stop];
        return;
    }

    UIImagePickerController *picker = [UIImagePickerController new];
    Class actualClass = object_getClass(picker);
    const char *objectArgument[] = {@encode(id)};
    const char *captureArgument[] = {@encode(UIImagePickerControllerCameraCaptureMode)};
    if (!SGTypedProbeMethod(actualClass, @selector(sourceType), @encode(UIImagePickerControllerSourceType), 0, NULL) ||
        !SGTypedProbeMethod(actualClass, @selector(setSourceType:), @encode(void), 1, sourceArgument) ||
        !SGTypedProbeMethod(actualClass, @selector(setMediaTypes:), @encode(void), 1, objectArgument) ||
        !SGTypedProbeMethod(actualClass, @selector(setCameraCaptureMode:), @encode(void), 1, captureArgument) ||
        (video && !SGTypedProbeMethod(actualClass, @selector(cameraCaptureMode), @encode(UIImagePickerControllerCameraCaptureMode), 0, NULL)) ||
        !SGTypedProbeMethod(actualClass, @selector(setDelegate:), @encode(void), 1, objectArgument)) {
        [self readingUnavailable];
        return;
    }
    @try {
        picker.sourceType = source;
        // A newly created picker defaults to the photo library.
        if (picker.sourceType != source) {
            [self readingUnavailable];
            return;
        }
        picker.mediaTypes = @[mediaType];
        picker.cameraCaptureMode = video ? UIImagePickerControllerCameraCaptureModeVideo : UIImagePickerControllerCameraCaptureModePhoto;
        if (video && picker.cameraCaptureMode != UIImagePickerControllerCameraCaptureModeVideo) {
            [self readingUnavailable];
            return;
        }
    } @catch (__unused NSException *exception) {
        [self show:@"Error" value:SGL(@"Could not open the system camera.")];
        [self stop];
        return;
    }
    self.cameraPicker = picker;
    self.cameraPickerOpening = YES;
    picker.delegate = self;
    picker.modalPresentationStyle = UIModalPresentationFullScreen;
    [self show:@"Status" value:SGL(@"Opening the camera…")];
    __weak typeof(self) weakSelf = self;
    [presenter presentViewController:picker animated:YES completion:^{
        SGProbe *probe = weakSelf;
        if (probe.cameraPicker != picker) return;
        probe.cameraPickerOpening = NO;
        BOOL presented = picker.presentingViewController != nil;
        if (presented) [probe show:@"Camera presentations" value:@"1"];
        if (!probe.running) [probe dismissCameraPicker];
        else if (presented) [probe show:@"Status" value:SGL(@"Camera open")];
        else {
            [probe show:@"Error" value:SGL(@"Could not open the system camera.")];
            [probe finishCameraPickerWithStatus:@"Failed"];
        }
    }];
}
- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    if (picker != self.cameraPicker) return;
    [self show:@"Camera cancellations" value:[@(++self.cameraPickerCancellations) stringValue]];
    if (self.running) [self finishCameraPickerWithStatus:@"Cancelled"];
}
- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey, id> *)info {
    if (picker != self.cameraPicker) return;
    if ([self.identifier isEqualToString:@"camera-picker-video"]) {
        [self show:@"Video completions" value:[@(++self.cameraPickerCompletions) stringValue]];
        if (self.running) [self finishCameraPickerWithStatus:@"Finished"];
        return;
    }
    [self show:@"Photo completions" value:[@(++self.cameraPickerCompletions) stringValue]];
    @autoreleasepool {
        id original = info[UIImagePickerControllerOriginalImage];
        __attribute__((objc_precise_lifetime)) UIImage *photo = [original isKindOfClass:UIImage.class] ? original : nil;
        CGSize size = photo.size;
        if (size.width > 0 && size.height > 0) {
            [self show:@"Photos received" value:[@(++self.cameraPickerPhotos) stringValue]];
            [self show:@"Image size" value:[NSString stringWithFormat:@"%.0f × %.0f", size.width * photo.scale, size.height * photo.scale]];
        } else {
            [self show:@"Image size" value:SGL(@"No value")];
        }
        CGImageRef pixels = photo.CGImage;
        [self show:@"Black-value sample" value:pixels ? SGPhotoSampleText(pixels, NO, NULL) : SGL(@"No image pixels to check.")];
    }
    if (self.running) [self finishCameraPickerWithStatus:@"Finished"];
}
- (void)startDepthCapture {
    AVAuthorizationStatus permission = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    [self show:@"Permission" value:[self authorizationText:permission]];
    if (permission != AVAuthorizationStatusAuthorized) {
        [self show:@"Error" value:SGL(@"Allow camera access before starting this check.")];
        [self stop];
        return;
    }
    NSUInteger generation = self.generation;
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.captureQueue, ^{
        SGProbe *probe = weakSelf;
        if (probe.running && probe.generation == generation) [probe configureDepthCaptureForGeneration:generation];
    });
}
- (void)configureDepthCaptureForGeneration:(NSUInteger)generation {
    Class outputClass = NSClassFromString(@"AVCaptureDepthDataOutput");
    const char *delegateAndQueue[] = {@encode(id), @encode(dispatch_queue_t)};
    if (!SGTypedProbeMethod(outputClass, @selector(setDelegate:callbackQueue:), @encode(void), 2, delegateAndQueue)) {
        [self show:@"Error" value:SGL(@"Depth output is unavailable.")];
        [self stopOnMainForGeneration:generation];
        return;
    }

    AVCaptureDevice *device = nil;
    AVCaptureDeviceFormat *format = SGDepthCaptureFormat(&device);
    if (!device) {
        [self show:@"Available" value:SGL(@"No camera offers depth readings.")];
        [self stopOnMainForGeneration:generation];
        return;
    }
    [self show:@"Camera" value:device.localizedName];

    AVCaptureSession *session = [AVCaptureSession new];
    session.automaticallyConfiguresApplicationAudioSession = NO;
    NSError *error = nil;
    AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:&error];
    if (!input || ![session canAddInput:input]) {
        if (error) [self error:error];
        else [self show:@"Error" value:SGL(@"The camera could not be opened.")];
        [self stopOnMainForGeneration:generation];
        return;
    }
    [session addInput:input];
    AVCaptureDepthDataOutput *output = [outputClass new];
    if (![session canAddOutput:output]) {
        [self show:@"Error" value:SGL(@"This session did not accept depth output.")];
        [self stopOnMainForGeneration:generation];
        return;
    }
    [session addOutput:output];
    if (!self.running || self.generation != generation) return;
    if (![device lockForConfiguration:&error]) {
        [self error:error];
        [self stopOnMainForGeneration:generation];
        return;
    }
    // Selecting the source format also makes the attached session use input priority.
    device.activeFormat = format;
    device.activeDepthDataFormat = format.supportedDepthDataFormats.firstObject;
    [device unlockForConfiguration];
    [output connectionWithMediaType:AVMediaTypeDepthData].enabled = YES;
    self.captureSession = session;
    self.depthCaptureOutput = output;
    self.depthCaptureGeneration = generation;
    self.depthReadings = (SGDepthCheckReadings){0};
    self.presentationDepthSampleRequested = YES;
    [output setDelegate:self callbackQueue:self.captureQueue];
    [self observeCaptureErrorsForSession:session generation:generation stopOnError:YES];
    [session startRunning];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation) return;
        [probe show:@"Depth output" value:SGL(@"Added to the capture session.")];
        [probe startTimer:^{ [weakSelf readDepthCaptureForGeneration:generation]; }];
    });
}
- (void)readDepthCaptureForGeneration:(NSUInteger)generation {
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.captureQueue, ^{
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation || probe.depthCaptureGeneration != generation) return;
        AVCaptureConnection *connection = [probe.depthCaptureOutput connectionWithMediaType:AVMediaTypeDepthData];
        NSString *connectionState = !connection ? @"No connection" :
            (connection.active && connection.enabled ? @"Connection active" : @"Connection inactive");
        BOOL started = probe.captureSession.running;
        SGDepthCheckReadings readings = probe.depthReadings;
        NSDictionary *presentation = probe.pendingDepthPresentation;
        probe.pendingDepthPresentation = nil;
        probe.presentationDepthSampleRequested = YES;
        dispatch_async(dispatch_get_main_queue(), ^{
            SGProbe *current = weakSelf;
            if (!current.running || current.generation != generation) return;
            current.values[@"Started"] = SGL(started ? @"Yes" : @"No");
            current.values[@"Depth connection"] = SGL(connectionState);
            current.values[@"Depth callbacks"] = [@(readings.callbacks) stringValue];
            current.values[@"Depth maps received"] = [@(readings.maps) stringValue];
            current.values[@"Dropped depth readings"] = [@(readings.drops) stringValue];
            current.values[@"Depth delivery"] = SGL(readings.maps ? @"Received" : @"No depth maps received yet.");
            if (readings.maps) {
                double seconds = CMTimeGetSeconds(readings.timestamp);
                current.values[@"Depth capture time"] = isfinite(seconds) ? [NSString stringWithFormat:@"%.3f s", seconds] : SGL(@"No value");
                current.values[@"Image size"] = [NSString stringWithFormat:@"%zu × %zu", readings.width, readings.height];
            }
            [current presentSample:presentation];
            if (current.updated) current.updated([current.values copy]);
        });
    });
}
- (void)depthDataOutput:(AVCaptureDepthDataOutput *)output didOutputDepthData:(AVDepthData *)depthData
              timestamp:(CMTime)timestamp connection:(AVCaptureConnection *)connection {
    if (output != self.depthCaptureOutput || !self.running || self.generation != self.depthCaptureGeneration) return;
    _depthReadings.callbacks++;
    CVPixelBufferRef map = depthData.depthDataMap;
    if (!map) return;
    size_t width = CVPixelBufferGetWidth(map), height = CVPixelBufferGetHeight(map);
    if (!width || !height) return;
    _depthReadings.maps++;
    _depthReadings.width = width;
    _depthReadings.height = height;
    _depthReadings.timestamp = timestamp;
    if (self.presentationDepthSampleRequested && self.presentationUpdated) {
        self.pendingDepthPresentation = SGDepthPresentationSample(map, depthData.depthDataAccuracy);
        self.presentationDepthSampleRequested = NO;
    }
    if (_depthReadings.maps == 1) {
        NSUInteger generation = self.depthCaptureGeneration;
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            SGProbe *probe = weakSelf;
            if (!probe.running || probe.generation != generation) return;
            probe.savedDepthSample = depthData;
            [probe show:@"Saved sample" value:SGL(@"A sample is ready to read again.")];
        });
    }
}
- (void)depthDataOutput:(AVCaptureDepthDataOutput *)output didDropDepthData:(AVDepthData *)depthData
              timestamp:(CMTime)timestamp connection:(AVCaptureConnection *)connection reason:(AVCaptureOutputDataDroppedReason)reason {
    if (output != self.depthCaptureOutput || !self.running || self.generation != self.depthCaptureGeneration) return;
    _depthReadings.drops++;
}
- (void)startCaptureWithMetadataOutputOnly:(BOOL)metadataOutputOnly {
    BOOL audio = [self.identifier isEqualToString:@"capture-audio"];
    if (audio) [self.values removeObjectsForKeys:@[@"Current channel levels", @"First channel levels"]];
    BOOL photoMattes = [self isPhotoMatteCheck];
    BOOL photo = [self.identifier isEqualToString:@"photo"] || photoMattes;
    BOOL livePhoto = [self isLivePhotoCheck];
    BOOL preview = self.showsCameraPreview;
    if (preview) self.cameraSceneChangeCount = 0;
    BOOL movie = [self.identifier isEqualToString:@"camera-movie"];
    BOOL legacyPhoto = [self isLegacyPhotoCheck];
    BOOL legacyBracket = [self.identifier isEqualToString:@"photo-legacy-bracket"];
    if (legacyPhoto && !legacyBracket) [self.values removeObjectForKey:@"Black-value sample"];
    BOOL metadataCheck = [self.identifier hasPrefix:@"camera-metadata"];
    BOOL videoCheck = [self isDirectVideoCheck];
    BOOL previewWithFrames = preview && videoCheck;
    BOOL bgra = [self.identifier isEqualToString:@"camera-bgra"];
    if (videoCheck || movie || preview || photoMattes || legacyBracket) {
        AVAuthorizationStatus permission = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
        [self show:@"Permission" value:[self authorizationText:permission]];
        if ((preview || photoMattes || legacyBracket) && permission != AVAuthorizationStatusAuthorized) {
            [self show:@"Error" value:SGL(@"Allow camera access before starting this check.")];
            [self stop];
            return;
        }
    }
    AVCaptureVideoPreviewLayer *previewLayer = self.cameraPreviewLayer;
    NSUInteger generation = self.generation;
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.captureQueue, ^{
        SGProbe *strongSelf = weakSelf;
        if (!strongSelf.running || strongSelf.generation != generation) return;
        if (photo) {
            [strongSelf startModernPhotoForGeneration:generation];
            return;
        }
        if (livePhoto) {
            [strongSelf startLivePhotoForGeneration:generation];
            return;
        }
        if (movie) {
            [strongSelf startCameraMovieForGeneration:generation];
            return;
        }
        BOOL cameraOnly = [strongSelf isCameraOnlySynchronization];
        if (cameraOnly) {
            AVAuthorizationStatus permission = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
            [strongSelf show:@"Permission" value:[strongSelf authorizationText:permission]];
            if (permission != AVAuthorizationStatusAuthorized) {
                [strongSelf show:@"Error" value:SGL(@"Allow camera access before starting this check.")];
                [strongSelf stopOnMainForGeneration:generation];
                return;
            }
        }
        AVCaptureSession *session = [AVCaptureSession new];
        BOOL includeAudio = [strongSelf.identifier isEqualToString:@"camera-metadata-sync-audio-no-input"];
        if (cameraOnly || includeAudio || preview || metadataOutputOnly) session.automaticallyConfiguresApplicationAudioSession = NO;
        if (metadataOutputOnly || includeAudio || [strongSelf.identifier isEqualToString:@"camera-metadata-sync-no-input"]) {
            [strongSelf startMetadataSession:session synchronized:!metadataOutputOnly generation:generation];
            return;
        }
        AVCaptureDevice *device = [AVCaptureDevice defaultDeviceWithMediaType:audio ? AVMediaTypeAudio : AVMediaTypeVideo];
        if (!device) {
            [strongSelf show:@"Error" value:SGL(audio ? @"No sound input is available." : @"No camera is available.")];
            if (!metadataCheck || cameraOnly) { [strongSelf stopOnMainForGeneration:generation]; return; }
        }
        NSError *error = nil;
        AVCaptureDeviceInput *input = device ? [AVCaptureDeviceInput deviceInputWithDevice:device error:&error] : nil;
        if (!strongSelf.running || strongSelf.generation != generation) return;
        if (previewWithFrames) [session beginConfiguration];
        if (input && [session canAddInput:input]) [session addInput:input];
        else {
            if (previewWithFrames) [session commitConfiguration];
            if (error) [strongSelf error:error];
            else if (device) [strongSelf show:@"Error" value:SGL(@"This input cannot be opened.")];
            if (!metadataCheck || cameraOnly) { [strongSelf stopOnMainForGeneration:generation]; return; }
        }
        if (preview && !previewWithFrames) {
            [strongSelf startCameraPreviewWithSession:session device:device layer:previewLayer videoOutput:nil generation:generation];
            return;
        }
        if (metadataCheck) {
            [strongSelf startMetadataSession:session synchronized:cameraOnly || [strongSelf.identifier isEqualToString:@"camera-metadata-sync"] generation:generation];
            return;
        }
        AVCaptureOutput *output;
        if (audio) {
            AVCaptureAudioDataOutput *audioOutput = [AVCaptureAudioDataOutput new];
            [audioOutput setSampleBufferDelegate:strongSelf queue:strongSelf.captureQueue];
            output = audioOutput;
        } else if (legacyPhoto) {
            Class cls = NSClassFromString(@"AVCaptureStillImageOutput");
            if (!SGTypedProbeMethod(object_getClass(cls), @selector(new), @encode(id), 0, NULL)) {
                [strongSelf show:@"Error" value:SGL(@"This reading method is not available.")];
                [strongSelf stopOnMainForGeneration:generation];
                return;
            }
            id still = [cls new];
            Class actualClass = object_getClass(still);
            const char *object[] = {@encode(id)};
            const char *capture[] = {@encode(id), "@?"};
            const char *sample[] = {@encode(CMSampleBufferRef)};
            SEL codecsSelector = NSSelectorFromString(@"availableImageDataCodecTypes");
            SEL settingsSelector = NSSelectorFromString(@"setOutputSettings:");
            IMP codecs = SGTypedProbeMethod(actualClass, codecsSelector, @encode(id), 0, NULL);
            IMP settings = SGTypedProbeMethod(actualClass, settingsSelector, @encode(void), 1, object);
            if (!codecs || !settings ||
                !SGTypedProbeMethod(actualClass, @selector(connectionWithMediaType:), @encode(id), 1, object) ||
                (!legacyBracket &&
                    (!SGTypedProbeMethod(actualClass, NSSelectorFromString(@"captureStillImageAsynchronouslyFromConnection:completionHandler:"), @encode(void), 2, capture) ||
                     !SGTypedProbeMethod(object_getClass(actualClass), NSSelectorFromString(@"jpegStillImageNSDataRepresentation:"), @encode(id), 1, sample)))) {
                [strongSelf show:@"Error" value:SGL(@"This reading method is not available.")];
                [strongSelf stopOnMainForGeneration:generation];
                return;
            }
            NSArray *availableCodecs = ((id (*)(id, SEL))codecs)(still, codecsSelector);
            if (![availableCodecs containsObject:AVVideoCodecTypeJPEG]) {
                [strongSelf show:@"Error" value:SGL(@"This photo method does not offer JPEG images on this device.")];
                [strongSelf stopOnMainForGeneration:generation];
                return;
            }
            ((void (*)(id, SEL, id))settings)(still, settingsSelector, @{AVVideoCodecKey:AVVideoCodecTypeJPEG});
            output = still;
        } else {
            AVCaptureVideoDataOutput *video = [AVCaptureVideoDataOutput new];
            // Empty settings request the camera's native format.
            video.videoSettings = @{};
            video.alwaysDiscardsLateVideoFrames = YES;
            [video setSampleBufferDelegate:strongSelf queue:strongSelf.captureQueue];
            output = video;
        }
        if (![session canAddOutput:output]) {
            if (previewWithFrames) [session commitConfiguration];
            [strongSelf show:@"Error" value:SGL(@"This reading method is not available.")];
            [strongSelf stopOnMainForGeneration:generation];
            return;
        }
        [session addOutput:output];
        if (previewWithFrames) [session commitConfiguration];
        if (bgra) {
            AVCaptureVideoDataOutput *video = (AVCaptureVideoDataOutput *)output;
            NSNumber *format = @(kCVPixelFormatType_32BGRA);
            if (![video.availableVideoCVPixelFormatTypes containsObject:format]) {
                [strongSelf show:@"Error" value:SGL(@"BGRA video frames are unavailable with this camera.")];
                [strongSelf stopOnMainForGeneration:generation];
                return;
            }
            video.videoSettings = @{(__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: format};
        }
        if (!strongSelf.running || strongSelf.generation != generation) return;
        strongSelf.captureSession = session;
        strongSelf.legacyPhotoOutput = legacyPhoto ? output : nil;
        if (audio || videoCheck) {
            strongSelf.directCaptureOutput = output;
            strongSelf.directCaptureGeneration = generation;
            strongSelf.directCaptureSampleCount = 0;
            BOOL delegateMatches = audio ? ((AVCaptureAudioDataOutput *)output).sampleBufferDelegate == strongSelf :
                ((AVCaptureVideoDataOutput *)output).sampleBufferDelegate == strongSelf;
            BOOL queueMatches = audio ? ((AVCaptureAudioDataOutput *)output).sampleBufferCallbackQueue == strongSelf.captureQueue :
                ((AVCaptureVideoDataOutput *)output).sampleBufferCallbackQueue == strongSelf.captureQueue;
            if (videoCheck) strongSelf.droppedVideoFrameCount = 0;
            dispatch_async(dispatch_get_main_queue(), ^{
                SGProbe *probe = weakSelf;
                if (!probe.running || probe.generation != generation) return;
                [probe show:@"Sample delegate matches" value:SGL(delegateMatches ? @"Yes" : @"No")];
                [probe show:@"Sample callback queue matches" value:SGL(queueMatches ? @"Yes" : @"No")];
                if (videoCheck) {
                    [probe show:@"Video output callbacks" value:@"0"];
                    [probe show:@"Dropped video frames" value:@"0"];
                    [probe show:@"Value" value:SGL(@"Waiting for a camera frame…")];
                }
            });
        }
        if (previewWithFrames) {
            [strongSelf startCameraPreviewWithSession:session device:device layer:previewLayer videoOutput:output generation:generation];
            return;
        }
        [strongSelf observeCaptureErrorsForSession:session generation:generation stopOnError:NO];
        [session startRunning];
        if (!strongSelf.running || strongSelf.generation != generation) return;
        BOOL started = session.running;
        NSString *videoConnectionState = nil;
        if (videoCheck) {
            AVCaptureConnection *connection = [output connectionWithMediaType:AVMediaTypeVideo];
            videoConnectionState = !connection ? @"No connection" : (connection.active && connection.enabled ? @"Connection active" : @"Connection inactive");
        }
        if (audio || videoCheck) {
            dispatch_async(dispatch_get_main_queue(), ^{
                SGProbe *probe = weakSelf;
                if (!probe.running || probe.generation != generation) return;
                [probe show:@"Started" value:SGL(started ? @"Yes" : @"No")];
                if (videoConnectionState) {
                    [probe show:@"Video connection" value:SGL(videoConnectionState)];
                    [probe startTimer:^{ [weakSelf readDirectVideoCounts]; }];
                } else if (audio) [probe startTimer:^{ [weakSelf readCaptureAudioMetersForGeneration:generation]; }];
            });
        } else {
            [strongSelf show:@"Started" value:SGL(started ? @"Yes" : @"No")];
        }
        if (legacyPhoto && strongSelf.running && strongSelf.generation == generation) {
            if (legacyBracket) [strongSelf captureLegacyBracket:output device:device generation:generation];
            else if (session.running) [strongSelf captureLegacyPhoto:output generation:generation];
        }
    });
}
static NSString *SGCaptureMeterReading(id channel) {
    if (!channel) return SGL(@"No value");
    Class cls = object_getClass(channel);
    SEL average = @selector(averagePowerLevel), peak = @selector(peakHoldLevel);
    IMP averageGetter = SGTypedProbeMethod(cls, average, @encode(float), 0, NULL);
    IMP peakGetter = SGTypedProbeMethod(cls, peak, @encode(float), 0, NULL);
    NSString *unavailable = SGL(@"This reading method is not available.");
    NSString *mean = averageGetter ? [NSString stringWithFormat:@"%.1f dB", ((float (*)(id, SEL))averageGetter)(channel, average)] : unavailable;
    NSString *maximum = peakGetter ? [NSString stringWithFormat:@"%.1f dB", ((float (*)(id, SEL))peakGetter)(channel, peak)] : unavailable;
    return [NSString stringWithFormat:@"%@: %@\n%@: %@", SGL(@"Average power"), mean, SGL(@"Peak hold"), maximum];
}
- (void)readCaptureAudioMetersForGeneration:(NSUInteger)generation {
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.captureQueue, ^{
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation || probe.directCaptureGeneration != generation) return;
        AVCaptureOutput *output = probe.directCaptureOutput;
        SEL connectionSelector = @selector(connectionWithMediaType:), channelsSelector = @selector(audioChannels);
        const char *object[] = {@encode(id)};
        IMP connectionGetter = SGTypedProbeMethod(object_getClass(output), connectionSelector, @encode(id), 1, object);
        id connection = connectionGetter ? ((id (*)(id, SEL, id))connectionGetter)(output, connectionSelector, AVMediaTypeAudio) : nil;
        IMP channelGetter = SGTypedProbeMethod(object_getClass(connection), channelsSelector, @encode(id), 0, NULL);
        NSArray *channels = channelGetter ? ((id (*)(id, SEL))channelGetter)(connection, channelsSelector) : nil;
        id channel = channels.firstObject;
        if (!probe.savedCaptureAudioChannel) probe.savedCaptureAudioChannel = channel;
        NSString *current;
        if (channel) current = SGCaptureMeterReading(channel);
        else if (connectionGetter && !connection) current = SGL(@"No connection");
        else if (channelGetter) current = SGL(@"No audio channels were returned.");
        else current = SGL(@"This reading method is not available.");
        NSString *first = probe.savedCaptureAudioChannel == channel && channel ? current : SGCaptureMeterReading(probe.savedCaptureAudioChannel);
        dispatch_async(dispatch_get_main_queue(), ^{
            SGProbe *active = weakSelf;
            if (!active.running || active.generation != generation) return;
            if ([active.values[@"Current channel levels"] isEqualToString:current] && [active.values[@"First channel levels"] isEqualToString:first]) return;
            active.values[@"Current channel levels"] = current;
            [active show:@"First channel levels" value:first];
        });
    });
}
- (void)readDirectVideoCounts {
    NSString *callbacks = [@(self.directCaptureSampleCount) stringValue];
    NSString *dropped = [@(self.droppedVideoFrameCount) stringValue];
    if (![self.values[@"Video output callbacks"] isEqualToString:callbacks]) [self show:@"Video output callbacks" value:callbacks];
    if (![self.values[@"Dropped video frames"] isEqualToString:dropped]) [self show:@"Dropped video frames" value:dropped];
}
- (BOOL)startCameraSceneMonitoring:(AVCaptureDevice *)device generation:(NSUInteger)generation {
    if (![device lockForConfiguration:NULL]) return NO;
    __weak typeof(self) weakSelf = self;
    self.cameraSceneChangeObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:AVCaptureDeviceSubjectAreaDidChangeNotification object:device queue:nil usingBlock:^(NSNotification *notification) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGProbe *probe = weakSelf;
            if (!probe.running || probe.generation != generation) return;
            probe.cameraSceneChangeCount++;
            [probe show:@"Scene change notices" value:[@(probe.cameraSceneChangeCount) stringValue]];
        });
    }];
    if (!device.subjectAreaChangeMonitoringEnabled) {
        self.cameraSceneDeviceToRestore = device;
        device.subjectAreaChangeMonitoringEnabled = YES;
    }
    BOOL enabled = device.subjectAreaChangeMonitoringEnabled;
    [device unlockForConfiguration];
    if (!enabled) {
        [NSNotificationCenter.defaultCenter removeObserver:self.cameraSceneChangeObserver];
        self.cameraSceneChangeObserver = nil;
        self.cameraSceneDeviceToRestore = nil;
    }
    return enabled;
}
- (BOOL)stopCameraSceneMonitoring {
    if (self.cameraSceneChangeObserver) [NSNotificationCenter.defaultCenter removeObserver:self.cameraSceneChangeObserver];
    self.cameraSceneChangeObserver = nil;
    AVCaptureDevice *device = self.cameraSceneDeviceToRestore;
    self.cameraSceneDeviceToRestore = nil;
    if (!device) return YES;
    if (![device lockForConfiguration:NULL]) return NO;
    device.subjectAreaChangeMonitoringEnabled = NO;
    BOOL restored = !device.subjectAreaChangeMonitoringEnabled;
    [device unlockForConfiguration];
    return restored;
}
- (void)requestCameraFocusWithSession:(AVCaptureSession *)session device:(AVCaptureDevice *)device generation:(NSUInteger)generation {
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.captureQueue, ^{
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation || probe.captureSession != session) return;
        NSString *status = @"Could not request focus.";
        NSError *error = nil;
        NSString *details = nil;
        if (session.running && SGCameraSupportsFocusMode(device, AVCaptureFocusModeAutoFocus) &&
            [device lockForConfiguration:&error]) {
            @try {
                AVCaptureFocusMode prior;
                BOOL hadPriorMode = SGReadCameraFocusMode(device, &prior);
                device.focusMode = AVCaptureFocusModeAutoFocus;
                if (!probe.cameraFocusDeviceToRestore && hadPriorMode &&
                    (prior == AVCaptureFocusModeLocked || prior == AVCaptureFocusModeContinuousAutoFocus)) {
                    probe.cameraFocusDeviceToRestore = device;
                    probe.cameraFocusModeToRestore = prior;
                }
                status = @"Focus request submitted";
            } @catch (NSException *exception) {
                details = exception.reason ?: exception.name;
            } @finally {
                [device unlockForConfiguration];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            SGProbe *active = weakSelf;
            if (!active.running || active.generation != generation) return;
            NSString *result = SGL(status);
            NSString *errorText = error ? SGMovieErrorText(error) : details;
            if (errorText) result = [NSString stringWithFormat:@"%@\n%@", result, errorText];
            [active show:@"Focus request" value:result];
        });
    });
}
- (BOOL)restoreCameraFocusMode {
    AVCaptureDevice *device = self.cameraFocusDeviceToRestore;
    self.cameraFocusDeviceToRestore = nil;
    if (!device) return YES;
    AVCaptureFocusMode prior = self.cameraFocusModeToRestore;
    if (!SGCameraSupportsFocusMode(device, prior) || ![device lockForConfiguration:NULL]) return NO;
    @try {
        AVCaptureFocusMode current;
        // Only restore a mode this action can have left on the camera.
        if (SGReadCameraFocusMode(device, &current) && current != prior &&
            (current == AVCaptureFocusModeAutoFocus || current == AVCaptureFocusModeLocked)) device.focusMode = prior;
    } @catch (__unused NSException *exception) {
        return NO;
    } @finally {
        [device unlockForConfiguration];
    }
    return YES;
}
- (void)startCameraPreviewWithSession:(AVCaptureSession *)session device:(AVCaptureDevice *)device layer:(AVCaptureVideoPreviewLayer *)layer
                          videoOutput:(AVCaptureOutput *)videoOutput generation:(NSUInteger)generation {
    if (!layer) {
        [self show:@"Error" value:SGL(@"This reading method is not available.")];
        [self stopOnMainForGeneration:generation];
        return;
    }
    self.captureSession = session;
    [self observeCaptureErrorsForSession:session generation:generation stopOnError:NO];
    // The layer backs a UIView. Attach it on the main queue before starting the graph.
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (self.running && self.generation == generation) layer.session = session;
    });
    if (!self.running || self.generation != generation) return;
    SGCameraDeviceObserver *deviceObserver = [[SGCameraDeviceObserver alloc] initWithCamera:device];
    self.cameraDeviceObserver = deviceObserver;
    [session startRunning];
    if (!self.running || self.generation != generation) return;
    BOOL sceneMonitoring = [self startCameraSceneMonitoring:device generation:generation];
    BOOL focusOnce = [self.identifier isEqualToString:@"camera-preview"] && session.running &&
        SGCameraSupportsFocusMode(device, AVCaptureFocusModeAutoFocus);
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        SGProbe *active = weakSelf;
        if (!active.running || active.generation != generation) return;
        if (focusOnce) active.cameraFocusOnceAction = ^{
            [weakSelf requestCameraFocusWithSession:session device:device generation:generation];
        };
        [active show:@"Scene change notices" value:sceneMonitoring ? [@(active.cameraSceneChangeCount) stringValue] :
            SGL(@"Could not enable scene change monitoring.")];
        [active startTimer:^{
            SGProbe *probe = weakSelf;
            [probe readCameraPreviewWithSession:session device:device layer:layer deviceObserver:deviceObserver];
            if (videoOutput) {
                AVCaptureConnection *connection = [videoOutput connectionWithMediaType:AVMediaTypeVideo];
                NSString *state = SGL(!connection ? @"No connection" :
                    (connection.active && connection.enabled ? @"Connection active" : @"Connection inactive"));
                if (![probe.values[@"Video connection"] isEqualToString:state]) [probe show:@"Video connection" value:state];
                [probe readDirectVideoCounts];
            }
        }];
    });
}
- (void)readCameraPreviewWithSession:(AVCaptureSession *)session device:(AVCaptureDevice *)device
                               layer:(AVCaptureVideoPreviewLayer *)layer deviceObserver:(SGCameraDeviceObserver *)deviceObserver {
    SEL selector = NSSelectorFromString(@"isPreviewing");
    IMP getter = SGTypedProbeMethod(object_getClass(layer), selector, @encode(BOOL), 0, NULL);
    Class deviceClass = object_getClass(device);
    NSString *unavailable = SGL(@"This reading method is not available.");
    SEL meterSelector = @selector(exposureTargetOffset);
    IMP meterGetter = SGTypedProbeMethod(deviceClass, meterSelector, @encode(float), 0, NULL);
    SEL isoSelector = @selector(ISO);
    IMP isoGetter = SGTypedProbeMethod(deviceClass, isoSelector, @encode(float), 0, NULL);
    SEL durationSelector = @selector(exposureDuration);
    IMP durationGetter = SGTypedProbeMethod(deviceClass, durationSelector, @encode(CMTime), 0, NULL);
    SEL lensSelector = @selector(lensPosition);
    IMP lensGetter = SGTypedProbeMethod(deviceClass, lensSelector, @encode(float), 0, NULL);
    AVCaptureFocusMode focusMode;
    BOOL hasFocusMode = SGReadCameraFocusMode(device, &focusMode);
    NSString *durationText = unavailable;
    if (durationGetter) {
        CMTime duration = ((CMTime (*)(id, SEL))durationGetter)(device, durationSelector);
        durationText = CMTIME_IS_NUMERIC(duration) ? [NSString stringWithFormat:@"%.6f s", CMTimeGetSeconds(duration)] : SGL(@"No value");
    }
    AVCaptureConnection *connection = layer.connection;
    BOOL sessionRunning = session.running;
    BOOL showingVideo = getter && ((BOOL (*)(id, SEL))getter)(layer, selector);
    if (self.presentationUpdated) {
        BOOL active = connection.active && connection.enabled;
        NSMutableDictionary<NSString *, id> *sample = [@{
            @"attached": @(layer.session == session), @"sessionRunning": @(sessionRunning), @"connectionActive": @(active),
            @"previewing": @(getter ? showingVideo : sessionRunning && active), @"verified": @(getter != NULL)} mutableCopy];
        CMFormatDescriptionRef format = connection.inputPorts.firstObject.formatDescription;
        if (format && CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video) {
            CGSize size = CMVideoFormatDescriptionGetPresentationDimensions(format, YES, YES);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            if (connection.supportsVideoOrientation) {
                AVCaptureVideoOrientation orientation = connection.videoOrientation;
                BOOL portrait = orientation == AVCaptureVideoOrientationPortrait || orientation == AVCaptureVideoOrientationPortraitUpsideDown;
                if (portrait != (size.height > size.width)) size = CGSizeMake(size.height, size.width);
            }
#pragma clang diagnostic pop
            if (size.width > 0 && size.height > 0) {
                sample[@"width"] = @(size.width);
                sample[@"height"] = @(size.height);
            }
        }
        [self presentSample:[sample copy]];
    }
    NSString *connectionState = connection ? [NSString stringWithFormat:SGL(@"%@, %@"),
        SGL(connection.active ? @"Connection active" : @"Connection inactive"), SGL(connection.enabled ? @"Enabled" : @"Disabled")] : SGL(@"No connection");
    NSMutableDictionary<NSString *, NSString *> *readings = [@{
        @"Preview session running": SGL(sessionRunning ? @"Yes" : @"No"),
        @"Preview connection": connectionState,
        @"Exposure offset": meterGetter ? [NSString stringWithFormat:@"%.2f EV", ((float (*)(id, SEL))meterGetter)(device, meterSelector)] : unavailable,
        @"ISO": isoGetter ? [NSString stringWithFormat:@"%.1f", ((float (*)(id, SEL))isoGetter)(device, isoSelector)] : unavailable,
        @"Exposure duration": durationText,
        @"Lens position": lensGetter ? [NSString stringWithFormat:@"%.3f", ((float (*)(id, SEL))lensGetter)(device, lensSelector)] : unavailable,
        @"Focus mode": hasFocusMode ? SGCameraFocusModeText(focusMode) : unavailable,
        @"One-shot focus locks": hasFocusMode ? [deviceObserver oneShotFocusLocks] : unavailable,
        @"White balance (RGB)": SGCameraWhiteBalanceReading(deviceClass, device, @selector(deviceWhiteBalanceGains)),
        @"Scene white balance (RGB)": SGCameraWhiteBalanceReading(deviceClass, device, @selector(grayWorldDeviceWhiteBalanceGains)),
        @"Camera reading changes": [deviceObserver countsText],
        @"Preview is showing video": getter ? SGL(showingVideo ? @"Yes" : @"No") : unavailable
    } mutableCopy];
    [deviceObserver readAdjustmentsInto:readings];
    BOOL changed = NO;
    for (NSString *key in readings) {
        if ([self.values[key] isEqualToString:readings[key]]) continue;
        self.values[key] = readings[key];
        changed = YES;
    }
    if (changed && self.updated) self.updated([self.values copy]);
}
- (void)startCameraMovieForGeneration:(NSUInteger)generation {
    NSURL *temporary = [NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES];
    NSURL *directory = [temporary URLByAppendingPathComponent:[NSString stringWithFormat:@"movie-%@", NSUUID.UUID.UUIDString] isDirectory:YES];
    NSError *error = nil;
    if (![NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions: @0700} error:&error]) {
        [self error:error];
        [self stopOnMainForGeneration:generation];
        return;
    }
    AVCaptureSession *session = [AVCaptureSession new];
    session.automaticallyConfiguresApplicationAudioSession = NO;
    AVCaptureMovieFileOutput *output = [AVCaptureMovieFileOutput new];
    output.maxRecordedDuration = CMTimeMake(2, 1);
    output.maxRecordedFileSize = 8 * 1024 * 1024;
    SGMovieRecording *recording = [SGMovieRecording new];
    recording.output = output;
    recording.queue = self.captureQueue;
    recording.directory = directory;
    recording.file = [directory URLByAppendingPathComponent:@"clip.mov" isDirectory:NO];
    __weak typeof(self) weakSelf = self;
    recording.report = ^(NSString *key, NSString *value) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGProbe *probe = weakSelf;
            if (probe.running && probe.generation == generation) [probe show:key value:value];
        });
    };
    recording.completed = ^{ [weakSelf stopOnMainForGeneration:generation]; };
    self.captureSession = session;
    self.movieRecording = recording;
    [self observeCaptureErrorsForSession:session generation:generation stopOnError:NO];
    @try {
        AVCaptureDevice *device = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
        AVCaptureDeviceInput *input = device ? [AVCaptureDeviceInput deviceInputWithDevice:device error:&error] : nil;
        if (input && [session canAddInput:input]) [session addInput:input];
        else recording.report(@"Movie session error", error ? SGMovieErrorText(error) :
            SGL(device ? @"This input cannot be opened." : @"No camera is available."));
        if ([session canAddOutput:output]) [session addOutput:output];
        else recording.report(@"Movie session error", SGL(@"The movie output could not be added."));
        [session startRunning];
    } @catch (NSException *exception) {
        recording.report(@"Movie session error", [NSString stringWithFormat:@"%@: %@", exception.name, exception.reason ?: exception.name]);
    }
    if (!self.running || self.generation != generation) { [recording finish]; return; }
    recording.report(@"Movie session running", SGL(session.running ? @"Yes" : @"No"));
    [recording start];
}
- (void)startLivePhotoForGeneration:(NSUInteger)generation {
    if (![self readCameraAndMicrophonePermissions]) {
        [self show:@"Error" value:SGL(@"Allow camera and microphone access before starting this check.")];
        [self stopOnMainForGeneration:generation];
        return;
    }
    AVCaptureSession *session = [AVCaptureSession new];
    AVCapturePhotoOutput *output = [AVCapturePhotoOutput new];
    SGLivePhotoCapture *capture = [SGLivePhotoCapture new];
    capture.session = session;
    capture.output = output;
    capture.queue = self.captureQueue;
    __weak typeof(self) weakSelf = self;
    capture.report = ^(NSString *key, NSString *value) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGProbe *probe = weakSelf;
            if (probe.running && probe.generation == generation) [probe show:key value:value];
        });
    };
    capture.completed = ^{ [weakSelf stopOnMainForGeneration:generation]; };
    self.livePhotoCapture = capture;
    [self observeCaptureErrorsForSession:session generation:generation stopOnError:NO];
    @try {
        if ([session canSetSessionPreset:AVCaptureSessionPresetPhoto]) session.sessionPreset = AVCaptureSessionPresetPhoto;
        for (AVMediaType mediaType in @[AVMediaTypeVideo, AVMediaTypeAudio]) {
            NSError *error = nil;
            AVCaptureDevice *device = [AVCaptureDevice defaultDeviceWithMediaType:mediaType];
            AVCaptureDeviceInput *input = device ? [AVCaptureDeviceInput deviceInputWithDevice:device error:&error] : nil;
            if (!input || ![session canAddInput:input]) {
                capture.report(@"Error", error ? SGMovieErrorText(error) : SGL([mediaType isEqualToString:AVMediaTypeVideo] ?
                    @"The camera could not be opened." : @"The microphone could not be opened."));
                [capture finish];
                return;
            }
            [session addInput:input];
        }
        if (![session canAddOutput:output]) {
            capture.report(@"Error", SGL(@"The camera could not be prepared for this photo."));
            [capture finish];
            return;
        }
        [session addOutput:output];
        capture.report(@"Available", SGL(output.livePhotoCaptureSupported ? @"Yes" : @"No"));
        if (!output.livePhotoCaptureSupported) { [capture finish]; return; }
        output.livePhotoCaptureEnabled = YES;
        if (!self.running || self.generation != generation) { [capture finish]; return; }
        [session startRunning];
        capture.report(@"Started", SGL(session.running ? @"Yes" : @"No"));
        if (!self.running || self.generation != generation) { [capture finish]; return; }
        if (!session.running || !output.livePhotoCaptureEnabled || output.livePhotoCaptureSuspended) {
            capture.report(@"Error", SGL(@"The camera could not be prepared for this photo."));
            [capture finish];
            return;
        }
        NSURL *temporary = [NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES];
        NSURL *directory = [temporary URLByAppendingPathComponent:[NSString stringWithFormat:@"live-photo-%@", NSUUID.UUID.UUIDString] isDirectory:YES];
        NSError *error = nil;
        if (![NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions: @0700} error:&error]) {
            capture.report(@"Error", SGMovieErrorText(error));
            [capture finish];
            return;
        }
        capture.directory = directory;
        capture.file = [directory URLByAppendingPathComponent:@"clip.mov" isDirectory:NO];
        AVCapturePhotoSettings *settings = [AVCapturePhotoSettings photoSettings];
        settings.livePhotoMovieFileURL = capture.file;
        if (!self.running || self.generation != generation) { [capture finish]; return; }
        [capture submitWithSettings:settings];
    } @catch (NSException *exception) {
        capture.report(@"Error", [NSString stringWithFormat:@"%@: %@", exception.name, exception.reason ?: exception.name]);
        [capture finish];
    }
}
- (BOOL)configurePhotoMatteOutput:(AVCapturePhotoOutput *)output settings:(AVCapturePhotoSettings *)settings generation:(NSUInteger)generation {
    Class outputClass = object_getClass(output), settingsClass = object_getClass(settings);
    const char *flagArgument[] = {@encode(BOOL)};
    SEL depthSupport = @selector(isDepthDataDeliverySupported);
    SEL portraitSupport = @selector(isPortraitEffectsMatteDeliverySupported);
    SEL enableDepth = @selector(setDepthDataDeliveryEnabled:);
    SEL enablePortrait = @selector(setPortraitEffectsMatteDeliveryEnabled:);
    SEL embedDepth = @selector(setEmbedsDepthDataInPhoto:);
    SEL embedPortrait = @selector(setEmbedsPortraitEffectsMatteInPhoto:);
    IMP depth = SGTypedProbeMethod(outputClass, depthSupport, @encode(BOOL), 0, NULL);
    IMP portrait = SGTypedProbeMethod(outputClass, portraitSupport, @encode(BOOL), 0, NULL);
    IMP outputDepth = SGTypedProbeMethod(outputClass, enableDepth, @encode(void), 1, flagArgument);
    IMP outputPortrait = SGTypedProbeMethod(outputClass, enablePortrait, @encode(void), 1, flagArgument);
    IMP requestDepth = SGTypedProbeMethod(settingsClass, enableDepth, @encode(void), 1, flagArgument);
    IMP requestPortrait = SGTypedProbeMethod(settingsClass, enablePortrait, @encode(void), 1, flagArgument);
    IMP requestEmbedDepth = SGTypedProbeMethod(settingsClass, embedDepth, @encode(void), 1, flagArgument);
    IMP requestEmbedPortrait = SGTypedProbeMethod(settingsClass, embedPortrait, @encode(void), 1, flagArgument);
    BOOL wantsDepth = depth && outputDepth && requestDepth && requestEmbedDepth &&
        ((BOOL (*)(id, SEL))depth)(output, depthSupport);
    if (wantsDepth) {
        ((void (*)(id, SEL, BOOL))outputDepth)(output, enableDepth, YES);
        ((void (*)(id, SEL, BOOL))requestDepth)(settings, enableDepth, YES);
        ((void (*)(id, SEL, BOOL))requestEmbedDepth)(settings, embedDepth, NO);
    }
    BOOL wantsPortrait = wantsDepth && portrait && outputPortrait && requestPortrait && requestEmbedPortrait &&
        ((BOOL (*)(id, SEL))portrait)(output, portraitSupport);
    if (wantsPortrait) {
        ((void (*)(id, SEL, BOOL))outputPortrait)(output, enablePortrait, YES);
        ((void (*)(id, SEL, BOOL))requestPortrait)(settings, enablePortrait, YES);
        ((void (*)(id, SEL, BOOL))requestEmbedPortrait)(settings, embedPortrait, NO);
    }

    const char *typesArgument[] = {@encode(id)};
    SEL availableTypes = @selector(availableSemanticSegmentationMatteTypes);
    SEL enableTypes = @selector(setEnabledSemanticSegmentationMatteTypes:);
    SEL embedTypes = @selector(setEmbedsSemanticSegmentationMattesInPhoto:);
    IMP available = SGTypedProbeMethod(outputClass, availableTypes, @encode(id), 0, NULL);
    IMP outputTypes = SGTypedProbeMethod(outputClass, enableTypes, @encode(void), 1, typesArgument);
    IMP requestTypes = SGTypedProbeMethod(settingsClass, enableTypes, @encode(void), 1, typesArgument);
    IMP requestEmbedTypes = SGTypedProbeMethod(settingsClass, embedTypes, @encode(void), 1, flagArgument);
    NSArray<NSString *> *types = available && outputTypes && requestTypes && requestEmbedTypes ?
        ((id (*)(id, SEL))available)(output, availableTypes) : nil;
    NSMutableArray<NSString *> *labels = [NSMutableArray array];
    if (types.count) {
        ((void (*)(id, SEL, id))outputTypes)(output, enableTypes, types);
        ((void (*)(id, SEL, id))requestTypes)(settings, enableTypes, types);
        ((void (*)(id, SEL, BOOL))requestEmbedTypes)(settings, embedTypes, NO);
        for (NSUInteger i = 0; i < types.count; i++) [labels addObject:SGPhotoMatteLabel(types[i], i)];
    }
    self.photoDepthRequested = wantsDepth;
    self.portraitMatteRequested = wantsPortrait;
    self.semanticMatteTypes = types;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation) return;
        [probe show:@"Photo depth requested" value:SGL(wantsDepth ? @"Yes" : @"No")];
        [probe show:@"Portrait mask requested" value:SGL(wantsPortrait ? @"Yes" : @"No")];
        [probe show:@"Segmentation masks requested" value:labels.count ? [labels componentsJoinedByString:@"\n"] : SGL(@"None")];
    });
    return wantsDepth || types.count > 0;
}
- (void)startModernPhotoForGeneration:(NSUInteger)generation {
    BOOL photoMattes = [self isPhotoMatteCheck];
    Class outputClass = NSClassFromString(@"AVCapturePhotoOutput");
    Class settingsClass = NSClassFromString(@"AVCapturePhotoSettings");
    Class photoClass = NSClassFromString(@"AVCapturePhoto");
    Class resolvedClass = NSClassFromString(@"AVCaptureResolvedPhotoSettings");
    Class sessionClass = NSClassFromString(@"AVCaptureSession");
    Class deviceClass = NSClassFromString(@"AVCaptureDevice");
    Class inputClass = NSClassFromString(@"AVCaptureDeviceInput");
    const char *object[] = {@encode(id)};
    const char *capture[] = {@encode(id), @encode(id)};
    const char *inputArguments[] = {@encode(id), @encode(NSError * __autoreleasing *)};
    if (!SGTypedProbeMethod(object_getClass(outputClass), @selector(new), @encode(id), 0, NULL) ||
        !SGTypedProbeMethod(outputClass, @selector(capturePhotoWithSettings:delegate:), @encode(void), 2, capture) ||
        !SGTypedProbeMethod(object_getClass(settingsClass), @selector(photoSettingsWithFormat:), @encode(id), 1, object) ||
        !SGTypedProbeMethod(settingsClass, @selector(uniqueID), @encode(int64_t), 0, NULL) ||
        (!photoMattes && !SGTypedProbeMethod(photoClass, @selector(fileDataRepresentation), @encode(id), 0, NULL)) ||
        !SGTypedProbeMethod(photoClass, @selector(resolvedSettings), @encode(id), 0, NULL) ||
        !SGTypedProbeMethod(resolvedClass, @selector(uniqueID), @encode(int64_t), 0, NULL) ||
        (!photoMattes && !SGTypedProbeMethod(resolvedClass, @selector(photoDimensions), @encode(CMVideoDimensions), 0, NULL)) ||
        !SGTypedProbeMethod(object_getClass(sessionClass), @selector(new), @encode(id), 0, NULL) ||
        !SGTypedProbeMethod(sessionClass, @selector(canAddInput:), @encode(BOOL), 1, object) ||
        !SGTypedProbeMethod(sessionClass, @selector(addInput:), @encode(void), 1, object) ||
        !SGTypedProbeMethod(sessionClass, @selector(canAddOutput:), @encode(BOOL), 1, object) ||
        !SGTypedProbeMethod(sessionClass, @selector(addOutput:), @encode(void), 1, object) ||
        !SGTypedProbeMethod(sessionClass, @selector(startRunning), @encode(void), 0, NULL) ||
        !SGTypedProbeMethod(sessionClass, @selector(stopRunning), @encode(void), 0, NULL) ||
        !SGTypedProbeMethod(sessionClass, @selector(isRunning), @encode(BOOL), 0, NULL) ||
        (!photoMattes && !SGTypedProbeMethod(object_getClass(deviceClass), @selector(defaultDeviceWithMediaType:), @encode(id), 1, object)) ||
        !SGTypedProbeMethod(object_getClass(inputClass), @selector(deviceInputWithDevice:error:), @encode(id), 2, inputArguments)) {
        [self show:@"Error" value:SGL(@"This reading method is not available.")];
        [self stopOnMainForGeneration:generation];
        return;
    }
    AVCapturePhotoOutput *output = [outputClass new];
    AVCapturePhotoSettings *settings = [settingsClass photoSettingsWithFormat:@{AVVideoCodecKey:AVVideoCodecTypeJPEG}];
    if (!output || !settings ||
        !SGTypedProbeMethod(object_getClass(output), @selector(capturePhotoWithSettings:delegate:), @encode(void), 2, capture) ||
        !SGTypedProbeMethod(object_getClass(settings), @selector(uniqueID), @encode(int64_t), 0, NULL)) {
        [self show:@"Error" value:SGL(@"This reading method is not available.")];
        [self stopOnMainForGeneration:generation];
        return;
    }
    AVCaptureSession *session = [sessionClass new];
    AVCaptureDevice *device;
    if (photoMattes) {
        const char *arguments[] = {@encode(id), @encode(id), @encode(AVCaptureDevicePosition)};
        SEL selector = @selector(defaultDeviceWithDeviceType:mediaType:position:);
        IMP front = SGTypedProbeMethod(object_getClass(deviceClass), selector, @encode(id), 3, arguments);
        device = front ? ((id (*)(id, SEL, id, id, AVCaptureDevicePosition))front)(deviceClass, selector,
            AVCaptureDeviceTypeBuiltInTrueDepthCamera, AVMediaTypeVideo, AVCaptureDevicePositionFront) : nil;
        if (!device) {
            [self show:@"Error" value:SGL(front ? @"No front depth camera is available." : @"This reading method is not available.")];
            [self stopOnMainForGeneration:generation];
            return;
        }
    } else {
        device = [deviceClass defaultDeviceWithMediaType:AVMediaTypeVideo];
    }
    NSError *inputError = nil;
    AVCaptureDeviceInput *input = device ? [inputClass deviceInputWithDevice:device error:&inputError] : nil;
    BOOL canAddInput = input && [session canAddInput:input];
    if (canAddInput) [session addInput:input];
    else if (inputError) [self error:inputError];
    else [self show:@"Error" value:SGL(device ? @"This input cannot be opened." : @"No camera is available.")];
    if (photoMattes && [session canSetSessionPreset:AVCaptureSessionPresetPhoto]) session.sessionPreset = AVCaptureSessionPresetPhoto;
    BOOL canAddOutput = [session canAddOutput:output];
    if (canAddOutput) [session addOutput:output];
    else [self show:@"Error" value:SGL(@"The camera could not be prepared for this photo.")];
    if (!self.running || self.generation != generation) return;
    if (photoMattes) {
        if (!canAddInput || !canAddOutput) {
            [self stopOnMainForGeneration:generation];
            return;
        }
        @try {
            BOOL configured = [self configurePhotoMatteOutput:output settings:settings generation:generation];
            if (!self.running || self.generation != generation) return;
            if (!configured) {
                [self show:@"Error" value:SGL(@"This camera does not offer photo depth or masks.")];
                [self stopOnMainForGeneration:generation];
                return;
            }
        } @catch (NSException *exception) {
            if (!self.running || self.generation != generation) return;
            [self show:@"Error" value:exception.reason ?: exception.name];
            [self stopOnMainForGeneration:generation];
            return;
        }
    }
    self.captureSession = session;
    self.photoOutput = output;
    self.photoCaptureGeneration = generation;
    self.photoRequestID = settings.uniqueID;
    self.photoRequestPending = YES;
    int64_t requestID = self.photoRequestID;
    __weak typeof(self) weakSelf = self;
    [self observeCaptureErrorsForSession:session generation:generation stopOnError:NO];
    [session startRunning];
    BOOL started = session.running;
    dispatch_async(dispatch_get_main_queue(), ^{
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation) return;
        [probe show:@"Started" value:SGL(started ? @"Yes" : @"No")];
        [probe show:@"Photo request number" value:[@(requestID) stringValue]];
        [probe show:@"Photo processing" value:SGL(@"Not received")];
        [probe show:@"Photo completion" value:SGL(@"Not received")];
        [probe show:@"Status" value:SGL(@"Waiting for the photo…")];
    });
    if (!self.running || self.generation != generation) return;
    // Submit even when the native setup has no usable input; report its own result.
    @try { [output capturePhotoWithSettings:settings delegate:self]; }
    @catch (NSException *exception) {
        self.photoRequestPending = NO;
        NSString *reason = exception.reason ?: exception.name;
        dispatch_async(dispatch_get_main_queue(), ^{
            SGProbe *probe = weakSelf;
            if (!probe.running || probe.generation != generation) return;
            [probe show:@"Error" value:reason];
            [probe show:@"Status" value:SGL(@"The photo request could not be submitted.")];
        });
    }
}
- (void)startMetadataSession:(AVCaptureSession *)session synchronized:(BOOL)synchronized generation:(NSUInteger)generation {
    BOOL cameraOnly = [self isCameraOnlySynchronization];
    Class metadataClass = NSClassFromString(@"AVCaptureMetadataOutput");
    const char *object[] = {@encode(id)};
    const char *delegateAndQueue[] = {@encode(id), @encode(dispatch_queue_t)};
    SEL setDelegate = @selector(setMetadataObjectsDelegate:queue:);
    SEL availableSelector = @selector(availableMetadataObjectTypes);
    SEL setTypesSelector = @selector(setMetadataObjectTypes:);
    SEL typesSelector = @selector(metadataObjectTypes);
    BOOL canCreateMetadata = SGTypedProbeMethod(object_getClass(metadataClass), @selector(new), @encode(id), 0, NULL) &&
        SGTypedProbeMethod(NSClassFromString(@"AVMetadataObject"), @selector(type), @encode(id), 0, NULL);
    id metadata = canCreateMetadata ? [metadataClass new] : nil;
    Class actualClass = object_getClass(metadata);
    IMP delegateMethod = SGTypedProbeMethod(actualClass, setDelegate, @encode(void), 2, delegateAndQueue);
    IMP availableMethod = SGTypedProbeMethod(actualClass, availableSelector, @encode(id), 0, NULL);
    IMP setTypesMethod = SGTypedProbeMethod(actualClass, setTypesSelector, @encode(void), 1, object);
    IMP typesMethod = SGTypedProbeMethod(actualClass, typesSelector, @encode(id), 0, NULL);
    if (!delegateMethod || !availableMethod || !setTypesMethod || !typesMethod || ![session canAddOutput:metadata]) {
        if (!cameraOnly) {
            [self show:@"Error" value:SGL(@"This reading method is not available.")];
            [self stopOnMainForGeneration:generation];
            return;
        }
        metadata = nil;
    }
    if (metadata) [session addOutput:metadata];
    if (cameraOnly) [self show:@"Detection output" value:SGL(metadata ? @"Added to the capture session." : @"This reading method is not available.")];
    id video = nil;
    AVCaptureAudioDataOutput *audio = nil;
    id depth = nil;
    id synchronizer = nil;
    IMP synchronizationDelegate = NULL;
    SEL synchronizationSelector = @selector(setDelegate:queue:);
    if (synchronized) {
        Class videoClass = NSClassFromString(@"AVCaptureVideoDataOutput");
        Class synchronizerClass = NSClassFromString(@"AVCaptureDataOutputSynchronizer");
        const char *boolean[] = {@encode(BOOL)};
        if (!SGTypedProbeMethod(object_getClass(videoClass), @selector(new), @encode(id), 0, NULL) ||
            !SGTypedProbeMethod(object_getClass(synchronizerClass), @selector(alloc), @encode(id), 0, NULL) ||
            !SGTypedProbeMethod(synchronizerClass, @selector(initWithDataOutputs:), @encode(id), 1, object) ||
            !SGTypedProbeMethod(NSClassFromString(@"AVCaptureSynchronizedDataCollection"), @selector(synchronizedDataForCaptureOutput:), @encode(id), 1, object) ||
            (metadata && !SGTypedProbeMethod(NSClassFromString(@"AVCaptureSynchronizedMetadataObjectData"), @selector(metadataObjects), @encode(id), 0, NULL)) ||
            !SGTypedProbeMethod(NSClassFromString(@"AVCaptureSynchronizedSampleBufferData"), @selector(sampleBufferWasDropped), @encode(BOOL), 0, NULL)) {
            [self show:@"Error" value:SGL(@"This reading method is not available.")];
            [self stopOnMainForGeneration:generation];
            return;
        }
        video = [videoClass new];
        IMP discard = SGTypedProbeMethod(object_getClass(video), @selector(setAlwaysDiscardsLateVideoFrames:), @encode(void), 1, boolean);
        if (!discard || !SGTypedProbeMethod(object_getClass(video), @selector(setSampleBufferDelegate:queue:), @encode(void), 2, delegateAndQueue) || ![session canAddOutput:video]) {
            [self show:@"Error" value:SGL(@"This reading method is not available.")];
            [self stopOnMainForGeneration:generation];
            return;
        }
        ((void (*)(id, SEL, BOOL))discard)(video, @selector(setAlwaysDiscardsLateVideoFrames:), YES);
        [session addOutput:video];
        NSMutableArray *outputs = [NSMutableArray arrayWithObject:video];
        if (metadata) [outputs addObject:metadata];
        BOOL addDepth = [self.identifier isEqualToString:@"camera-metadata-sync-audio-no-input"];
        if (cameraOnly || addDepth) {
            audio = [AVCaptureAudioDataOutput new];
            if (![session canAddOutput:audio]) {
                [self show:@"Error" value:SGL(@"This reading method is not available.")];
                [self stopOnMainForGeneration:generation];
                return;
            }
            [session addOutput:audio];
            [outputs addObject:audio];
        }
        if (addDepth) {
            Class depthClass = NSClassFromString(@"AVCaptureDepthDataOutput");
            if (SGTypedProbeMethod(object_getClass(depthClass), @selector(new), @encode(id), 0, NULL)) depth = [depthClass new];
            if (!depth) {
                [self show:@"Depth output" value:SGL(@"Depth output is unavailable.")];
            } else if (![session canAddOutput:depth]) {
                [self show:@"Depth output" value:SGL(@"This session did not accept depth output.")];
                depth = nil;
            } else {
                [session addOutput:depth];
                [outputs addObject:depth];
                [self show:@"Depth output" value:SGL(@"Added to the capture session.")];
            }
        }
        @try {
            // A declared init message preserves ARC's init-family ownership rules.
            synchronizer = [[synchronizerClass alloc] initWithDataOutputs:[outputs copy]];
        } @catch (NSException *exception) {
            if (!self.running || self.generation != generation) return;
            [self show:@"Error" value:SGL(@"This camera check could not be prepared.")];
            [self show:@"Error details" value:exception.reason ?: exception.name];
            [self stopOnMainForGeneration:generation];
            return;
        }
        synchronizationDelegate = SGTypedProbeMethod(object_getClass(synchronizer), synchronizationSelector, @encode(void), 2, delegateAndQueue);
        if (!synchronizationDelegate) {
            [self show:@"Error" value:SGL(@"This reading method is not available.")];
            [self stopOnMainForGeneration:generation];
            return;
        }
    }
    // Supported types depend on the connected input, so query after adding outputs.
    NSArray *available = metadata ? ((id (*)(id, SEL))availableMethod)(metadata, availableSelector) : nil;
    if (available.count) ((void (*)(id, SEL, id))setTypesMethod)(metadata, setTypesSelector, available);
    NSArray *subscribed = metadata ? ((id (*)(id, SEL))typesMethod)(metadata, typesSelector) : nil;
    if (!self.running || self.generation != generation) return;
    self.captureSession = session;
    self.metadataOutput = metadata;
    self.metadataVideoOutput = video;
    self.metadataAudioOutput = audio;
    self.metadataDepthOutput = depth;
    self.metadataSynchronizer = synchronizer;
    self.metadataCaptureGeneration = generation;
    self.metadataUpdateCount = 0;
    self.synchronizedGroupQueued = NO;
    self.synchronizedVideoFrameCount = 0;
    self.synchronizedAudioBufferCount = 0;
    self.lastSynchronizedPixelCheck = nil;
    self.lastSynchronizedSoundCheck = nil;
    self.metadataLastDisplayTime = 0;
    self.metadataDisplayScheduled = NO;
    self.metadataPendingDisplay = nil;
    __weak typeof(self) weakSelf = self;
    [self observeCaptureErrorsForSession:session generation:generation stopOnError:YES];
    if (synchronized) {
        ((void (*)(id, SEL, id, dispatch_queue_t))synchronizationDelegate)(synchronizer, synchronizationSelector, self, self.captureQueue);
    } else {
        SEL mediaTypesSelector = NSSelectorFromString(@"connectionMediaTypes");
        IMP mediaTypesMethod = SGTypedProbeMethod(actualClass, mediaTypesSelector, @encode(id), 0, NULL);
        NSArray *mediaTypes = mediaTypesMethod ? ((id (*)(id, SEL))mediaTypesMethod)(metadata, mediaTypesSelector) : nil;
        AVMediaType mediaType = [mediaTypes isKindOfClass:NSArray.class] && mediaTypes.count == 1 ? mediaTypes.firstObject : nil;
        if ([AVMediaTypeMetadataObject isEqual:mediaType] || [AVMediaTypeMetadata isEqual:mediaType])
            self.metadataConnectionMediaType = mediaType;
        ((void (*)(id, SEL, id, dispatch_queue_t))delegateMethod)(metadata, setDelegate, self, self.captureQueue);
    }
    [session startRunning];
    BOOL started = session.running;
    NSString *availableText = available.count ? [available componentsJoinedByString:@"\n"] : SGL(@"None");
    NSString *subscribedText = subscribed.count ? [subscribed componentsJoinedByString:@"\n"] : SGL(@"None");
    dispatch_async(dispatch_get_main_queue(), ^{
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation) return;
        if (metadata) {
            [probe show:@"Available detection types" value:availableText];
            [probe show:@"Subscribed detection types" value:subscribedText];
        }
        [probe show:@"Started" value:SGL(started ? @"Yes" : @"No")];
        [probe show:@"Status" value:SGL(started ? (synchronized ? @"Waiting for a synchronized update…" : @"Waiting for a detection update…") : @"The camera session is not running.")];
    });
}
- (void)metadataUnavailableForGeneration:(NSUInteger)generation {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        SGProbe *probe = weakSelf;
        if (probe.running && probe.generation == generation) [probe readingUnavailable];
    });
}
- (void)displayMetadataObjects:(NSArray *)objects missingEntry:(BOOL)missingEntry outputDetails:(NSDictionary<NSString *, NSString *> *)outputDetails generation:(NSUInteger)generation {
    NSUInteger updates = ++self.metadataUpdateCount;
    NSMutableDictionary<NSString *, NSNumber *> *counts = [NSMutableDictionary dictionary];
    for (id object in objects) {
        IMP typeMethod = SGTypedProbeMethod(object_getClass(object), @selector(type), @encode(id), 0, NULL);
        if (!typeMethod) { [self metadataUnavailableForGeneration:generation]; return; }
        NSString *type = ((id (*)(id, SEL))typeMethod)(object, @selector(type));
        NSString *label = type ?: SGL(@"No value");
        counts[label] = @([counts[label] unsignedIntegerValue] + 1);
    }
    NSMutableArray *typeCounts = [NSMutableArray array];
    for (NSString *type in [[counts allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        [typeCounts addObject:[NSString stringWithFormat:@"%@: %@", type, counts[type]]];
    }
    NSString *typesText = objects ? (typeCounts.count ? [typeCounts componentsJoinedByString:@"\n"] : SGL(@"None")) : SGL(@"No value");
    NSString *countText = objects ? [@(objects.count) stringValue] : SGL(@"No value");
    NSString *value = missingEntry ? SGL(@"No detection data accompanied this update.") :
        (!objects ? SGL(@"No detection list was returned.") : SGL(objects.count ? @"Detection objects were received. Recognized contents were not read." : @"No objects were reported in this update."));
    __weak typeof(self) weakSelf = self;
    // Coalesce display work, retaining only strings and the latest count. A final
    // empty update must still replace an earlier detection after callbacks stop.
    self.metadataPendingDisplay = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            SGProbe *probe = weakSelf;
            if (!probe.running || probe.generation != generation) return;
            [probe show:@"Updates received" value:[@(updates) stringValue]];
            [probe show:@"Objects found" value:countText];
            [probe show:@"Detected types" value:typesText];
            for (NSString *key in outputDetails) [probe show:key value:outputDetails[key]];
            [probe received:value];
            [probe show:@"Status" value:SGL(@"Updates received")];
        });
    };
    if (self.metadataDisplayScheduled) return;
    self.metadataDisplayScheduled = YES;
    NSTimeInterval delay = fmax(0, 0.5 - (NSProcessInfo.processInfo.systemUptime - self.metadataLastDisplayTime));
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), self.captureQueue, ^{
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation) return;
        probe.metadataDisplayScheduled = NO;
        probe.metadataLastDisplayTime = NSProcessInfo.processInfo.systemUptime;
        dispatch_block_t display = probe.metadataPendingDisplay;
        probe.metadataPendingDisplay = nil;
        if (display) display();
    });
}
- (void)captureOutput:(AVCaptureOutput *)output didOutputMetadataObjects:(NSArray<__kindof AVMetadataObject *> *)objects fromConnection:(AVCaptureConnection *)connection {
    NSUInteger generation = self.metadataCaptureGeneration;
    if (!self.running || self.generation != generation || output != self.metadataOutput || self.metadataSynchronizer) return;
    // Observe the mode before display coalescing. An empty native update can occur too.
    SGProbeCameraMode mode = self.metadataUninjected ? SGProbeCameraModeUninjected : SGProbeCameraModeUnknown;
    if (!self.metadataUninjected && !self.firstBlankDetectionUpdate && self.readObjectDetectionCameraMode) {
        mode = self.readObjectDetectionCameraMode();
        self.metadataUninjected = mode == SGProbeCameraModeUninjected;
    }
    AVMediaType mediaType = self.metadataConnectionMediaType;
    AVCaptureConnection *lookedUp = mediaType ? [output connectionWithMediaType:mediaType] : nil;
    if (!self.originalDetectionConnection && (mode == SGProbeCameraModeOriginal || mode == SGProbeCameraModeUninjected) &&
        objects.count && connection && connection == lookedUp && connection.output == output)
        self.originalDetectionConnection = connection;

    NSString *detail = SGL(@"No connection was passed.");
    if (connection) {
        NSArray<AVCaptureInputPort *> *ports = connection.inputPorts;
        NSMutableArray<AVMediaType> *portTypes = [NSMutableArray arrayWithCapacity:ports.count];
        for (AVCaptureInputPort *port in ports) [portTypes addObject:port.mediaType];
        NSArray<AVCaptureConnection *> *connections = output.connections;
        BOOL listed = connections && [connections indexOfObjectIdenticalTo:connection] != NSNotFound;
        detail = [NSString stringWithFormat:SGL(@"Same output: %1$@\nInput ports: %2$@\nListed by the output: %3$@"),
            SGL(connection.output == output ? @"Yes" : @"No"), ports ? [@(ports.count) stringValue] : SGL(@"No value"),
            SGL(listed ? @"Yes" : @"No")];
        NSString *portDetail = [NSString stringWithFormat:SGL(@"Input port types: %1$@\nEnabled: %2$@"),
            ports ? (portTypes.count ? [portTypes componentsJoinedByString:@", "] : SGL(@"None")) : SGL(@"No value"),
            SGL(connection.enabled ? @"Yes" : @"No")];
        detail = [detail stringByAppendingFormat:@"\n%@", portDetail];
    }
    AVCaptureConnection *original = self.originalDetectionConnection;
    NSString *identity = [NSString stringWithFormat:SGL(@"Media type queried: %1$@\nMatches query result: %2$@\nMatches first original detection: %3$@"),
        mediaType ?: SGL(@"No value"), SGL(!lookedUp ? @"No value" : (connection == lookedUp ? @"Yes" : @"No")),
        SGL(!original ? @"Not checked" : (connection == original ? @"Yes" : @"No"))];
    detail = [detail stringByAppendingFormat:@"\n%@", identity];
    if (mode == SGProbeCameraModeBlank) {
        self.firstBlankDetectionUpdate = [NSString stringWithFormat:SGL(@"Update %1$@, detected objects: %2$@\n%3$@"),
            [@(self.metadataUpdateCount + 1) stringValue], objects ? [@(objects.count) stringValue] : SGL(@"No value"), detail];
    }
    NSDictionary *details = self.firstBlankDetectionUpdate ?
        @{@"Detection callback connection": detail, @"First update with blank picture reported": self.firstBlankDetectionUpdate} :
        @{@"Detection callback connection": detail};
    [self displayMetadataObjects:objects missingEntry:NO outputDetails:details generation:generation];
}
- (void)dataOutputSynchronizer:(AVCaptureDataOutputSynchronizer *)synchronizer didOutputSynchronizedDataCollection:(AVCaptureSynchronizedDataCollection *)collection {
    NSUInteger generation = self.metadataCaptureGeneration;
    if (!self.running || self.generation != generation || synchronizer != self.metadataSynchronizer) return;
    const char *object[] = {@encode(id)};
    SEL dataSelector = @selector(synchronizedDataForCaptureOutput:);
    IMP dataMethod = SGTypedProbeMethod(object_getClass(collection), dataSelector, @encode(id), 1, object);
    if (!dataMethod) { [self metadataUnavailableForGeneration:generation]; return; }
    id metadataOutput = self.metadataOutput;
    id metadata = metadataOutput ? ((id (*)(id, SEL, id))dataMethod)(collection, dataSelector, metadataOutput) : nil;
    NSArray *objects = nil;
    if (metadata) {
        IMP objectsMethod = SGTypedProbeMethod(object_getClass(metadata), @selector(metadataObjects), @encode(id), 0, NULL);
        if (!objectsMethod) { [self metadataUnavailableForGeneration:generation]; return; }
        objects = ((id (*)(id, SEL))objectsMethod)(metadata, @selector(metadataObjects));
    }
    id video = ((id (*)(id, SEL, id))dataMethod)(collection, dataSelector, self.metadataVideoOutput);
    NSMutableDictionary<NSString *, NSString *> *outputDetails = [NSMutableDictionary dictionary];
    for (NSString *key in @[@"Video contents", @"Drop reason", @"Video capture time", @"Samples in update", @"Pixel format", @"Image size", @"Black-value sample"])
        outputDetails[key] = SGL(@"No value");
    outputDetails[@"Video delivery"] = SGL(@"No video data accompanied this update.");
    CMTime videoTime = kCMTimeInvalid;
    BOOL hasVideoPixels = NO;
    CMSampleBufferRef videoSample = NULL;
    if (video) {
        Class cls = object_getClass(video);
        IMP dropped = SGTypedProbeMethod(cls, @selector(sampleBufferWasDropped), @encode(BOOL), 0, NULL);
        outputDetails[@"Video delivery"] = dropped ?
            SGL(((BOOL (*)(id, SEL))dropped)(video, @selector(sampleBufferWasDropped)) ? @"Dropped" : @"Received") :
            SGL(@"This reading method is not available.");
        IMP reasonMethod = SGTypedProbeMethod(cls, @selector(droppedReason), @encode(AVCaptureOutputDataDroppedReason), 0, NULL);
        if (reasonMethod) {
            AVCaptureOutputDataDroppedReason reason = ((AVCaptureOutputDataDroppedReason (*)(id, SEL))reasonMethod)(video, @selector(droppedReason));
            switch (reason) {
                case AVCaptureOutputDataDroppedReasonNone: outputDetails[@"Drop reason"] = SGL(@"None"); break;
                case AVCaptureOutputDataDroppedReasonLateData: outputDetails[@"Drop reason"] = SGL(@"Delivery was too late."); break;
                case AVCaptureOutputDataDroppedReasonOutOfBuffers: outputDetails[@"Drop reason"] = SGL(@"No free capture buffers."); break;
                case AVCaptureOutputDataDroppedReasonDiscontinuity: outputDetails[@"Drop reason"] = SGL(@"Capture was interrupted."); break;
                default: outputDetails[@"Drop reason"] = [NSString stringWithFormat:SGL(@"Other reason (%ld)"), (long)reason]; break;
            }
        } else outputDetails[@"Drop reason"] = SGL(@"This reading method is not available.");
        if (SGReadSynchronizedTime(video, &videoTime)) {
            outputDetails[@"Video capture time"] = CMTIME_IS_NUMERIC(videoTime) ?
                [NSString stringWithFormat:@"%.6f s", CMTimeGetSeconds(videoTime)] : SGL(@"No numeric capture time was returned.");
        } else outputDetails[@"Video capture time"] = SGL(@"This reading method is not available.");
        IMP videoSampleMethod = SGTypedProbeMethod(cls, @selector(sampleBuffer), @encode(CMSampleBufferRef), 0, NULL);
        if (videoSampleMethod) {
            videoSample = ((CMSampleBufferRef (*)(id, SEL))videoSampleMethod)(video, @selector(sampleBuffer));
            if (videoSample) {
                outputDetails[@"Samples in update"] = [@(CMSampleBufferGetNumSamples(videoSample)) stringValue];
                CVPixelBufferRef image = CMSampleBufferGetImageBuffer(videoSample);
                if (image) {
                    hasVideoPixels = YES;
                    outputDetails[@"Video contents"] = SGL(@"Image pixels were returned.");
                    outputDetails[@"Pixel format"] = SGPixelFormatText(CVPixelBufferGetPixelFormatType(image));
                    outputDetails[@"Image size"] = [NSString stringWithFormat:@"%lu × %lu", (unsigned long)CVPixelBufferGetWidth(image), (unsigned long)CVPixelBufferGetHeight(image)];
                    outputDetails[@"Black-value sample"] = SGBlackSampleText(image);
                } else {
                    outputDetails[@"Video contents"] = SGL(@"A sample was returned without image pixels.");
                    outputDetails[@"Black-value sample"] = SGL(@"No image pixels to check.");
                    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(videoSample);
                    if (format && CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video) {
                        outputDetails[@"Pixel format"] = SGPixelFormatText(CMFormatDescriptionGetMediaSubType(format));
                        CMVideoDimensions dimensions = CMVideoFormatDescriptionGetDimensions(format);
                        outputDetails[@"Image size"] = [NSString stringWithFormat:@"%d × %d", dimensions.width, dimensions.height];
                    }
                }
            } else outputDetails[@"Video contents"] = SGL(@"Unexpected empty sample: this video entry must include a sample.");
        } else outputDetails[@"Video contents"] = SGL(@"This reading method is not available.");
    }
    BOOL hasAudioSamples = NO;
    CMSampleBufferRef audioSample = NULL;
    id audio = nil;
    if (self.metadataAudioOutput) {
        audio = ((id (*)(id, SEL, id))dataMethod)(collection, dataSelector, self.metadataAudioOutput);
        CMTime audioTime = kCMTimeInvalid, detectionTime = kCMTimeInvalid;
        hasAudioSamples = SGDescribeSynchronizedAudio(audio, &audioTime, &audioSample, outputDetails);
        if ([self isCameraOnlySynchronization]) {
            if (hasVideoPixels) {
                self.synchronizedVideoFrameCount++;
                self.lastSynchronizedPixelCheck = outputDetails[@"Black-value sample"];
            }
            if (hasAudioSamples) {
                self.synchronizedAudioBufferCount++;
                self.lastSynchronizedSoundCheck = outputDetails[@"Audio silence check"];
            }
            [outputDetails removeObjectsForKeys:@[@"Black-value sample", @"Audio silence check"]];
            outputDetails[@"Video frames received"] = [@(self.synchronizedVideoFrameCount) stringValue];
            outputDetails[@"Audio buffers received"] = [@(self.synchronizedAudioBufferCount) stringValue];
            outputDetails[@"Last pixel check"] = self.lastSynchronizedPixelCheck ?: SGL(@"No value");
            outputDetails[@"Last sound check"] = self.lastSynchronizedSoundCheck ?: SGL(@"No value");
        }
        if (metadataOutput) {
            SGReadSynchronizedTime(metadata, &detectionTime);
            outputDetails[@"Synchronized timestamps"] = SGSynchronizedTimestampComparison(videoTime, audioTime, detectionTime);
        }
        IMP countMethod = SGTypedProbeMethod(object_getClass(collection), @selector(count), @encode(NSUInteger), 0, NULL);
        outputDetails[@"Entries in update"] = countMethod ?
            [@(((NSUInteger (*)(id, SEL))countMethod)(collection, @selector(count))) stringValue] : SGL(@"This reading method is not available.");
    }
    if (self.metadataDepthOutput) {
        id depth = ((id (*)(id, SEL, id))dataMethod)(collection, dataSelector, self.metadataDepthOutput);
        outputDetails[@"Depth delivery"] = SGL(depth ? @"This update includes a depth entry." : @"No depth entry accompanied this update.");
    }
    if (!self.synchronizedGroupQueued && (hasVideoPixels || hasAudioSamples || objects.count) &&
        ([self isCameraOnlySynchronization] || [self.identifier isEqualToString:@"camera-metadata-sync"])) {
        self.synchronizedGroupQueued = YES;
        NSMutableDictionary *outputs = [NSMutableDictionary dictionary];
        outputs[@"Video delivery"] = self.metadataVideoOutput;
        outputs[@"Audio delivery"] = self.metadataAudioOutput;
        outputs[@"Detection entry"] = metadataOutput;
        outputs[@"Depth delivery"] = self.metadataDepthOutput;
        NSMutableDictionary *group = [@{@"collection": collection, @"outputs": [outputs copy]} mutableCopy];
        group[@"videoEntry"] = video;
        group[@"audioEntry"] = audio;
        // The callback lends its buffers. Transfer one retain per saved buffer to the group.
        if (videoSample) group[@"videoSample"] = CFBridgingRelease(CFRetain(videoSample));
        if (audioSample) group[@"audioSample"] = CFBridgingRelease(CFRetain(audioSample));
        __weak SGProbe *weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            SGProbe *probe = weakSelf;
            if (!probe.running || probe.generation != generation) return;
            probe.savedSynchronizedGroup = group;
            [probe show:@"Saved sample" value:SGL(@"A sample is ready to read again.")];
        });
    }
    [self displayMetadataObjects:objects missingEntry:!metadata outputDetails:[outputDetails copy] generation:generation];
}
- (void)captureLegacyPhoto:(id)output generation:(NSUInteger)generation {
    Class cls = object_getClass(output);
    const char *object[] = {@encode(id)};
    const char *capture[] = {@encode(id), "@?"};
    const char *sample[] = {@encode(CMSampleBufferRef)};
    SEL connectionSelector = @selector(connectionWithMediaType:);
    SEL captureSelector = NSSelectorFromString(@"captureStillImageAsynchronouslyFromConnection:completionHandler:");
    SEL jpegSelector = NSSelectorFromString(@"jpegStillImageNSDataRepresentation:");
    IMP connectionMethod = SGTypedProbeMethod(cls, connectionSelector, @encode(id), 1, object);
    IMP captureMethod = SGTypedProbeMethod(cls, captureSelector, @encode(void), 2, capture);
    IMP jpegMethod = SGTypedProbeMethod(object_getClass(cls), jpegSelector, @encode(id), 1, sample);
    if (!connectionMethod || !captureMethod || !jpegMethod) {
        [self show:@"Error" value:SGL(@"This reading method is not available.")];
        [self stopOnMainForGeneration:generation];
        return;
    }
    AVCaptureConnection *connection = ((id (*)(id, SEL, id))connectionMethod)(output, connectionSelector, AVMediaTypeVideo);
    if (!connection) {
        [self show:@"Error" value:SGL(@"No camera connection is available for this photo request.")];
        [self stopOnMainForGeneration:generation];
        return;
    }
    __weak typeof(self) weakSelf = self;
    __weak id weakOutput = output;
    dispatch_async(dispatch_get_main_queue(), ^{
        SGProbe *probe = weakSelf;
        if (probe.running && probe.generation == generation && probe.legacyPhotoOutput == weakOutput) {
            [probe show:@"Status" value:SGL(@"Waiting for the photo…")];
        }
    });
    void (^handler)(CMSampleBufferRef, NSError *) = ^(CMSampleBufferRef image, NSError *error) {
        SGProbe *probe = weakSelf;
        id expectedOutput = weakOutput;
        if (!probe.running || probe.generation != generation || !expectedOutput || probe.legacyPhotoOutput != expectedOutput) return;
        NSString *value;
        NSString *blackSample = nil;
        if (!image) {
            value = SGL(@"No photo was returned.");
        } else {
            CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(image);
            if (!format || CMFormatDescriptionGetMediaType(format) != kCMMediaType_Video ||
                CMFormatDescriptionGetMediaSubType(format) != kCMVideoCodecType_JPEG) {
                value = SGL(@"The returned photo was not in JPEG format.");
            } else {
                // The sample is borrowed for this callback; only formatted text leaves it.
                NSData *data = ((id (*)(id, SEL, CMSampleBufferRef))jpegMethod)(cls, jpegSelector, image);
                if (!data) {
                    value = SGL(@"No JPEG data was returned for this photo.");
                } else {
                    UIImage *decoded = [UIImage imageWithData:data scale:1];
                    if (!decoded.CGImage) {
                        value = SGL(@"The JPEG data could not be read as an image.");
                    } else {
                        blackSample = SGPhotoSampleText(decoded.CGImage, NO, NULL);
                        CMVideoDimensions dimensions = CMVideoFormatDescriptionGetDimensions(format);
                        value = [NSString stringWithFormat:@"%@: %lu %@\n%@: %ld × %ld", SGL(@"Photo size"),
                            (unsigned long)data.length, SGL(@"bytes"), SGL(@"Image size"), (long)dimensions.width, (long)dimensions.height];
                    }
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            SGProbe *current = weakSelf;
            if (!current.running || current.generation != generation || current.legacyPhotoOutput != expectedOutput) return;
            [current error:error];
            if (blackSample) [current show:@"Black-value sample" value:blackSample];
            [current received:value];
            [current show:@"Status" value:SGL(@"Photo request finished.")];
        });
    };
    if (self.running && self.generation == generation && self.legacyPhotoOutput == output) {
        ((void (*)(id, SEL, id, void (^)(CMSampleBufferRef, NSError *)))captureMethod)(output, captureSelector, connection, handler);
    }
}
- (void)captureLegacyBracket:(AVCaptureOutput *)output device:(AVCaptureDevice *)device generation:(NSUInteger)generation {
    SEL captureSelector = sel_registerName("captureStillImageBracketAsynchronouslyFromConnection:withSettingsArray:completionHandler:");
    const char *captureArguments[] = {@encode(id), @encode(id), "@?"};
    IMP capture = SGTypedProbeMethod(object_getClass(output), captureSelector, @encode(void), 3, captureArguments);
    Class settingsClass = NSClassFromString(@"AVCaptureAutoExposureBracketedStillImageSettings");
    SEL factorySelector = sel_registerName("autoExposureSettingsWithExposureTargetBias:");
    const char *factoryArguments[] = {@encode(float)};
    IMP factory = SGTypedProbeMethod(object_getClass(settingsClass), factorySelector, @encode(id), 1, factoryArguments);
    if (!capture || !factory) {
        [self show:@"Error" value:SGL(@"This reading method is not available.")];
        [self stopOnMainForGeneration:generation];
        return;
    }
    AVCaptureConnection *connection = [output connectionWithMediaType:AVMediaTypeVideo];
    if (!connection) {
        [self show:@"Error" value:SGL(@"No camera connection is available for this photo request.")];
        [self stopOnMainForGeneration:generation];
        return;
    }
    float lower = MAX(-1.0f, device.minExposureTargetBias), upper = MIN(1.0f, device.maxExposureTargetBias);
    if (!(lower < upper)) {
        [self show:@"Error" value:SGL(@"This camera could not provide two exposure levels.")];
        [self stopOnMainForGeneration:generation];
        return;
    }

    __weak typeof(self) weakSelf = self;
    __weak AVCaptureOutput *weakOutput = output;
    const NSUInteger requested = 2;
    __block NSUInteger callbacks = 0, photos = 0, errors = 0;
    void (^handler)(CMSampleBufferRef, id, NSError *) = ^(CMSampleBufferRef sample, id setting, NSError *error) {
        SGProbe *probe = weakSelf;
        AVCaptureOutput *expectedOutput = weakOutput;
        if (!probe.running || probe.generation != generation || !expectedOutput || probe.legacyPhotoOutput != expectedOutput) return;
        // Read the borrowed sample here. Only a result and the error cross to the main queue.
        CMFormatDescriptionRef format = sample ? CMSampleBufferGetFormatDescription(sample) : NULL;
        CMBlockBufferRef bytes = sample ? CMSampleBufferGetDataBuffer(sample) : NULL;
        BOOL jpeg = format && CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video &&
            CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_JPEG;
        BOOL photo = jpeg && bytes && CMBlockBufferGetDataLength(bytes) > 0 && CMSampleBufferDataIsReady(sample) && !error;
        NSString *result = SGL(photo ? @"A JPEG photo was received." :
            (!sample ? @"No photo was returned." : (!jpeg ? @"The returned photo was not in JPEG format." : @"No JPEG data was returned for this photo.")));
        dispatch_async(dispatch_get_main_queue(), ^{
            SGProbe *active = weakSelf;
            if (!active.running || active.generation != generation || active.legacyPhotoOutput != expectedOutput) return;
            active.values[@"Photo callbacks"] = [@(++callbacks) stringValue];
            if (photo) photos++;
            if (error) errors++;
            active.values[@"Photos received"] = [@(photos) stringValue];
            active.values[@"Photo callbacks with errors"] = [@(errors) stringValue];
            [active error:error];
            [active received:result];
            if (callbacks == requested) {
                [active stop];
                [active show:@"Status" value:SGL(@"Photo request finished.")];
            }
        });
    };

    @try {
        id (*makeSettings)(id, SEL, float) = (id (*)(id, SEL, float))factory;
        id darker = makeSettings(settingsClass, factorySelector, lower);
        id brighter = makeSettings(settingsClass, factorySelector, upper);
        if (!darker || !brighter) {
            [self show:@"Error" value:SGL(@"The camera could not be prepared for this photo.")];
            [self stopOnMainForGeneration:generation];
            return;
        }
        [self show:@"Photos requested" value:[@(requested) stringValue]];
        [self show:@"Photo callbacks" value:@"0"];
        [self show:@"Photos received" value:@"0"];
        [self show:@"Photo callbacks with errors" value:@"0"];
        [self show:@"Status" value:SGL(@"Waiting for the photos…")];
        if (self.running && self.generation == generation && self.legacyPhotoOutput == output)
            ((void (*)(id, SEL, id, id, void (^)(CMSampleBufferRef, id, NSError *)))capture)(
                output, captureSelector, connection, @[darker, brighter], handler);
    } @catch (NSException *exception) {
        [self show:@"Error" value:exception.reason];
        [self stopOnMainForGeneration:generation];
    }
}
- (void)stopOnMainForGeneration:(NSUInteger)generation {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (weakSelf.generation == generation) [weakSelf stop];
    });
}
- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer fromConnection:(AVCaptureConnection *)connection {
    NSUInteger generation = self.directCaptureGeneration;
    if (output != self.directCaptureOutput || !self.running || self.generation != generation) return;
    NSUInteger count = ++self.directCaptureSampleCount;
    // UI updates are capped independently of the incoming frame rate.
    if (count != 1 && count % 15 != 0) return;
    NSString *reading;
    if ([output isKindOfClass:AVCaptureAudioDataOutput.class]) {
        CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sampleBuffer);
        size_t length = block ? CMBlockBufferGetDataLength(block) : 0;
        char *bytes = NULL;
        size_t contiguous = 0;
        BOOL inspected = block && CMBlockBufferGetDataPointer(block, 0, &contiguous, NULL, &bytes) == kCMBlockBufferNoErr && contiguous == length;
        NSString *zeroText = inspected ? SGL(SGAudioBytesAreZero(bytes, contiguous) ? @"Yes" : @"No") : SGL(@"Not checked");
        reading = [NSString stringWithFormat:@"%@: %lu\n%@: %ld\n%@: %lu\n%@: %@", SGL(@"Updates received"), (unsigned long)count, SGL(@"Samples in update"), (long)CMSampleBufferGetNumSamples(sampleBuffer), SGL(@"Data size"), (unsigned long)length, SGL(@"All bytes zero"), zeroText];
    } else {
        CVPixelBufferRef image = sampleBuffer ? CMSampleBufferGetImageBuffer(sampleBuffer) : NULL;
        reading = image ? [NSString stringWithFormat:@"%@: %zu × %zu\n%@: %@\n%@: %@",
            SGL(@"Image size"), CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image),
            SGL(@"Pixel format"), SGPixelFormatText(CVPixelBufferGetPixelFormatType(image)),
            SGL(@"Black-value sample"), SGBlackSampleText(image)] : SGL(@"A sample was returned without image pixels.");
    }
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (weakSelf.running && weakSelf.generation == generation) [weakSelf received:reading];
    });
}
- (void)captureOutput:(AVCaptureOutput *)output didDropSampleBuffer:(CMSampleBufferRef)sampleBuffer fromConnection:(AVCaptureConnection *)connection {
    NSUInteger generation = self.directCaptureGeneration;
    if (output != self.directCaptureOutput || !self.running || self.generation != generation) return;

    NSUInteger count = ++self.droppedVideoFrameCount;
    // Drop notifications can arrive as often as regular frames.
    if (count != 1 && count % 15 != 0) return;

    CFTypeRef attachment = CMGetAttachment(sampleBuffer, kCMSampleBufferAttachmentKey_DroppedFrameReason, NULL);
    NSString *reason = @"Unknown";
    if (attachment) {
        if (CFEqual(attachment, kCMSampleBufferDroppedFrameReason_FrameWasLate)) reason = @"Frame arrived too late";
        else if (CFEqual(attachment, kCMSampleBufferDroppedFrameReason_OutOfBuffers)) reason = @"No free video buffer";
        else if (CFEqual(attachment, kCMSampleBufferDroppedFrameReason_Discontinuity)) reason = @"Video stream was interrupted";
    }
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (weakSelf.running && weakSelf.generation == generation) [weakSelf show:@"Drop reason" value:SGL(reason)];
    });
}
- (void)readPhotoMattes:(AVCapturePhoto *)photo processingError:(NSError *)error generation:(NSUInteger)generation {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSMutableDictionary<NSString *, id> *retained = [NSMutableDictionary dictionary];
    AVDepthData *photoDepth = nil;
    id photoBacking = nil;
    NSString *depthText = nil;
    NSString *processingError = error ? [NSString stringWithFormat:@"%@\n%@ (%ld)", error.localizedDescription, error.domain, (long)error.code] : SGL(@"None");
    if (photo) {
        IMP resolve = SGTypedProbeMethod(object_getClass(photo), @selector(resolvedSettings), @encode(id), 0, NULL);
        id settings = resolve ? ((id (*)(id, SEL))resolve)(photo, @selector(resolvedSettings)) : nil;
        IMP request = SGTypedProbeMethod(object_getClass(settings), @selector(uniqueID), @encode(int64_t), 0, NULL);
        if (!request) {
            [self show:@"Photo processing error" value:processingError];
            [self show:@"Photo processing" value:SGL(resolve && !settings ? @"No photo details were returned." : @"This reading method is not available.")];
            return;
        }
        if (((int64_t (*)(id, SEL))request)(settings, @selector(uniqueID)) != self.photoRequestID) return;
        if (self.photoDepthRequested) {
            BOOL available;
            photoDepth = SGPhotoReadDepth(photo, &available);
            depthText = available ? SGProbeFieldStatus(photoDepth, YES, nil) : SGL(@"This reading method is not available.");
            if (photoDepth) {
                BOOL defined;
                id backing = SGPhotoReadBacking(photo, &defined);
                Class backingClass = objc_lookUpClass("AVCapturePhotoInternal");
                if (backingClass && object_getClass(backing) == backingClass) photoBacking = backing;
            }
        }
        if (self.portraitMatteRequested) {
            SEL selector = @selector(portraitEffectsMatte);
            IMP getter = SGTypedProbeMethod(object_getClass(photo), selector, @encode(id), 0, NULL);
            id matte = getter ? ((id (*)(id, SEL))getter)(photo, selector) : nil;
            NSString *label = SGL(@"Portrait mask");
            BOOL readable = NO;
            NSString *text = getter ? SGPhotoMatteText(matte, &readable) : SGL(@"This reading method is not available.");
            [lines addObject:[NSString stringWithFormat:@"%@\n%@", label, text]];
            if (readable) retained[label] = matte;
        }
        const char *typeArgument[] = {@encode(id)};
        SEL selector = @selector(semanticSegmentationMatteForType:);
        IMP getter = SGTypedProbeMethod(object_getClass(photo), selector, @encode(id), 1, typeArgument);
        [self.semanticMatteTypes enumerateObjectsUsingBlock:^(NSString *type, NSUInteger index, BOOL *stop) {
            id matte = getter ? ((id (*)(id, SEL, id))getter)(photo, selector, type) : nil;
            NSString *label = SGPhotoMatteLabel(type, index);
            BOOL readable = NO;
            NSString *text = getter ? SGPhotoMatteText(matte, &readable) : SGL(@"This reading method is not available.");
            [lines addObject:[NSString stringWithFormat:@"%@\n%@", label, text]];
            if (readable) retained[label] = matte;
        }];
    }
    NSString *processing = SGL(photo ? @"Received" : @"No photo was returned.");
    NSString *summary = lines.count ? [lines componentsJoinedByString:@"\n\n"] : SGL(@"No mask was returned.");
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        SGProbe *probe = weakSelf;
        if (!probe.running || probe.generation != generation) return;
        [probe show:@"Photo processing error" value:processingError];
        [probe show:@"Photo processing" value:processing];
        [probe show:@"Photo masks" value:summary];
        if (depthText) [probe show:@"Depth image" value:depthText];
        if (retained.count && !probe.savedPhotoMattes) probe.savedPhotoMattes = retained;
        if (photoDepth && !probe.savedDepthPhoto) {
            probe.savedDepthPhoto = photo;
            probe.savedPhotoDepth = photoDepth;
            probe.savedPhotoBacking = photoBacking;
        }
        if ([probe hasSavedSample]) {
            [probe show:@"Saved sample" value:SGL(@"A sample is ready to read again.")];
        }
        [probe show:@"Status" value:SGL(@"Photo processing result received.")];
    });
}
- (void)captureOutput:(AVCapturePhotoOutput *)output didFinishProcessingPhoto:(AVCapturePhoto *)photo error:(NSError *)error {
    __weak typeof(self) weakSelf = self;
    // Photo delegates use a framework queue. Serialize this request's state locally.
    dispatch_async(self.captureQueue, ^{
        SGProbe *probe = weakSelf;
        NSUInteger generation = probe.photoCaptureGeneration;
        if (!probe.running || probe.generation != generation || output != probe.photoOutput || !probe.photoRequestPending) return;
        if ([probe isPhotoMatteCheck]) {
            [probe readPhotoMattes:photo processingError:error generation:generation];
            return;
        }
        NSString *value = SGL(@"No photo was returned.");
        NSString *formatText = SGL(@"No value");
        NSString *dataSize = SGL(@"No value");
        NSString *imageSize = SGL(@"No value");
        NSString *reportedSize = SGL(@"No value");
        NSString *blackSample = SGL(@"No image pixels to check.");
        NSString *contents = nil;
        BOOL unavailable = NO;
        if (photo) {
            IMP detailsMethod = SGTypedProbeMethod(object_getClass(photo), @selector(resolvedSettings), @encode(id), 0, NULL);
            IMP dataMethod = SGTypedProbeMethod(object_getClass(photo), @selector(fileDataRepresentation), @encode(id), 0, NULL);
            if (!detailsMethod || !dataMethod) unavailable = YES;
            else {
                id details = ((id (*)(id, SEL))detailsMethod)(photo, @selector(resolvedSettings));
                IMP requestMethod = SGTypedProbeMethod(object_getClass(details), @selector(uniqueID), @encode(int64_t), 0, NULL);
                IMP dimensionsMethod = SGTypedProbeMethod(object_getClass(details), @selector(photoDimensions), @encode(CMVideoDimensions), 0, NULL);
                if (!details) value = SGL(@"No photo details were returned.");
                else if (!requestMethod || !dimensionsMethod) unavailable = YES;
                else {
                    int64_t requestID = ((int64_t (*)(id, SEL))requestMethod)(details, @selector(uniqueID));
                    if (requestID != probe.photoRequestID) return;
                    contents = SGPhotoReadSummary(photo);
                    CMVideoDimensions dimensions = ((CMVideoDimensions (*)(id, SEL))dimensionsMethod)(details, @selector(photoDimensions));
                    reportedSize = [NSString stringWithFormat:@"%ld × %ld", (long)dimensions.width, (long)dimensions.height];
                    NSData *data = ((id (*)(id, SEL))dataMethod)(photo, @selector(fileDataRepresentation));
                    value = SGL(@"No JPEG data was returned for this photo.");
                    if (data) {
                        dataSize = [NSString stringWithFormat:@"%lu %@", (unsigned long)data.length, SGL(@"bytes")];
                        const unsigned char *bytes = data.bytes;
                        BOOL jpeg = data.length >= 3 && bytes[0] == 0xff && bytes[1] == 0xd8 && bytes[2] == 0xff;
                        UIImage *image = jpeg ? [UIImage imageWithData:data scale:1] : nil;
                        CGImageRef decodedImage = image.CGImage;
                        if (!jpeg) {
                            formatText = SGL(@"Not JPEG");
                            value = SGL(@"The returned photo was not in JPEG format.");
                        } else if (!decodedImage) {
                            value = SGL(@"The JPEG data could not be read as an image.");
                        } else {
                            formatText = @"JPEG";
                            blackSample = SGPhotoSampleText(decodedImage, NO, NULL);
                            // Scale 1 yields pixel dimensions, including the image's orientation.
                            imageSize = [NSString stringWithFormat:@"%.0f × %.0f", image.size.width, image.size.height];
                            value = SGL(@"A JPEG photo was received.");
                        }
                    }
                }
            }
        }
        NSString *processingError = error ? [NSString stringWithFormat:@"%@\n%@ (%ld)", error.localizedDescription, error.domain, (long)error.code] : SGL(@"None");
        dispatch_async(dispatch_get_main_queue(), ^{
            SGProbe *current = weakSelf;
            if (!current.running || current.generation != generation) return;
            [current show:@"Photo processing error" value:processingError];
            if (unavailable) { [current readingUnavailable]; return; }
            [current show:@"Photo processing" value:value];
            [current show:@"Photo format" value:formatText];
            [current show:@"Photo size" value:dataSize];
            [current show:@"Image size" value:imageSize];
            [current show:@"Reported image size" value:reportedSize];
            [current show:@"Black-value sample" value:blackSample];
            if (contents) [current show:@"Photo contents" value:contents];
            [current received:value];
            [current show:@"Status" value:SGL(@"Photo processing result received.")];
        });
    });
}
- (void)captureOutput:(AVCapturePhotoOutput *)output didFinishCaptureForResolvedSettings:(AVCaptureResolvedPhotoSettings *)resolvedSettings error:(NSError *)error {
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.captureQueue, ^{
        SGProbe *probe = weakSelf;
        NSUInteger generation = probe.photoCaptureGeneration;
        if (!probe.running || probe.generation != generation || output != probe.photoOutput || !probe.photoRequestPending) return;
        IMP requestMethod = SGTypedProbeMethod(object_getClass(resolvedSettings), @selector(uniqueID), @encode(int64_t), 0, NULL);
        BOOL unavailable = resolvedSettings && !requestMethod;
        if (requestMethod && ((int64_t (*)(id, SEL))requestMethod)(resolvedSettings, @selector(uniqueID)) != probe.photoRequestID) return;
        probe.photoRequestPending = NO;
        NSString *completionError = error ? [NSString stringWithFormat:@"%@\n%@ (%ld)", error.localizedDescription, error.domain, (long)error.code] : SGL(@"None");
        dispatch_async(dispatch_get_main_queue(), ^{
            SGProbe *current = weakSelf;
            if (!current.running || current.generation != generation) return;
            [current show:@"Photo completion error" value:completionError];
            if (unavailable) { [current readingUnavailable]; return; }
            [current show:@"Photo completion" value:SGL(resolvedSettings ? @"Received" : @"No photo details were returned.")];
            if ([current isPhotoMatteCheck]) [current pauseForSavedSample];
            [current show:@"Status" value:SGL(@"Photo request finished.")];
        });
    });
}
- (void)audioRecorderEncodeErrorDidOccur:(AVAudioRecorder *)recorder error:(NSError *)error { if (self.running && recorder == self.recorder) [self error:error]; }
- (void)audioRecorderDidFinishRecording:(AVAudioRecorder *)recorder successfully:(BOOL)flag {
    if (self.running && recorder == self.recorder) [self show:@"Finished" value:SGL(flag ? @"Yes" : @"No")];
}

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    if (central != self.central) return;
    NSArray *names = @[@"Unknown", @"Restarting", @"Not supported", @"Not allowed", @"Off", @"On"];
    NSInteger state = central.state;
    [self show:@"Bluetooth" value:state < (NSInteger)names.count ? SGL(names[state]) : [@(state) stringValue]];
    if (self.running && state == CBManagerStatePoweredOn) [central scanForPeripheralsWithServices:nil options:nil];
}
- (void)centralManager:(CBCentralManager *)central didDiscoverPeripheral:(CBPeripheral *)peripheral advertisementData:(NSDictionary<NSString *, id> *)advertisementData RSSI:(NSNumber *)RSSI {
    if (central != self.central) return;
    NSString *name = peripheral.name ?: advertisementData[CBAdvertisementDataLocalNameKey] ?: SGL(@"Unnamed device");
    [self received:[NSString stringWithFormat:@"%@\n%@: %@ dBm\n%@", name, SGL(@"Signal"), RSSI, peripheral.identifier.UUIDString]];
}
- (void)readWiFi {
    CFArrayRef interfaces = CNCopySupportedInterfaces();
    NSMutableArray<NSString *> *networks = [NSMutableArray array];
    if (interfaces) {
        for (NSString *interface in (__bridge NSArray *)interfaces) {
            NSDictionary *info = CFBridgingRelease(CNCopyCurrentNetworkInfo((__bridge CFStringRef)interface));
            if (info) [networks addObject:[NSString stringWithFormat:@"%@\n%@", info[(__bridge NSString *)kCNNetworkInfoKeySSID] ?: SGL(@"No value"), info[(__bridge NSString *)kCNNetworkInfoKeyBSSID] ?: SGL(@"No value")]];
        }
        CFRelease(interfaces);
    }
    [self received:networks.count ? [networks componentsJoinedByString:@"\n\n"] : SGL(@"No network information was returned.")];
}
- (void)readWiFiNetwork {
    Class networkClass = SGHotspotNetworkClass();
    SEL fetch = NSSelectorFromString(@"fetchCurrentWithCompletionHandler:");
    Method method = networkClass ? class_getClassMethod(networkClass, fetch) : NULL;
    if (!SGHotspotFetchMatches(method)) {
        [self show:@"Value" value:SGL(@"This reading method is not available.")];
        [self stop];
        return;
    }
    NSUInteger generation = self.generation;
    __weak typeof(self) weakSelf = self;
    void (^completion)(id) = ^(id network) {
        if (!weakSelf.running || weakSelf.generation != generation) return;
        if (!network) {
            [weakSelf received:SGL(@"No network information was returned.")];
            return;
        }
        NSArray<NSString *> *names = @[@"SSID", @"BSSID"];
        NSArray<NSString *> *labels = @[@"Network name", @"Access point address"];
        for (NSUInteger i = 0; i < names.count; i++) {
            SEL selector = NSSelectorFromString(names[i]);
            IMP getter = SGHotspotGetter(network, selector, @encode(id));
            if (getter) [weakSelf show:labels[i] value:((id (*)(id, SEL))getter)(network, selector)];
            else [weakSelf show:labels[i] value:SGL(@"This reading method is not available.")];
        }
        SEL security = NSSelectorFromString(@"securityType");
        IMP getter = SGHotspotGetter(network, security, @encode(NSInteger));
        if (getter) {
            NSInteger value = ((NSInteger (*)(id, SEL))getter)(network, security);
            NSArray<NSString *> *types = @[@"Open", @"WEP", @"Personal", @"Enterprise", @"Unknown"];
            [weakSelf show:@"Security" value:value >= 0 && value < (NSInteger)types.count ? SGL(types[value]) : [@(value) stringValue]];
        }
        [weakSelf received:SGL(@"Network information was returned.")];
    };
    // The public API delivers this completion on the application's main queue.
    ((void (*)(id, SEL, void (^)(id)))method_getImplementation(method))(networkClass, fetch, completion);
}

- (void)readCellularDetails {
    if (!self.running) return;
    NSArray<NSArray<NSString *> *> *fields = @[
        @[@"subscriberCellularProvider", @"Carrier — older method"],
        @[@"serviceSubscriberCellularProviders", @"Carriers by line"],
        @[@"currentRadioAccessTechnology", @"Network type — older method"],
        @[@"serviceCurrentRadioAccessTechnology", @"Network types by line"],
        @[@"dataServiceIdentifier", @"Data line"]
    ];
    NSUInteger available = 0;
    for (NSUInteger i = 0; i < fields.count; i++) {
        SEL selector = NSSelectorFromString(fields[i][0]);
        IMP getter = SGTypedProbeMethod(object_getClass(self.cellularInfo), selector, @encode(id), 0, NULL);
        NSString *text = SGL(@"This reading method is not available.");
        if (getter) {
            available++;
            id value = ((id (*)(id, SEL))getter)(self.cellularInfo, selector);
            if (i == 0) text = SGCellularCarrierText(value);
            else if (i == 1 || i == 3) text = SGCellularDictionaryText(value, i == 1);
            else text = value ?: SGL(@"No value");
        }
        [self show:fields[i][1] value:text];
    }
    [self received:SGL(available ? @"Cellular details were read." : @"This reading method is not available.")];
}

- (void)receivedCellularEvent:(NSString *)key value:(NSString *)value generation:(NSUInteger)generation {
    if (![NSThread isMainThread]) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf receivedCellularEvent:key value:value generation:generation]; });
        return;
    }
    if (!self.running || self.generation != generation) return;
    self.sampleCount++;
    [self show:key value:value];
    [self show:@"Updates received" value:[@(self.sampleCount) stringValue]];
    [self readCellularDetails];
}

- (void)startCellular {
    Class cls = SGCellularInfoClass();
    if (!cls) { [self readingUnavailable]; return; }
    self.cellularInfo = [cls new];
    if (!self.cellularInfo) {
        [self show:@"Value" value:SGL(@"No cellular information object was returned.")];
        [self stop];
        return;
    }
    self.cellularObservers = [NSMutableArray array];
    NSUInteger generation = self.generation;
    __weak typeof(self) weakSelf = self;
    NSArray<NSString *> *notifiers = @[@"setSubscriberCellularProviderDidUpdateNotifier:", @"setServiceSubscriberCellularProvidersDidUpdateNotifier:"];
    NSArray<NSString *> *notifierLabels = @[@"Carrier updates — older method", @"Carrier updates"];
    const char *blockArgument[] = {"@?"};
    for (NSUInteger i = 0; i < notifiers.count; i++) {
        SEL selector = NSSelectorFromString(notifiers[i]);
        IMP setter = SGTypedProbeMethod(object_getClass(self.cellularInfo), selector, @encode(void), 1, blockArgument);
        NSString *label = notifierLabels[i];
        if (!setter) { [self show:label value:SGL(@"This reading method is not available.")]; continue; }
        BOOL carrier = i == 0;
        void (^notifier)(id) = ^(id value) {
            if (!weakSelf.running || weakSelf.generation != generation) return;
            [weakSelf receivedCellularEvent:label value:carrier ? SGCellularCarrierText(value) : value generation:generation];
        };
        self.cellularListeners |= i == 0 ? SGCellularLegacyNotifier : SGCellularServiceNotifier;
        [self show:label value:SGL(@"Waiting for an update.")];
        ((void (*)(id, SEL, void (^)(id)))setter)(self.cellularInfo, selector, notifier);
    }
    SEL delegate = NSSelectorFromString(@"setDelegate:");
    const char *delegateArgument[] = {@encode(id)};
    IMP setDelegate = SGTypedProbeMethod(object_getClass(self.cellularInfo), delegate, @encode(void), 1, delegateArgument);
    if (setDelegate) {
        self.cellularDelegate = [SGCellularCheckDelegate new];
        self.cellularDelegate.changed = ^(NSString *identifier) {
            [weakSelf receivedCellularEvent:@"Data line changes" value:identifier generation:generation];
        };
        self.cellularListeners |= SGCellularDataDelegate;
        [self show:@"Data line changes" value:SGL(@"Waiting for an update.")];
        ((void (*)(id, SEL, id))setDelegate)(self.cellularInfo, delegate, self.cellularDelegate);
    } else [self show:@"Data line changes" value:SGL(@"This reading method is not available.")];
    NSArray<NSString *> *notificationSymbols = @[@"CTRadioAccessTechnologyDidChangeNotification", @"CTServiceRadioAccessTechnologyDidChangeNotification"];
    NSArray<NSString *> *notificationLabels = @[@"Network type changes — older method", @"Network type changes"];
    for (NSUInteger i = 0; i < notificationSymbols.count; i++) {
        NSString *name = SGCellularNotificationName(notificationSymbols[i].UTF8String);
        NSString *label = notificationLabels[i];
        if (!name) { [self show:label value:SGL(@"This reading method is not available.")]; continue; }
        [self show:label value:SGL(@"Waiting for an update.")];
        id observer = [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            [weakSelf receivedCellularEvent:label value:note.object ? [note.object description] : SGL(@"An update was received without details.") generation:generation];
        }];
        [self.cellularObservers addObject:observer];
    }
    [self show:@"Updates received" value:@"0"];
    [self readCellularDetails];
}

- (void)stopCellular {
    for (id observer in self.cellularObservers) [NSNotificationCenter.defaultCenter removeObserver:observer];
    self.cellularObservers = nil;
    SGClearCellularListeners(self.cellularInfo, self.cellularListeners);
    self.cellularListeners = 0;
    self.cellularDelegate = nil;
    self.cellularInfo = nil;
}
- (void)startNFC {
    Class sessionClass = NSClassFromString(@"NFCNDEFReaderSession");
    if (!sessionClass || ![sessionClass readingAvailable]) {
        [self show:@"Value" value:SGL(@"Not available on this device.")];
        [self stop];
        return;
    }
    @try {
        self.tagSession = [[sessionClass alloc] initWithDelegate:self queue:dispatch_get_main_queue() invalidateAfterFirstRead:YES];
        self.tagSession.alertMessage = SGL(@"Hold the device near a tag to read it.");
        [self.tagSession beginSession];
    } @catch (NSException *exception) {
        [self show:@"Error" value:exception.reason];
        [self stop];
    }
}
- (void)readerSession:(NFCNDEFReaderSession *)session didDetectNDEFs:(NSArray<NFCNDEFMessage *> *)messages {
    if (session != self.tagSession) return;
    NSMutableArray *values = [NSMutableArray array];
    for (NFCNDEFMessage *message in messages) {
        for (NFCNDEFPayload *record in message.records) {
            NSString *text = [[NSString alloc] initWithData:record.payload encoding:NSUTF8StringEncoding];
            [values addObject:text ?: [NSString stringWithFormat:@"%@: %lu", SGL(@"Data size"), (unsigned long)record.payload.length]];
        }
    }
    [self received:[values componentsJoinedByString:@"\n"]];
}
- (void)readerSession:(NFCNDEFReaderSession *)session didInvalidateWithError:(NSError *)error {
    if (!self.running || session != self.tagSession) return;
    [self error:error];
    [self stop];
}
- (void)readARDepth:(ARFrame *)frame includeImage:(BOOL)includeImage publish:(BOOL)publish {
    if (!publish && self.values[@"First depth capture time"]) return;
    Class frameClass = frame ? object_getClass(frame) : NSClassFromString(@"ARFrame");
    SEL timeSelector = @selector(capturedDepthDataTimestamp);
    IMP timeGetter = SGTypedProbeMethod(frameClass, timeSelector, @encode(NSTimeInterval), 0, NULL);
    NSTimeInterval time = frame && timeGetter ? ((NSTimeInterval (*)(id, SEL))timeGetter)(frame, timeSelector) : 0;

    if (includeImage) {
        SEL depthSelector = @selector(capturedDepthData);
        IMP depthGetter = SGTypedProbeMethod(frameClass, depthSelector, @encode(id), 0, NULL);
        BOOL present = frame && depthGetter && ((id (*)(id, SEL))depthGetter)(frame, depthSelector) != nil;
        // Depth can arrive less often than color. Keep one matching timestamp
        // even when its frame falls between display updates.
        if (present && time > 0 && !self.values[@"First depth capture time"])
            [self show:@"First depth capture time" value:[NSString stringWithFormat:@"%.6f s", time]];
        if (publish) {
            NSString *depth = frame && depthGetter ? SGL(present ? @"Present" : @"Absent") : SGARFrameReadingStatus(depthGetter != NULL);
            [self show:@"Depth image" value:depth];
        }
    }
    if (publish) {
        NSString *value = frame && timeGetter ? [NSString stringWithFormat:@"%.6f s", time] : SGARFrameReadingStatus(timeGetter != NULL);
        [self show:@"Depth capture time" value:value];
    }
}
- (void)readARCurrentFrameStatus {
    ARSession *session = self.arSession;
    if (!self.running || !session || self.arSessionGeneration != self.generation) return;
    NSString *value;
    @try {
        SEL selector = @selector(currentFrame);
        IMP getter = SGTypedProbeMethod(object_getClass(session), selector, @encode(id), 0, NULL);
        value = getter ? SGL(((id (*)(id, SEL))getter)(session, selector) ? @"Present" : @"Absent") :
            SGL(@"This reading method is not available.");
    } @catch (NSException *exception) {
        value = [NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name];
    }
    if (![self.values[@"Current AR frame"] isEqualToString:value]) [self show:@"Current AR frame" value:value];
}
- (void)readAREnvironmentProbes:(ARFrame *)frame {
    NSString *probes = SGL(@"This reading method is not available.");
    NSString *textured = probes;
    @try {
        Class probeClass = NSClassFromString(@"AREnvironmentProbeAnchor");
        SEL anchorsSelector = @selector(anchors);
        SEL textureSelector = @selector(environmentTexture);
        IMP anchorsGetter = SGTypedProbeMethod(object_getClass(frame), anchorsSelector, @encode(id), 0, NULL);
        if (probeClass && anchorsGetter) {
            NSArray<ARAnchor *> *anchors = ((id (*)(id, SEL))anchorsGetter)(frame, anchorsSelector);
            NSUInteger probeCount = 0, texturedCount = 0;
            BOOL texturesAvailable = YES;
            for (ARAnchor *anchor in anchors) {
                if (![anchor isKindOfClass:probeClass]) continue;
                probeCount++;
                IMP getter = SGTypedProbeMethod(object_getClass(anchor), textureSelector, @encode(id), 0, NULL);
                if (!getter) texturesAvailable = NO;
                else if (((id (*)(id, SEL))getter)(anchor, textureSelector)) texturedCount++;
            }
            probes = anchors ? [@(probeCount) stringValue] : SGL(@"No value");
            if (texturesAvailable) textured = anchors ? [@(texturedCount) stringValue] : SGL(@"No value");
        }
    } @catch (NSException *exception) {
        probes = [NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name];
        textured = probes;
    }
    [self show:@"Environment probes" value:probes];
    [self show:@"Probes with a texture" value:textured];
}
static SGARAnchorCounts SGCountARAnchors(NSArray<ARAnchor *> *anchors, NSUUID *marker) {
    SGARAnchorCounts counts = {0};
    Class planeClass = NSClassFromString(@"ARPlaneAnchor");
    for (ARAnchor *anchor in anchors) {
        if ([anchor isKindOfClass:planeClass]) counts.planes++;
        if (marker && [marker isEqual:anchor.identifier]) counts.markers++;
    }
    return counts;
}

static NSString *SGARAnchorEventText(SGARAnchorCounts counts) {
    return [NSString stringWithFormat:@"%@: %lu\n%@: %lu", SGL(@"Planes"), (unsigned long)counts.planes,
        SGL(@"Check markers"), (unsigned long)counts.markers];
}

- (void)resetARAnchorEvents {
    [self.values removeObjectForKey:@"Marker removal"];
    self.arAnchorEvents = (SGARAnchorEventCounts){.events = {{0, 0}}};
    NSUInteger eventCount = self.showsARSurfaceView ? SGARAnchorEventCount : SGARAnchorNodeRequested;
    for (NSUInteger event = 0; event < eventCount; event++)
        self.values[SGARAnchorEventTitles[event]] = SGARAnchorEventText(_arAnchorEvents.events[event]);
}
- (void)addARCheckAnchor {
    Class anchorClass = NSClassFromString(@"ARAnchor");
    const char *arguments[] = {@encode(id)};
    if (SGARNamedAnchorConstructorMatches(anchorClass) &&
        SGTypedProbeMethod(anchorClass, @selector(identifier), @encode(id), 0, NULL) &&
        SGTypedProbeMethod(object_getClass(self.arSession), @selector(addAnchor:), @encode(void), 1, arguments)) {
        ARAnchor *anchor = [(ARAnchor *)[anchorClass alloc] initWithName:@"Reverie Check"
                                                           transform:matrix_identity_float4x4];
        if (anchor) {
            self.arCheckAnchor = anchor;
            self.arCheckAnchorIdentifier = anchor.identifier;
            [self.arSession addAnchor:anchor];
            return;
        }
    }
    [self show:self.showsARSurfaceView ? @"Check markers" : @"App markers in frame" value:SGL(@"This reading method is not available.")];
}
- (BOOL)canRemoveARCheckAnchor {
    const char *arguments[] = {@encode(id)};
    return self.running && self.arSessionGeneration == self.generation && self.arCheckAnchor && self.arCheckAnchorSeen &&
        SGTypedProbeMethod(object_getClass(self.arSession), @selector(removeAnchor:), @encode(void), 1, arguments);
}
- (void)removeARCheckAnchor {
    if (!self.canRemoveARCheckAnchor) return;
    ARAnchor *anchor = self.arCheckAnchor;
    self.arCheckAnchor = nil;
    [self show:@"Marker removal" value:SGL(@"Removal requested")];
    [self.arSession removeAnchor:anchor];
}
- (void)readARCheckAnchors:(ARFrame *)frame {
    NSString *planes = SGL(@"This reading method is not available.");
    NSString *markers = planes;
    NSUUID *identifier = self.arCheckAnchorIdentifier;
    @try {
        if (SGTypedProbeMethod(object_getClass(frame), @selector(anchors), @encode(id), 0, NULL)) {
            NSArray<ARAnchor *> *anchors = frame.anchors;
            if (anchors) {
                SGARAnchorCounts counts = SGCountARAnchors(anchors, identifier);
                if (counts.markers) self.arCheckAnchorSeen = YES;
                planes = [@(counts.planes) stringValue];
                markers = [@(counts.markers) stringValue];
            } else {
                planes = markers = SGL(@"No value");
            }
        }
    } @catch (NSException *exception) {
        planes = markers = [NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name];
    }
    [self show:@"Detected planes" value:planes];
    if (identifier) [self show:@"App markers in frame" value:markers];
}
- (void)recordARAnchorCounts:(SGARAnchorCounts)counts event:(SGARAnchorEvent)event {
    if (!counts.planes && !counts.markers) return;
    if (counts.markers && event == SGARAnchorsAdded) self.arCheckAnchorSeen = YES;
    if (counts.markers && event == SGARAnchorsRemoved) {
        self.arCheckAnchor = nil;
        if (self.values[@"Marker removal"]) self.values[@"Marker removal"] = SGL(@"Removal confirmed");
    }
    SGARAnchorCounts *total = &_arAnchorEvents.events[event];
    BOOL firstEvent = !total->planes && !total->markers;
    total->planes += counts.planes;
    total->markers += counts.markers;
    NSString *title = SGARAnchorEventTitles[event];
    // Subsequent updates refresh with the session frame counts or the view's timer.
    if ((event != SGARAnchorsUpdated && event != SGARAnchorNodeWillUpdate) || firstEvent)
        [self show:title value:SGARAnchorEventText(*total)];
    else if (!self.showsARSurfaceView) self.values[title] = SGARAnchorEventText(*total);
}
- (void)recordARAnchorEvent:(SGARAnchorEvent)event session:(ARSession *)session anchors:(NSArray<ARAnchor *> *)anchors {
    if (![self.identifier isEqualToString:@"ar-anchors"] || !self.running ||
        session != self.arSession || self.arSessionGeneration != self.generation) return;
    [self recordARAnchorCounts:SGCountARAnchors(anchors, self.arCheckAnchorIdentifier) event:event];
}
- (void)session:(ARSession *)session didAddAnchors:(NSArray<ARAnchor *> *)anchors {
    [self recordARAnchorEvent:SGARAnchorsAdded session:session anchors:anchors];
}
- (void)session:(ARSession *)session didUpdateAnchors:(NSArray<ARAnchor *> *)anchors {
    [self recordARAnchorEvent:SGARAnchorsUpdated session:session anchors:anchors];
}
- (void)session:(ARSession *)session didRemoveAnchors:(NSArray<ARAnchor *> *)anchors {
    [self recordARAnchorEvent:SGARAnchorsRemoved session:session anchors:anchors];
}
- (void)recordARViewAnchorEvent:(SGARAnchorEvent)event renderer:(id<SCNSceneRenderer>)renderer anchor:(ARAnchor *)anchor {
    BOOL plane = [anchor isKindOfClass:NSClassFromString(@"ARPlaneAnchor")];
    NSUUID *identifier = plane ? nil : anchor.identifier;
    __weak id<SCNSceneRenderer> weakRenderer = renderer;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        SGProbe *probe = weakSelf;
        id<SCNSceneRenderer> currentRenderer = weakRenderer;
        if (!currentRenderer || !probe.running || probe.arSurfaceView != currentRenderer) return;
        SGARAnchorCounts counts = {.planes = plane, .markers = [probe.arCheckAnchorIdentifier isEqual:identifier]};
        [probe recordARAnchorCounts:counts event:event];
    });
}
- (SCNNode *)renderer:(id<SCNSceneRenderer>)renderer nodeForAnchor:(ARAnchor *)anchor {
    [self recordARViewAnchorEvent:SGARAnchorNodeRequested renderer:renderer anchor:anchor];
    return [NSClassFromString(@"SCNNode") node];
}
- (void)renderer:(id<SCNSceneRenderer>)renderer didAddNode:(SCNNode *)node forAnchor:(ARAnchor *)anchor {
    [self recordARViewAnchorEvent:SGARAnchorsAdded renderer:renderer anchor:anchor];
}
- (void)renderer:(id<SCNSceneRenderer>)renderer willUpdateNode:(SCNNode *)node forAnchor:(ARAnchor *)anchor {
    [self recordARViewAnchorEvent:SGARAnchorNodeWillUpdate renderer:renderer anchor:anchor];
}
- (void)renderer:(id<SCNSceneRenderer>)renderer didUpdateNode:(SCNNode *)node forAnchor:(ARAnchor *)anchor {
    [self recordARViewAnchorEvent:SGARAnchorsUpdated renderer:renderer anchor:anchor];
}
- (void)renderer:(id<SCNSceneRenderer>)renderer didRemoveNode:(SCNNode *)node forAnchor:(ARAnchor *)anchor {
    [self recordARViewAnchorEvent:SGARAnchorsRemoved renderer:renderer anchor:anchor];
}
- (void)renderer:(id<SCNSceneRenderer>)renderer didRenderScene:(SCNScene *)scene atTime:(NSTimeInterval)time {
    __weak id<SCNSceneRenderer> weakRenderer = renderer;
    __weak SCNScene *weakScene = scene;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        SGProbe *probe = weakSelf;
        ARSCNView *view = probe.arSurfaceView;
        if (probe.running && view && weakRenderer == view && weakScene == view.scene) probe.arViewRenderCount++;
    });
}
- (void)publishARViewCounts {
    NSString *title = SGARAnchorEventTitles[SGARAnchorsUpdated];
    NSString *value = SGARAnchorEventText(_arAnchorEvents.events[SGARAnchorsUpdated]);
    NSString *beforeTitle = SGARAnchorEventTitles[SGARAnchorNodeWillUpdate];
    NSString *beforeValue = SGARAnchorEventText(_arAnchorEvents.events[SGARAnchorNodeWillUpdate]);
    BOOL beforeCountChanged = ![self.values[beforeTitle] isEqualToString:beforeValue];
    self.values[beforeTitle] = beforeValue;
    NSString *renderCount = [@(self.arViewRenderCount) stringValue];
    BOOL renderCountChanged = ![self.values[@"Frames rendered"] isEqualToString:renderCount];
    self.values[@"Frames rendered"] = renderCount;
    if (renderCountChanged || beforeCountChanged || ![self.values[title] isEqualToString:value]) [self show:title value:value];
}
- (BOOL)canRequestARWorldMap {
    return [self.identifier isEqualToString:@"ar"] && self.running && self.arSession && !self.arWorldMapPending;
}
- (void)requestARWorldMap {
    if (!self.canRequestARWorldMap) return;
    ARSession *session = self.arSession;
    SEL selector = NSSelectorFromString(@"getCurrentWorldMapWithCompletionHandler:");
    const char *arguments[] = {"@?"};
    IMP request = SGTypedProbeMethod(object_getClass(session), selector, @encode(void), 1, arguments);
    [self.values removeObjectsForKeys:@[@"World map anchors", @"World map feature points", @"World map error"]];
    if (!request) {
        [self show:@"World map" value:SGL(@"This reading method is not available.")];
        return;
    }

    NSUInteger generation = self.arSessionGeneration;
    __weak typeof(self) weakSelf = self;
    self.arWorldMapPending = YES;
    [self show:@"World map" value:SGL(@"Waiting for a world map…")];
    @try {
        void (^completion)(ARWorldMap *, NSError *) = ^(ARWorldMap *map, NSError *error) {
            // This session uses the main delegate queue. Keep only counts and status.
            SGProbe *probe = weakSelf;
            if (!probe.running || probe.generation != generation || !probe.arWorldMapPending) return;
            probe.arWorldMapPending = NO;
            if (map) {
                Class mapClass = object_getClass(map);
                if (SGTypedProbeMethod(mapClass, @selector(anchors), @encode(id), 0, NULL))
                    probe.values[@"World map anchors"] = [@(map.anchors.count) stringValue];
                ARPointCloud *points = SGTypedProbeMethod(mapClass, @selector(rawFeaturePoints), @encode(id), 0, NULL) ? map.rawFeaturePoints : nil;
                if (SGTypedProbeMethod(object_getClass(points), @selector(count), @encode(NSUInteger), 0, NULL))
                    probe.values[@"World map feature points"] = [@(points.count) stringValue];
            }
            if (error) probe.values[@"World map error"] = [NSString stringWithFormat:@"%@\n%@ (%ld)",
                error.localizedDescription, error.domain, (long)error.code];
            [probe show:@"World map" value:SGL(map ? @"Received" : @"Not received")];
        };
        ((void (*)(id, SEL, void (^)(ARWorldMap *, NSError *)))request)(session, selector, completion);
    } @catch (NSException *exception) {
        self.arWorldMapPending = NO;
        self.values[@"World map error"] = exception.reason ?: exception.name;
        [self show:@"World map" value:SGL(@"Not received")];
    }
}
- (BOOL)canRequestARReferenceObject {
    return [self isARReferenceObjectCheck] && self.running && self.arSession && !self.arReferenceObjectPending;
}
- (void)requestARReferenceObject {
    if (!self.canRequestARReferenceObject) return;
    ARSession *session = self.arSession;
    IMP request = SGARReferenceObjectMethod(object_getClass(session));
    [self.values removeObjectsForKeys:@[@"Feature points", @"Reference object error"]];
    if (!request || !SGTypedProbeMethod(object_getClass(session), @selector(currentFrame), @encode(id), 0, NULL)) {
        [self show:@"Reference object" value:SGL(@"This reading method is not available.")];
        return;
    }

    ARFrame *frame = session.currentFrame;
    if (frame && !SGTypedProbeMethod(object_getClass(frame), @selector(camera), @encode(id), 0, NULL)) {
        [self show:@"Reference object" value:SGL(@"This reading method is not available.")];
        return;
    }
    ARCamera *camera = frame.camera;
    if (!camera) {
        [self show:@"Reference object" value:SGL(@"No camera frame yet. Try again when a frame arrives.")];
        return;
    }
    if (!SGARMatrixGetterMatches(object_getClass(camera), @selector(transform))) {
        [self show:@"Reference object" value:SGL(@"This reading method is not available.")];
        return;
    }

    // ARKit's camera looks along negative Z. The range along its axis is 20–50 cm.
    simd_float4x4 transform = camera.transform;
    simd_float3 center = {0.f, 0.f, -0.35f};
    simd_float3 extent = {0.30f, 0.30f, 0.30f};
    NSUInteger generation = self.arSessionGeneration;
    __weak typeof(self) weakSelf = self;
    self.arReferenceObjectPending = YES;
    [self show:@"Reference object" value:SGL(@"Waiting for the scan result…")];
    @try {
        typedef void (^SGARReferenceObjectCompletion)(ARReferenceObject *, NSError *);
        SGARReferenceObjectCompletion completion = ^(ARReferenceObject *object, NSError *error) {
            // This completion runs on the session's main delegate queue.
            SGProbe *probe = weakSelf;
            if (!probe.running || probe.generation != generation || !probe.arReferenceObjectPending) return;
            probe.arReferenceObjectPending = NO;
            if (object) {
                ARPointCloud *points = SGTypedProbeMethod(object_getClass(object), @selector(rawFeaturePoints), @encode(id), 0, NULL) ?
                    object.rawFeaturePoints : nil;
                probe.values[@"Feature points"] = SGTypedProbeMethod(object_getClass(points), @selector(count), @encode(NSUInteger), 0, NULL) ?
                    [@(points.count) stringValue] : SGL(@"No value");
            }
            if (error) probe.values[@"Reference object error"] = [NSString stringWithFormat:@"%@\n%@ (%ld)",
                error.localizedDescription, error.domain, (long)error.code];
            [probe show:@"Reference object" value:SGL(object ? @"Present" : @"Absent")];
        };
        ((void (*)(id, SEL, simd_float4x4, simd_float3, simd_float3, SGARReferenceObjectCompletion))request)(session,
            @selector(createReferenceObjectWithTransform:center:extent:completionHandler:), transform, center, extent, completion);
    } @catch (NSException *exception) {
        self.arReferenceObjectPending = NO;
        self.values[@"Reference object error"] = exception.reason ?: exception.name;
        [self show:@"Reference object" value:SGL(@"Absent")];
    }
}
- (BOOL)canCheckARSurfaces {
    return ([self.identifier isEqualToString:@"ar"] || self.showsARSurfaceView) && self.running && self.arSession;
}
static IMP SGARBooleanSetter(Class cls, SEL selector) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method_getNumberOfArguments(method) != 3) return NULL;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (strcmp(signature.methodReturnType, @encode(void))) return NULL;
    const char *argument = [signature getArgumentTypeAtIndex:2];
    if (!strchr("BcCsSiIlLqQ", argument[0])) return NULL;
    return method_getImplementation(method);
}

static BOOL SGARRenderingMethods(ARSCNView *view, IMP *setPlaying, IMP *setRendersContinuously) {
    if (!view || !setPlaying || !setRendersContinuously) return NO;
    Class cls = object_getClass(view);
    *setPlaying = SGARBooleanSetter(cls, @selector(setPlaying:));
    *setRendersContinuously = SGARBooleanSetter(cls, @selector(setRendersContinuously:));
    return *setPlaying || *setRendersContinuously;
}
- (BOOL)canToggleARRendering {
    IMP setPlaying = NULL, setRendersContinuously = NULL;
    return self.showsARSurfaceView && self.running && SGARRenderingMethods(self.arSurfaceView, &setPlaying, &setRendersContinuously);
}
- (void)toggleARRendering {
    IMP setPlaying = NULL, setRendersContinuously = NULL;
    if (!self.canToggleARRendering || !SGARRenderingMethods(self.arSurfaceView, &setPlaying, &setRendersContinuously)) return;
    BOOL paused = !self.arRenderingPaused;
    SEL playing = @selector(setPlaying:), rendersContinuously = @selector(setRendersContinuously:);
    if (setPlaying) ((void (*)(id, SEL, BOOL))setPlaying)(self.arSurfaceView, playing, !paused);
    if (setRendersContinuously) ((void (*)(id, SEL, BOOL))setRendersContinuously)(self.arSurfaceView, rendersContinuously, !paused);
    self.arRenderingPaused = paused;
    [self show:@"Rendering" value:SGL(paused ? @"Paused" : @"Running")];
    [self sampleARRenderedView];
}
- (void)stopARRaycastCheck {
    self.arSurfaceRequest++;
    id tracked = self.arTrackedRaycast;
    self.arTrackedRaycast = nil;
    if (!tracked) return;
    SEL selector = NSSelectorFromString(@"stopTracking");
    IMP stop = SGTypedProbeMethod(object_getClass(tracked), selector, @encode(void), 0, NULL);
    if (stop) ((void (*)(id, SEL))stop)(tracked, selector);
}
- (void)checkARSurfaces {
    if (!self.canCheckARSurfaces) return;
    if (self.showsARSurfaceView) { [self checkARViewSurfaces]; return; }
    [self stopARRaycastCheck];
    NSString *unavailable = SGL(@"This reading method is not available.");
    self.values[@"Surface hits"] = unavailable;
    self.values[@"Older surface hits"] = unavailable;
    self.values[@"Tracked surfaces"] = unavailable;
    [self.values removeObjectForKey:@"Surface check error"];
    @try {
        ARSession *session = self.arSession;
        Class sessionClass = object_getClass(session);
        SEL current = @selector(currentFrame);
        IMP currentFrame = SGTypedProbeMethod(sessionClass, current, @encode(id), 0, NULL);
        ARFrame *frame = currentFrame ? ((id (*)(id, SEL))currentFrame)(session, current) : nil;
        if (!frame) {
            NSString *status = SGARFrameReadingStatus(currentFrame != NULL);
            self.values[@"Surface hits"] = status;
            self.values[@"Older surface hits"] = status;
            [self show:@"Tracked surfaces" value:status];
            return;
        }

        CGPoint center = CGPointMake(0.5, 0.5);
        Class frameClass = object_getClass(frame);
        SEL legacy = NSSelectorFromString(@"hitTest:types:");
        const char *legacyArguments[] = {@encode(CGPoint), @encode(NSUInteger)};
        IMP hitTest = SGTypedProbeMethod(frameClass, legacy, @encode(id), 2, legacyArguments);
        if (hitTest) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            NSUInteger types = ARHitTestResultTypeEstimatedHorizontalPlane | ARHitTestResultTypeEstimatedVerticalPlane;
#pragma clang diagnostic pop
            self.values[@"Older surface hits"] = SGARSurfaceHitCount(((id (*)(id, SEL, CGPoint, NSUInteger))hitTest)(frame, legacy, center, types));
        }

        SEL makeQuery = NSSelectorFromString(@"raycastQueryFromPoint:allowingTarget:alignment:");
        SEL once = NSSelectorFromString(@"raycast:");
        SEL continuous = NSSelectorFromString(@"trackedRaycast:updateHandler:");
        const char *queryArguments[] = {@encode(CGPoint), @encode(ARRaycastTarget), @encode(ARRaycastTargetAlignment)};
        const char *objectArgument[] = {@encode(id)};
        const char *trackedArguments[] = {@encode(id), "@?"};
        IMP query = SGTypedProbeMethod(frameClass, makeQuery, @encode(id), 3, queryArguments);
        IMP raycast = SGTypedProbeMethod(sessionClass, once, @encode(id), 1, objectArgument);
        IMP track = SGTypedProbeMethod(sessionClass, continuous, @encode(id), 2, trackedArguments);
        if (query) {
            ARRaycastQuery *ray = ((id (*)(id, SEL, CGPoint, ARRaycastTarget, ARRaycastTargetAlignment))query)(frame, makeQuery,
                center, ARRaycastTargetEstimatedPlane, ARRaycastTargetAlignmentAny);
            if (ray) {
                if (self.savedARRaycastQuery != ray) {
                    self.appCreatedARRaycastQuery = nil;
                    [self.values removeObjectForKey:@"App-created ray (origin 1, 2, 3)"];
                }
                self.savedARRaycastQuery = ray;
                self.values[@"Saved sample"] = SGL(@"A sample is ready to read again.");
                self.values[@"Saved ray geometry"] = SGARRayText(ray);
            }
            if (raycast) self.values[@"Surface hits"] = ray ?
                SGARSurfaceHitCount(((id (*)(id, SEL, id))raycast)(session, once, ray)) : SGL(@"No ray was returned.");
            if (track) {
                self.values[@"Tracked surfaces"] = SGL(@"No ray was returned.");
                if (ray) {
                    NSUInteger request = self.arSurfaceRequest;
                    __block NSUInteger updates = 0;
                    __weak typeof(self) weakSelf = self;
                    void (^update)(NSArray *) = ^(NSArray *results) {
                        // This session uses the main delegate queue.
                        SGProbe *probe = weakSelf;
                        if (!probe.running || probe.arSurfaceRequest != request) return;
                        [probe show:@"Tracked surfaces" value:[NSString stringWithFormat:SGL(@"%lu updates, latest hit count %@"),
                            (unsigned long)++updates, SGARSurfaceHitCount(results)]];
                    };
                    self.values[@"Tracked surfaces"] = SGL(@"Waiting for tracked surface updates…");
                    self.arTrackedRaycast = ((id (*)(id, SEL, id, void (^)(NSArray *)))track)(session, continuous, ray, update);
                    if (!self.arTrackedRaycast) self.values[@"Tracked surfaces"] = SGL(@"No tracked ray was returned.");
                }
            }
        }
    } @catch (NSException *exception) {
        self.values[@"Surface check error"] = exception.reason ?: exception.name;
    }
    [self show:@"Tracked surfaces" value:self.values[@"Tracked surfaces"]];
}
- (void)checkARViewSurfaces {
    ARSCNView *view = self.arSurfaceView;
    NSString *unavailable = SGL(@"This reading method is not available.");
    self.values[@"Older surface hits"] = unavailable;
    self.values[@"View ray"] = unavailable;
    [self.values removeObjectForKey:@"Surface check error"];
    @try {
        if (!self.arSession.currentFrame) {
            self.values[@"Older surface hits"] = SGARFrameReadingStatus(YES);
            [self show:@"View ray" value:SGARFrameReadingStatus(YES)];
            return;
        }
        CGPoint center = CGPointMake(CGRectGetMidX(view.bounds), CGRectGetMidY(view.bounds));
        Class cls = object_getClass(view);
        SEL legacy = NSSelectorFromString(@"hitTest:types:");
        const char *hitArguments[] = {@encode(CGPoint), @encode(NSUInteger)};
        IMP hitTest = SGTypedProbeMethod(cls, legacy, @encode(id), 2, hitArguments);
        if (hitTest) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            NSUInteger types = ARHitTestResultTypeFeaturePoint | ARHitTestResultTypeEstimatedHorizontalPlane |
                ARHitTestResultTypeEstimatedVerticalPlane | ARHitTestResultTypeExistingPlaneUsingExtent;
#pragma clang diagnostic pop
            id hits = ((id (*)(id, SEL, CGPoint, NSUInteger))hitTest)(view, legacy, center, types);
            self.values[@"Older surface hits"] = SGARSurfaceHitCount(hits);
        }
        SEL querySelector = NSSelectorFromString(@"raycastQueryFromPoint:allowingTarget:alignment:");
        const char *queryArguments[] = {@encode(CGPoint), @encode(ARRaycastTarget), @encode(ARRaycastTargetAlignment)};
        IMP query = SGTypedProbeMethod(cls, querySelector, @encode(id), 3, queryArguments);
        if (query) {
            id ray = ((id (*)(id, SEL, CGPoint, ARRaycastTarget, ARRaycastTargetAlignment))query)(view, querySelector,
                center, ARRaycastTargetEstimatedPlane, ARRaycastTargetAlignmentAny);
            self.values[@"View ray"] = SGL(ray ? @"Received" : @"No ray was returned.");
        }
    } @catch (NSException *exception) {
        self.values[@"Surface check error"] = exception.reason ?: exception.name;
    }
    [self show:@"View ray" value:self.values[@"View ray"]];
}

static SCNNode *SGCreateARViewSampleMarker(void) {
    Class planeClass = NSClassFromString(@"SCNPlane");
    Class materialClass = NSClassFromString(@"SCNMaterial");
    Class nodeClass = NSClassFromString(@"SCNNode");
    const CFStringRef *constantLighting = dlsym(RTLD_DEFAULT, "SCNLightingModelConstant");
    if (!planeClass || !materialClass || !nodeClass || !constantLighting || !*constantLighting) return nil;

    SCNPlane *plane = [planeClass planeWithWidth:0.055 height:0.055];
    SCNMaterial *material = [materialClass material];
    material.lightingModelName = (__bridge NSString *)*constantLighting;
    material.diffuse.contents = UIColor.magentaColor;
    material.doubleSided = YES;
    plane.firstMaterial = material;
    return [nodeClass nodeWithGeometry:plane];
}

- (NSString *)readARRenderedCameraInView:(ARSCNView *)view transform:(simd_float4x4 *)transform {
    NSString *unavailable = SGL(@"This reading method is not available.");
    NSString *waiting = SGL(@"Waiting for the preview to render…");
    if (!SGTypedProbeMethod(object_getClass(view), @selector(pointOfView), @encode(id), 0, NULL)) return unavailable;
    SCNNode *camera = view.pointOfView;
    if (!camera) return waiting;
    Class cameraClass = object_getClass(camera);
    if (!SGTypedProbeMethod(cameraClass, @selector(camera), @encode(id), 0, NULL) ||
        !SGTypedProbeMethod(cameraClass, @selector(presentationNode), @encode(id), 0, NULL)) return unavailable;
    SCNNode *renderedCamera = camera.presentationNode;
    if (!camera.camera || !renderedCamera) return waiting;
    if (!SGARMatrixGetterMatches(object_getClass(renderedCamera), @selector(simdWorldTransform))) return unavailable;

    *transform = renderedCamera.simdWorldTransform;
    self.values[@"Rendered camera position"] = [NSString stringWithFormat:@"x %.5f m\ny %.5f m\nz %.5f m",
        transform->columns[3].x, transform->columns[3].y, transform->columns[3].z];
    self.values[@"Rendered camera orientation"] = [NSString stringWithFormat:@"%.5f, %.5f, %.5f\n%.5f, %.5f, %.5f\n%.5f, %.5f, %.5f",
        transform->columns[0].x, transform->columns[1].x, transform->columns[2].x,
        transform->columns[0].y, transform->columns[1].y, transform->columns[2].y,
        transform->columns[0].z, transform->columns[1].z, transform->columns[2].z];
    return nil;
}

- (NSString *)readARModelCameraInView:(ARSCNView *)view {
    if (!SGTypedProbeMethod(object_getClass(view), @selector(pointOfView), @encode(id), 0, NULL))
        return SGL(@"This reading method is not available.");
    SCNNode *camera = view.pointOfView;
    if (!camera) return SGL(@"Waiting for the preview to render…");
    if (!SGARMatrixGetterMatches(object_getClass(camera), @selector(simdTransform)))
        return SGL(@"This reading method is not available.");
    simd_float4x4 transform = camera.simdTransform;
    self.values[@"Model camera position"] = [NSString stringWithFormat:@"x %.5f m\ny %.5f m\nz %.5f m",
        transform.columns[3].x, transform.columns[3].y, transform.columns[3].z];
    self.values[@"Model camera orientation"] = [NSString stringWithFormat:@"%.5f, %.5f, %.5f\n%.5f, %.5f, %.5f\n%.5f, %.5f, %.5f",
        transform.columns[0].x, transform.columns[1].x, transform.columns[2].x,
        transform.columns[0].y, transform.columns[1].y, transform.columns[2].y,
        transform.columns[0].z, transform.columns[1].z, transform.columns[2].z];
    return nil;
}

- (void)sampleARRenderedView {
    if (!self.showsARSurfaceView || !self.canCheckARSurfaces) return;
    [self.values removeObjectsForKeys:@[@"Virtual color marker", @"Model camera position", @"Model camera orientation", @"Rendered camera position", @"Rendered camera orientation", @"Sample timestamp"]];
    self.values[@"Frames rendered"] = [@(self.arViewRenderCount) stringValue];
    ARSCNView *view = self.arSurfaceView;
    if (!view.window || CGRectIsEmpty(view.bounds)) {
        [self show:@"Preview background" value:SGL(@"Waiting for the preview to render…")];
        return;
    }
    @try {
        simd_float4x4 transform;
        NSString *modelPoseStatus = [self readARModelCameraInView:view];
        if (modelPoseStatus) {
            self.values[@"Model camera position"] = modelPoseStatus;
            self.values[@"Model camera orientation"] = modelPoseStatus;
        }
        NSString *poseStatus = [self readARRenderedCameraInView:view transform:&transform];
        if (poseStatus) {
            self.values[@"Rendered camera position"] = poseStatus;
            self.values[@"Rendered camera orientation"] = poseStatus;
        }

        // The pose can be reread even when this session has no new AR frame.
        ARFrame *frame = self.arSession.currentFrame;
        Class frameClass = object_getClass(frame);
        self.values[@"Sample timestamp"] = SGL(@"No value");
        if (SGTypedProbeMethod(frameClass, @selector(timestamp), @encode(NSTimeInterval), 0, NULL)) {
            NSTimeInterval timestamp = frame.timestamp;
            if (isfinite(timestamp)) self.values[@"Sample timestamp"] = [NSString stringWithFormat:@"%.6f s", timestamp];
        }
        if (!frame) {
            [self show:@"Preview background" value:SGL(@"Waiting for a camera frame…")];
            return;
        }
        NSString *unavailable = SGL(@"This reading method is not available.");
        Class transactionClass = NSClassFromString(@"SCNTransaction");
        if (!SGTypedProbeMethod(frameClass, @selector(camera), @encode(id), 0, NULL) ||
            !SGTypedProbeMethod(object_getClass(view), @selector(snapshot), @encode(id), 0, NULL) ||
            !SGTypedProbeMethod(object_getClass(transactionClass), @selector(flush), @encode(void), 0, NULL)) {
            [self show:@"Preview background" value:unavailable];
            return;
        }
        if (poseStatus || !frame.camera) {
            [self show:@"Preview background" value:poseStatus ?: SGL(@"Waiting for the preview to render…")];
            return;
        }
        SCNNode *marker = self.arRenderedSampleMarker ?: SGCreateARViewSampleMarker();
        if (!marker || ![marker respondsToSelector:@selector(setSimdWorldTransform:)]) {
            [self show:@"Preview background" value:unavailable];
            return;
        }
        // Keep the check geometry in the scene, centered along the current rendered camera's -Z axis.
        if (!self.arRenderedSampleMarker) {
            self.arRenderedSampleMarker = marker;
            [view.scene.rootNode addChildNode:marker];
        }
        transform.columns[3] -= 0.45f * transform.columns[2];
        marker.simdWorldTransform = transform;
        [transactionClass flush];

        uint8_t pixels[SGPhotoSampleCount][4];
        BOOL readable;
        @autoreleasepool {
            __attribute__((objc_precise_lifetime)) UIImage *snapshot = [view snapshot];
            CGImageRef image = snapshot.CGImage;
            readable = image && SGReadPhotoSamplePixels(image, pixels);
        }
        if (!readable) {
            [self show:@"Preview background" value:SGL(@"The image pixels could not be read.")];
            return;
        }
        size_t nonblack = 0;
        size_t center = SGPhotoSampleCount / 2;
        for (size_t i = 0; i < SGPhotoSampleCount; i++) {
            if (i != center && (pixels[i][0] || pixels[i][1] || pixels[i][2])) nonblack++;
        }
        const uint8_t *color = pixels[center]; // BGRA: magenta has strong blue and red with little green.
        BOOL markerVisible = color[0] >= 128 && color[2] >= 128 && color[1] <= 64;
        self.values[@"Virtual color marker"] = SGL(markerVisible ? @"Present" : @"Absent");
        [self show:@"Preview background" value:[NSString stringWithFormat:SGL(@"Nonzero sampled pixels: %zu of %zu"),
            nonblack, (size_t)SGPhotoSampleCount - 1]];
    } @catch (NSException *exception) {
        [self show:@"Preview background" value:[NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name]];
    }
}
- (void)startARSurfaceView {
    [self.values removeObjectsForKeys:@[@"Current AR frame", @"Older surface hits", @"View ray", @"Surface check error", @"Check markers",
        @"Preview background", @"Virtual color marker", @"Rendered camera position", @"Rendered camera orientation", @"Sample timestamp", @"Rendering"]];
    self.arViewRenderCount = 0;
    self.arRenderingPaused = NO;
    self.values[@"Frames rendered"] = @"0";
    [self resetARAnchorEvents];
    [self readPermission];
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo] != AVAuthorizationStatusAuthorized) {
        [self stop];
        [self show:@"Error" value:SGL(@"Allow camera access before starting this check.")];
        return;
    }
    UIView *container = self.arSurfaceContainer;
    Class viewClass = NSClassFromString(@"ARSCNView");
    Class configurationClass = NSClassFromString(@"ARWorldTrackingConfiguration");
    Class sceneClass = NSClassFromString(@"SCNScene");
    Class nodeClass = NSClassFromString(@"SCNNode");
    const char *initArguments[] = {@encode(CGRect), @encode(id)};
    const char *objectArgument[] = {@encode(id)};
    const char *planeArgument[] = {@encode(ARPlaneDetection)};
    if (!container || !SGTypedProbeMethod(viewClass, @selector(initWithFrame:options:), @encode(id), 2, initArguments) ||
        !SGTypedProbeMethod(viewClass, @selector(session), @encode(id), 0, NULL) ||
        !SGTypedProbeMethod(viewClass, @selector(setScene:), @encode(void), 1, objectArgument) ||
        !SGTypedProbeMethod(viewClass, @selector(setDelegate:), @encode(void), 1, objectArgument) ||
        !SGTypedProbeMethod(object_getClass(sceneClass), @selector(scene), @encode(id), 0, NULL) ||
        !SGTypedProbeMethod(object_getClass(nodeClass), @selector(node), @encode(id), 0, NULL) ||
        !SGTypedProbeMethod(object_getClass(configurationClass), @selector(new), @encode(id), 0, NULL) ||
        !SGTypedProbeMethod(object_getClass(configurationClass), @selector(isSupported), @encode(BOOL), 0, NULL) ||
        !SGTypedProbeMethod(configurationClass, @selector(setPlaneDetection:), @encode(void), 1, planeArgument) ||
        ![configurationClass isSupported]) {
        [self readingUnavailable];
        return;
    }

    static void *metal;
    if (!metal) metal = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY | RTLD_LOCAL);
    __typeof__(&MTLCreateSystemDefaultDevice) defaultDevice = metal ? dlsym(metal, "MTLCreateSystemDefaultDevice") : NULL;
    if (!defaultDevice || !defaultDevice()) {
        [self stop];
        [self show:@"Error" value:SGL(@"The AR view cannot access a graphics device.")];
        return;
    }
    @try {
        ARSCNView *view = [(ARSCNView *)[viewClass alloc] initWithFrame:container.bounds options:nil];
        ARSession *session = view.session;
        SCNScene *scene = [sceneClass scene];
        Class sessionClass = object_getClass(session);
        if (!scene || !SGTypedProbeMethod(sessionClass, @selector(currentFrame), @encode(id), 0, NULL) ||
            !SGTypedProbeMethod(sessionClass, @selector(runWithConfiguration:), @encode(void), 1, objectArgument) ||
            !SGTypedProbeMethod(sessionClass, @selector(pause), @encode(void), 0, NULL)) {
            [self readingUnavailable];
            return;
        }
        ARWorldTrackingConfiguration *configuration = [configurationClass new];
        configuration.planeDetection = ARPlaneDetectionHorizontal | ARPlaneDetectionVertical;
        view.scene = scene;
        view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        self.arSurfaceView = view;
        self.arSession = session;
        self.arSessionGeneration = self.generation;
        self.arRenderingPaused = NO;
        view.delegate = self;
        [container addSubview:view];
        [self show:@"Current AR frame" value:SGL(@"Waiting for a camera frame…")];
        [session runWithConfiguration:configuration];
        [self addARCheckAnchor];
        __weak typeof(self) weakSelf = self;
        [self startTimer:^{
            SGProbe *probe = weakSelf;
            [probe readARCurrentFrameStatus];
            [probe publishARViewCounts];
        }];
    } @catch (NSException *exception) {
        [self stop];
        [self show:@"Error" value:exception.reason ?: exception.name];
    }
}
- (void)showARExposure:(ARCamera *)camera {
    Class cls = camera ? object_getClass(camera) : NSClassFromString(@"ARCamera");
    SEL duration = @selector(exposureDuration), offset = @selector(exposureOffset);
    IMP readDuration = SGTypedProbeMethod(cls, duration, @encode(NSTimeInterval), 0, NULL);
    IMP readOffset = SGTypedProbeMethod(cls, offset, @encode(float), 0, NULL);
    [self show:@"Exposure duration" value:camera && readDuration ?
        [NSString stringWithFormat:@"%.6f s", ((NSTimeInterval (*)(id, SEL))readDuration)(camera, duration)] :
        SGARFrameReadingStatus(readDuration != NULL)];
    [self show:@"Exposure offset" value:camera && readOffset ?
        [NSString stringWithFormat:@"%.2f EV", ((float (*)(id, SEL))readOffset)(camera, offset)] :
        SGARFrameReadingStatus(readOffset != NULL)];
}
- (void)startAR {
    BOOL faceDepth = [self.identifier isEqualToString:@"ar-face-depth"];
    BOOL audioCheck = [self isARAudioCheck];
    BOOL referenceObjectCheck = [self isARReferenceObjectCheck];
    SEL sceneDepthSelector = [self arSceneDepthSelector];
    BOOL environment = [self.identifier isEqualToString:@"ar-environment"];
    BOOL planeCheck = [self.identifier isEqualToString:@"ar-anchors"];
    Class sessionClass = NSClassFromString(@"ARSession");
    NSString *configurationName = @"ARWorldTrackingConfiguration";
    if (faceDepth) configurationName = @"ARFaceTrackingConfiguration";
    else if (referenceObjectCheck) configurationName = @"ARObjectScanningConfiguration";
    Class configurationClass = NSClassFromString(configurationName);
    [self.values removeObjectForKey:@"Current AR frame"];
    if (sceneDepthSelector) [self.values removeObjectsForKeys:@[@"Depth delivery", @"Value"]];
    [self.values removeObjectsForKeys:@[@"World map", @"World map anchors", @"World map feature points", @"World map error"]];
    [self.values removeObjectsForKeys:@[@"Surface hits", @"Older surface hits", @"Tracked surfaces", @"Surface check error"]];
    if (referenceObjectCheck) [self.values removeObjectsForKeys:@[@"Reference object", @"Reference object error", @"Feature points"]];
    [self show:@"Frames received" value:@"0"];
    if (referenceObjectCheck) {
        if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo] != AVAuthorizationStatusAuthorized) {
            [self stop];
            [self show:@"Error" value:SGL(@"Allow camera access before starting this check.")];
            return;
        }
    } else if (audioCheck) {
        self.arAudioCounts = (SGARAudioCounts){0};
        [self.values removeObjectsForKeys:@[@"Audio callbacks received", @"Audio frames received", @"Audio frames checked",
            @"Audio format", @"Audio sample rate", @"Audio channels", @"Audio silence check"]];
        if (![self readCameraAndMicrophonePermissions]) {
            [self show:@"Error" value:SGL(@"Allow camera and microphone access before starting this check.")];
            [self stop];
            return;
        }
    } else if (planeCheck) {
        [self resetARAnchorEvents];
        [self show:@"Detected planes" value:SGARFrameReadingStatus(YES)];
        [self show:@"App markers in frame" value:SGARFrameReadingStatus(YES)];
    } else if (environment) {
        [self show:@"Environment probes" value:SGARFrameReadingStatus(YES)];
        [self show:@"Probes with a texture" value:SGARFrameReadingStatus(YES)];
    } else if (!sceneDepthSelector) {
        [self readARDepth:nil includeImage:faceDepth publish:YES];
        [self show:@"Saved sample" value:SGARFrameReadingStatus(YES)];
        if (faceDepth) {
            [self.values removeObjectForKey:@"First depth capture time"];
            [self show:@"Face tracking light estimate" value:SGARFrameReadingStatus(YES)];
        } else {
            [self show:@"Camera grain intensity" value:SGARCameraGrainText(NSClassFromString(@"ARFrame"), nil)];
            [self show:@"World mapping" value:SGARWorldMappingText(NSClassFromString(@"ARFrame"), nil)];
            [self showARExposure:nil];
        }
    }
    const char *objectArgument[] = {@encode(id)};
    const char *queueArgument[] = {@encode(dispatch_queue_t)};
    const char *booleanArgument[] = {@encode(BOOL)};
    const char *texturingArgument[] = {@encode(AREnvironmentTexturing)};
    const char *planeArgument[] = {@encode(ARPlaneDetection)};
    const char *semanticsArgument[] = {@encode(ARFrameSemantics)};
    SEL setTexturing = @selector(setEnvironmentTexturing:);
    IMP texturing = environment ? SGTypedProbeMethod(configurationClass, setTexturing, @encode(void), 1, texturingArgument) : NULL;
    SEL setAudioData = @selector(setProvidesAudioData:);
    IMP audioData = audioCheck ? SGTypedProbeMethod(configurationClass, setAudioData, @encode(void), 1, booleanArgument) : NULL;
    if (!sessionClass || !configurationClass ||
        !SGTypedProbeMethod(object_getClass(sessionClass), @selector(new), @encode(id), 0, NULL) ||
        !SGTypedProbeMethod(object_getClass(configurationClass), @selector(new), @encode(id), 0, NULL) ||
        !SGTypedProbeMethod(sessionClass, @selector(runWithConfiguration:), @encode(void), 1, objectArgument) ||
        !SGTypedProbeMethod(sessionClass, @selector(pause), @encode(void), 0, NULL) ||
        !SGTypedProbeMethod(sessionClass, @selector(setDelegate:), @encode(void), 1, objectArgument) ||
        !SGTypedProbeMethod(sessionClass, @selector(setDelegateQueue:), @encode(void), 1, queueArgument) ||
        (referenceObjectCheck && (!SGARReferenceObjectMethod(sessionClass) ||
            !SGTypedProbeMethod(sessionClass, @selector(currentFrame), @encode(id), 0, NULL) ||
            !SGTypedProbeMethod(NSClassFromString(@"ARFrame"), @selector(camera), @encode(id), 0, NULL) ||
            !SGARMatrixGetterMatches(NSClassFromString(@"ARCamera"), @selector(transform)))) ||
        (environment && (!texturing || !NSClassFromString(@"AREnvironmentProbeAnchor"))) ||
        (audioCheck && !audioData) ||
        (planeCheck && (!NSClassFromString(@"ARPlaneAnchor") ||
            !SGTypedProbeMethod(configurationClass, @selector(setPlaneDetection:), @encode(void), 1, planeArgument))) ||
        (!faceDepth && !sceneDepthSelector && !environment && !planeCheck && !audioCheck && !referenceObjectCheck &&
            !SGTypedProbeMethod(configurationClass, @selector(setLightEstimationEnabled:), @encode(void), 1, booleanArgument))) {
        [self readingUnavailable];
        return;
    }
    IMP supported = SGTypedProbeMethod(object_getClass(configurationClass), @selector(isSupported), @encode(BOOL), 0, NULL);
    BOOL available = supported && ((BOOL (*)(id, SEL))supported)(configurationClass, @selector(isSupported));
    if (supported) [self show:@"Available" value:SGL(available ? @"Yes" : @"No")];
    if ((faceDepth || audioCheck || referenceObjectCheck) && !available) {
        [self readingUnavailable];
        return;
    }
    ARFrameSemantics semantics = sceneDepthSelector == @selector(smoothedSceneDepth) ?
        ARFrameSemanticSmoothedSceneDepth : ARFrameSemanticSceneDepth;
    if (self.checkingPairedSceneDepth) semantics |= ARFrameSemanticSmoothedSceneDepth;
    SEL setSemantics = @selector(setFrameSemantics:);
    IMP setDepthSemantics = NULL;
    if (sceneDepthSelector) {
        SEL supports = @selector(supportsFrameSemantics:);
        IMP supportsDepth = SGTypedProbeMethod(object_getClass(configurationClass), supports, @encode(BOOL), 1, semanticsArgument);
        setDepthSemantics = SGTypedProbeMethod(configurationClass, setSemantics, @encode(void), 1, semanticsArgument);
        if (!supportsDepth || !setDepthSemantics ||
            (!self.checkingPairedSceneDepth && !SGTypedProbeMethod(NSClassFromString(@"ARFrame"), sceneDepthSelector, @encode(id), 0, NULL)) ||
            !SGTypedProbeMethod(NSClassFromString(@"ARDepthData"), @selector(depthMap), @encode(CVPixelBufferRef), 0, NULL)) {
            [self readingUnavailable];
            return;
        }
        if (!((BOOL (*)(id, SEL, ARFrameSemantics))supportsDepth)(configurationClass, supports, semantics)) {
            [self readingUnavailable];
            if (self.checkingPairedSceneDepth) [self show:@"Value" value:SGL(@"This device cannot request both depth readings together.")];
            return;
        }
        [self show:@"Available" value:SGL(@"Yes")];
        [self show:@"Depth delivery" value:SGARFrameReadingStatus(YES)];
    }
    @try {
        self.arSession = [sessionClass new];
        self.arSessionGeneration = self.generation;
        self.arSession.delegateQueue = dispatch_get_main_queue();
        self.arSession.delegate = self;
        ARConfiguration *configuration = [configurationClass new];
        if (audioCheck) {
            ((void (*)(id, SEL, BOOL))audioData)(configuration, setAudioData, YES);
        } else if (planeCheck) {
            ((ARWorldTrackingConfiguration *)configuration).planeDetection = ARPlaneDetectionHorizontal;
        } else if (environment) {
            ((void (*)(id, SEL, AREnvironmentTexturing))texturing)(configuration, setTexturing, AREnvironmentTexturingAutomatic);
        } else if (sceneDepthSelector) {
            ((void (*)(id, SEL, ARFrameSemantics))setDepthSemantics)(configuration, setSemantics, semantics);
        } else if (!faceDepth && !referenceObjectCheck) {
            configuration.lightEstimationEnabled = YES;
            [self show:@"Value" value:SGL(@"Waiting for a camera frame…")];
        }
        [self.arSession runWithConfiguration:configuration];
        if (planeCheck) [self addARCheckAnchor];
        __weak typeof(self) weakSelf = self;
        NSTimeInterval depthDeadline = self.checkingPairedSceneDepth ? NSProcessInfo.processInfo.systemUptime + 15.0 : 0.0;
        [self startTimer:^{
            if (depthDeadline && NSProcessInfo.processInfo.systemUptime >= depthDeadline) {
                [weakSelf stop];
                [weakSelf show:@"Value" value:SGL(@"No frame with two usable depth readings arrived within 15 seconds.")];
                return;
            }
            [weakSelf readARCurrentFrameStatus];
            if (audioCheck) [weakSelf showARAudioReadings];
        }];
    } @catch (NSException *exception) {
        [self show:@"Error" value:exception.reason];
        [self stop];
    }
}
- (void)readARSceneDepth:(ARFrame *)frame selector:(SEL)selector publish:(BOOL)publish {
    IMP getter = SGTypedProbeMethod(object_getClass(frame), selector, @encode(id), 0, NULL);
    id depth = getter ? ((id (*)(id, SEL))getter)(frame, selector) : nil;
    CVPixelBufferRef map = SGARSceneDepthMap(depth);
    SGDepthPixelCounts pixels = SGSampleDepthPixels(map, 8);
    if (pixels.valid && !self.savedARSceneDepth) {
        self.savedARSceneDepth = depth;
        [self show:@"Saved sample" value:SGL(@"A sample is ready to read again.")];
        publish = YES;
    }
    if (!publish) return;
    NSString *status = getter ? SGL(depth ? @"Present" : @"Absent") : SGL(@"This reading method is not available.");
    [self show:@"Depth delivery" value:status];
    [self show:@"Value" value:depth ? SGARSceneDepthText(depth, map, pixels) : status];
}

- (void)readPairedSceneDepthInFrame:(ARFrame *)frame publish:(BOOL)publish {
    // The public getters also register depth objects. Use only KVC to isolate delivery through the fields.
    BOOL sceneDefined, smoothedDefined;
    id scene = SGProbeReadField(frame, @"_sceneDepth", &sceneDefined);
    id smoothed = SGProbeReadField(frame, @"_smoothedSceneDepth", &smoothedDefined);
    id sceneObject = self.savedARDepthFrame ? self.savedARSceneDepth : scene;
    id smoothedObject = self.savedARDepthFrame ? self.savedARSmoothedDepth : smoothed;
    CVPixelBufferRef sceneMap = SGARSceneDepthMap(sceneObject), smoothedMap = SGARSceneDepthMap(smoothedObject);
    SGDepthPixelCounts scenePixels = SGSampleDepthPixels(sceneMap, 8), smoothedPixels = SGSampleDepthPixels(smoothedMap, 8);
    if (!self.savedARDepthFrame) {
        if (!sceneDefined || !smoothedDefined) {
            [self readingUnavailable];
        } else if (scenePixels.valid && smoothedPixels.valid) {
            self.savedARDepthFrame = frame;
            self.savedARSceneDepth = scene;
            self.savedARSmoothedDepth = smoothed;
            [self pauseForSavedSample];
        } else if (!publish) {
            return;
        }
    }
    [self show:@"Depth delivery" value:[NSString localizedStringWithFormat:SGL(@"_sceneDepth: %@\n_smoothedSceneDepth: %@"),
        SGProbeFieldStatus(scene, sceneDefined, self.savedARSceneDepth),
        SGProbeFieldStatus(smoothed, smoothedDefined, self.savedARSmoothedDepth)]];
    if (self.savedARDepthFrame) {
        [self show:@"Saved sample values" value:[NSString stringWithFormat:@"%@\n%@\n\n%@\n%@",
            SGL(@"Scene depth"), SGARSceneDepthText(sceneObject, sceneMap, scenePixels),
            SGL(@"Smoothed scene depth"), SGARSceneDepthText(smoothedObject, smoothedMap, smoothedPixels)]];
    }
}
- (void)session:(ARSession *)session didUpdateFrame:(ARFrame *)frame {
    if (!self.running || session != self.arSession || self.arSessionGeneration != self.generation) return;
    self.sampleCount++;
    if ([self isARAudioCheck]) return;
    BOOL publish = self.sampleCount == 1 || self.sampleCount % 15 == 0;
    SEL sceneDepthSelector = [self arSceneDepthSelector];
    BOOL faceDepth = [self.identifier isEqualToString:@"ar-face-depth"];
    if (publish) [self show:@"Frames received" value:[@(self.sampleCount) stringValue]];
    if ([self isARReferenceObjectCheck]) return;
    if (self.checkingPairedSceneDepth) {
        [self readPairedSceneDepthInFrame:frame publish:publish];
        return;
    }
    if (sceneDepthSelector) {
        if (publish || !self.savedARSceneDepth) [self readARSceneDepth:frame selector:sceneDepthSelector publish:publish];
        return;
    }
    if (!faceDepth && !publish) return;
    if ([self.identifier isEqualToString:@"ar-anchors"]) {
        [self readARCheckAnchors:frame];
        return;
    }
    if ([self.identifier isEqualToString:@"ar-environment"]) {
        [self readAREnvironmentProbes:frame];
        return;
    }
    [self readARDepth:frame includeImage:faceDepth publish:publish];
    if (faceDepth) {
        if (publish)
            [self show:@"Face tracking light estimate" value:[self readARLightFromFrame:frame faceTracking:YES]];
        return;
    }
    Class frameClass = object_getClass(frame);
    [self show:@"Camera grain intensity" value:SGARCameraGrainText(frameClass, frame)];
    [self show:@"World mapping" value:SGARWorldMappingText(frameClass, frame)];
    if (!SGTypedProbeMethod(frameClass, @selector(capturedImage), @encode(CVPixelBufferRef), 0, NULL) ||
        !SGTypedProbeMethod(frameClass, @selector(camera), @encode(id), 0, NULL)) {
        [self readingUnavailable];
        return;
    }
    ARCamera *camera = frame.camera;
    if (camera && [self.identifier isEqualToString:@"ar"]) {
        if (!self.savedARCamera) self.values[@"Saved sample"] = SGL(@"A sample is ready to read again.");
        self.savedARCamera = camera;
    }
    [self showARExposure:camera];
    NSString *position = SGL(@"No value");
    NSString *direction = position;
    NSString *tracking = SGL(@"No value");
    if (camera) {
        if (SGARMatrixGetterMatches(object_getClass(camera), @selector(transform))) {
            simd_float4x4 transform = camera.transform;
            position = [NSString stringWithFormat:@"%.4f, %.4f, %.4f", transform.columns[3].x, transform.columns[3].y, transform.columns[3].z];
            direction = [NSString stringWithFormat:@"%.4f, %.4f, %.4f\n%.4f, %.4f, %.4f\n%.4f, %.4f, %.4f",
                transform.columns[0].x, transform.columns[1].x, transform.columns[2].x,
                transform.columns[0].y, transform.columns[1].y, transform.columns[2].y,
                transform.columns[0].z, transform.columns[1].z, transform.columns[2].z];
        } else position = direction = SGL(@"This reading method is not available.");
        if (SGTypedProbeMethod(object_getClass(camera), @selector(trackingState), @encode(ARTrackingState), 0, NULL))
            tracking = [NSString stringWithFormat:@"%ld", (long)camera.trackingState];
        else tracking = SGL(@"This reading method is not available.");
    }
    NSString *light = [self readARLightFromFrame:frame faceTracking:NO];
    CVPixelBufferRef image = frame.capturedImage;
    [self show:@"Image size" value:image ? [NSString stringWithFormat:@"%lu × %lu", (unsigned long)CVPixelBufferGetWidth(image), (unsigned long)CVPixelBufferGetHeight(image)] : SGL(@"No image was returned.")];
    [self show:@"Pixel format" value:image ? SGPixelFormatText(CVPixelBufferGetPixelFormatType(image)) : SGL(@"No value")];
    [self show:@"Black-value sample" value:image ? SGBlackSampleText(image) : SGL(@"No image was returned.")];
    [self show:@"Optional image data" value:SGAROptionalVisualText(frame)];
    [self show:@"Direction matrix" value:direction];
    [self received:[NSString stringWithFormat:@"%@: %@\n%@: %@\n%@: %@", SGL(@"Position"), position, SGL(@"Light level"), light, SGL(@"Tracking state"), tracking]];
}
- (NSString *)readARLightFromFrame:(ARFrame *)frame faceTracking:(BOOL)faceTracking {
    @try {
        SEL selector = @selector(lightEstimate);
        IMP getter = SGTypedProbeMethod(object_getClass(frame), selector, @encode(id), 0, NULL);
        if (!getter) return SGL(@"This reading method is not available.");
        ARLightEstimate *estimate = ((id (*)(id, SEL))getter)(frame, selector);
        if (!estimate) return SGL(@"No value");
        if (faceTracking && ![estimate isKindOfClass:NSClassFromString(@"ARDirectionalLightEstimate")])
            return SGL(@"Only ambient light was returned.");
        if (faceTracking ? !self.savedARLightEstimate : estimate != self.savedARLightEstimate) {
            [self.values removeObjectForKey:@"Saved sample values"];
            [self.values removeObjectForKey:@"Copied sample"];
            self.savedARLightEstimate = estimate;
            self.savedARLightCopy = nil;
            [self show:@"Saved sample" value:SGL(@"A sample is ready to read again.")];
        }
        return faceTracking ? SGARLightText(estimate) : SGARLightReading(estimate, @selector(ambientIntensity));
    } @catch (NSException *exception) {
        return [NSString stringWithFormat:@"%@: %@", SGL(@"Error"), exception.reason ?: exception.name];
    }
}
- (void)showARAudioReadings {
    SGARAudioCounts counts = self.arAudioCounts;
    self.values[@"Frames received"] = [@(self.sampleCount) stringValue];
    self.values[@"Audio callbacks received"] = [@(counts.callbacks) stringValue];
    self.values[@"Audio frames received"] = [@(counts.frames) stringValue];
    self.values[@"Audio frames checked"] = [@(counts.checkedFrames) stringValue];
    NSString *result = self.running ? @"Waiting for sound input…" : @"No sound samples were returned.";
    if (counts.nonzero) result = @"The samples received include a nonzero value.";
    else if (counts.unsupportedFormat) result = @"Silence check is unavailable for this audio format.";
    else if (counts.checkedFrames) result = @"All checked samples are zero.";
    else if (counts.frames) result = @"No audio samples could be checked.";
    else if (counts.callbacks) result = @"No sound samples were returned.";
    [self show:@"Audio silence check" value:SGL(result)];
}
- (void)session:(ARSession *)session didOutputAudioSampleBuffer:(CMSampleBufferRef)sample {
    if (![self isARAudioCheck] || !self.running || session != self.arSession || self.arSessionGeneration != self.generation) return;
    _arAudioCounts.callbacks++;
    if (!sample || !CMSampleBufferDataIsReady(sample)) return;
    CMItemCount frames = CMSampleBufferGetNumSamples(sample);
    if (frames <= 0) return;
    _arAudioCounts.frames += (uint64_t)frames;
    CMFormatDescriptionRef description = CMSampleBufferGetFormatDescription(sample);
    const AudioStreamBasicDescription *format = description && CMFormatDescriptionGetMediaType(description) == kCMMediaType_Audio ?
        CMAudioFormatDescriptionGetStreamBasicDescription(description) : NULL;
    if (format && !self.values[@"Audio format"]) {
        self.values[@"Audio format"] = SGAudioFormatText(format);
        self.values[@"Audio sample rate"] = [NSString localizedStringWithFormat:@"%.6g Hz", format->mSampleRate];
        self.values[@"Audio channels"] = [@(format->mChannelsPerFrame) stringValue];
    }
    UInt32 sampleBytes = format ? SGAudioQueueTapSampleBytes(*format) : 0;
    if (!sampleBytes) _arAudioCounts.unsupportedFormat = YES;
    else if (frames <= UINT32_MAX)
        _arAudioCounts.checkedFrames += SGInspectAudioSamplePCM(sample, format, sampleBytes, (UInt32)frames, &_arAudioCounts.nonzero);
}
- (void)session:(ARSession *)session didFailWithError:(NSError *)error {
    if (!self.running || session != self.arSession || self.arSessionGeneration != self.generation) return;
    if ([self isARReferenceObjectCheck]) [self stop];
    [self error:error];
}
- (void)startControllers {
    self.controllerMotions = [NSMutableArray array];
    self.controllerPriorActive = [NSMutableDictionary dictionary];
    [self show:@"Controllers connected" value:[NSString stringWithFormat:@"%lu", (unsigned long)GCController.controllers.count]];
    __weak typeof(self) weakSelf = self;
    NSUInteger generation = self.generation;
    SEL getActive = NSSelectorFromString(@"sensorsActive");
    SEL setActive = NSSelectorFromString(@"setSensorsActive:");
    const char *activeArguments[] = {@encode(BOOL)};
    for (GCController *controller in GCController.controllers) {
        GCMotion *motion = controller.motion;
        if (!motion) continue;
        [self.controllerMotions addObject:motion];
        Class cls = object_getClass(motion);
        IMP getter = SGTypedProbeMethod(cls, getActive, @encode(BOOL), 0, NULL);
        IMP setter = SGTypedProbeMethod(cls, setActive, @encode(void), 1, activeArguments);
        if (getter && setter) {
            self.controllerPriorActive[[NSValue valueWithNonretainedObject:motion]] = @(((BOOL (*)(id, SEL))getter)(motion, getActive));
            ((void (*)(id, SEL, BOOL))setter)(motion, setActive, YES);
        }
        motion.valueChangedHandler = ^(GCMotion *value) {
            if (!weakSelf.running || weakSelf.generation != generation) return;
            [weakSelf received:[NSString stringWithFormat:@"%@: %.5f, %.5f, %.5f\n%@: %.5f, %.5f, %.5f\n%@: %.5f, %.5f, %.5f, %.5f\n%@: %.5f, %.5f, %.5f", SGL(@"Gravity"), value.gravity.x, value.gravity.y, value.gravity.z, SGL(@"Movement"), value.userAcceleration.x, value.userAcceleration.y, value.userAcceleration.z, SGL(@"Attitude"), value.attitude.x, value.attitude.y, value.attitude.z, value.attitude.w, SGL(@"Rotation"), value.rotationRate.x, value.rotationRate.y, value.rotationRate.z]];
        };
    }
    if (!self.controllerMotions.count) [self received:SGL(@"No controller with movement readings is connected.")];
}
- (void)homeManagerDidUpdateHomes:(HMHomeManager *)manager {
    if (!self.running || manager != self.homeManager) return;
    NSMutableArray<NSString *> *values = [NSMutableArray array];
    NSSet *readingTypes = [NSSet setWithArray:@[HMCharacteristicTypeCurrentTemperature, HMCharacteristicTypeCurrentRelativeHumidity, HMCharacteristicTypeCurrentLightLevel, HMCharacteristicTypeMotionDetected, HMCharacteristicTypeOccupancyDetected, HMCharacteristicTypeContactState, HMCharacteristicTypeSmokeDetected, HMCharacteristicTypeCarbonDioxideDetected, HMCharacteristicTypeCarbonDioxideLevel, HMCharacteristicTypeCarbonMonoxideDetected, HMCharacteristicTypeCarbonMonoxideLevel, HMCharacteristicTypeLeakDetected, HMCharacteristicTypeAirQuality]];
    NSUInteger generation = self.generation;
    for (HMHome *home in manager.homes) {
        for (HMAccessory *accessory in home.accessories) {
            for (HMService *service in accessory.services) {
                for (HMCharacteristic *characteristic in service.characteristics) {
                    if (![readingTypes containsObject:characteristic.characteristicType] || ![characteristic.properties containsObject:HMCharacteristicPropertyReadable]) continue;
                    [values addObject:[NSString stringWithFormat:SGL(@"%@ (%@): %@"), accessory.name, service.name, characteristic.value ?: SGL(@"No value")]];
                    __weak typeof(self) weakSelf = self;
                    [characteristic readValueWithCompletionHandler:^(NSError *error) {
                        if (!weakSelf.running || weakSelf.generation != generation) return;
                        [weakSelf error:error];
                        [weakSelf received:[NSString stringWithFormat:SGL(@"%@ (%@)\n%@"), accessory.name, service.name, characteristic.value ?: SGL(@"No value")]];
                    }];
                }
            }
        }
    }
    [self received:values.count ? [values componentsJoinedByString:@"\n"] : SGL(@"No home readings were returned.")];
}
- (void)readResearchPermission {
    @try {
        id reader = self.researchReader ?: SGResearchReader();
        SEL selector = NSSelectorFromString(@"authorizationStatus");
        IMP getter = SGTypedProbeMethod(object_getClass(reader), selector, @encode(NSInteger), 0, NULL);
        [self show:@"Permission" value:getter ? SGResearchAuthorizationText(((NSInteger (*)(id, SEL))getter)(reader, selector)) : SGL(@"This reading method is not available.")];
    } @catch (NSException *exception) {
        [self show:@"Error" value:exception.reason];
    }
}
- (void)requestResearchPermission {
    NSString *sensor = SGResearchSensor();
    Class cls = NSClassFromString(@"SRSensorReader");
    SEL selector = NSSelectorFromString(@"requestAuthorizationForSensors:completion:");
    const char *arguments[] = {@encode(id), "@?"};
    IMP request = SGTypedProbeMethod(object_getClass(cls), selector, @encode(void), 2, arguments);
    if (!sensor || !request) {
        [self show:@"Permission" value:SGL(@"This reading method is not available.")];
        return;
    }
    [self show:@"Permission request" value:SGL(@"Waiting for the permission request to finish…")];
    __weak typeof(self) weakSelf = self;
    @try {
        ((void (*)(id, SEL, NSSet *, void (^)(NSError *)))request)(cls, selector, [NSSet setWithObject:sensor], ^(NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                SGProbe *probe = weakSelf;
                if (!probe) return;
                [probe error:error];
                [probe show:@"Permission request" value:SGL(error ? @"The permission request failed." : @"The permission request finished.")];
                [probe readResearchPermission];
            });
        });
    } @catch (NSException *exception) {
        [self show:@"Error" value:exception.reason];
        [self show:@"Permission request" value:SGL(@"The permission request failed.")];
    }
}
- (void)clearResearch {
    id reader = self.researchReader;
    const char *arguments[] = {@encode(id)};
    SEL selector = NSSelectorFromString(@"setDelegate:");
    IMP setter = SGTypedProbeMethod(object_getClass(reader), selector, @encode(void), 1, arguments);
    @try {
        if (setter) ((void (*)(id, SEL, id))setter)(reader, selector, nil);
    } @catch (NSException *exception) {
        [self show:@"Error" value:exception.reason];
    }
    self.researchDelegate = nil;
    self.researchRequest = nil;
    self.researchReader = nil;
}
- (void)startResearchDevices {
    [self clearResearch];
    @try {
        id reader = SGResearchReader();
        Class cls = object_getClass(reader);
        SEL fetchSelector = NSSelectorFromString(@"fetchDevices");
        SEL delegateSelector = NSSelectorFromString(@"setDelegate:");
        const char *delegateArguments[] = {@encode(id)};
        IMP fetch = SGTypedProbeMethod(cls, fetchSelector, @encode(void), 0, NULL);
        IMP setDelegate = SGTypedProbeMethod(cls, delegateSelector, @encode(void), 1, delegateArguments);
        if (!fetch || !setDelegate) {
            self.running = NO;
            [self show:@"Status" value:SGL(@"This reading method is not available.")];
            return;
        }
        self.researchReader = reader;
        SGResearchCheckDelegate *delegate = [SGResearchCheckDelegate new];
        self.researchDelegate = delegate;
        NSUInteger generation = self.generation;
        __weak typeof(self) weakSelf = self;
        __weak id weakReader = reader;
        delegate.devicesFinished = ^(id source, NSArray *devices, NSError *error, BOOL failed) {
            if (source != weakReader) return;
            NSNumber *count = [devices isKindOfClass:NSArray.class] ? @(devices.count) : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                SGProbe *probe = weakSelf;
                if (!probe.running || probe.generation != generation) return;
                probe.running = NO;
                [probe clearResearch];
                if (failed) {
                    [probe error:error];
                    [probe show:@"Status" value:SGL(@"Failed")];
                } else {
                    if (count) [probe show:@"Devices returned" value:count.stringValue];
                    [probe show:@"Status" value:SGL(count ? @"Completed successfully" : @"No device list was returned.")];
                }
            });
        };
        ((void (*)(id, SEL, id))setDelegate)(reader, delegateSelector, delegate);
        [self readResearchPermission];
        [self show:@"Status" value:SGL(@"Waiting for the device list…")];
        ((void (*)(id, SEL))fetch)(reader, fetchSelector);
        [self show:@"Device query" value:SGL(@"Request sent")];
    } @catch (NSException *exception) {
        self.running = NO;
        [self clearResearch];
        [self show:@"Error" value:exception.reason];
        [self show:@"Status" value:SGL(@"Failed")];
    }
}
- (void)startResearch {
    [self clearResearch];
    @try {
        id reader = SGResearchReader();
        Class requestClass = NSClassFromString(@"SRFetchRequest");
        const char *objectArguments[] = {@encode(id)};
        const char *timeArguments[] = {@encode(double)};
        SEL fetchSelector = NSSelectorFromString(@"fetch:");
        SEL delegateSelector = NSSelectorFromString(@"setDelegate:");
        SEL fromSelector = NSSelectorFromString(@"setFrom:");
        SEL toSelector = NSSelectorFromString(@"setTo:");
        IMP fetch = SGTypedProbeMethod(object_getClass(reader), fetchSelector, @encode(void), 1, objectArguments);
        IMP setDelegate = SGTypedProbeMethod(object_getClass(reader), delegateSelector, @encode(void), 1, objectArguments);
        IMP initRequest = SGTypedProbeMethod(requestClass, @selector(init), @encode(id), 0, NULL);
        IMP setFrom = SGTypedProbeMethod(requestClass, fromSelector, @encode(void), 1, timeArguments);
        IMP setTo = SGTypedProbeMethod(requestClass, toSelector, @encode(void), 1, timeArguments);
        double (*currentTime)(void) = (double (*)(void))dlsym(SGResearchFramework ?: RTLD_DEFAULT, "SRAbsoluteTimeGetCurrent");
        CFAbsoluteTime (*toCFAbsoluteTime)(double) = (CFAbsoluteTime (*)(double))dlsym(SGResearchFramework ?: RTLD_DEFAULT, "SRAbsoluteTimeToCFAbsoluteTime");
        if (!reader || !fetch || !setDelegate || !initRequest || !setFrom || !setTo || !currentTime || !toCFAbsoluteTime) {
            self.running = NO;
            [self show:@"Status" value:SGL(@"This reading method is not available.")];
            return;
        }
        id request = ((SGResearchRequestInit)initRequest)([requestClass alloc], @selector(init));
        if (!request) {
            self.running = NO;
            [self show:@"Status" value:SGL(@"The research query could not be prepared.")];
            return;
        }
        // SensorKit holds new records for 24 hours. Keep the entire window older than that.
        double end = currentTime() - 25 * 60 * 60;
        double start = end - 60 * 60;
        ((void (*)(id, SEL, double))setFrom)(request, fromSelector, start);
        ((void (*)(id, SEL, double))setTo)(request, toSelector, end);
        // Leaving device unset selects the current device; no device discovery is needed.
        self.researchReader = reader;
        self.researchRequest = request;
        SGResearchCheckDelegate *proxy = [SGResearchCheckDelegate new];
        self.researchDelegate = proxy;
        NSUInteger generation = self.generation;
        __weak typeof(self) weakSelf = self;
        __weak id weakReader = reader;
        proxy.fetched = ^BOOL(id source, id fetchedRequest, id result) {
            SGProbe *probe = weakSelf;
            if (!probe.running || probe.generation != generation || source != weakReader) return NO;
            NSString *value;
            NSString *errorText;
            @try { value = SGResearchSampleText(result, toCFAbsoluteTime); }
            @catch (NSException *exception) { errorText = exception.reason; }
            BOOL hasResult = result != nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                SGProbe *current = weakSelf;
                if (!current.running || current.generation != generation) return;
                if (hasResult) current.sampleCount++;
                [current show:@"Records returned" value:[@(current.sampleCount) stringValue]];
                if (errorText) [current show:@"Error" value:errorText];
                if (value) [current received:value];
            });
            return YES;
        };
        proxy.completed = ^(id source, id fetchedRequest) {
            if (source != weakReader) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                SGProbe *probe = weakSelf;
                if (!probe.running || probe.generation != generation) return;
                if (!probe.sampleCount) [probe received:SGL(@"No ambient light records were returned. An empty result alone does not confirm protection.")];
                probe.running = NO;
                [probe clearResearch];
                [probe show:@"Research query completion" value:SGL(@"Completed successfully")];
                [probe show:@"Status" value:SGL(@"Research query finished.")];
            });
        };
        proxy.failed = ^(id source, id fetchedRequest, NSError *error) {
            if (source != weakReader) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                SGProbe *probe = weakSelf;
                if (!probe.running || probe.generation != generation) return;
                probe.running = NO;
                [probe clearResearch];
                [probe error:error];
                [probe show:@"Research query completion" value:SGL(@"Failed")];
                [probe show:@"Status" value:SGL(@"Research query failed.")];
            });
        };
        proxy.authorizationChanged = ^(id source, NSInteger status) {
            if (source != weakReader) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                SGProbe *probe = weakSelf;
                if (probe.running && probe.generation == generation) [probe show:@"Permission" value:SGResearchAuthorizationText(status)];
            });
        };
        ((void (*)(id, SEL, id))setDelegate)(reader, delegateSelector, proxy);
        [self show:@"Requested period" value:[NSString stringWithFormat:@"%@ – %@",
            SGDateText([NSDate dateWithTimeIntervalSinceReferenceDate:toCFAbsoluteTime(start)]),
            SGDateText([NSDate dateWithTimeIntervalSinceReferenceDate:toCFAbsoluteTime(end)])]];
        [self show:@"Records returned" value:@"0"];
        [self show:@"Research query completion" value:SGL(@"Not received")];
        [self show:@"Status" value:SGL(@"Waiting for saved ambient light readings…")];
        ((void (*)(id, SEL, id))fetch)(reader, fetchSelector, request);
    } @catch (NSException *exception) {
        self.running = NO;
        [self clearResearch];
        [self show:@"Error" value:exception.reason];
        [self show:@"Research query completion" value:SGL(@"Failed")];
        [self show:@"Status" value:SGL(@"Research query failed.")];
    }
}
- (void)startHealth {
    if (![HKHealthStore isHealthDataAvailable]) {
        [self show:@"Value" value:SGL(@"Not available on this device.")]; [self stop]; return;
    }
    self.healthStore = self.healthStore ?: [HKHealthStore new];
    HKQuantityType *type = [HKObjectType quantityTypeForIdentifier:HKQuantityTypeIdentifierHeartRate];
    NSSortDescriptor *sort = [NSSortDescriptor sortDescriptorWithKey:HKSampleSortIdentifierEndDate ascending:NO];
    __weak typeof(self) weakSelf = self;
    NSUInteger generation = self.generation;
    self.healthQuery = [[HKSampleQuery alloc] initWithSampleType:type predicate:nil limit:1 sortDescriptors:@[sort] resultsHandler:^(HKSampleQuery *query, NSArray<HKSample *> *results, NSError *error) {
        if (!weakSelf.running || weakSelf.generation != generation) return;
        [weakSelf error:error];
        HKQuantitySample *sample = (HKQuantitySample *)results.firstObject;
        if (sample) {
            HKUnit *unit = [[HKUnit countUnit] unitDividedByUnit:[HKUnit minuteUnit]];
            [weakSelf received:[NSString stringWithFormat:@"%.2f / min\n%@", [sample.quantity doubleValueForUnit:unit], sample.endDate]];
        } else [weakSelf received:SGL(@"No saved reading was returned.")];
    }];
    @try { [self.healthStore executeQuery:self.healthQuery]; }
    @catch (NSException *exception) { [self show:@"Error" value:exception.reason]; [self stop]; }
}
- (void)stop {
    [self stopKeepingLocationManager:NO];
}
- (void)stopKeepingLocationManager:(BOOL)keepLocationManager {
    BOOL hadSavedSample = [self hasSavedSample];
    if (!self.running && !keepLocationManager && self.savedLocationSample) [self discardLocationManager];
    [self clearSavedSample];
    if ([self isCameraPickerCheck]) {
        self.cameraPicker.delegate = nil;
        if (self.running) [self finishCameraPickerWithStatus:@"Stopped"];
        return;
    }
    if ([self.identifier isEqualToString:@"camera-document"]) {
        self.documentScanner.delegate = nil;
        if (self.running) [self finishDocumentScanWithStatus:@"Stopped"];
        else if (hadSavedSample) [self show:@"Status" value:SGL(@"Stopped")];
        return;
    }
    self.motionComparisonSample = nil;
    self.motionComparisonAttitude = nil;
    self.motionComparisonTime = nil;
    [self.values removeObjectForKey:@"Next sample comparison"];
    if (!self.running) {
        if ([self.replayKitCheck canRequestStop]) {
            [self.replayKitCheck requestStop];
        } else if (self.audioQueueStorage) {
            [self.values removeObjectForKey:@"Error"];
            if ([self finishAudioQueueInput]) [self show:@"Status" value:SGL(@"Stopped")];
        } else if (hadSavedSample) [self show:@"Status" value:SGL(@"Stopped")];
        return;
    }
    // Publish samples received since the last screen capture refresh before invalidating the run.
    if (self.screenCaptureCheck) [self.timer fire];
    self.running = NO;
    self.generation++;
    if (self.locationCacheObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:self.locationCacheObserver];
        self.locationCacheObserver = nil;
    }
    [self.timer invalidate];
    self.timer = nil;
    SGScreenCaptureCheck *screenCapture = self.screenCaptureCheck;
    self.screenCaptureStopRequested = NO;
    self.screenCaptureCheck = nil;
    [screenCapture stop];
    if (self.arSession && [self isARAudioCheck]) [self showARAudioReadings];
    if (self.replayKitCheck == SGActiveReplayKitCheck && self.replayKitCheck) {
        [self.replayKitCheck requestStop];
        [self.values addEntriesFromDictionary:self.replayKitCheck.readings];
    }
    if (self.processInfoObserver) [NSNotificationCenter.defaultCenter removeObserver:self.processInfoObserver];
    self.processInfoObserver = nil;
    [self stopCellular];
    [self clearResearch];
    [self stopLocationUpdater];
    [self stopLocationCondition];
    self.mapLocationView.delegate = nil;
    self.mapLocationView.showsUserLocation = NO;
    self.mapLocationView = nil;
    [self stopLegacyAcceleration];
    if (!self.presentationMotionManager) {
        [self.motionManager stopAccelerometerUpdates];
        [self.motionManager stopGyroUpdates];
        [self.motionManager stopMagnetometerUpdates];
        [self.motionManager stopDeviceMotionUpdates];
    } else if ([self.identifier isEqualToString:@"accel"]) {
        [self.motionManager stopAccelerometerUpdates];
    } else if ([self.identifier isEqualToString:@"gyro"]) {
        [self.motionManager stopGyroUpdates];
    } else if ([self.identifier isEqualToString:@"magnetic"]) {
        [self.motionManager stopMagnetometerUpdates];
    } else if ([self.identifier isEqualToString:@"motion"]) {
        [self.motionManager stopDeviceMotionUpdates];
    }
    [self.firstMotionQueue cancelAllOperations];
    self.firstMotionQueue.suspended = NO;
    self.firstMotionQueue = nil;
    if ([self.pedometer respondsToSelector:@selector(stopPedometerUpdates)]) [self.pedometer stopPedometerUpdates];
    self.pedometer = nil;
    if (self.pedometerEventsStarted) {
        SEL operation = @selector(stopPedometerEventUpdates);
        IMP finish = SGTypedProbeMethod(object_getClass(self.pedometerEventManager), operation, @encode(void), 0, NULL);
        if (finish) ((void (*)(id, SEL))finish)(self.pedometerEventManager, operation);
    }
    self.pedometerEventsStarted = NO;
    self.pedometerEventManager = nil;
    if ([self.legacyStepCounter respondsToSelector:@selector(stopStepCountingUpdates)]) [self.legacyStepCounter stopStepCountingUpdates];
    self.legacyStepCounter = nil;
    if ([self.activityManager respondsToSelector:@selector(stopActivityUpdates)]) [self.activityManager stopActivityUpdates];
    self.activityManager = nil;
    if (self.relativeAltitudeStarted) [self.altimeter stopRelativeAltitudeUpdates];
    if (self.absoluteAltitudeStarted) {
        SEL operation = NSSelectorFromString(@"stopAbsoluteAltitudeUpdates");
        IMP finish = SGTypedProbeMethod(object_getClass(self.altimeter), operation, @encode(void), 0, NULL);
        if (finish) ((void (*)(id, SEL))finish)(self.altimeter, operation);
    }
    self.relativeAltitudeStarted = NO;
    self.absoluteAltitudeStarted = NO;
    self.altimeter = nil;
    [self stopAmbientPressure];
    IMP stopHeadphones = SGTypedProbeMethod(object_getClass(self.headphoneManager), @selector(stopDeviceMotionUpdates), @encode(void), 0, NULL);
    if (stopHeadphones) {
        ((void (*)(id, SEL))stopHeadphones)(self.headphoneManager, @selector(stopDeviceMotionUpdates));
        [self readHeadphoneStatus];
    }
    self.headphoneManager = nil;
    if ([self isRegionCheck]) {
        if ([self regionMethodsAvailable]) [self removeOwnedRegionsShowingPreviousRun:NO];
        self.regionObserver = nil;
        self.checkRegion = nil;
        self.regionStateRequested = NO;
        self.regionRegistrationAction = 0;
        self.regionCallbackOrder = nil;
    } else if ([self.identifier isEqualToString:@"location-significant"]) {
        if (self.significantLocationStarted) [self.locationManager stopMonitoringSignificantLocationChanges];
        self.significantLocationStarted = NO;
    } else if ([self.identifier isEqualToString:@"location-visits"]) {
        [self requestOwnedVisitStop];
    } else {
        [self.locationManager stopUpdatingLocation];
        [self.locationManager stopUpdatingHeading];
    }
    if (!keepLocationManager) [self discardLocationManager];
    for (id observer in self.batteryObservers) [NSNotificationCenter.defaultCenter removeObserver:observer];
    self.batteryObservers = nil;
    if (self.brightnessObserver) [NSNotificationCenter.defaultCenter removeObserver:self.brightnessObserver];
    self.brightnessObserver = nil;
    if (self.proximityObserver) [NSNotificationCenter.defaultCenter removeObserver:self.proximityObserver];
    self.proximityObserver = nil;
    if (self.restoreProximityMonitoring) self.restoreProximityMonitoring();
    self.restoreProximityMonitoring = nil;
    if (self.ownsDeviceMonitoring) {
        if ([self.identifier isEqualToString:@"battery"]) UIDevice.currentDevice.batteryMonitoringEnabled = self.priorBatteryMonitoring;
        if (self.orientationObserver) {
            [NSNotificationCenter.defaultCenter removeObserver:self.orientationObserver];
            self.orientationObserver = nil;
            UIDevice *device = UIDevice.currentDevice;
            [device endGeneratingDeviceOrientationNotifications];
            [self show:@"Orientation notices enabled" value:SGL(device.generatesDeviceOrientationNotifications ? @"On" : @"Off")];
        }
        self.ownsDeviceMonitoring = NO;
    }
    AVAudioRecorder *recorder = self.recorder;
    if (recorder) {
        NSTimeInterval timeBeforeStop = recorder.currentTime;
        [recorder stop];
        NSTimeInterval timeAfterStop = recorder.currentTime;
        self.recorder = nil;
        if (timeBeforeStop > 0) {
            [self show:@"Recorder time after stopping" value:[NSString stringWithFormat:@"%.6f s", timeAfterStop]];
        }
    }
    if (self.recordingURL) {
        NSError *error = nil;
        if (![NSFileManager.defaultManager removeItemAtURL:self.recordingURL error:&error] && error.code != NSFileNoSuchFileError) [self error:error];
        self.recordingURL = nil;
    }
    if (self.engine) {
        [self stopEngineInputObservation];
        [self.engine stop];
        if (self.audioSinkStorage) [self showAudioSinkCounters];
        self.audioSinkStorage = nil;
        if (self.hasAudioTap) [self.engine.inputNode removeTapOnBus:0];
        self.hasAudioTap = NO;
        if (self.finishMixedAudioCheck) {
            self.finishMixedAudioCheck();
            self.finishMixedAudioCheck = nil;
        }
        if (self.restoreMutedSpeechCheck) {
            self.restoreMutedSpeechCheck();
            self.restoreMutedSpeechCheck = nil;
            self.values[@"Engine running"] = SGL(self.engine.running ? @"On" : @"Off");
        }
        self.engine = nil;
    }
    [self stopAudioUnitInput];
    [self finishAudioQueueInput];
    if (self.audioState) {
        if (self.audioState->unit) {
            AudioOutputUnitStop(self.audioState->unit);
            if (self.audioState->renderNotifyRegistered) {
                OSStatus result = AudioUnitRemoveRenderNotify(self.audioState->unit, SGRemoteIORenderNotify, self.audioState);
                if (result != noErr) [self show:@"Error details" value:[NSString stringWithFormat:SGL(@"Could not stop read notifications (%d)."), (int)result]];
            }
            AudioUnitUninitialize(self.audioState->unit);
            AudioComponentInstanceDispose(self.audioState->unit);
        }
        if (!self.engineCounterStorage) {
            free(self.audioState->samples);
            free(self.audioState);
        }
        self.audioState = NULL;
        self.engineCounterStorage = nil;
    }
    AVCaptureVideoPreviewLayer *previewLayer = self.cameraPreviewLayer;
    self.cameraFocusOnceAction = nil;
    if (previewLayer) [self.values removeObjectsForKeys:@[@"Preview session running", @"Preview connection", @"Preview is showing video",
        @"Exposure offset", @"ISO", @"Exposure duration", @"Adjusting exposure", @"Exposure adjustment seen",
        @"Focus mode", @"One-shot focus locks", @"Focus request", @"Adjusting focus", @"Focus adjustment seen",
        @"Adjusting white balance", @"White balance adjustment seen",
        @"Lens position", @"White balance (RGB)", @"Scene white balance (RGB)", @"Camera reading changes", @"Scene change notices"]];
    NSUInteger stoppedGeneration = self.generation;
    dispatch_async(self.captureQueue, ^{
        if (![self stopCameraSceneMonitoring]) dispatch_async(dispatch_get_main_queue(), ^{
            if (self.generation == stoppedGeneration) [self show:@"Error details" value:SGL(@"Could not restore scene change monitoring.")];
        });
        AVCaptureSession *capture = self.captureSession;
        [self.movieRecording requestStop];
        self.movieRecording = nil;
        [self.livePhotoCapture finish];
        self.livePhotoCapture = nil;
        const char *delegateAndQueue[] = {@encode(id), @encode(dispatch_queue_t)};
        SEL syncDelegate = @selector(setDelegate:queue:);
        IMP finishSynchronization = SGTypedProbeMethod(object_getClass(self.metadataSynchronizer), syncDelegate, @encode(void), 2, delegateAndQueue);
        if (finishSynchronization) ((void (*)(id, SEL, id, dispatch_queue_t))finishSynchronization)(self.metadataSynchronizer, syncDelegate, nil, NULL);
        SEL metadataDelegate = @selector(setMetadataObjectsDelegate:queue:);
        IMP finishMetadata = SGTypedProbeMethod(object_getClass(self.metadataOutput), metadataDelegate, @encode(void), 2, delegateAndQueue);
        if (finishMetadata) ((void (*)(id, SEL, id, dispatch_queue_t))finishMetadata)(self.metadataOutput, metadataDelegate, nil, NULL);
        SEL videoDelegate = @selector(setSampleBufferDelegate:queue:);
        IMP finishVideo = SGTypedProbeMethod(object_getClass(self.metadataVideoOutput), videoDelegate, @encode(void), 2, delegateAndQueue);
        if (finishVideo) ((void (*)(id, SEL, id, dispatch_queue_t))finishVideo)(self.metadataVideoOutput, videoDelegate, nil, NULL);
        if ([self.directCaptureOutput isKindOfClass:AVCaptureVideoDataOutput.class]) {
            [(AVCaptureVideoDataOutput *)self.directCaptureOutput setSampleBufferDelegate:nil queue:NULL];
        } else {
            [(AVCaptureAudioDataOutput *)self.directCaptureOutput setSampleBufferDelegate:nil queue:NULL];
        }
        self.directCaptureOutput = nil;
        [self.depthCaptureOutput setDelegate:nil callbackQueue:NULL];
        self.depthCaptureOutput = nil;
        self.depthCaptureGeneration = 0;
        self.pendingDepthPresentation = nil;
        self.savedCaptureAudioChannel = nil;
        self.directCaptureGeneration = 0;
        if (self.captureErrorObserver) [NSNotificationCenter.defaultCenter removeObserver:self.captureErrorObserver];
        self.captureErrorObserver = nil;
        self.metadataSynchronizer = nil;
        self.metadataOutput = nil;
        self.metadataVideoOutput = nil;
        self.metadataAudioOutput = nil;
        self.metadataDepthOutput = nil;
        self.metadataConnectionMediaType = nil;
        self.originalDetectionConnection = nil;
        self.firstBlankDetectionUpdate = nil;
        self.metadataUninjected = NO;
        self.metadataCaptureGeneration = 0;
        self.metadataDisplayScheduled = NO;
        self.metadataPendingDisplay = nil;
        self.captureSession = nil;
        self.photoOutput = nil;
        self.photoCaptureGeneration = 0;
        self.photoRequestID = 0;
        self.photoRequestPending = NO;
        self.photoDepthRequested = NO;
        self.portraitMatteRequested = NO;
        self.semanticMatteTypes = nil;
        self.legacyPhotoOutput = nil;
        [self.cameraDeviceObserver invalidate];
        self.cameraDeviceObserver = nil;
        if (![self restoreCameraFocusMode]) dispatch_async(dispatch_get_main_queue(), ^{
            if (self.generation == stoppedGeneration) [self show:@"Error details" value:SGL(@"Could not restore the previous focus mode.")];
        });
        [capture stopRunning];
        if (previewLayer && capture) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (previewLayer.session == capture) previewLayer.session = nil;
            });
        }
    });
    if (self.audioSessionActive) {
        NSError *error = nil;
        [AVAudioSession.sharedInstance setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:&error];
        [self error:error];
        self.audioSessionActive = NO;
    }
    [self.central stopScan];
    self.central.delegate = nil;
    self.central = nil;
    if (self.pathMonitor) { nw_path_monitor_cancel(self.pathMonitor); self.pathMonitor = nil; }
    [self.tagSession invalidateSession];
    self.tagSession = nil;
    [self stopARRaycastCheck];
    [self.arSession pause];
    if (self.arSurfaceView) {
        [self publishARViewCounts];
        self.arRenderingPaused = NO;
        self.arSurfaceView.delegate = nil;
        [self.arSurfaceView removeFromSuperview];
        self.arSurfaceView = nil;
        self.arRenderedSampleMarker = nil;
    } else self.arSession.delegate = nil;
    self.arSession = nil;
    self.arCheckAnchorIdentifier = nil;
    self.arCheckAnchor = nil;
    self.arCheckAnchorSeen = NO;
    self.arSessionGeneration = 0;
    self.arWorldMapPending = NO;
    if (self.arReferenceObjectPending) {
        self.arReferenceObjectPending = NO;
        [self show:@"Reference object" value:SGL(@"Stopped")];
    }
    SEL setControllerActive = NSSelectorFromString(@"setSensorsActive:");
    const char *controllerActiveArguments[] = {@encode(BOOL)};
    for (GCMotion *motion in self.controllerMotions) {
        motion.valueChangedHandler = nil;
        NSNumber *prior = self.controllerPriorActive[[NSValue valueWithNonretainedObject:motion]];
        if (prior) {
            IMP setter = SGTypedProbeMethod(object_getClass(motion), setControllerActive, @encode(void), 1, controllerActiveArguments);
            if (setter) ((void (*)(id, SEL, BOOL))setter)(motion, setControllerActive, prior.boolValue);
        }
    }
    self.controllerMotions = nil;
    self.controllerPriorActive = nil;
    self.homeManager.delegate = nil;
    self.homeManager = nil;
    if (self.healthQuery) [self.healthStore stopQuery:self.healthQuery];
    self.healthQuery = nil;
    NSString *status = [self.identifier isEqualToString:@"recorded-motion-request"] ? @"Check stopped. Submitted recording requests cannot be cancelled here." :
        (([self.identifier isEqualToString:@"photo"] || [self isLegacyPhotoCheck]) ? @"Check stopped. A photo already requested may still finish." :
        ([self isResearchCheck] ? @"Check stopped. A query already submitted may still finish." :
        ([self.identifier isEqualToString:@"location-visits"] || [self isReplayKitCheck] || self.audioQueueStorage ? @"Check stopped." : @"Stopped")));
    [self show:@"Status" value:SGL(status)];
}
@end
