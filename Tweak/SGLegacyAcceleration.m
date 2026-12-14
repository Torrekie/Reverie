#import "SGRuntime.h"
#import "SGMotionSample.h"
#import <objc/runtime.h>
#import <math.h>
#import <string.h>
#import <stdlib.h>

@protocol SGLegacyAccelerationReceiver
- (void)accelerometer:(id)accelerometer didAccelerate:(id)acceleration;
@end

static Class SGLegacySampleClass;
static Class SGLegacyNativeSampleClass;
static char SGLegacySampleKey;
static char SGLegacyReadStateKey;
static char SGLegacyStreamKey;
static NSHashTable *SGLegacyStreams;
static IMP SGLegacyOriginalDelegate;
static IMP SGLegacyOriginalSetDelegate;
static IMP SGLegacyOriginalInterval;
static IMP SGLegacyOriginalSetInterval;
static IMP SGLegacyOriginalReads[6];
static _Thread_local unsigned SGLegacyOriginalDepth;

@interface SGLegacyAccelerationValues : NSObject
@property(nonatomic) NSTimeInterval timestamp;
@property(nonatomic) CMAcceleration acceleration;
@end
@implementation SGLegacyAccelerationValues
@end

@interface SGLegacyAccelerationReadState : NSObject
@property(nonatomic) BOOL hasTimestamp;
@property(nonatomic) NSTimeInterval timestamp;
@property(nonatomic, copy) NSDictionary *rule;
@property(nonatomic, strong) id sample;
@end
@implementation SGLegacyAccelerationReadState
@end

// Copied to a runtime subclass only after checking the native class's storage
// and inherited NSObject lifecycle. These methods never read native ivars.
@interface SGLegacyAccelerationMethods : NSObject
- (double)timestamp;
- (double)x;
- (double)y;
- (double)z;
@end
@implementation SGLegacyAccelerationMethods
- (double)timestamp { return ((SGLegacyAccelerationValues *)objc_getAssociatedObject(self, &SGLegacySampleKey)).timestamp; }
- (double)x { return ((SGLegacyAccelerationValues *)objc_getAssociatedObject(self, &SGLegacySampleKey)).acceleration.x; }
- (double)y { return ((SGLegacyAccelerationValues *)objc_getAssociatedObject(self, &SGLegacySampleKey)).acceleration.y; }
- (double)z { return ((SGLegacyAccelerationValues *)objc_getAssociatedObject(self, &SGLegacySampleKey)).acceleration.z; }
- (NSString *)description {
    SGLegacyAccelerationValues *values = objc_getAssociatedObject(self, &SGLegacySampleKey);
    CMAcceleration a = values.acceleration;
    return [NSString stringWithFormat:@"<UIAcceleration: x=%g; y=%g; z=%g; timestamp=%g>", a.x, a.y, a.z, values.timestamp];
}
- (NSString *)debugDescription { return [self description]; }
@end

@class SGLegacyAccelerationProxy;
@interface SGLegacyAccelerationStream : NSObject
@property(nonatomic, weak) id manager;
@property(nonatomic, weak) id<SGLegacyAccelerationReceiver> delegate;
@property(nonatomic) BOOL acceptsUpdates;
@property(nonatomic) BOOL nativeInstalled;
@property(nonatomic) BOOL hasRequest;
@property(nonatomic) uint64_t generation;
@property(nonatomic, copy) NSDictionary *rule;
@property(nonatomic, strong) SGLegacyAccelerationProxy *proxy;
@property(nonatomic, strong) dispatch_source_t timer;
@end
@implementation SGLegacyAccelerationStream
- (void)dealloc { if (_timer) dispatch_source_cancel(_timer); }
@end

static BOOL SGLegacyHasMethod(Class cls, SEL selector, const char *result, NSUInteger count, const char **arguments) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method_getNumberOfArguments(method) != count + 2) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (result[0] == '@' ? signature.methodReturnType[0] != '@' : strcmp(signature.methodReturnType, result)) return NO;
    for (NSUInteger i = 0; i < count; i++) {
        const char *actual = [signature getArgumentTypeAtIndex:i + 2];
        if (arguments[i][0] == '@' && actual[0] == '@') continue;
        if (strcmp(actual, arguments[i])) return NO;
    }
    return YES;
}

static NSString *SGLegacyPrepareSample(void) {
    Class cls = NSClassFromString(@"UIAcceleration");
    if (!cls) return @"sampleClassMissing";
    if (class_getSuperclass(cls) != [NSObject class]) return @"sampleSuperclassMismatch";
    // UIAcceleration in the inspected UIKitCore owns only four scalar doubles,
    // with no initialization, allocation or destruction beyond NSObject.
    // Check those relationships directly rather than infer them from an OS.
    const char *lifecycle[] = {"init", "dealloc"};
    for (NSUInteger i = 0; i < 2; i++) {
        SEL selector = sel_registerName(lifecycle[i]);
        Method method = class_getInstanceMethod(cls, selector);
        Method base = class_getInstanceMethod([NSObject class], selector);
        if (!method || method_getImplementation(method) != method_getImplementation(base)) return @"sampleLifecycleMismatch";
    }
    if (class_getInstanceMethod(cls, sel_registerName(".cxx_construct")) ||
        class_getInstanceMethod(cls, sel_registerName(".cxx_destruct"))) return @"sampleLifecycleMismatch";
    const char *allocation[] = {"alloc", "allocWithZone:", "initialize"};
    for (NSUInteger i = 0; i < 3; i++) {
        SEL selector = sel_registerName(allocation[i]);
        Method method = class_getClassMethod(cls, selector);
        Method base = class_getClassMethod([NSObject class], selector);
        if (!method || method_getImplementation(method) != method_getImplementation(base)) return @"sampleAllocationMismatch";
    }
    unsigned count = 0;
    Ivar *ivars = class_copyIvarList(cls, &count);
    BOOL scalarStorage = count == 4;
    for (unsigned i = 0; i < count; i++) if (strcmp(ivar_getTypeEncoding(ivars[i]), @encode(double))) scalarStorage = NO;
    free(ivars);
    if (!scalarStorage || class_getIvarLayout(cls) || class_getWeakIvarLayout(cls)) return @"sampleStorageMismatch";
    const char *getters[] = {"timestamp", "x", "y", "z"};
    for (NSUInteger i = 0; i < 4; i++)
        if (!SGLegacyHasMethod(cls, sel_registerName(getters[i]), @encode(double), 0, NULL)) return @"sampleGetterABIMismatch";
    if (!SGLegacyHasMethod(cls, @selector(description), @encode(id), 0, NULL) ||
        !SGLegacyHasMethod(cls, @selector(debugDescription), @encode(id), 0, NULL)) return @"sampleDescriptionABIMismatch";
    Class sample = objc_allocateClassPair(cls, "SGReverieLegacyAcceleration", 0);
    if (!sample) return @"sampleSubclassUnavailable";
    const char *methods[] = {"timestamp", "x", "y", "z", "description", "debugDescription"};
    for (NSUInteger i = 0; i < 6; i++) {
        SEL selector = sel_registerName(methods[i]);
        Method provider = class_getInstanceMethod([SGLegacyAccelerationMethods class], selector);
        if (!class_addMethod(sample, selector, method_getImplementation(provider), method_getTypeEncoding(provider))) {
            objc_disposeClassPair(sample); return @"sampleMethodInstallationFailed";
        }
    }
    objc_registerClassPair(sample); SGLegacySampleClass = sample;
    return nil;
}

static id SGLegacyCreateSample(NSDictionary *rule) {
    if (!SGLegacySampleClass) return nil;
    CMDeviceMotion *motion = SGMotionCreateMotion(rule, CMAttitudeReferenceFrameXArbitraryZVertical);
    SGLegacyAccelerationValues *values = [SGLegacyAccelerationValues new];
    values.timestamp = motion.timestamp; values.acceleration = motion.gravity;
    id sample = [[SGLegacySampleClass alloc] init];
    objc_setAssociatedObject(sample, &SGLegacySampleKey, values, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return sample;
}

static SGLegacyAccelerationReadState *SGLegacyReadSource(id object) {
    if (!SGLegacyNativeSampleClass || object_getClass(object) != SGLegacyNativeSampleClass) return nil;
    return objc_getAssociatedObject(object, &SGLegacyReadStateKey);
}

static void SGLegacyMarkNativeSample(id object) {
    if (!SGLegacyNativeSampleClass || object_getClass(object) != SGLegacyNativeSampleClass) return;
    @synchronized (object) {
        if (!objc_getAssociatedObject(object, &SGLegacyReadStateKey))
            objc_setAssociatedObject(object, &SGLegacyReadStateKey, [SGLegacyAccelerationReadState new], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static id SGLegacyReadReceiver(id object, SGLegacyAccelerationReadState *state, NSDictionary *rule) {
    if (!state || SGModeForRule(rule) == SGModeNative) return object;
    @synchronized (state) {
        if (!state.hasTimestamp) {
            state.timestamp = NSProcessInfo.processInfo.systemUptime;
            state.hasTimestamp = YES;
        }
        if (!state.sample || ![state.rule isEqual:rule]) {
            state.sample = SGLegacyCreateSample(rule);
            // This is our newly created subclass's associated storage, not the
            // native sample's scalar fields. Its first protected time is stable.
            SGLegacyAccelerationValues *values = objc_getAssociatedObject(state.sample, &SGLegacySampleKey);
            values.timestamp = state.timestamp;
            state.rule = rule;
        }
        return state.sample;
    }
}

static IMP SGLegacyReadReplacement(SEL selector, NSUInteger index) {
    IMP *original = &SGLegacyOriginalReads[index];
    IMP fixed = class_getMethodImplementation(SGLegacySampleClass, selector);
    if (index < 4) return imp_implementationWithBlock(^double(id object) {
        SGLegacyAccelerationReadState *state = SGLegacyReadSource(object);
        if (!state) return ((double (*)(id, SEL))*original)(object, selector);
        id receiver = SGLegacyReadReceiver(object, state, SGRule(@"motion"));
        if (receiver != object) return ((double (*)(id, SEL))fixed)(receiver, selector);
        double value = ((double (*)(id, SEL))*original)(object, selector);
        receiver = SGLegacyReadReceiver(object, state, SGRule(@"motion"));
        return receiver == object ? value : ((double (*)(id, SEL))fixed)(receiver, selector);
    });
    return imp_implementationWithBlock(^id(id object) {
        SGLegacyAccelerationReadState *state = SGLegacyReadSource(object);
        if (!state) return ((id (*)(id, SEL))*original)(object, selector);
        id receiver = SGLegacyReadReceiver(object, state, SGRule(@"motion"));
        if (receiver != object) return ((id (*)(id, SEL))fixed)(receiver, selector);
        id value = ((id (*)(id, SEL))*original)(object, selector);
        receiver = SGLegacyReadReceiver(object, state, SGRule(@"motion"));
        return receiver == object ? value : ((id (*)(id, SEL))fixed)(receiver, selector);
    });
}

static void SGLegacyInstallReadHooks(NSMutableArray<NSString *> *entries) {
    if (!SGLegacySampleClass) {
        [entries addObject:@"Retained UIAcceleration reads are not connected: fixed sample factory unavailable"];
        return;
    }
    Class cls = class_getSuperclass(SGLegacySampleClass);
    const char *names[] = {"timestamp", "x", "y", "z", "description", "debugDescription"};
    for (NSUInteger i = 0; i < 6; i++) {
        Method method = class_getInstanceMethod(cls, sel_registerName(names[i]));
        NSMethodSignature *signature = method ? [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)] : nil;
        if (!signature || signature.numberOfArguments != 2 ||
            strcmp(signature.methodReturnType, i < 4 ? @encode(double) : @encode(id)) ||
            strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
            strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) {
            [entries addObject:@"Retained UIAcceleration reads are not connected: getter ABI unavailable"];
            return;
        }
    }
    NSUInteger installed = 0;
    for (NSUInteger i = 0; i < 6; i++) {
        SEL selector = sel_registerName(names[i]);
        IMP replacement = SGLegacyReadReplacement(selector, i);
        BOOL ready = replacement && SGInstallInstanceHook(cls, selector, replacement, &SGLegacyOriginalReads[i]);
        if (ready) installed++;
        else if (replacement) imp_removeBlock(replacement);
        [entries addObject:[NSString stringWithFormat:@"UIAcceleration %s%@", names[i], ready ? @"" : @": not installed"]];
    }
    // Mark sources only after every requested reading path has been connected.
    if (installed == 6) SGLegacyNativeSampleClass = cls;
    [entries addObject:installed == 6 ?
        @"Retained exact native delegate samples use current fixed movement values and a stable synthetic time; other sources and subclasses are unchanged" :
        @"Retained UIAcceleration source tracking is not enabled: reading hooks incomplete"];
}

static void SGLegacySetOriginalDelegate(id manager, id delegate) {
    if (!manager) return;
    SGLegacyOriginalDepth++;
    @try {
        // UIKit uses private Core Motion starts, but public availability/active/
        // stop methods. Its own stream must reach the native stop when protected.
        SGMotionPerformNativeOperation(^{
            ((void (*)(id, SEL, id))SGLegacyOriginalSetDelegate)(manager, @selector(setDelegate:), delegate);
        });
    } @finally { SGLegacyOriginalDepth--; }
}

static void SGLegacyCancelTimer(SGLegacyAccelerationStream *stream) {
    stream.generation++;
    if (stream.timer) { dispatch_source_cancel(stream.timer); stream.timer = nil; }
}

static void SGLegacyStopOriginal(SGLegacyAccelerationStream *stream) {
    stream.proxy = nil;
    if (!stream.nativeInstalled) return;
    stream.nativeInstalled = NO;
    SGLegacySetOriginalDelegate(stream.manager, nil);
}

@interface SGLegacyAccelerationProxy : NSObject <SGLegacyAccelerationReceiver>
@property(nonatomic, weak) SGLegacyAccelerationStream *stream;
@end
@implementation SGLegacyAccelerationProxy
- (void)accelerometer:(id)accelerometer didAccelerate:(id)acceleration {
    SGLegacyAccelerationStream *stream = _stream;
    if (!stream) return;
    id<SGLegacyAccelerationReceiver> delegate;
    @synchronized (stream) {
        if (stream.proxy != self || !stream.nativeInstalled || accelerometer != stream.manager || SGCurrentMode(@"motion") != SGModeNative) return;
        delegate = stream.delegate;
        if (!delegate) { SGLegacyStopOriginal(stream); return; }
    }
    // Preserve UIKit's callback thread; no stream lock is held in app code.
    SGLegacyMarkNativeSample(acceleration);
    [delegate accelerometer:accelerometer didAccelerate:acceleration];
}
@end

static void SGLegacyStartVirtual(SGLegacyAccelerationStream *stream) {
    id manager = stream.manager;
    if (!SGLegacySampleClass || !manager || !stream.delegate || !stream.acceptsUpdates || SGModeForRule(stream.rule) != SGModeSpoof) return;
    double interval = ((double (*)(id, SEL))SGLegacyOriginalInterval)(manager, @selector(updateInterval));
    // The native active setter uses 0.1 s for finite nonpositive requests. The
    // virtual source shares motion's 100 Hz ceiling; nonfinite requests wait.
    if (!isfinite(interval)) return;
    interval = interval > 0 ? fmax(interval, 0.01) : 0.1;
    uint64_t nanoseconds = interval >= (double)INT64_MAX / NSEC_PER_SEC ? INT64_MAX : (uint64_t)(interval * NSEC_PER_SEC);
    uint64_t generation = stream.generation;
    __weak SGLegacyAccelerationStream *weakStream = stream;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, nanoseconds, NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        SGLegacyAccelerationStream *current = weakStream;
        if (!current) return;
        id manager, sample;
        id<SGLegacyAccelerationReceiver> delegate;
        NSDictionary *rule;
        @synchronized (current) {
            rule = SGRule(@"motion");
            if (current.generation != generation || SGModeForRule(rule) != SGModeSpoof) return;
            manager = current.manager; delegate = current.delegate;
            if (!manager || !delegate) { SGLegacyCancelTimer(current); return; }
            sample = SGLegacyCreateSample(rule);
        }
        @synchronized (current) {
            if (current.generation != generation || current.delegate != delegate || ![SGRule(@"motion") isEqual:rule]) return;
        }
        if (sample) [delegate accelerometer:manager didAccelerate:sample];
    });
    stream.timer = timer; dispatch_resume(timer);
}

static SGLegacyAccelerationStream *SGLegacyGetStream(id manager) {
    @synchronized (manager) {
        SGLegacyAccelerationStream *stream = objc_getAssociatedObject(manager, &SGLegacyStreamKey);
        if (!stream) {
            stream = [SGLegacyAccelerationStream new]; stream.manager = manager;
            id delegate = ((id (*)(id, SEL))SGLegacyOriginalDelegate)(manager, @selector(delegate));
            stream.delegate = delegate; stream.nativeInstalled = delegate != nil;
            stream.rule = SGRule(@"motion");
            objc_setAssociatedObject(manager, &SGLegacyStreamKey, stream, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            @synchronized (SGLegacyStreams) { [SGLegacyStreams addObject:stream]; }
        }
        return stream;
    }
}

// The caller holds this stream's lock, never the registry lock.
static void SGLegacyApplyRequest(SGLegacyAccelerationStream *stream) {
    SGLegacyCancelTimer(stream);
    if (SGModeForRule(stream.rule) == SGModeNative && stream.delegate && stream.acceptsUpdates) {
        SGLegacyAccelerationProxy *proxy = [SGLegacyAccelerationProxy new]; proxy.stream = stream;
        stream.proxy = proxy; stream.nativeInstalled = YES;
        SGLegacySetOriginalDelegate(stream.manager, proxy);
    } else {
        SGLegacyStopOriginal(stream);
        SGLegacyStartVirtual(stream);
    }
}

static id SGLegacyDelegate(id self, SEL selector) {
    if (SGLegacyOriginalDepth) return ((id (*)(id, SEL))SGLegacyOriginalDelegate)(self, selector);
    SGLegacyAccelerationStream *stream = objc_getAssociatedObject(self, &SGLegacyStreamKey);
    if (!stream) return ((id (*)(id, SEL))SGLegacyOriginalDelegate)(self, selector);
    @synchronized (stream) { return stream.delegate; }
}

static void SGLegacySetDelegate(id self, SEL selector, id delegate) {
    if (SGLegacyOriginalDepth) { ((void (*)(id, SEL, id))SGLegacyOriginalSetDelegate)(self, selector, delegate); return; }
    SGLegacyAccelerationStream *stream = SGLegacyGetStream(self);
    @synchronized (stream) {
        // Native UIKit ignores an unchanged non-nil delegate, but always handles nil.
        if (delegate && stream.hasRequest && stream.delegate == delegate) return;
        stream.hasRequest = YES; stream.delegate = delegate;
        stream.acceptsUpdates = [delegate respondsToSelector:@selector(accelerometer:didAccelerate:)];
        stream.rule = SGRule(@"motion");
        SGLegacyApplyRequest(stream);
    }
}

static void SGLegacySetInterval(id self, SEL selector, double interval) {
    if (SGLegacyOriginalDepth) { ((void (*)(id, SEL, double))SGLegacyOriginalSetInterval)(self, selector, interval); return; }
    SGLegacyOriginalDepth++;
    @try {
        SGMotionPerformNativeOperation(^{ ((void (*)(id, SEL, double))SGLegacyOriginalSetInterval)(self, selector, interval); });
    } @finally { SGLegacyOriginalDepth--; }
    SGLegacyAccelerationStream *stream = objc_getAssociatedObject(self, &SGLegacyStreamKey);
    if (!stream) return;
    @synchronized (stream) {
        if (SGCurrentMode(@"motion") == SGModeNative) return;
        SGLegacyCancelTimer(stream); SGLegacyStartVirtual(stream);
    }
}

void SGInstallLegacyAccelerationHooks(void) {
    Class cls = NSClassFromString(@"UIAccelerometer");
    if (!cls) { SGRegisterModule(@"legacyAcceleration", @"unavailable", @[@"managerClassMissing"]); return; }
    const char *objectArgument[] = {@encode(id)};
    const char *intervalArgument[] = {@encode(double)};
    if (!SGLegacyHasMethod(object_getClass(cls), @selector(sharedAccelerometer), @encode(id), 0, NULL) ||
        !SGLegacyHasMethod(cls, @selector(delegate), @encode(id), 0, NULL) ||
        !SGLegacyHasMethod(cls, @selector(setDelegate:), @encode(void), 1, objectArgument) ||
        !SGLegacyHasMethod(cls, @selector(updateInterval), @encode(double), 0, NULL) ||
        !SGLegacyHasMethod(cls, @selector(setUpdateInterval:), @encode(void), 1, intervalArgument)) {
        SGRegisterModule(@"legacyAcceleration", @"unavailable", @[@"managerABIMismatch"]); return;
    }
    SGLegacyStreams = [NSHashTable weakObjectsHashTable];
    SGLegacyOriginalInterval = method_getImplementation(class_getInstanceMethod(cls, @selector(updateInterval)));
    NSMutableArray *entries = [NSMutableArray new];
    NSString *sampleError = SGLegacyPrepareSample();
    [entries addObject:sampleError ? [@"fixedDataUnavailable:" stringByAppendingString:sampleError] : @"UIAcceleration:runtimeLifecycleChecked"];
    SGLegacyInstallReadHooks(entries);
    if (!SGInstallInstanceHook(cls, @selector(delegate), (IMP)SGLegacyDelegate, &SGLegacyOriginalDelegate)) {
        [entries addObject:@"delegateHookFailed"]; SGRegisterModule(@"legacyAcceleration", @"unavailable", entries); return;
    }
    [entries addObject:@"delegate"];
    if (!SGInstallInstanceHook(cls, @selector(setDelegate:), (IMP)SGLegacySetDelegate, &SGLegacyOriginalSetDelegate)) {
        [entries addObject:@"setDelegateHookFailed"]; SGRegisterModule(@"legacyAcceleration", @"unavailable", entries); return;
    }
    [entries addObject:@"setDelegate:"];
    if (SGInstallInstanceHook(cls, @selector(setUpdateInterval:), (IMP)SGLegacySetInterval, &SGLegacyOriginalSetInterval)) [entries addObject:@"setUpdateInterval:"];
    [[NSNotificationCenter defaultCenter] addObserverForName:@"SGConfigurationDidChange" object:nil queue:nil usingBlock:^(NSNotification *note) {
        (void)note;
        NSDictionary *rule = SGRule(@"motion");
        SGMode mode = SGModeForRule(rule);
        NSArray *streams; @synchronized (SGLegacyStreams) { streams = SGLegacyStreams.allObjects; }
        for (SGLegacyAccelerationStream *stream in streams) @synchronized (stream) {
            if (mode == SGModeForRule(stream.rule) && (mode == SGModeNative || [rule isEqual:stream.rule])) continue;
            stream.rule = rule;
            SGLegacyApplyRequest(stream);
        }
    }];
    SGRegisterModule(@"legacyAcceleration", sampleError ? @"fixedDataUnavailable" : @"partial", entries);
}
