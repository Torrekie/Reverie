// Object-only fixture for the ordinary Check App. No location service is started.
#import <Foundation/Foundation.h>
#import <CoreLocation/CoreLocation.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <notify.h>
#include <string.h>
#include <unistd.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

@interface CLVisit (SGFixtureMethods)
- (instancetype)initWithCoordinate:(CLLocationCoordinate2D)coordinate horizontalAccuracy:(CLLocationAccuracy)accuracy
                       arrivalDate:(NSDate *)arrival departureDate:(NSDate *)departure detectionDate:(NSDate *)detection;
- (NSDate *)detectionDate;
@end
@interface CLFloor (SGFixtureMethods)
- (instancetype)initWithLevel:(NSInteger)level;
@end

static const char *const CoreLocationPath = "/System/Library/Frameworks/CoreLocation.framework/CoreLocation";
static NSArray *subjects, *controls, *fixedCopies;
static NSArray *firstFixedSettings;
static NSMutableDictionary *phases;

static const char *ImagePath(const void *address) {
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info info = {0};
    return address && dladdr(address, &info) ? info.dli_fname : NULL;
}

static void *LoadedSymbol(const char *library, const char *symbol, BOOL *seen) {
    for (uint32_t index = 0; index < _dyld_image_count(); index++) {
        const char *path = _dyld_get_image_name(index);
        const char *slash = path ? strrchr(path, '/') : NULL;
        if (!slash || strcmp(slash + 1, library)) continue;
        *seen = YES;
        void *image = dlopen(path, RTLD_NOLOAD | RTLD_LAZY | RTLD_LOCAL | RTLD_FIRST);
        if (!image) return NULL;
        void *address = dlsym(image, symbol);
        const char *owner = ImagePath(address);
        dlclose(image);
        return owner && !strcmp(owner, path) ? address : NULL;
    }
    return NULL;
}

static BOOL FixtureMethod(Class cls, SEL selector, const char *result, const char *const *arguments,
                          NSUInteger count, NSSet *installed) {
    Method method = class_getInstanceMethod(cls, selector);
    const char *classPath = class_getImageName(cls);
    if (!classPath || strcmp(classPath, CoreLocationPath) || !method ||
        method == class_getInstanceMethod(class_getSuperclass(cls), selector)) return NO;
    NSMethodSignature *sig = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (sig.numberOfArguments != count + 2 || strcmp(sig.methodReturnType, result) ||
        strcmp([sig getArgumentTypeAtIndex:0], @encode(id)) || strcmp([sig getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    for (NSUInteger index = 0; index < count; index++) {
        const char *actual = [sig getArgumentTypeAtIndex:index + 2];
        if (!strcmp(arguments[index], "@") && actual[0] == '@' && actual[1] != '?') continue;
        if (strcmp(actual, arguments[index])) return NO;
    }
    const char *owner = ImagePath((const void *)method_getImplementation(method));
    if (owner && !strcmp(owner, CoreLocationPath)) return YES;
    return [installed containsObject:[NSString stringWithFormat:@"%@ %@", NSStringFromClass(cls), NSStringFromSelector(selector)]];
}

static NSString *ObjectContracts(NSSet *installed) {
    const char *visitArgs[] = {@encode(CLLocationCoordinate2D), @encode(CLLocationAccuracy), "@", "@", "@"};
    if (!FixtureMethod(CLVisit.class, @selector(initWithCoordinate:horizontalAccuracy:arrivalDate:departureDate:detectionDate:),
                       "@", visitArgs, 5, nil)) return @"Native CLVisit initializer unavailable";
    const char *floorArgs[] = {@encode(NSInteger)};
    if (!FixtureMethod(CLFloor.class, @selector(initWithLevel:), "@", floorArgs, 1, nil))
        return @"Native CLFloor initializer unavailable";
    if (!FixtureMethod(CLVisit.class, @selector(detectionDate), "@", NULL, 0, installed))
        return @"CLVisit detectionDate ABI or original implementation unavailable";
    return nil;
}

static NSArray *NewSubjects(NSInteger level) {
    NSDate *arrival = [NSDate dateWithTimeIntervalSinceReferenceDate:123456 + level];
    CLVisit *visit = [[CLVisit alloc] initWithCoordinate:CLLocationCoordinate2DMake(12.5, -43.75)
        horizontalAccuracy:23 arrivalDate:arrival departureDate:[arrival dateByAddingTimeInterval:3600]
        detectionDate:[arrival dateByAddingTimeInterval:120]];
    CLFloor *floor = [[CLFloor alloc] initWithLevel:level];
    return object_getClass(visit) == CLVisit.class && object_getClass(floor) == CLFloor.class ? @[visit, floor] : nil;
}

static NSDictionary *Values(id object) {
    if (object_getClass(object) == CLFloor.class) return @{@"level": @([(CLFloor *)object level])};
    if (object_getClass(object) != CLVisit.class) return @{@"error": @"Unexpected object class"};
    CLVisit *visit = object;
    CLLocationCoordinate2D coordinate = visit.coordinate;
    return @{@"latitude": @(coordinate.latitude), @"longitude": @(coordinate.longitude),
        @"accuracy": @(visit.horizontalAccuracy), @"arrival": visit.arrivalDate ?: @"missing",
        @"departure": visit.departureDate ?: @"missing", @"detection": visit.detectionDate ?: @"missing"};
}

static NSDictionary *Reading(id object, id copy) {
    NSError *error = nil;
    NSData *archive = [NSKeyedArchiver archivedDataWithRootObject:object requiringSecureCoding:YES error:&error];
    id decoded = archive ? [NSKeyedUnarchiver unarchivedObjectOfClass:[object class] fromData:archive error:&error] : nil;
    return @{@"saved": Values(object), @"copy": Values(copy), @"distinctCopy": @(copy != object),
        @"decoded": decoded ? Values(decoded) : @{@"error": error.localizedDescription ?: @"No decoded object"}};
}

static NSDictionary *ReadPhase(NSString *phase) {
    BOOL coreSeen = NO, sensorsSeen = NO;
    CFDictionaryRef (*copyStatus)(void) = LoadedSymbol("Reverie.dylib", "SGCopyStatus", &coreSeen);
    void (*mark)(id) = LoadedSymbol("ReverieSensors.dylib", "SGLocationMarkNativeObject", &sensorsSeen);
    BOOL baseline = [phase isEqualToString:@"baseline"];
    if (baseline && (coreSeen || sensorsSeen)) return @{@"error": @"Baseline requires Check without Reverie"};
    if (!baseline && (!copyStatus || !mark)) return @{@"error": @"Loaded Reverie status or Sensors marking function unavailable"};
    NSDictionary *status = copyStatus ? CFBridgingRelease(copyStatus()) : nil;
    NSString *mode = baseline ? @"uninjected" : status[@"effectiveModes"][@"location"];
    NSString *expected = [phase hasPrefix:@"fixed"] ? @"spoof" : [phase isEqualToString:@"unavailable"] ? phase : @"native";
    if (!baseline && (![status[@"configurationAvailable"] boolValue] || ![mode isEqual:expected]))
        return @{@"error": @"Requested phase does not match effective configuration", @"mode": mode ?: @"unknown"};
    NSArray *fixedSettings = nil;
    if ([mode isEqual:@"spoof"]) {
        NSDictionary *(*readRule)(NSString *) = LoadedSymbol("Reverie.dylib", "SGRule", &coreSeen);
        NSDictionary *rule = readRule ? readRule(@"location") : nil;
        if (!rule[@"latitude"] || !rule[@"longitude"] || !rule[@"accuracy"]) return @{@"error": @"Fixed settings unavailable"};
        fixedSettings = @[rule[@"latitude"], rule[@"longitude"], rule[@"accuracy"]];
    }
    NSMutableSet *installed = [NSMutableSet set];
    for (NSDictionary *hook in status[@"hooks"])
        if ([hook[@"library"][@"image"] isEqual:@"CoreLocation"]) [installed addObject:hook[@"entry"]];
    if (!baseline) {
        for (NSString *entry in @[@"CLVisit coordinate", @"CLVisit horizontalAccuracy", @"CLVisit arrivalDate",
                 @"CLVisit departureDate", @"CLVisit detectionDate", @"CLVisit copyWithZone:", @"CLVisit encodeWithCoder:",
                 @"CLFloor level", @"CLFloor copyWithZone:", @"CLFloor encodeWithCoder:"])
            if (![installed containsObject:entry]) return @{@"error": @"Required CoreLocation hook unavailable", @"entry": entry};
    }
    NSString *failure = ObjectContracts(installed);
    if (failure) return @{@"error": failure};
    if (!subjects) {
        if (!baseline && ![phase isEqual:@"native"]) return @{@"error": @"Read native first in this process"};
        NSArray *newSubjects = NewSubjects(17), *newControls = NewSubjects(-8);
        if (!newSubjects || !newControls) return @{@"error": @"Initializer did not return exact native objects"};
        if (!baseline) for (id object in newSubjects) mark(object);
        subjects = newSubjects;
        controls = newControls;
    }
    if (!fixedCopies && !baseline && ![phase isEqual:@"native"] && ![phase isEqual:@"fixed"])
        return @{@"error": @"Read fixed first to retain its copies"};
    id visitCopy = [subjects[0] copy], floorCopy = [subjects[1] copy];
    if (!visitCopy || !floorCopy) return @{@"error": @"Native copy did not return objects"};
    if ([phase isEqual:@"fixed"] && !fixedCopies) {
        fixedCopies = @[visitCopy, floorCopy];
        firstFixedSettings = fixedSettings;
    }
    NSMutableDictionary *result = [@{@"mode": mode, @"markedSubjects": @(!baseline),
        @"visit": Reading(subjects[0], visitCopy), @"floor": Reading(subjects[1], floorCopy),
        @"controlVisit": Reading(controls[0], [controls[0] copy]), @"controlFloor": Reading(controls[1], [controls[1] copy])} mutableCopy];
    if (fixedCopies) result[@"heldFixedCopies"] = @{@"visit": Values(fixedCopies[0]), @"floor": Values(fixedCopies[1])};
    if (fixedSettings) result[@"fixedSettingsChangedSinceFirst"] = @(![firstFixedSettings isEqual:fixedSettings]);
    return result;
}

static void WriteReceipt(NSString *status) {
    NSDictionary *receipt = @{@"pid": @(getpid()), @"scope": @"Constructed CoreLocation objects only",
        @"status": status, @"phases": phases};
    // Preserve native date precision and distantPast. Readers with a narrower
    // calendar range can compare the binary plist's reference-date seconds.
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:receipt format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    [data writeToFile:[NSTemporaryDirectory() stringByAppendingPathComponent:@"ReverieLocationObjectReadout.plist"] atomically:YES];
}

__attribute__((constructor)) static void InstallLocationReadout(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSBundle *app = NSBundle.mainBundle;
        if (getuid() != 501 || geteuid() != 501 || ![app.executablePath.lastPathComponent isEqual:@"ReverieCheck"] ||
            ![@[@"dev.torrekie.reverie.check", @"dev.torrekie.reverie.check.development"] containsObject:app.bundleIdentifier]) return;
        phases = [NSMutableDictionary new];
        for (NSString *phase in @[@"baseline", @"native", @"fixed", @"fixed-changed", @"unavailable", @"restored"]) {
            int token;
            NSString *name = [@"dev.torrekie.reverie.fixture.location-objects." stringByAppendingString:phase];
            if (notify_register_dispatch(name.UTF8String, &token, dispatch_get_main_queue(), ^(int unused) {
                @try { phases[phase] = ReadPhase(phase); }
                @catch (NSException *exception) { phases[phase] = @{@"error": exception.reason ?: exception.name}; }
                WriteReceipt(phase);
            }) != NOTIFY_STATUS_OK) { WriteReceipt([@"Registration failed for " stringByAppendingString:phase]); return; }
        }
        WriteReceipt(@"Ready");
    });
}
