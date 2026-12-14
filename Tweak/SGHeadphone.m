#import "SGRuntime.h"
#import "SGMotionSample.h"
#import <objc/runtime.h>
#import <string.h>

typedef void (^SGHeadphoneHandler)(CMDeviceMotion *, NSError *);

@interface SGHeadphoneStream : NSObject
@property(nonatomic, weak) id manager;
@property(nonatomic) BOOL requested;
@property(nonatomic) BOOL nativeRunning;
@property(nonatomic) BOOL usesHandler;
@property(nonatomic) uint64_t generation;
@property(nonatomic) uint64_t nativeGeneration;
@property(nonatomic) SGMode appliedMode;
@property(nonatomic, copy) NSDictionary *rule;
@property(nonatomic, strong) NSOperationQueue *queue;
@property(nonatomic, copy) SGHeadphoneHandler handler;
@property(nonatomic, strong) dispatch_source_t timer;
@property(nonatomic, strong) CMDeviceMotion *lastSample;
@end

@implementation SGHeadphoneStream
- (void)dealloc { if (_timer) dispatch_source_cancel(_timer); }
@end

static char SGHeadphoneStreamKey;
static NSHashTable<SGHeadphoneStream *> *SGHeadphoneStreams;
static dispatch_queue_t SGHeadphoneScheduler;
static _Thread_local unsigned SGHeadphoneOriginalDepth;
static IMP SGHeadphoneOriginalStart;
static IMP SGHeadphoneOriginalStartHandler;
static IMP SGHeadphoneOriginalStop;
static IMP SGHeadphoneOriginalData;
static IMP SGHeadphoneOriginalActive;
static IMP SGHeadphoneOriginalInterval;
static const NSTimeInterval SGHeadphoneInterval = 0.01;

static SGHeadphoneStream *SGHeadphoneGetStream(id manager) {
    @synchronized (manager) {
        SGHeadphoneStream *stream = objc_getAssociatedObject(manager, &SGHeadphoneStreamKey);
        if (!stream) {
            stream = [SGHeadphoneStream new]; stream.manager = manager;
            stream.rule = SGRule(@"headphoneMotion"); stream.appliedMode = SGModeForRule(stream.rule);
            objc_setAssociatedObject(manager, &SGHeadphoneStreamKey, stream, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            @synchronized (SGHeadphoneStreams) { [SGHeadphoneStreams addObject:stream]; }
        }
        return stream;
    }
}

static void SGHeadphoneCancelTimer(SGHeadphoneStream *stream) {
    if (stream.timer) { dispatch_source_cancel(stream.timer); stream.timer = nil; }
}

static void SGHeadphoneStopOriginal(SGHeadphoneStream *stream) {
    if (!stream.nativeRunning) return;
    stream.nativeRunning = NO; stream.nativeGeneration++;
    id manager = stream.manager;
    if (!manager) return;
    SGHeadphoneOriginalDepth++;
    ((void (*)(id, SEL))SGHeadphoneOriginalStop)(manager, sel_registerName("stopDeviceMotionUpdates"));
    SGHeadphoneOriginalDepth--;
}

static void SGHeadphoneStartOriginal(SGHeadphoneStream *stream) {
    id manager = stream.manager;
    if (!manager) return;
    if (!stream.nativeRunning) stream.nativeGeneration++;
    uint64_t generation = stream.nativeGeneration;
    stream.nativeRunning = YES;
    SGHeadphoneOriginalDepth++;
    if (stream.usesHandler) {
        __weak SGHeadphoneStream *weakStream = stream;
        SGHeadphoneHandler handler = stream.handler;
        SGHeadphoneHandler guarded = ^(CMDeviceMotion *data, NSError *error) {
            SGHeadphoneStream *target = weakStream;
            if (!target) return;
            @synchronized (target) {
                if (!target.manager || !target.requested || !target.nativeRunning || target.nativeGeneration != generation || SGCurrentMode(@"headphoneMotion") != SGModeNative) return;
            }
            // App code may synchronously use the main thread, where settings apply.
            // Never hold the stream lock while invoking an app's callback.
            if (handler) handler(data, error);
        };
        ((void (*)(id, SEL, id, id))SGHeadphoneOriginalStartHandler)(manager, sel_registerName("startDeviceMotionUpdatesToQueue:withHandler:"), stream.queue, guarded);
    } else {
        ((void (*)(id, SEL))SGHeadphoneOriginalStart)(manager, sel_registerName("startDeviceMotionUpdates"));
    }
    SGHeadphoneOriginalDepth--;
}

static void SGHeadphoneStartVirtual(SGHeadphoneStream *stream) {
    SGHeadphoneCancelTimer(stream); stream.lastSample = nil;
    if (!stream.manager || !stream.requested || stream.appliedMode != SGModeSpoof) return;
    uint64_t generation = stream.generation;
    NSDictionary *rule = stream.rule;
    __weak SGHeadphoneStream *weakStream = stream;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, SGHeadphoneScheduler);
    // Headphone motion has no interval setter in the known public lifecycle.
    // 100 Hz is Reverie's virtual cadence, not a claim about native hardware.
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, (uint64_t)(SGHeadphoneInterval * NSEC_PER_SEC), NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        SGHeadphoneStream *target = weakStream;
        if (!target) return;
        CMDeviceMotion *sample;
        SGHeadphoneHandler handler;
        NSOperationQueue *queue;
        @synchronized (target) {
            NSDictionary *currentRule = SGRule(@"headphoneMotion");
            if (!target.manager || !target.requested || target.generation != generation || SGModeForRule(currentRule) != SGModeSpoof || ![currentRule isEqual:rule]) return;
            sample = SGMotionCreateMotion(rule, CMAttitudeReferenceFrameXArbitraryZVertical);
            target.lastSample = sample; handler = target.handler; queue = target.queue;
        }
        if (!handler) return;
        [queue addOperationWithBlock:^{
            SGHeadphoneStream *current = weakStream;
            if (!current) return;
            @synchronized (current) {
                NSDictionary *currentRule = SGRule(@"headphoneMotion");
                if (!current.manager || !current.requested || current.generation != generation || SGModeForRule(currentRule) != SGModeSpoof || ![currentRule isEqual:rule]) return;
            }
            handler(sample, nil);
        }];
    });
    stream.timer = timer; dispatch_resume(timer);
}

// The caller holds only this stream's lock. The registry lock is never held here.
static void SGHeadphoneApplyRule(SGHeadphoneStream *stream, NSDictionary *rule) {
    if (!stream.manager) {
        stream.requested = NO; stream.generation++; stream.nativeGeneration++;
        stream.nativeRunning = NO; SGHeadphoneCancelTimer(stream);
        stream.lastSample = nil; stream.handler = nil; stream.queue = nil;
        return;
    }
    SGMode mode = SGModeForRule(rule);
    if (mode == stream.appliedMode && (mode == SGModeNative || [rule isEqual:stream.rule])) return;
    stream.generation++; SGHeadphoneCancelTimer(stream); SGHeadphoneStopOriginal(stream);
    stream.lastSample = nil; stream.rule = rule; stream.appliedMode = mode;
    if (!stream.requested) return;
    if (mode == SGModeNative) SGHeadphoneStartOriginal(stream);
    else if (mode == SGModeSpoof) SGHeadphoneStartVirtual(stream);
}

static void SGHeadphoneBegin(id manager, NSOperationQueue *queue, SGHeadphoneHandler handler, BOOL usesHandler) {
    SGHeadphoneStream *stream = SGHeadphoneGetStream(manager);
    @synchronized (stream) {
        NSDictionary *rule = SGRule(@"headphoneMotion");
        SGMode mode = SGModeForRule(rule);
        stream.generation++; SGHeadphoneCancelTimer(stream);
        if (mode != SGModeNative) SGHeadphoneStopOriginal(stream);
        stream.lastSample = nil; stream.requested = YES; stream.usesHandler = usesHandler;
        stream.queue = queue; stream.handler = handler; stream.rule = rule; stream.appliedMode = mode;
        // A second virtual start replaces the current subscription. Each native
        // call keeps its own handler and epoch; the framework chooses which of
        // its registrations remain active across repeated native starts.
        if (mode == SGModeNative) SGHeadphoneStartOriginal(stream);
        else if (mode == SGModeSpoof) SGHeadphoneStartVirtual(stream);
    }
}

static void SGHeadphoneStart(id self, SEL selector) {
    if (SGHeadphoneOriginalDepth) { ((void (*)(id, SEL))SGHeadphoneOriginalStart)(self, selector); return; }
    SGHeadphoneBegin(self, nil, nil, NO);
}

static void SGHeadphoneStartHandler(id self, SEL selector, NSOperationQueue *queue, SGHeadphoneHandler handler) {
    if (SGHeadphoneOriginalDepth) { ((void (*)(id, SEL, id, id))SGHeadphoneOriginalStartHandler)(self, selector, queue, handler); return; }
    SGHeadphoneBegin(self, queue, handler, YES);
}

static void SGHeadphoneStop(id self, SEL selector) {
    if (SGHeadphoneOriginalDepth) { ((void (*)(id, SEL))SGHeadphoneOriginalStop)(self, selector); return; }
    SGHeadphoneStream *stream = SGHeadphoneGetStream(self);
    @synchronized (stream) {
        stream.requested = NO; stream.generation++; SGHeadphoneCancelTimer(stream);
        if (stream.nativeRunning) SGHeadphoneStopOriginal(stream);
        else if (SGCurrentMode(@"headphoneMotion") == SGModeNative) {
            SGHeadphoneOriginalDepth++;
            ((void (*)(id, SEL))SGHeadphoneOriginalStop)(self, selector);
            SGHeadphoneOriginalDepth--;
        }
        stream.handler = nil; stream.queue = nil;
    }
}

static id SGHeadphoneData(id self, SEL selector) {
    if (SGHeadphoneOriginalDepth) return ((id (*)(id, SEL))SGHeadphoneOriginalData)(self, selector);
    SGHeadphoneStream *stream = SGHeadphoneGetStream(self);
    @synchronized (stream) {
        SGHeadphoneApplyRule(stream, SGRule(@"headphoneMotion"));
        if (stream.appliedMode == SGModeSpoof) return stream.lastSample;
        return ((id (*)(id, SEL))SGHeadphoneOriginalData)(self, selector);
    }
}

static BOOL SGHeadphoneActive(id self, SEL selector) {
    if (SGHeadphoneOriginalDepth) return ((BOOL (*)(id, SEL))SGHeadphoneOriginalActive)(self, selector);
    SGHeadphoneStream *stream = SGHeadphoneGetStream(self);
    @synchronized (stream) {
        SGHeadphoneApplyRule(stream, SGRule(@"headphoneMotion"));
        if (stream.appliedMode == SGModeSpoof) return stream.requested;
        return ((BOOL (*)(id, SEL))SGHeadphoneOriginalActive)(self, selector);
    }
}

static NSTimeInterval SGHeadphoneUpdateInterval(id self, SEL selector) {
    if (!SGHeadphoneOriginalDepth && SGCurrentMode(@"headphoneMotion") == SGModeSpoof) return SGHeadphoneInterval;
    return ((NSTimeInterval (*)(id, SEL))SGHeadphoneOriginalInterval)(self, selector);
}

static BOOL SGHeadphoneHasMethod(Class cls, SEL selector, const char *result, NSUInteger count, const char **arguments) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method_getNumberOfArguments(method) != count + 2) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (strcmp(signature.methodReturnType, result)) return NO;
    for (NSUInteger i = 0; i < count; i++) {
        const char *actual = [signature getArgumentTypeAtIndex:i + 2];
        if (!strcmp(arguments[i], @encode(id)) && actual[0] == '@' && actual[1] != '?') continue;
        if (strcmp(actual, arguments[i])) return NO;
    }
    return YES;
}

void SGInstallHeadphoneHooks(void) {
    // No static class reference or subclass depends on this later system class.
    Class cls = NSClassFromString(@"CMHeadphoneMotionManager");
    const char *handlerArguments[] = {@encode(id), @encode(SGHeadphoneHandler)};
    BOOL lifecycle = SGHeadphoneHasMethod(cls, sel_registerName("startDeviceMotionUpdates"), @encode(void), 0, NULL) &&
        SGHeadphoneHasMethod(cls, sel_registerName("startDeviceMotionUpdatesToQueue:withHandler:"), @encode(void), 2, handlerArguments) &&
        SGHeadphoneHasMethod(cls, sel_registerName("stopDeviceMotionUpdates"), @encode(void), 0, NULL) &&
        SGHeadphoneHasMethod(cls, sel_registerName("deviceMotion"), @encode(id), 0, NULL) &&
        SGHeadphoneHasMethod(cls, sel_registerName("isDeviceMotionActive"), @encode(BOOL), 0, NULL) &&
        SGHeadphoneHasMethod(NSClassFromString(@"CMDeviceMotion"), sel_registerName("sensorLocation"), @encode(NSInteger), 0, NULL);
    if (!lifecycle) { SGRegisterModule(@"headphoneMotion", @"unavailable", @[]); return; }
    SGHeadphoneStreams = [NSHashTable weakObjectsHashTable];
    SGHeadphoneScheduler = dispatch_queue_create("dev.torrekie.reverie.headphone-motion", DISPATCH_QUEUE_SERIAL);
    NSMutableArray *entries = [NSMutableArray array];
    SEL selectors[] = {sel_registerName("startDeviceMotionUpdates"), sel_registerName("startDeviceMotionUpdatesToQueue:withHandler:"), sel_registerName("stopDeviceMotionUpdates"), sel_registerName("deviceMotion"), sel_registerName("isDeviceMotionActive")};
    IMP replacements[] = {(IMP)SGHeadphoneStart, (IMP)SGHeadphoneStartHandler, (IMP)SGHeadphoneStop, (IMP)SGHeadphoneData, (IMP)SGHeadphoneActive};
    IMP *originals[] = {&SGHeadphoneOriginalStart, &SGHeadphoneOriginalStartHandler, &SGHeadphoneOriginalStop, &SGHeadphoneOriginalData, &SGHeadphoneOriginalActive};
    for (NSUInteger i = 0; i < sizeof(selectors) / sizeof(selectors[0]); i++) {
        if (SGInstallInstanceHook(cls, selectors[i], replacements[i], originals[i])) [entries addObject:NSStringFromSelector(selectors[i])];
    }
    SEL interval = sel_registerName("deviceMotionUpdateInterval");
    if (SGHeadphoneHasMethod(cls, interval, @encode(NSTimeInterval), 0, NULL) && SGInstallInstanceHook(cls, interval, (IMP)SGHeadphoneUpdateInterval, &SGHeadphoneOriginalInterval)) [entries addObject:NSStringFromSelector(interval)];
    [[NSNotificationCenter defaultCenter] addObserverForName:@"SGConfigurationDidChange" object:nil queue:nil usingBlock:^(NSNotification *note) {
        (void)note;
        NSArray *streams; @synchronized (SGHeadphoneStreams) { streams = SGHeadphoneStreams.allObjects; }
        NSDictionary *rule = SGRule(@"headphoneMotion");
        for (SGHeadphoneStream *stream in streams) @synchronized (stream) {
            SGHeadphoneApplyRule(stream, rule);
        }
    }];
    // Authorization, availability, delegate access and connection monitoring stay
    // native. Stopping native motion can change its connection-event timing; no
    // connection events or missing-hardware/error trajectories are synthesized.
    // Other later CMDeviceMotion fields remain unverified.
    SGRegisterModule(@"headphoneMotion", entries.count ? @"partial" : @"unavailable", entries);
}
