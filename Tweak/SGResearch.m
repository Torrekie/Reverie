#import "SGRuntime.h"
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach-o/loader.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

@protocol SGResearchReader <NSObject>
- (id)delegate;
@end

@protocol SGResearchDelegate <NSObject>
@optional
- (void)sensorReader:(id)reader didCompleteFetch:(id)request;
- (void)sensorReader:(id)reader didFetchDevices:(NSArray *)devices;
- (void)sensorReaderWillStartRecording:(id)reader;
- (void)sensorReaderDidStopRecording:(id)reader;
@end

@interface SGResearchFetch : NSObject
@property(nonatomic) NSUInteger pending;
@property(nonatomic) BOOL empty;
@end
@implementation SGResearchFetch
@end

@interface SGResearchState : NSObject
@property(nonatomic, weak) id reader;
@property(nonatomic, strong) NSMapTable<id, SGResearchFetch *> *requests;
@property(nonatomic) BOOL recordingRequested;
@property(nonatomic, strong) id recordingConfiguration;
@property(nonatomic) BOOL hasAppliedMode;
@property(nonatomic) BOOL protected;
@property(nonatomic) uint64_t deviceProtectionGeneration;
@end
@implementation SGResearchState
@end

static void *SGResearchFramework;
static char SGResearchStateKey;
static NSHashTable<SGResearchState *> *SGResearchReaders;
static BOOL SGResearchDelegateAvailable;
static BOOL SGResearchFetchTracking;
static NSArray<NSString *> *SGResearchRecordingEntries;
static IMP SGResearchOriginalInit;
static IMP SGResearchOriginalFetch;
static IMP SGResearchOriginalStart;
static IMP SGResearchOriginalStop;
static IMP SGResearchOriginalDevices;
static IMP SGResearchOriginalDevicesWithCompletion;
static IMP SGResearchOriginalResult;
static IMP SGResearchOriginalComplete;
static IMP SGResearchOriginalError;
static IMP SGResearchOriginalWillStart;
static IMP SGResearchOriginalStartError;
static IMP SGResearchOriginalDidStop;
static IMP SGResearchOriginalStopError;
static IMP SGResearchOriginalConfiguredStart;
static IMP SGResearchStopWithCompletion;

typedef void (^SGResearchCompletion)(NSError *);
typedef void (^SGResearchDevicesCompletion)(NSArray *, NSError *);
typedef id (*SGResearchInitFunction)(id __attribute__((ns_consumed)), SEL, id) __attribute__((ns_returns_retained));
typedef void (*SGResearchStartFunction)(id, SEL, id, SGResearchCompletion);
typedef void (*SGResearchStopFunction)(id, SEL, SGResearchCompletion);

static BOOL SGResearchProtected(void) { return SGCurrentMode(@"research") != SGModeNative; }

static SGResearchState *SGResearchGetState(id reader) {
    @synchronized (reader) {
        SGResearchState *state = objc_getAssociatedObject(reader, &SGResearchStateKey);
        if (!state) {
            state = [SGResearchState new]; state.reader = reader;
            state.requests = [[NSMapTable alloc] initWithKeyOptions:NSPointerFunctionsStrongMemory | NSPointerFunctionsObjectPointerPersonality
                                                      valueOptions:NSPointerFunctionsStrongMemory capacity:0];
            objc_setAssociatedObject(reader, &SGResearchStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            @synchronized (SGResearchReaders) { [SGResearchReaders addObject:state]; }
        }
        return state;
    }
}

static id<SGResearchDelegate> SGResearchCurrentDelegate(id reader) {
    return SGResearchDelegateAvailable ? [(id<SGResearchReader>)reader delegate] : nil;
}

static void SGResearchCompleteEmpty(id reader, id request) {
    id<SGResearchDelegate> delegate = SGResearchCurrentDelegate(reader);
    if ([delegate respondsToSelector:@selector(sensorReader:didCompleteFetch:)])
        [delegate sensorReader:reader didCompleteFetch:request];
}

static void SGResearchRecordingNotification(id reader, BOOL start) {
    id<SGResearchDelegate> delegate = SGResearchCurrentDelegate(reader);
    if (start) {
        if ([delegate respondsToSelector:@selector(sensorReaderWillStartRecording:)]) [delegate sensorReaderWillStartRecording:reader];
    } else if ([delegate respondsToSelector:@selector(sensorReaderDidStopRecording:)]) [delegate sensorReaderDidStopRecording:reader];
}

static void SGResearchReportRecordingFailure(NSString *operation, NSError *error) {
    if (!error) return;
    NSString *failure = [NSString stringWithFormat:@"%@: %@:%ld", operation, error.domain, (long)error.code];
    SGRegisterModule(@"researchRecording", @"partial", [SGResearchRecordingEntries arrayByAddingObject:failure]);
}

static void SGResearchCleanup(id reader) {
    if (!SGResearchStopWithCompletion) return;
    // Use the original completion API so cleanup can revoke native recording
    // without generating a stop event for the delegate.
    ((SGResearchStopFunction)SGResearchStopWithCompletion)(reader, sel_registerName("stopRecordingWithCompletionHandler:"), ^(NSError *error) {
        SGResearchReportRecordingFailure(@"Earlier recording interest could not be cleared", error);
    });
}

static void SGResearchApplyMode(SGResearchState *state, BOOL resume) {
    BOOL cleanup = NO, start = NO;
    id configuration = nil;
    @synchronized (state) {
        BOOL protected = SGResearchProtected();
        if (state.hasAppliedMode && state.protected == protected) return;
        state.hasAppliedMode = YES; state.protected = protected;
        if (protected) {
            state.deviceProtectionGeneration++;
            for (SGResearchFetch *request in state.requests.objectEnumerator) request.empty = YES;
            cleanup = SGResearchStopWithCompletion != NULL;
        } else if (resume && state.recordingRequested) {
            start = SGResearchOriginalConfiguredStart || SGResearchOriginalStart;
            configuration = state.recordingConfiguration;
        }
    }
    id reader = state.reader;
    // Neither native entry points nor app callbacks run while a state lock is held.
    if (reader && cleanup) SGResearchCleanup(reader);
    if (reader && start && !SGResearchProtected()) {
        if (SGResearchOriginalConfiguredStart) {
            // The existing app request already owns its completion. Restore
            // hardware interest with a separate completion for this transition.
            __weak id weakReader = reader;
            ((SGResearchStartFunction)SGResearchOriginalConfiguredStart)(reader,
                sel_registerName("_startRecordingWithSensorConfiguration:completionHandler:"), configuration, ^(NSError *error) {
                    SGResearchReportRecordingFailure(@"Recording could not resume", error);
                    id activeReader = weakReader;
                    if (!error && activeReader && SGResearchProtected()) SGResearchCleanup(activeReader);
                });
        } else {
            ((void (*)(id, SEL))SGResearchOriginalStart)(reader, sel_registerName("startRecording"));
            if (SGResearchProtected()) SGResearchCleanup(reader);
        }
    }
}

static BOOL SGResearchFinishFetch(SGResearchState *state, id request) {
    @synchronized (state) {
        BOOL empty = SGResearchProtected();
        SGResearchFetch *fetch = request ? [state.requests objectForKey:request] : nil;
        if (fetch) {
            fetch.empty |= empty; empty = fetch.empty;
            if (--fetch.pending == 0) [state.requests removeObjectForKey:request];
        }
        return empty;
    }
}

static id SGResearchInit(id self __attribute__((ns_consumed)), SEL selector, id sensor) __attribute__((ns_returns_retained));
static id SGResearchInit(id self __attribute__((ns_consumed)), SEL selector, id sensor) {
    id reader = ((SGResearchInitFunction)SGResearchOriginalInit)(self, selector, sensor);
    if (reader) SGResearchApplyMode(SGResearchGetState(reader), YES);
    return reader;
}

static void SGResearchFetchRequest(id self, SEL selector, id request) {
    SGResearchState *state = SGResearchGetState(self);
    SGResearchApplyMode(state, YES);
    BOOL empty;
    @synchronized (state) {
        empty = SGResearchProtected();
        if (SGResearchFetchTracking && request) {
            SGResearchFetch *fetch = [state.requests objectForKey:request];
            empty |= fetch.empty;
            if (!empty) {
                if (!fetch) { fetch = [SGResearchFetch new]; [state.requests setObject:fetch forKey:request]; }
                fetch.pending++;
            }
        }
    }
    if (empty) {
        // This is Reverie's synchronous empty-success profile, not a claim about
        // denied authorization or missing hardware. No SRFetchResult is created.
        SGResearchCompleteEmpty(self, request);
    } else ((void (*)(id, SEL, id))SGResearchOriginalFetch)(self, selector, request);
}

static void SGResearchStart(id self, SEL selector) {
    SGResearchState *state = SGResearchGetState(self);
    SGResearchApplyMode(state, NO);
    @synchronized (state) {
        state.recordingRequested = YES;
        state.recordingConfiguration = @{};
    }
    if (SGResearchProtected()) SGResearchRecordingNotification(self, YES);
    else {
        ((void (*)(id, SEL))SGResearchOriginalStart)(self, selector);
        if (!SGResearchOriginalConfiguredStart && SGResearchProtected()) SGResearchCleanup(self);
    }
}

static void SGResearchStop(id self, SEL selector) {
    SGResearchState *state = SGResearchGetState(self);
    SGResearchApplyMode(state, NO);
    @synchronized (state) {
        state.recordingRequested = NO;
        state.recordingConfiguration = nil;
    }
    if (SGResearchProtected()) SGResearchRecordingNotification(self, NO);
    else ((void (*)(id, SEL))SGResearchOriginalStop)(self, selector);
}

static void SGResearchConfiguredStart(id self, SEL selector, id configuration, SGResearchCompletion completion) {
    SGResearchStartFunction original = (SGResearchStartFunction)SGResearchOriginalConfiguredStart;
    if (!completion) {
        if (!SGResearchProtected()) original(self, selector, configuration, nil);
        return;
    }
    SGResearchState *state = SGResearchGetState(self);
    SGResearchApplyMode(state, NO);
    @synchronized (state) {
        state.recordingRequested = YES;
        state.recordingConfiguration = configuration;
    }
    if (SGResearchProtected()) { completion(nil); return; }
    __weak id weakReader = self;
    original(self, selector, configuration, ^(NSError *error) {
        id reader = weakReader;
        if (!error && reader && SGResearchProtected()) SGResearchCleanup(reader);
        completion(error);
    });
}

static void SGResearchStopCompletion(id self, SEL selector, SGResearchCompletion completion) {
    SGResearchStopFunction original = (SGResearchStopFunction)SGResearchStopWithCompletion;
    if (!completion) {
        if (!SGResearchProtected()) original(self, selector, nil);
        return;
    }
    SGResearchState *state = SGResearchGetState(self);
    SGResearchApplyMode(state, NO);
    @synchronized (state) {
        state.recordingRequested = NO;
        state.recordingConfiguration = nil;
    }
    if (SGResearchProtected()) completion(nil);
    else original(self, selector, completion);
}

static void SGResearchDevices(id self, SEL selector) {
    SGResearchApplyMode(SGResearchGetState(self), YES);
    if (!SGResearchProtected()) { ((void (*)(id, SEL))SGResearchOriginalDevices)(self, selector); return; }
    id<SGResearchDelegate> delegate = SGResearchCurrentDelegate(self);
    if ([delegate respondsToSelector:@selector(sensorReader:didFetchDevices:)]) [delegate sensorReader:self didFetchDevices:@[]];
}

static void SGResearchDevicesWithCompletion(id self, SEL selector, SGResearchDevicesCompletion completion) {
    SGResearchState *state = SGResearchGetState(self);
    SGResearchApplyMode(state, YES);
    BOOL empty;
    uint64_t generation;
    @synchronized (state) {
        empty = SGResearchProtected();
        generation = state.deviceProtectionGeneration;
    }
    if (empty) {
        if (completion) completion(@[], nil);
        return;
    }

    void (*original)(id, SEL, SGResearchDevicesCompletion) = (void (*)(id, SEL, SGResearchDevicesCompletion))SGResearchOriginalDevicesWithCompletion;
    if (!completion) {
        original(self, selector, nil);
        return;
    }
    original(self, selector, ^(NSArray *devices, NSError *error) {
        BOOL hide;
        @synchronized (state) {
            hide = SGResearchProtected() || state.deviceProtectionGeneration != generation;
        }
        // The framework's original completion still chooses the delegate and
        // delivers on the reply thread. Each call owns its own generation.
        completion(hide ? @[] : devices, hide ? nil : error);
    });
}

static BOOL SGResearchResult(id self, SEL selector, id request, id result) {
    SGResearchState *state = SGResearchGetState(self);
    BOOL empty;
    @synchronized (state) {
        empty = SGResearchProtected();
        SGResearchFetch *fetch = request ? [state.requests objectForKey:request] : nil;
        if (fetch) { fetch.empty |= empty; empty = fetch.empty; }
    }
    // In the inspected implementation NO causes the original fetch block to call
    // didCompleteFetch:. That terminal helper owns the pending-count decrement.
    return empty ? NO : ((BOOL (*)(id, SEL, id, id))SGResearchOriginalResult)(self, selector, request, result);
}

static void SGResearchComplete(id self, SEL selector, id request) {
    if (SGResearchFinishFetch(SGResearchGetState(self), request)) SGResearchCompleteEmpty(self, request);
    else ((void (*)(id, SEL, id))SGResearchOriginalComplete)(self, selector, request);
}

static void SGResearchError(id self, SEL selector, id request, NSError *error) {
    if (SGResearchFinishFetch(SGResearchGetState(self), request)) SGResearchCompleteEmpty(self, request);
    else ((void (*)(id, SEL, id, id))SGResearchOriginalError)(self, selector, request, error);
}

static void SGResearchWillStart(id self, SEL selector) {
    if (!SGResearchProtected()) ((void (*)(id, SEL))SGResearchOriginalWillStart)(self, selector);
}
static void SGResearchStartError(id self, SEL selector, NSError *error) {
    if (!SGResearchProtected()) ((void (*)(id, SEL, id))SGResearchOriginalStartError)(self, selector, error);
}
static void SGResearchDidStop(id self, SEL selector) {
    if (!SGResearchProtected()) ((void (*)(id, SEL))SGResearchOriginalDidStop)(self, selector);
}
static void SGResearchStopError(id self, SEL selector, NSError *error) {
    if (!SGResearchProtected()) ((void (*)(id, SEL, id))SGResearchOriginalStopError)(self, selector, error);
}

static BOOL SGResearchHasABI(Class cls, SEL selector, const char *result, NSUInteger objects, BOOL block) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    const char *actualResult = signature.methodReturnType;
    BOOL objectResult = !strcmp(result, @encode(id)) && actualResult[0] == '@' && actualResult[1] != '?';
    if ((!objectResult && strcmp(actualResult, result)) || signature.numberOfArguments != objects + 2) return NO;
    for (NSUInteger i = 0; i < signature.numberOfArguments; i++) {
        const char *actual = [signature getArgumentTypeAtIndex:i];
        if (i == 1) { if (strcmp(actual, @encode(SEL))) return NO; }
        else if (block && i == signature.numberOfArguments - 1) { if (strcmp(actual, @encode(SGResearchCompletion))) return NO; }
        else if (actual[0] != '@' || actual[1] == '?') return NO;
    }
    return YES;
}

static const void *SGResearchKnownImage(IMP implementation) {
    static const uint8_t expectedUUID[] = {0xa2, 0xc7, 0xb6, 0x73, 0x47, 0xe0, 0x32, 0xfc,
                                          0x8b, 0x61, 0x39, 0x13, 0x6a, 0x9e, 0x68, 0x33};
    const void *address = (const void *)implementation;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    if (!dladdr(address, &image) || !image.dli_fbase) return NULL;
    const struct mach_header_64 *header = image.dli_fbase;
    if (header->magic != MH_MAGIC_64 || header->cputype != CPU_TYPE_ARM64 ||
        (header->cpusubtype & ~CPU_SUBTYPE_MASK) != CPU_SUBTYPE_ARM64E) return NULL;
    const uint8_t *cursor = (const uint8_t *)(header + 1), *end = cursor + header->sizeofcmds;
    BOOL uuid = NO; uint32_t version = 0, compatibility = 0, platform = 0; uint64_t source = 0;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        if ((size_t)(end - cursor) < sizeof(struct load_command)) return NULL;
        const struct load_command *command = (const struct load_command *)cursor;
        if (command->cmdsize < sizeof(*command) || command->cmdsize > (size_t)(end - cursor)) return NULL;
        if (command->cmd == LC_UUID && command->cmdsize >= sizeof(struct uuid_command))
            uuid = !memcmp(((const struct uuid_command *)command)->uuid, expectedUUID, sizeof(expectedUUID));
        if (command->cmd == LC_ID_DYLIB && command->cmdsize >= sizeof(struct dylib_command)) {
            version = ((const struct dylib_command *)command)->dylib.current_version;
            compatibility = ((const struct dylib_command *)command)->dylib.compatibility_version;
        }
        if (command->cmd == LC_SOURCE_VERSION && command->cmdsize >= sizeof(struct source_version_command))
            source = ((const struct source_version_command *)command)->version;
        if (command->cmd == LC_BUILD_VERSION && command->cmdsize >= sizeof(struct build_version_command))
            platform = ((const struct build_version_command *)command)->platform;
        cursor += command->cmdsize;
    }
    // LC_SOURCE_VERSION 411.0.22.0.0 identifies the inspected implementation.
    return uuid && version == 0x10000 && compatibility == 0x10000 && source == 451899302084608ULL && platform == PLATFORM_IOS ? header : NULL;
}

void SGInstallResearchHooks(void) {
    SGResearchFramework = dlopen("/System/Library/Frameworks/SensorKit.framework/SensorKit", RTLD_LAZY | RTLD_LOCAL);
    Class cls = NSClassFromString(@"SRSensorReader");
    if (!cls) { SGRegisterModule(@"research", @"unavailable", @[]); return; }
    SGResearchReaders = [NSHashTable weakObjectsHashTable];
    SGResearchDelegateAvailable = SGResearchHasABI(cls, @selector(delegate), @encode(id), 0, NO);
    NSMutableArray<NSString *> *entries = [NSMutableArray new];
    Method fetch = class_getInstanceMethod(cls, sel_registerName("fetch:"));
    const void *known = fetch ? SGResearchKnownImage(method_getImplementation(fetch)) : NULL;
    SEL internal[] = {sel_registerName("fetchingRequest:didFetchResult:"), sel_registerName("didCompleteFetch:"), sel_registerName("fetchingRequest:failedWithError:"),
                      sel_registerName("sensorReaderWillStartRecording"), sel_registerName("startRecordingFailedWithError:"), sel_registerName("sensorReaderDidStopRecording"), sel_registerName("stopRecordingFailedWithError:")};
    IMP replacements[] = {(IMP)SGResearchResult, (IMP)SGResearchComplete, (IMP)SGResearchError, (IMP)SGResearchWillStart, (IMP)SGResearchStartError, (IMP)SGResearchDidStop, (IMP)SGResearchStopError};
    IMP *originals[] = {&SGResearchOriginalResult, &SGResearchOriginalComplete, &SGResearchOriginalError, &SGResearchOriginalWillStart, &SGResearchOriginalStartError, &SGResearchOriginalDidStop, &SGResearchOriginalStopError};
    NSUInteger objects[] = {2, 1, 2, 0, 1, 0, 1};
    BOOL internalMatches = known != NULL;
    for (NSUInteger i = 0; i < sizeof(internal) / sizeof(internal[0]); i++) {
        Method method = class_getInstanceMethod(cls, internal[i]);
        if (!SGResearchHasABI(cls, internal[i], i == 0 ? @encode(BOOL) : @encode(void), objects[i], NO) ||
            !method || SGResearchKnownImage(method_getImplementation(method)) != known) internalMatches = NO;
    }
    if (internalMatches) for (NSUInteger i = 0; i < sizeof(internal) / sizeof(internal[0]); i++)
        if (SGInstallInstanceHook(cls, internal[i], replacements[i], originals[i])) [entries addObject:NSStringFromSelector(internal[i])];
    SGResearchFetchTracking = SGResearchOriginalResult && SGResearchOriginalComplete && SGResearchOriginalError;
    SEL configuredStart = sel_registerName("_startRecordingWithSensorConfiguration:completionHandler:");
    Method configuredStartMethod = class_getInstanceMethod(cls, configuredStart);
    if (known && SGResearchHasABI(cls, configuredStart, @encode(void), 2, YES) &&
        SGResearchKnownImage(method_getImplementation(configuredStartMethod)) == known &&
        SGInstallInstanceHook(cls, configuredStart, (IMP)SGResearchConfiguredStart, &SGResearchOriginalConfiguredStart))
        [entries addObject:NSStringFromSelector(configuredStart)];
    SEL cleanup = sel_registerName("stopRecordingWithCompletionHandler:");
    Method cleanupMethod = class_getInstanceMethod(cls, cleanup);
    if (known && SGResearchHasABI(cls, cleanup, @encode(void), 1, YES) &&
        SGResearchKnownImage(method_getImplementation(cleanupMethod)) == known) {
        IMP nativeStop = method_getImplementation(cleanupMethod);
        if (SGInstallInstanceHook(cls, cleanup, (IMP)SGResearchStopCompletion, &SGResearchStopWithCompletion))
            [entries addObject:NSStringFromSelector(cleanup)];
        else SGResearchStopWithCompletion = nativeStop;
    }
    SGResearchRecordingEntries = SGResearchStopWithCompletion ? @[@"Known-image recording stop completion API; authorization remains native"] : @[@"Earlier recording interests cannot be confirmed cleared on this library; restarting the app does not confirm collection stopped"];
    BOOL recordingHelpers = SGResearchOriginalWillStart && SGResearchOriginalStartError && SGResearchOriginalDidStop && SGResearchOriginalStopError;
    Method publicDevices = class_getInstanceMethod(cls, sel_registerName("fetchDevices"));
    const void *nativeDevicesImage = publicDevices ? SGResearchKnownImage(method_getImplementation(publicDevices)) : NULL;
    SEL public[] = {sel_registerName("initWithSensor:"), sel_registerName("fetch:"), sel_registerName("startRecording"), sel_registerName("stopRecording"), sel_registerName("fetchDevices")};
    IMP publicReplacements[] = {(IMP)SGResearchInit, (IMP)SGResearchFetchRequest, (IMP)SGResearchStart, (IMP)SGResearchStop, (IMP)SGResearchDevices};
    IMP *publicOriginals[] = {&SGResearchOriginalInit, &SGResearchOriginalFetch, &SGResearchOriginalStart, &SGResearchOriginalStop, &SGResearchOriginalDevices};
    NSUInteger publicObjects[] = {1, 1, 0, 0, 0};
    for (NSUInteger i = 0; i < sizeof(public) / sizeof(public[0]); i++)
        if (SGResearchHasABI(cls, public[i], i == 0 ? @encode(id) : @encode(void), publicObjects[i], NO) &&
            SGInstallInstanceHook(cls, public[i], publicReplacements[i], publicOriginals[i])) [entries addObject:NSStringFromSelector(public[i])];
    SEL devicesWithCompletion = sel_registerName("fetchDevices:");
    Method devicesMethod = class_getInstanceMethod(cls, devicesWithCompletion);
    // Public fetchDevices dispatches to this exact two-object completion ABI.
    // Verify the internal method independently of the sample/recording helpers.
    if (known && SGResearchOriginalDevices && nativeDevicesImage == known &&
        SGResearchHasABI(cls, devicesWithCompletion, @encode(void), 1, YES) &&
        SGResearchKnownImage(method_getImplementation(devicesMethod)) == known &&
        SGInstallInstanceHook(cls, devicesWithCompletion, (IMP)SGResearchDevicesWithCompletion, &SGResearchOriginalDevicesWithCompletion)) {
        [entries addObject:@"fetchDevices: (covers each in-flight device list separately)"];
    }
    BOOL publicReady = SGResearchDelegateAvailable && SGResearchOriginalInit && SGResearchOriginalFetch && SGResearchOriginalStart && SGResearchOriginalStop && SGResearchOriginalDevices;
    [entries addObject:@"Protected calls use synchronous empty-success callbacks and preserve the native weak delegate"];
    if (!SGResearchDelegateAvailable) [entries addObject:@"Native delegate getter ABI unavailable; synthetic callbacks cannot be delivered"];
    [entries addObject:@"Concurrent reuse of one request shares an empty latch until every tracked fetch terminates"];
    if (!SGResearchOriginalDevicesWithCompletion)
        [entries addObject:@"A device list requested before protection may still be delivered on this library"];
    [entries addObject:@"Queued recording events across mode changes and Swift SRReader bridging remain unverified"];
    if (!SGResearchFetchTracking) [entries addObject:@"Fetches started before protection may still return data on this library; close and reopen the app before checking this rule"];
    if (!SGResearchOriginalConfiguredStart) [entries addObject:@"Direct configured recording requests and quiet recording resume are unavailable on this library"];
    if (!recordingHelpers || !SGResearchStopWithCompletion) [entries addObject:@"Earlier recording interests and queued recording events cannot be confirmed blocked or cleared on this library"];
    SGRegisterModule(@"research", publicReady && SGResearchFetchTracking && recordingHelpers && SGResearchStopWithCompletion ? @"partial" : (SGResearchOriginalFetch ? @"restartRequired" : @"unavailable"), entries);
    SGRegisterModule(@"researchRecording", @"partial", SGResearchRecordingEntries);
    [NSNotificationCenter.defaultCenter addObserverForName:@"SGConfigurationDidChange" object:nil queue:nil usingBlock:^(NSNotification *note) {
        (void)note;
        NSArray *readers; @synchronized (SGResearchReaders) { readers = SGResearchReaders.allObjects; }
        for (SGResearchState *state in readers) SGResearchApplyMode(state, YES);
    }];
}
