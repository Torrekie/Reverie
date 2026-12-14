#import "SGRuntime.h"
#import "../Shared/SGSensorHistorySupport.h"
#import <CoreMotion/CMAccelerometer.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/runtime.h>
#import <os/log.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stddef.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <limits.h>

static Class SGHistoryListClass;
static Class SGHistorySampleClass;
static char SGHistoryListKey;
static char SGHistorySampleKey;
static NSObject *SGHistoryStoreLock;
static NSArray<NSString *> *SGHistoryEntries;
static _Atomic(IMP) SGHistoryRecordPredecessor, SGHistoryQueryPredecessor;

typedef struct {
    float x, y, z;
    uint64_t microseconds;
} SGHistoryAccelerationRecord;

typedef id (*SGHistorySampleInitializer)(id __attribute__((ns_consumed)), SEL,
    SGHistoryAccelerationRecord *, uint64_t, double, uint64_t) __attribute__((ns_returns_retained));
static SGHistorySampleInitializer SGHistoryNativeSampleInitializer;
static SEL SGHistoryNativeSampleInitSelector;

@interface SGHistorySampleValues : NSObject {
@public
    // The pointer encoding does not specify packing. The zero-filled storage
    // covers both the compact and naturally aligned record, including padding.
    SGHistoryAccelerationRecord neutral;
}
@property(nonatomic) CMAcceleration acceleration;
@property(nonatomic) NSTimeInterval timestamp;
@property(nonatomic, copy) NSDate *date;
@property(nonatomic) uint64_t identifier;
@end
@implementation SGHistorySampleValues
@end

static SGHistorySampleValues *SGHistoryValuesForNewSample(id sample) {
    if (SGHistoryNativeSampleInitializer) return objc_getAssociatedObject(sample, &SGHistorySampleKey);
    SGHistorySampleValues *values = [SGHistorySampleValues new];
    objc_setAssociatedObject(sample, &SGHistorySampleKey, values, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return values;
}

// Compiled Objective-C methods preserve the ARC ownership conventions of init/copy
// when their IMPs are installed on a subclass of the actual runtime data class.
@interface SGHistorySampleMethods : NSObject <NSSecureCoding, NSCopying>
@end
@implementation SGHistorySampleMethods
- (instancetype)init {
    // Keep a separate record alive with each sample, including decoded samples.
    SGHistorySampleValues *values = [SGHistorySampleValues new];
    self = SGHistoryNativeSampleInitializer(self, SGHistoryNativeSampleInitSelector, &values->neutral, 0, 0, 0);
    if (self) objc_setAssociatedObject(self, &SGHistorySampleKey, values, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return self;
}
+ (BOOL)supportsSecureCoding { return YES; }
- (CMAcceleration)acceleration { return [(SGHistorySampleValues *)objc_getAssociatedObject(self, &SGHistorySampleKey) acceleration]; }
- (NSTimeInterval)timestamp { return [(SGHistorySampleValues *)objc_getAssociatedObject(self, &SGHistorySampleKey) timestamp]; }
- (NSDate *)startDate { return [(SGHistorySampleValues *)objc_getAssociatedObject(self, &SGHistorySampleKey) date]; }
// The inspected startTime returns the same scalar used by native startDate's
// dateWithTimeIntervalSinceReferenceDate:, rather than seconds since boot.
- (double)startTime { return [self startDate].timeIntervalSinceReferenceDate; }
- (uint64_t)identifier { return [(SGHistorySampleValues *)objc_getAssociatedObject(self, &SGHistorySampleKey) identifier]; }
- (id)copyWithZone:(NSZone *)zone { (void)zone; return self; }
- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [self init];
    if (self) {
        SGHistorySampleValues *value = SGHistoryValuesForNewSample(self);
        value.acceleration = (CMAcceleration){[coder decodeDoubleForKey:@"x"], [coder decodeDoubleForKey:@"y"], [coder decodeDoubleForKey:@"z"]};
        value.timestamp = [coder decodeDoubleForKey:@"timestamp"];
        value.date = [coder decodeObjectOfClass:NSDate.class forKey:@"date"];
        value.identifier = (uint64_t)[coder decodeInt64ForKey:@"identifier"];
    }
    return self;
}
- (void)encodeWithCoder:(NSCoder *)coder {
    CMAcceleration acceleration = [self acceleration];
    [coder encodeDouble:acceleration.x forKey:@"x"];
    [coder encodeDouble:acceleration.y forKey:@"y"];
    [coder encodeDouble:acceleration.z forKey:@"z"];
    [coder encodeDouble:[self timestamp] forKey:@"timestamp"];
    [coder encodeObject:[self startDate] forKey:@"date"];
    [coder encodeInt64:(int64_t)[self identifier] forKey:@"identifier"];
}
- (NSString *)description {
    CMAcceleration acceleration = [self acceleration];
    return [NSString stringWithFormat:@"<%@: date=%@; timestamp=%g; identifier=%llu; acceleration=(%g, %g, %g)>",
        NSStringFromClass(object_getClass(self)), [self startDate], [self timestamp], (unsigned long long)[self identifier],
        acceleration.x, acceleration.y, acceleration.z];
}
@end

@interface SGHistoryListValues : NSObject {
@public
    unsigned long mutation;
}
@property(nonatomic, copy) NSArray<NSDictionary *> *intervals;
@property(nonatomic) CMAcceleration acceleration;
@property(nonatomic) NSUInteger intervalIndex;
@property(nonatomic) int64_t nextSample;
@property(nonatomic) BOOL started;
@property(nonatomic, copy) NSArray *chunk;
@end
@implementation SGHistoryListValues
@end

@interface SGHistoryListMethods : NSObject <NSFastEnumeration>
@end
@implementation SGHistoryListMethods
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state objects:(id __unsafe_unretained [])buffer count:(NSUInteger)count {
    SGHistoryListValues *values = objc_getAssociatedObject(self, &SGHistoryListKey);
    // The public list is single-threaded and the inspected native implementation
    // owns one consuming cursor. Keep each returned chunk alive until the next call.
    state->itemsPtr = buffer; state->mutationsPtr = &values->mutation;
    NSMutableArray *chunk = [NSMutableArray arrayWithCapacity:count];
    while (chunk.count < count && values.intervalIndex < values.intervals.count) {
        NSDictionary *interval = values.intervals[values.intervalIndex];
        int64_t first = [interval[@"first"] longLongValue], last = [interval[@"last"] longLongValue];
        if (!values.started) { values.nextSample = first; values.started = YES; }
        if (values.nextSample > last) { values.intervalIndex++; values.started = NO; continue; }
        double wall = (double)values.nextSample / 50.0;
        id sample = [SGHistorySampleClass new];
        if (!sample) break;
        SGHistorySampleValues *sampleValues = SGHistoryValuesForNewSample(sample);
        sampleValues.acceleration = values.acceleration;
        sampleValues.timestamp = [interval[@"uptime"] doubleValue] + wall - [interval[@"wall"] doubleValue];
        sampleValues.date = [NSDate dateWithTimeIntervalSinceReferenceDate:wall];
        sampleValues.identifier = [interval[@"identifier"] unsignedLongLongValue];
        buffer[chunk.count] = sample; [chunk addObject:sample]; values.nextSample++;
    }
    values.chunk = chunk; state->state++;
    return chunk.count;
}
- (NSString *)description {
    SGHistoryListValues *values = objc_getAssociatedObject(self, &SGHistoryListKey);
    return [NSString stringWithFormat:@"<%@: %lu recorded intervals>", NSStringFromClass(object_getClass(self)), (unsigned long)values.intervals.count];
}
@end

static BOOL SGHistoryMatchingMethods(Method actual, Method template) {
    if (!actual || !template) return NO;
    NSMethodSignature *left = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(actual)];
    NSMethodSignature *right = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(template)];
    if (left.numberOfArguments != right.numberOfArguments || strcmp(left.methodReturnType, right.methodReturnType)) return NO;
    for (NSUInteger i = 0; i < left.numberOfArguments; i++)
        if (strcmp([left getArgumentTypeAtIndex:i], [right getArgumentTypeAtIndex:i])) return NO;
    return YES;
}

static BOOL SGHistoryPrepareListClass(Class list) {
    SEL enumerate = @selector(countByEnumeratingWithState:objects:count:);
    Method enumerateTemplate = class_getInstanceMethod(SGHistoryListMethods.class, enumerate);
    if (!SGHistoryMatchingMethods(class_getInstanceMethod(list, enumerate), enumerateTemplate)) return NO;
    Class listSubclass = objc_allocateClassPair(list, "SGReverieSensorHistoryList", 0);
    if (!listSubclass) return NO;
    Method description = class_getInstanceMethod(SGHistoryListMethods.class, @selector(description));
    if (!class_addMethod(listSubclass, enumerate, method_getImplementation(enumerateTemplate), method_getTypeEncoding(enumerateTemplate)) ||
        !class_addMethod(listSubclass, @selector(description), method_getImplementation(description), method_getTypeEncoding(description))) {
        objc_disposeClassPair(listSubclass);
        return NO;
    }
    objc_registerClassPair(listSubclass);
    SGHistoryListClass = listSubclass;
    return YES;
}

static void SGHistoryPrepareSampleClass(Class sample, Method initializer) {
    NSArray<NSString *> *sampleMethods = SGRecorderHistorySampleMethodNames();
    for (NSString *name in sampleMethods) {
        SEL selector = NSSelectorFromString(name);
        if (!SGHistoryMatchingMethods(class_getInstanceMethod(sample, selector),
                                      class_getInstanceMethod(SGHistorySampleMethods.class, selector))) return;
    }
    Method secure = class_getClassMethod(sample, @selector(supportsSecureCoding));
    Method templateSecure = class_getClassMethod(SGHistorySampleMethods.class, @selector(supportsSecureCoding));
    if (!SGHistoryMatchingMethods(secure, templateSecure)) return;
    Class sampleSubclass = objc_allocateClassPair(sample, "SGReverieRecordedAcceleration", 0);
    if (!sampleSubclass) return;
    for (NSString *name in sampleMethods) {
        SEL selector = NSSelectorFromString(name); Method method = class_getInstanceMethod(SGHistorySampleMethods.class, selector);
        if (!class_addMethod(sampleSubclass, selector, method_getImplementation(method), method_getTypeEncoding(method))) goto failed;
    }
    if (!class_addMethod(object_getClass(sampleSubclass), @selector(supportsSecureCoding), method_getImplementation(templateSecure), method_getTypeEncoding(templateSecure))) goto failed;
    if (initializer) {
        Method init = class_getInstanceMethod(SGHistorySampleMethods.class, @selector(init));
        if (!class_addMethod(sampleSubclass, @selector(init), method_getImplementation(init), method_getTypeEncoding(init))) goto failed;
        SGHistoryNativeSampleInitializer = (SGHistorySampleInitializer)method_getImplementation(initializer);
        SGHistoryNativeSampleInitSelector = method_getName(initializer);
    }
    objc_registerClassPair(sampleSubclass);
    SGHistorySampleClass = sampleSubclass;
    return;
failed:
    objc_disposeClassPair(sampleSubclass);
}

static void SGHistoryReport(NSString *state, NSString *message, NSError *error) {
    SGRegisterModule(@"motionHistory", state, SGHistoryEntries);
    os_log_error(OS_LOG_DEFAULT, "Reverie motion history: %{public}@ (%{public}@:%ld)",
        message, error.domain ?: @"", (long)error.code);
}

static NSError *SGHistoryStoreError(NSString *description) {
    return [NSError errorWithDomain:@"dev.torrekie.reverie.motion-history" code:1
                          userInfo:@{NSLocalizedDescriptionKey: description}];
}

static NSString *SGHistoryBootIdentifier(void) {
    char value[128] = {0}; size_t length = sizeof(value);
    if (sysctlbyname("kern.bootsessionuuid", value, &length, NULL, 0) || !length || length >= sizeof(value)) return nil;
    value[length] = 0;
    NSUUID *identifier = [[NSUUID alloc] initWithUUIDString:[NSString stringWithUTF8String:value]];
    return identifier.UUIDString;
}

static NSURL *SGHistoryStoreDirectory(NSString **executable, NSString **bundle, NSError **error) {
    NSBundle *mainBundle = NSBundle.mainBundle;
    *executable = mainBundle.executablePath ?: NSProcessInfo.processInfo.arguments.firstObject;
    *bundle = mainBundle.bundleIdentifier ?: @"";
    NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    if (!support.isFileURL || !(*executable).length || ![(*executable) isAbsolutePath]) return nil;
    // Use the actual host's Application Support. No user home, jailbreak prefix,
    // container path or shared app-group identifier is assumed here.
    NSData *identity = [NSPropertyListSerialization dataWithPropertyList:@[*bundle, *executable]
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
    if (!identity) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH]; CC_SHA256(identity.bytes, (CC_LONG)identity.length, digest);
    NSMutableString *name = [NSMutableString stringWithCapacity:sizeof(digest) * 2];
    for (NSUInteger i = 0; i < sizeof(digest); i++) [name appendFormat:@"%02x", digest[i]];
    NSURL *directory = [[support URLByAppendingPathComponent:@"dev.torrekie.reverie" isDirectory:YES]
        URLByAppendingPathComponent:name isDirectory:YES];
    NSDictionary *attributes = @{NSFilePosixPermissions: @0700, NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication};
    if (![NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:attributes error:error] ||
        ![NSFileManager.defaultManager setAttributes:attributes ofItemAtPath:directory.path error:error]) return nil;
    return directory;
}

static BOOL SGHistoryInteger(id value, int64_t *result) {
    if (![value isKindOfClass:NSNumber.class]) return NO;
    double number = [value doubleValue];
    if (!isfinite(number) || number < 0 || number >= (double)INT64_MAX || floor(number) != number) return NO;
    *result = [value longLongValue]; return YES;
}

static BOOL SGHistoryValidLedger(id object, NSString *executable, NSString *bundle, NSString *boot) {
    if (![object isKindOfClass:NSDictionary.class] || ![object[@"version"] isEqual:@1] ||
        ![object[@"executable"] isEqual:executable] || ![object[@"bundle"] isEqual:bundle] ||
        ![object[@"boot"] isEqual:boot] || ![object[@"intervals"] isKindOfClass:NSArray.class]) return NO;
    int64_t next; if (!SGHistoryInteger(object[@"nextIdentifier"], &next) || next < 1) return NO;
    int64_t previous = -1;
    for (id interval in object[@"intervals"]) {
        if (![interval isKindOfClass:NSDictionary.class]) return NO;
        int64_t first, last, identifier;
        if (!SGHistoryInteger(interval[@"first"], &first) || !SGHistoryInteger(interval[@"last"], &last) ||
            !SGHistoryInteger(interval[@"identifier"], &identifier) || first > last || first <= previous ||
            identifier < 1 || identifier >= next) return NO;
        for (NSString *key in @[@"wall", @"uptime"]) if (![interval[key] isKindOfClass:NSNumber.class] || !isfinite([interval[key] doubleValue])) return NO;
        if ([interval[@"uptime"] doubleValue] < 0) return NO;
        previous = last;
    }
    return YES;
}

static BOOL SGHistoryWriteLedger(NSDictionary *ledger, NSURL *url, NSError **error) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:ledger format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
    if (!data) return NO;
    NSURL *temporary = [url.URLByDeletingLastPathComponent URLByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingString:@".tmp"]];
    int descriptor = open(temporary.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (descriptor < 0) { if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil]; return NO; }
    close(descriptor);
    BOOL written = [data writeToURL:temporary options:NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication error:error];
    if (written) written = [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0600,
        NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication} ofItemAtPath:temporary.path error:error];
    if (written && rename(temporary.fileSystemRepresentation, url.fileSystemRepresentation)) {
        if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil]; written = NO;
    }
    if (!written) [NSFileManager.defaultManager removeItemAtURL:temporary error:NULL];
    return written;
}

static BOOL SGHistoryCleanOlderSessions(NSURL *directory, NSString *boot, NSDate *now, NSError **error) {
    NSArray *files = [NSFileManager.defaultManager contentsOfDirectoryAtURL:directory
        includingPropertiesForKeys:@[NSURLContentModificationDateKey, NSURLIsRegularFileKey]
        options:NSDirectoryEnumerationSkipsHiddenFiles error:error];
    if (!files) return NO;
    for (NSURL *url in files) {
        if (![url.pathExtension isEqual:@"plist"] || [url.lastPathComponent.stringByDeletingPathExtension isEqual:boot] ||
            ![[NSUUID alloc] initWithUUIDString:url.lastPathComponent.stringByDeletingPathExtension]) continue;
        NSDictionary *values = [url resourceValuesForKeys:@[NSURLContentModificationDateKey, NSURLIsRegularFileKey] error:error];
        if (!values) return NO;
        NSDate *modified = values[NSURLContentModificationDateKey];
        if ([values[NSURLIsRegularFileKey] boolValue] && [modified isKindOfClass:NSDate.class] &&
            [now timeIntervalSinceDate:modified] >= 259200.0 && ![NSFileManager.defaultManager removeItemAtURL:url error:error]) return NO;
    }
    return YES;
}

// The caller holds the in-process lock; the separate lock file also serializes
// read/modify/rename across processes with the same exact executable identity.
static NSMutableDictionary *SGHistoryOpenLedger(NSURL **url, int *lock, NSDate *now) {
    NSError *error = nil; NSString *executable = nil, *bundle = nil;
    NSString *boot = SGHistoryBootIdentifier();
    if (!boot) { SGHistoryReport(@"unsupportedContext", @"The current startup session could not be identified.", nil); return nil; }
    NSURL *directory = SGHistoryStoreDirectory(&executable, &bundle, &error);
    if (!directory) {
        SGHistoryReport(error ? @"storageError" : @"unsupportedContext", @"The recording folder is not available.", error); return nil;
    }
    NSURL *lockURL = [directory URLByAppendingPathComponent:@"records.lock"];
    *lock = open(lockURL.fileSystemRepresentation, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    if (*lock < 0 || flock(*lock, LOCK_EX)) {
        error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
        if (*lock >= 0) close(*lock); *lock = -1;
        SGHistoryReport(@"storageError", @"The recording folder could not be opened.", error); return nil;
    }
    if (![NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0600,
        NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication} ofItemAtPath:lockURL.path error:&error] ||
        !SGHistoryCleanOlderSessions(directory, boot, now, &error)) {
        SGHistoryReport(@"storageError", @"Saved recordings could not be maintained.", error); return nil;
    }
    *url = [directory URLByAppendingPathComponent:[boot stringByAppendingString:@".plist"]];
    NSData *data = [NSData dataWithContentsOfURL:*url options:0 error:&error];
    if (!data) {
        if ([error.domain isEqual:NSCocoaErrorDomain] && error.code == NSFileReadNoSuchFileError)
            return [@{@"version": @1, @"executable": executable, @"bundle": bundle, @"boot": boot,
                      @"nextIdentifier": @1, @"intervals": @[]} mutableCopy];
        SGHistoryReport(@"storageError", @"Saved recordings could not be read.", error); return nil;
    }
    id ledger = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:&error];
    if (!SGHistoryValidLedger(ledger, executable, bundle, boot)) {
        SGHistoryReport(@"storageError", @"The saved recording history is not readable.", error ?: SGHistoryStoreError(@"The saved recording history is not readable.")); return nil;
    }
    return [ledger mutableCopy];
}

static NSArray<NSDictionary *> *SGHistoryRetainedIntervals(NSArray<NSDictionary *> *intervals, int64_t cutoff) {
    NSMutableArray *result = [NSMutableArray array];
    for (NSDictionary *interval in intervals) {
        if ([interval[@"last"] longLongValue] < cutoff) continue;
        NSMutableDictionary *kept = [interval mutableCopy];
        if ([kept[@"first"] longLongValue] < cutoff) kept[@"first"] = @(cutoff);
        [result addObject:kept];
    }
    return result;
}

static void SGHistoryCloseLedger(int lock) { if (lock >= 0) { flock(lock, LOCK_UN); close(lock); } }

static id SGHistoryCreateList(NSArray<NSDictionary *> *intervals, NSDictionary *rule) {
    SGHistoryListValues *values = [SGHistoryListValues new]; values.intervals = intervals;
    values.acceleration = (CMAcceleration){[rule[@"x"] doubleValue], [rule[@"y"] doubleValue], [rule[@"z"] doubleValue]};
    id list = [SGHistoryListClass new];
    objc_setAssociatedObject(list, &SGHistoryListKey, values, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return list;
}

static BOOL SGHistorySampleIndex(double wall, int64_t *index) {
    double ticks = floor(wall * 50.0);
    if (!isfinite(ticks) || ticks < 0 || ticks >= (double)INT64_MAX) return NO;
    *index = (int64_t)ticks; return YES;
}

static void SGHistoryRecord(id recorder, SEL selector, NSTimeInterval duration) {
    if (SGCurrentMode(@"motionHistory") == SGModeNative) {
        IMP predecessor = atomic_load_explicit(&SGHistoryRecordPredecessor, memory_order_acquire);
        ((void (*)(id, SEL, NSTimeInterval))predecessor)(recorder, selector, duration);
        return;
    }
    if (!isfinite(duration) || duration <= 0) { SGHistoryReport(@"invalidRequest", @"The requested recording length is not valid.", nil); return; }
    @synchronized (SGHistoryStoreLock) {
        NSDate *now = NSDate.date; double wall = now.timeIntervalSinceReferenceDate, uptime = NSProcessInfo.processInfo.systemUptime;
        int64_t first, last, cutoff;
        if (!SGHistorySampleIndex(wall, &first) || !SGHistorySampleIndex(wall + fmin(duration, 43200.0), &last) ||
            !SGHistorySampleIndex(wall - 259200.0, &cutoff)) { SGHistoryReport(@"invalidRequest", @"The recording time is not supported.", nil); return; }
        first++; cutoff++;
        NSURL *url = nil; int lock = -1;
        NSMutableDictionary *ledger = SGHistoryOpenLedger(&url, &lock, now);
        if (!ledger) { SGHistoryCloseLedger(lock); return; }
        NSMutableArray *intervals = [SGHistoryRetainedIntervals(ledger[@"intervals"], cutoff) mutableCopy];
        NSMutableArray *added = [NSMutableArray array]; int64_t cursor = first;
        uint64_t next = [ledger[@"nextIdentifier"] unsignedLongLongValue];
        for (NSDictionary *interval in intervals) {
            int64_t start = [interval[@"first"] longLongValue], end = [interval[@"last"] longLongValue];
            if (end < cursor) continue;
            if (start > last) break;
            if (start > cursor) {
                [added addObject:@{@"first": @(cursor), @"last": @(start - 1), @"wall": @(wall), @"uptime": @(uptime), @"identifier": @(next++)}];
            }
            if (end >= cursor) cursor = end + 1;
            if (cursor > last) break;
        }
        if (cursor <= last) [added addObject:@{@"first": @(cursor), @"last": @(last), @"wall": @(wall), @"uptime": @(uptime), @"identifier": @(next++)}];
        [intervals addObjectsFromArray:added];
        [intervals sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"first"] compare:b[@"first"]]; }];
        ledger[@"intervals"] = intervals; ledger[@"nextIdentifier"] = @(next);
        NSError *error = nil; BOOL saved = SGHistoryWriteLedger(ledger, url, &error); SGHistoryCloseLedger(lock);
        if (!saved) SGHistoryReport(@"storageError", @"The requested recording could not be saved.", error);
        else SGRegisterModule(@"motionHistory", SGHistorySampleClass ? @"partial" : @"fixedDataUnavailable", SGHistoryEntries);
    }
}

static id SGHistoryQuery(id recorder, SEL selector, NSDate *from, NSDate *to) {
    NSDictionary *rule = SGRule(@"motionHistory"); SGMode mode = SGModeForRule(rule);
    if (mode == SGModeNative) {
        IMP predecessor = atomic_load_explicit(&SGHistoryQueryPredecessor, memory_order_acquire);
        id result = ((id (*)(id, SEL, id, id))predecessor)(recorder, selector, from, to);
        // Native history retrieval can block. A newly protected rule must not
        // receive a real list produced while that request was in flight.
        rule = SGRule(@"motionHistory"); mode = SGModeForRule(rule);
        if (mode == SGModeNative) return result;
    }
    double lower = from.timeIntervalSinceReferenceDate, upper = to.timeIntervalSinceReferenceDate;
    if (!from || !to || !isfinite(lower) || !isfinite(upper) || lower > upper ||
        !isfinite(upper - lower) || upper - lower > 43200.0) {
        SGHistoryReport(@"invalidRequest", @"The requested time range is not valid.", nil); return nil;
    }
    // Recording requests still save their intervals. An empty read does not
    // depend on the ledger and must preserve any recording error diagnostics.
    if (mode == SGModeUnavailable && SGHistoryListClass) return SGHistoryCreateList(@[], rule);
    if (!SGHistorySampleClass) {
        SGHistoryReport(@"fixedDataUnavailable", mode == SGModeUnavailable ? @"An empty recording list is not available with this system library." :
            @"Fixed recordings are not available with this system library.", nil);
        return nil;
    }
    NSMutableArray *result;
    @synchronized (SGHistoryStoreLock) {
        NSDate *now = NSDate.date; double wall = now.timeIntervalSinceReferenceDate;
        // This fixed source deliberately follows the local SDK's (from,to]
        // boundary. Current web documentation uses a different boundary.
        lower = fmax(lower, wall - 259200.0); upper = fmin(upper, wall);
        int64_t cutoff;
        if (!SGHistorySampleIndex(wall - 259200.0, &cutoff)) { SGHistoryReport(@"invalidRequest", @"The requested recording time is not supported.", nil); return nil; }
        cutoff++;
        NSURL *url = nil; int lock = -1;
        NSMutableDictionary *ledger = SGHistoryOpenLedger(&url, &lock, now);
        if (!ledger) { SGHistoryCloseLedger(lock); return nil; }
        NSArray *retained = SGHistoryRetainedIntervals(ledger[@"intervals"], cutoff);
        if (![retained isEqual:ledger[@"intervals"]]) {
            ledger[@"intervals"] = retained; NSError *error = nil;
            if (!SGHistoryWriteLedger(ledger, url, &error)) {
                SGHistoryCloseLedger(lock); SGHistoryReport(@"storageError", @"Expired recordings could not be removed.", error); return nil;
            }
        }
        if (upper <= lower) {
            SGHistoryCloseLedger(lock);
            SGRegisterModule(@"motionHistory", @"partial", SGHistoryEntries);
            return SGHistoryCreateList(@[], rule);
        }
        int64_t first, last;
        if (!SGHistorySampleIndex(lower, &first) || !SGHistorySampleIndex(upper, &last)) {
            SGHistoryCloseLedger(lock); SGHistoryReport(@"invalidRequest", @"The requested recording time is not supported.", nil); return nil;
        }
        first++;
        result = [NSMutableArray array];
        for (NSDictionary *interval in retained) {
            int64_t begin = MAX(first, [interval[@"first"] longLongValue]), end = MIN(last, [interval[@"last"] longLongValue]);
            if (begin > end) continue;
            NSMutableDictionary *part = [interval mutableCopy]; part[@"first"] = @(begin); part[@"last"] = @(end); [result addObject:part];
        }
        SGHistoryCloseLedger(lock);
        SGRegisterModule(@"motionHistory", @"partial", SGHistoryEntries);
    }
    // The ledger can block on another process. Apply the current protected
    // rule at delivery. A protected query never initiates a native retrieval.
    NSDictionary *currentRule = SGRule(@"motionHistory");
    SGMode currentMode = SGModeForRule(currentRule);
    if (currentMode == SGModeUnavailable) return SGHistoryCreateList(@[], currentRule);
    return SGHistoryCreateList(result, currentMode == SGModeSpoof ? currentRule : rule);
}

static BOOL SGHistoryInstallHook(Class cls, SEL selector, IMP replacement, _Atomic(IMP) *slot) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;
    IMP current = method_getImplementation(method);
    if (!current || current == replacement) return NO;
    // The backend can publish the replacement before returning its predecessor.
    atomic_store_explicit(slot, current, memory_order_release);
    IMP previous = NULL;
    if (!SGInstallInstanceHook(cls, selector, replacement, &previous)) return NO;
    atomic_store_explicit(slot, previous, memory_order_release);
    return YES;
}

void SGInstallSensorHistoryHooks(void) {
    SGHistoryEntries = @[];
    SGHistoryStoreLock = [NSObject new];
    Class cls = objc_lookUpClass("CMSensorRecorder");
    SGRecorderHistoryClasses classes = {0};
    SGRecorderHistoryCapabilities capability = SGInspectRecorderHistory(cls, class_getInstanceMethod, &classes);
    if (capability.list == SGCapabilityPresent && SGHistoryPrepareListClass(classes.list) &&
        capability.factory == SGCapabilityPresent)
        SGHistoryPrepareSampleClass(classes.sample, classes.sampleInitializer);
    NSMutableArray *entries = [NSMutableArray array];
    SEL record = sel_registerName("recordAccelerometerForDuration:"), query = sel_registerName("accelerometerDataFromDate:toDate:");
    if (capability.record == SGCapabilityPresent &&
        SGHistoryInstallHook(cls, record, (IMP)SGHistoryRecord, &SGHistoryRecordPredecessor)) [entries addObject:NSStringFromSelector(record)];
    if (capability.query == SGCapabilityPresent &&
        SGHistoryInstallHook(cls, query, (IMP)SGHistoryQuery, &SGHistoryQueryPredecessor)) [entries addObject:NSStringFromSelector(query)];
    SGHistoryEntries = [entries copy];
    SGRegisterModule(@"motionHistory", entries.count ? (SGHistorySampleClass ? @"partial" : @"fixedDataUnavailable") : @"unsupported", SGHistoryEntries);
}
