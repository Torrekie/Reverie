#import "SGRuntime.h"
#import <AVFoundation/AVFoundation.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach/mach_time.h>
#import <math.h>
#import <string.h>
#import <stdatomic.h>
#import <stdbool.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

// Virtual input is limited to the isolated input-tap graph. Starting a native engine
// which has previously enabled its input node can reopen input even after its tap was removed.
static NSString * const SGEngineErrorDomain = @"dev.torrekie.reverie.audio-engine";
static char SGEngineStateKey;
static char SGEngineNodeStateKey;
static char SGEngineNodeBindingKey;
static NSHashTable *SGEngines;
static NSObject *SGEngineRegistryLock;
static __thread NSUInteger SGEngineOriginalDepth;
static atomic_bool SGEngineNativeAllowed;

static id (*SGEngineInputOriginal)(id, SEL);
static id (*SGEngineOutputOriginal)(id, SEL);
static id (*SGEngineMixerOriginal)(id, SEL);
static void (*SGEnginePrepareOriginal)(id, SEL);
static BOOL (*SGEngineStartOriginal)(id, SEL, NSError **);
static void (*SGEngineStopOriginal)(id, SEL);
static void (*SGEnginePauseOriginal)(id, SEL);
static BOOL (*SGEngineRunningOriginal)(id, SEL);
static void (*SGEngineAttachOriginal)(id, SEL, AVAudioNode *);
static void (*SGEngineDetachOriginal)(id, SEL, AVAudioNode *);
static void (*SGEngineTapOriginal)(id, SEL, AVAudioNodeBus, AVAudioFrameCount, AVAudioFormat *, AVAudioNodeTapBlock);
static void (*SGEngineNodeTapOriginal)(id, SEL, AVAudioNodeBus, AVAudioFrameCount, AVAudioFormat *, AVAudioNodeTapBlock);
static AVAudioEngine *(*SGEngineNodeOwner)(id, SEL);
static void (*SGEngineRemoveTapOriginal)(id, SEL, AVAudioNodeBus);
static id (*SGEngineOutputFormatOriginal)(id, SEL, AVAudioNodeBus);
static id (*SGEngineInputFormatOriginal)(id, SEL, AVAudioNodeBus);
static id (*SGEngineRenderTimeOriginal)(id, SEL);
static BOOL (*SGEngineManualRenderingGetter)(id, SEL);
static BOOL (*SGEngineEnableManualOriginal)(id, SEL, AVAudioEngineManualRenderingMode, AVAudioFormat *, AVAudioFrameCount, NSError **);
static void (*SGEngineDisableManualOriginal)(id, SEL);

// Both public sink receivers use this call ABI. Keeping the type here also
// allows builds using headers from before the newer realtime-safe initializer.
typedef OSStatus (^SGEngineSinkReceiver)(const AudioTimeStamp *, AVAudioFrameCount, const AudioBufferList *);
typedef id (*SGEngineSinkInitializer)(id __attribute__((ns_consumed)), SEL, SGEngineSinkReceiver)
    __attribute__((ns_returns_retained));
static SGEngineSinkInitializer SGEngineSinkInitOriginal, SGEngineRealtimeSinkInitOriginal;
static SEL SGEngineSinkSelector;

static BOOL SGEngineNativeInputAllowed(void) {
    return SGReadRealtimeMicrophoneMode ? SGReadRealtimeMicrophoneMode() == SGModeNative :
        atomic_load_explicit(&SGEngineNativeAllowed, memory_order_acquire);
}

static id SGEngineInitSink(id __attribute__((ns_consumed)) node, SEL selector, SGEngineSinkReceiver receiver)
    __attribute__((ns_returns_retained));
static id SGEngineInitSink(id __attribute__((ns_consumed)) node, SEL selector, SGEngineSinkReceiver receiver) {
    SGEngineSinkInitializer original = selector == SGEngineSinkSelector ?
        SGEngineSinkInitOriginal : SGEngineRealtimeSinkInitOriginal;
    if (!receiver) return original(node, selector, receiver);
    // The hardware buffer is borrowed for the duration of the call. Suppress
    // the entire delivery under protection, without touching it or waiting
    // for the engine to finish stopping.
    return original(node, selector, ^OSStatus(const AudioTimeStamp *when, AVAudioFrameCount frames,
            const AudioBufferList *buffers) {
        return SGEngineNativeInputAllowed() ? receiver(when, frames, buffers) : noErr;
    });
}

static BOOL SGEngineOwnSystemMethod(Class cls, Method method) {
    if (!method || method == class_getInstanceMethod(class_getSuperclass(cls), method_getName(method))) return NO;
    const char *image = class_getImageName(cls);
    if (!image ||
        (strcmp(image, "/System/Library/Frameworks/AVFAudio.framework/AVFAudio") &&
         strcmp(image, "/System/Library/Frameworks/AVFoundation.framework/Frameworks/AVFAudio.framework/AVFAudio"))) return NO;
    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info info = {0};
    return dladdr(address, &info) && info.dli_fname && !strcmp(info.dli_fname, image);
}

static BOOL SGEngineConnectSink(Class sink, SEL selector, SGEngineSinkInitializer *original) {
    Method method = class_getInstanceMethod(sink, selector);
    return SGEngineOwnSystemMethod(sink, method) && !strcmp(method_getTypeEncoding(method), "@24@0:8@?16") &&
        SGInstallInstanceHook(sink, selector, (IMP)SGEngineInitSink, (IMP *)original);
}

@interface SGEngineTap : NSObject {
@public
    atomic_bool sgNativeDelivery;
}
@property(nonatomic, copy) AVAudioNodeTapBlock block;
@property(nonatomic, strong) AVAudioFormat *requestedFormat;
@property(nonatomic, strong) AVAudioFormat *format;
@property(nonatomic) AVAudioFrameCount frames;
@property(nonatomic) AVAudioNodeBus bus;
@property(nonatomic) AVAudioFramePosition sampleTime;
@property(nonatomic) BOOL nativeInstalled;
@property(nonatomic) NSUInteger generation;
@property(nonatomic, strong) dispatch_source_t timer;
@property(nonatomic, strong) NSError *error;
@end
@implementation SGEngineTap
- (instancetype)init {
    self = [super init];
    if (self) atomic_init(&sgNativeDelivery, false);
    return self;
}
- (void)dealloc { if (_timer) dispatch_source_cancel(_timer); }
@end

@interface SGEngineTapOrigin : NSObject {
@public
    atomic_bool sgDeviceInputRequested;
}
@end
@implementation SGEngineTapOrigin
@end

@interface SGEngineNodeBinding : NSObject {
@public
    _Atomic(uint64_t) sgRevision;
    atomic_uint sgTransfers;
}
@end
@implementation SGEngineNodeBinding
@end

@interface SGEngineState : NSObject
@property(nonatomic, weak) AVAudioEngine *engine;
@property(nonatomic, weak) AVAudioInputNode *input;
@property(nonatomic, strong) SGEngineTap *tap;
@property(nonatomic, strong) NSHashTable *attachedByApp;
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, strong) AVAudioTime *lastRenderTime;
@property(nonatomic, strong, readonly) SGEngineTapOrigin *tapOrigin;
@property(nonatomic) BOOL outputRequested;
@property(nonatomic) BOOL virtualRunning;
@property(nonatomic) BOOL appSuppliedInput;
@property(nonatomic) BOOL manualInputRequested;
@property(nonatomic) SGMode appliedMode;
@end
@implementation SGEngineState
- (instancetype)init {
    self = [super init];
    if (self) {
        _attachedByApp = [NSHashTable weakObjectsHashTable];
        _queue = dispatch_queue_create("dev.torrekie.reverie.audio-input", DISPATCH_QUEUE_SERIAL);
        _tapOrigin = [SGEngineTapOrigin new];
        atomic_init(&_tapOrigin->sgDeviceInputRequested, false);
        _appliedMode = SGCurrentMode(@"microphone");
    }
    return self;
}
@end

static SGEngineState *SGEngineStateForEngine(AVAudioEngine *engine, BOOL create) {
    if (!engine) return nil;
    @synchronized (engine) {
        SGEngineState *state = objc_getAssociatedObject(engine, &SGEngineStateKey);
        if (!state && create) {
            state = [SGEngineState new];
            state.engine = engine;
            objc_setAssociatedObject(engine, &SGEngineStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            @synchronized (SGEngineRegistryLock) { [SGEngines addObject:engine]; }
        }
        return state;
    }
}

static SGEngineState *SGEngineStateForInput(AVAudioInputNode *input) {
    SGEngineState *state = objc_getAssociatedObject(input, &SGEngineNodeStateKey);
    if (state) return state;
    state = SGEngineStateForEngine(input.engine, YES);
    if (state) @synchronized (state) {
        state.input = input;
        if (state.appSuppliedInput) state.manualInputRequested = YES;
        else atomic_store_explicit(&state.tapOrigin->sgDeviceInputRequested, true, memory_order_release);
        objc_setAssociatedObject(input, &SGEngineNodeStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return state;
}

static NSError *SGEngineError(NSInteger code, NSString *description) {
    return [NSError errorWithDomain:SGEngineErrorDomain code:code
                          userInfo:@{NSLocalizedDescriptionKey: description}];
}

static AVAudioFormat *SGEngineDefaultFormat(void) {
    static AVAudioFormat *format;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000 channels:1]; });
    return format;
}

static void SGEngineCancelTimer(SGEngineTap *tap) {
    tap.generation++;
    if (tap.timer) dispatch_source_cancel(tap.timer);
    tap.timer = nil;
}

static BOOL SGEngineProtectDeviceInput(SGEngineState *state) {
    return !state.appSuppliedInput && SGCurrentMode(@"microphone") == SGModeSpoof;
}

static BOOL SGEngineHasRequestedInput(SGEngineState *state) {
    return state.input || state.manualInputRequested;
}

static SGEngineNodeBinding *SGEngineBindingForNode(AVAudioNode *node) {
    @synchronized (node) {
        SGEngineNodeBinding *binding = objc_getAssociatedObject(node, &SGEngineNodeBindingKey);
        if (!binding) {
            binding = [SGEngineNodeBinding new];
            atomic_init(&binding->sgRevision, 0);
            atomic_init(&binding->sgTransfers, 0);
            objc_setAssociatedObject(node, &SGEngineNodeBindingKey, binding, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return binding;
    }
}

static SGEngineNodeBinding *SGEngineBeginNodeTransfer(AVAudioNode *node) {
    if (!SGEngineNodeTapOriginal || !node) return nil;
    SGEngineNodeBinding *binding = SGEngineBindingForNode(node);
    atomic_fetch_add_explicit(&binding->sgTransfers, 1, memory_order_acq_rel);
    atomic_fetch_add_explicit(&binding->sgRevision, 1, memory_order_acq_rel);
    return binding;
}

static void SGEngineTapNode(AVAudioNode *node, SEL selector, AVAudioNodeBus bus, AVAudioFrameCount frames,
                            AVAudioFormat *format, AVAudioNodeTapBlock block) {
    if (SGEngineOriginalDepth || !block) {
        SGEngineNodeTapOriginal(node, selector, bus, frames, format, block);
        return;
    }
    SGEngineNodeBinding *binding = SGEngineBindingForNode(node);
    uint64_t revision = atomic_load_explicit(&binding->sgRevision, memory_order_acquire);
    AVAudioEngine *engine = atomic_load_explicit(&binding->sgTransfers, memory_order_acquire) ? nil :
        SGEngineNodeOwner(node, @selector(engine));
    SGEngineTapOrigin *origin = SGEngineStateForEngine(engine, YES).tapOrigin;
    SGEngineNodeTapOriginal(node, selector, bus, frames, format, ^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
        if (!SGEngineNativeInputAllowed() &&
            (!origin || atomic_load_explicit(&origin->sgDeviceInputRequested, memory_order_acquire) ||
             atomic_load_explicit(&binding->sgTransfers, memory_order_acquire) ||
             atomic_load_explicit(&binding->sgRevision, memory_order_acquire) != revision)) return;
        block(buffer, when);
    });
}

static NSError *SGEngineGraphError(SGEngineState *state) {
    AVAudioEngine *engine = state.engine;
    if (!engine || !state.input) return SGEngineError(1, @"Fixed input is not available for this audio setup.");
    if (state.outputRequested)
        return SGEngineError(1, @"Silence pauses microphone input in this audio setup. Use a separate engine for playback.");
    NSString *paused = @"Silence pauses microphone input in this audio setup.";
    if (state.attachedByApp.allObjects.count || engine.isInManualRenderingMode)
        return SGEngineError(1, paused);
    if ([engine outputConnectionPointsForNode:state.input outputBus:0].count)
        return SGEngineError(1, paused);
    // attachedNodes is absent on some supported runtimes. Public attachNode: calls are tracked
    // independently; this extra view also catches nodes attached internally by newer frameworks.
    if ([engine respondsToSelector:@selector(attachedNodes)]) {
        NSSet *attached = ((NSSet *(*)(id, SEL))objc_msgSend)(engine, @selector(attachedNodes));
        for (AVAudioNode *node in attached) {
            if (node == state.input || [node isKindOfClass:NSClassFromString(@"AVAudioOutputNode")] ||
                [node isKindOfClass:NSClassFromString(@"AVAudioMixerNode")]) continue;
            return SGEngineError(1, paused);
        }
    }
    return nil;
}

static void SGEngineValidateTap(SGEngineTap *tap) {
    tap.error = nil;
    tap.format = tap.requestedFormat ?: SGEngineDefaultFormat();
    const AudioStreamBasicDescription *description = tap.format.streamDescription;
    if (!description || description->mFormatID != kAudioFormatLinearPCM ||
        tap.format.commonFormat == AVAudioOtherFormat || !tap.format.channelCount ||
        !isfinite(tap.format.sampleRate) || tap.format.sampleRate <= 0) {
        tap.error = SGEngineError(2, @"This sound format cannot be used with fixed input.");
        return;
    }
    // The native tap contract describes a maximum supported buffer duration of 400 ms.
    // Smaller requested buffers are delivered exactly as requested by this synthetic source.
    double seconds = tap.frames / tap.format.sampleRate;
    if (tap.bus != 0 || !tap.frames || !isfinite(seconds) || seconds > 0.4 || seconds * NSEC_PER_SEC < 1) {
        tap.error = SGEngineError(3, @"This sound buffer size cannot be used with fixed input.");
        return;
    }
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:tap.format frameCapacity:tap.frames];
    if (!buffer) tap.error = SGEngineError(2, @"This sound format cannot be used with fixed input.");
}

static void SGEngineStartTimer(SGEngineState *state) {
    SGEngineTap *tap = state.tap;
    if (!tap || tap.timer || !state.virtualRunning || tap.error) return;
    NSUInteger generation = ++tap.generation;
    uint64_t interval = (uint64_t)llround((double)tap.frames / tap.format.sampleRate * NSEC_PER_SEC);
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, state.queue);
    tap.timer = timer;
    __weak SGEngineState *weakState = state;
    __weak SGEngineTap *weakTap = tap;
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval), interval, interval / 20);
    dispatch_source_set_event_handler(timer, ^{
        SGEngineState *owner = weakState;
        SGEngineTap *current = weakTap;
        AVAudioNodeTapBlock callback;
        AVAudioFormat *format;
        AVAudioFrameCount frames;
        AVAudioFramePosition position;
        @synchronized (owner) {
            if (!owner || !current || !owner.engine || owner.tap != current || !owner.virtualRunning ||
                current.generation != generation || SGCurrentMode(@"microphone") != SGModeSpoof) return;
            callback = current.block;
            format = current.format;
            frames = current.frames;
            position = current.sampleTime;
            current.sampleTime += frames;
        }
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
        if (!buffer) return;
        buffer.frameLength = frames;
        AudioBufferList *buffers = buffer.mutableAudioBufferList;
        for (UInt32 i = 0; i < buffers->mNumberBuffers; i++)
            memset(buffers->mBuffers[i].mData, 0, buffers->mBuffers[i].mDataByteSize);
        AVAudioTime *when = [AVAudioTime timeWithHostTime:mach_absolute_time() sampleTime:position atRate:format.sampleRate];
        @synchronized (owner) {
            if (!owner.virtualRunning || owner.tap != current || current.generation != generation ||
                SGCurrentMode(@"microphone") != SGModeSpoof) return;
            owner.lastRenderTime = when;
        }
        // AVAudioNode's tap API has no caller-supplied queue. This source uses its own serial
        // delivery queue, not the hardware render thread, and never starts a native input unit.
        callback(buffer, when);
    });
    dispatch_resume(timer);
}

static void SGEngineRemoveNativeTap(SGEngineState *state) {
    SGEngineTap *tap = state.tap;
    if (tap) atomic_store_explicit(&tap->sgNativeDelivery, false, memory_order_release);
    if (!tap.nativeInstalled) return;
    tap.nativeInstalled = NO;
    AVAudioInputNode *input = state.input;
    if (!input) return;
    SGEngineOriginalDepth++;
    @try { SGEngineRemoveTapOriginal(input, @selector(removeTapOnBus:), tap.bus); }
    @finally { SGEngineOriginalDepth--; }
}

static void SGEngineInstallNativeTap(SGEngineState *state) {
    SGEngineTap *tap = state.tap;
    if (!tap || tap.nativeInstalled) return;
    AVAudioNodeTapBlock userBlock = tap.block;
    BOOL appSuppliedInput = state.appSuppliedInput;
    AVAudioNodeTapBlock callback = ^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
        // Native rendering must not wait for configuration, weak references, or ObjC locks.
        if ((!appSuppliedInput && !SGEngineNativeInputAllowed()) ||
            !atomic_load_explicit(&tap->sgNativeDelivery, memory_order_acquire)) return;
        userBlock(buffer, when);
    };
    SGEngineOriginalDepth++;
    @try {
        tap.nativeInstalled = YES;
        atomic_store_explicit(&tap->sgNativeDelivery, true, memory_order_release);
        SGEngineTapOriginal(state.input, @selector(installTapOnBus:bufferSize:format:block:),
                            tap.bus, tap.frames, tap.requestedFormat, callback);
    } @catch (NSException *exception) {
        atomic_store_explicit(&tap->sgNativeDelivery, false, memory_order_release);
        tap.nativeInstalled = NO;
        @throw;
    } @finally { SGEngineOriginalDepth--; }
}

static void SGEngineRetireModeTap(SGEngineState *state) {
    // AVAudioEngine removes native I/O taps in both mode transitions. Retire
    // the App's logical tap and suppress queued invocations of its wrapper.
    SGEngineTap *tap = state.tap;
    if (tap) atomic_store_explicit(&tap->sgNativeDelivery, false, memory_order_release);
    SGEngineCancelTimer(tap);
    state.tap = nil;
    state.virtualRunning = NO;
    state.lastRenderTime = nil;
}

static BOOL SGEngineEnableManual(id self, SEL selector, AVAudioEngineManualRenderingMode mode,
                                 AVAudioFormat *format, AVAudioFrameCount frames, NSError **error) {
    if (!SGEngineManualRenderingGetter)
        return SGEngineEnableManualOriginal(self, selector, mode, format, frames, error);
    SGEngineState *state = SGEngineStateForEngine(self, YES);
    @synchronized (state) {
        if (state.virtualRunning) {
            if (error) *error = SGEngineError(AVAudioEngineManualRenderingErrorInitialized,
                @"Stop the audio engine before changing the rendering mode.");
            return NO;
        }
        BOOL hadInput = state.input != nil;
        BOOL result;
        SGEngineOriginalDepth++;
        @try { result = SGEngineEnableManualOriginal(self, selector, mode, format, frames, error); }
        @finally { SGEngineOriginalDepth--; }
        if (result) {
            state.appSuppliedInput = SGEngineManualRenderingGetter(self, @selector(isInManualRenderingMode));
            if (state.appSuppliedInput && hadInput) state.manualInputRequested = YES;
            SGEngineRetireModeTap(state);
        }
        return result;
    }
}

static void SGEngineDisableManual(id self, SEL selector) {
    SGEngineState *state = SGEngineStateForEngine(self, SGEngineManualRenderingGetter != NULL);
    @synchronized (state) {
        if (state.appSuppliedInput) {
            // Switching to device I/O can detach the old weak node. Retain the
            // input request so a later device start is still subject to policy.
            if (state.input) state.manualInputRequested = YES;
            if (state.manualInputRequested)
                atomic_store_explicit(&state.tapOrigin->sgDeviceInputRequested, true, memory_order_release);
            state.appSuppliedInput = NO;
            SGEngineRetireModeTap(state);
        }
        SGEngineOriginalDepth++;
        @try { SGEngineDisableManualOriginal(self, selector); }
        @finally { SGEngineOriginalDepth--; }
    }
}

static id SGEngineInput(id self, SEL selector) {
    if (SGEngineOriginalDepth) return SGEngineInputOriginal(self, selector);
    SGEngineState *state = SGEngineStateForEngine(self, YES);
    @synchronized (state) {
        if (state.appSuppliedInput) state.manualInputRequested = YES;
        else atomic_store_explicit(&state.tapOrigin->sgDeviceInputRequested, true, memory_order_release);
        // Stop before obtaining a newly requested input from a currently playing engine. The
        // native engine cannot safely resume that mixed graph under this module's subset.
        if (SGEngineProtectDeviceInput(state) && SGEngineRunningOriginal(self, @selector(isRunning))) {
            SGEngineOriginalDepth++;
            @try { SGEngineStopOriginal(self, @selector(stop)); }
            @finally { SGEngineOriginalDepth--; }
        }
        SGEngineOriginalDepth++;
        id input;
        @try { input = SGEngineInputOriginal(self, selector); }
        @finally { SGEngineOriginalDepth--; }
        state.input = input;
        if (input) objc_setAssociatedObject(input, &SGEngineNodeStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return input;
    }
}

static id SGEngineOutput(id self, SEL selector) {
    id (*original)(id, SEL) = selector == @selector(outputNode) ? SGEngineOutputOriginal : SGEngineMixerOriginal;
    if (SGEngineOriginalDepth) return original(self, selector);
    SGEngineState *state = SGEngineStateForEngine(self, YES);
    @synchronized (state) {
        state.outputRequested = YES;
        if (state.virtualRunning) { state.virtualRunning = NO; SGEngineCancelTimer(state.tap); }
    }
    SGEngineOriginalDepth++;
    @try { return original(self, selector); }
    @finally { SGEngineOriginalDepth--; }
}

static void SGEngineAttach(id self, SEL selector, AVAudioNode *node) {
    BOOL appAttachment = !SGEngineOriginalDepth;
    SGEngineNodeBinding *binding = SGEngineBeginNodeTransfer(node);
    SGEngineOriginalDepth++;
    @try { SGEngineAttachOriginal(self, selector, node); }
    @finally {
        SGEngineOriginalDepth--;
        if (binding) atomic_fetch_sub_explicit(&binding->sgTransfers, 1, memory_order_release);
    }
    if (!appAttachment) return;
    SGEngineState *state = SGEngineStateForEngine(self, YES);
    @synchronized (state) {
        [state.attachedByApp addObject:node];
        if (state.virtualRunning) { state.virtualRunning = NO; SGEngineCancelTimer(state.tap); }
    }
}

static void SGEngineDetach(id self, SEL selector, AVAudioNode *node) {
    SGEngineNodeBinding *binding = SGEngineBeginNodeTransfer(node);
    SGEngineOriginalDepth++;
    @try { SGEngineDetachOriginal(self, selector, node); }
    @finally {
        SGEngineOriginalDepth--;
        if (binding) atomic_fetch_sub_explicit(&binding->sgTransfers, 1, memory_order_release);
    }
    SGEngineState *state = SGEngineStateForEngine(self, NO);
    @synchronized (state) { [state.attachedByApp removeObject:node]; }
}

static void SGEnginePrepare(id self, SEL selector) {
    if (SGEngineOriginalDepth) { SGEnginePrepareOriginal(self, selector); return; }
    SGEngineState *state = SGEngineStateForEngine(self, NO);
    @synchronized (state) {
        if (SGEngineHasRequestedInput(state) && SGEngineProtectDeviceInput(state)) return;
        SGEngineOriginalDepth++;
        @try { SGEnginePrepareOriginal(self, selector); }
        @finally { SGEngineOriginalDepth--; }
    }
}

static BOOL SGEngineStartVirtual(SGEngineState *state, NSError **error) {
    AVAudioEngine *engine = state.engine;
    if (SGEngineRunningOriginal(engine, @selector(isRunning))) {
        SGEngineOriginalDepth++;
        @try { SGEngineStopOriginal(engine, @selector(stop)); }
        @finally { SGEngineOriginalDepth--; }
    }
    SGEngineRemoveNativeTap(state);
    if (state.tap && !state.tap.format) SGEngineValidateTap(state.tap);
    NSError *failure = SGEngineGraphError(state);
    if (!failure && !state.tap) failure = SGEngineError(1, @"Fixed input requires a separate recording tap in this audio setup.");
    if (!failure) failure = state.tap.error;
    if (failure) {
        state.virtualRunning = NO;
        SGEngineCancelTimer(state.tap);
        if (error) *error = failure;
        return NO;
    }
    if (!state.virtualRunning) { state.virtualRunning = YES; SGEngineStartTimer(state); }
    return YES;
}

static BOOL SGEngineStart(id self, SEL selector, NSError **error) {
    if (SGEngineOriginalDepth) return SGEngineStartOriginal(self, selector, error);
    // Input access must use the same lock even when this is the engine's first call.
    SGEngineState *state = SGEngineStateForEngine(self, YES);
    @synchronized (state) {
        if (SGEngineHasRequestedInput(state) && SGEngineProtectDeviceInput(state)) return SGEngineStartVirtual(state, error);
        state.virtualRunning = NO;
        SGEngineCancelTimer(state.tap);
        if (state.input && (state.appSuppliedInput || SGCurrentMode(@"microphone") == SGModeNative))
            SGEngineInstallNativeTap(state);
        // A native tap install can take time. Recheck before entering the native start path.
        if (SGEngineHasRequestedInput(state) && SGEngineProtectDeviceInput(state)) return SGEngineStartVirtual(state, error);
        // Keep start ordered with the configuration observer's stop. Otherwise a native start
        // could run just after that observer had already stopped the engine for a new rule.
        SGEngineOriginalDepth++;
        BOOL result;
        @try { result = SGEngineStartOriginal(self, selector, error); }
        @finally { SGEngineOriginalDepth--; }
        if (result && SGEngineHasRequestedInput(state) && SGEngineProtectDeviceInput(state)) {
            SGEngineOriginalDepth++;
            @try { SGEngineStopOriginal(self, @selector(stop)); }
            @finally { SGEngineOriginalDepth--; }
            SGEngineRemoveNativeTap(state);
            if (error) *error = SGEngineError(4, @"The input setting changed. Start the audio input again.");
            return NO;
        }
        return result;
    }
}

static void SGEngineStop(id self, SEL selector) {
    SGEngineState *state = SGEngineStateForEngine(self, NO);
    @synchronized (state) {
        state.virtualRunning = NO;
        SGEngineCancelTimer(state.tap);
        state.tap.sampleTime = 0;
        state.lastRenderTime = nil;
    }
    SGEngineOriginalDepth++;
    @try { SGEngineStopOriginal(self, selector); }
    @finally { SGEngineOriginalDepth--; }
}

static void SGEnginePause(id self, SEL selector) {
    SGEngineState *state = SGEngineStateForEngine(self, NO);
    @synchronized (state) { state.virtualRunning = NO; SGEngineCancelTimer(state.tap); }
    SGEngineOriginalDepth++;
    @try { SGEnginePauseOriginal(self, selector); }
    @finally { SGEngineOriginalDepth--; }
}

static BOOL SGEngineRunning(id self, SEL selector) {
    if (SGEngineOriginalDepth) return SGEngineRunningOriginal(self, selector);
    SGEngineState *state = SGEngineStateForEngine(self, NO);
    @synchronized (state) {
        return SGEngineHasRequestedInput(state) && SGEngineProtectDeviceInput(state) ?
            state.virtualRunning : SGEngineRunningOriginal(self, selector);
    }
}

static id SGEngineFormat(id self, SEL selector, AVAudioNodeBus bus) {
    id (*original)(id, SEL, AVAudioNodeBus) = selector == @selector(outputFormatForBus:) ?
        SGEngineOutputFormatOriginal : SGEngineInputFormatOriginal;
    if (!SGEngineOriginalDepth && SGCurrentMode(@"microphone") == SGModeSpoof && bus == 0) {
        SGEngineState *state = SGEngineStateForInput(self);
        @synchronized (state) {
            return state.appSuppliedInput ? original(self, selector, bus) : state.tap.format ?: SGEngineDefaultFormat();
        }
    }
    return original(self, selector, bus);
}

static id SGEngineRenderTime(id self, SEL selector) {
    if (!SGEngineOriginalDepth && SGCurrentMode(@"microphone") == SGModeSpoof) {
        SGEngineState *state = SGEngineStateForInput(self);
        @synchronized (state) {
            if (!state.appSuppliedInput) return state.virtualRunning ? state.lastRenderTime : nil;
            return SGEngineRenderTimeOriginal(self, selector);
        }
    }
    return SGEngineRenderTimeOriginal(self, selector);
}

static void SGEngineTapInput(id self, SEL selector, AVAudioNodeBus bus, AVAudioFrameCount frames,
                              AVAudioFormat *format, AVAudioNodeTapBlock block) {
    if (SGEngineOriginalDepth) { SGEngineTapOriginal(self, selector, bus, frames, format, block); return; }
    SGEngineState *state = SGEngineStateForInput(self);
    if (!state) { SGEngineTapOriginal(self, selector, bus, frames, format, block); return; }
    @synchronized (state) {
        if (state.tap) [NSException raise:NSInvalidArgumentException format:@"A sound tap is already installed on this input."];
        if (!block) [NSException raise:NSInvalidArgumentException format:@"A sound tap needs a callback."];
        SGEngineTap *tap = [SGEngineTap new];
        tap.bus = bus; tap.frames = frames; tap.requestedFormat = format; tap.block = block;
        state.tap = tap;
        if (SGEngineProtectDeviceInput(state)) {
            if (SGEngineRunningOriginal(state.engine, @selector(isRunning))) {
                SGEngineOriginalDepth++;
                @try { SGEngineStopOriginal(state.engine, @selector(stop)); }
                @finally { SGEngineOriginalDepth--; }
            }
            SGEngineValidateTap(tap);
            if (state.virtualRunning && !SGEngineGraphError(state)) SGEngineStartTimer(state);
        } else {
            @try { SGEngineInstallNativeTap(state); }
            @catch (NSException *exception) { state.tap = nil; @throw; }
        }
    }
}

static void SGEngineRemoveTap(id self, SEL selector, AVAudioNodeBus bus) {
    if (SGEngineOriginalDepth) { SGEngineRemoveTapOriginal(self, selector, bus); return; }
    SGEngineState *state = SGEngineStateForInput(self);
    @synchronized (state) {
        if (state.tap && state.tap.bus == bus) {
            SGEngineCancelTimer(state.tap);
            SGEngineRemoveNativeTap(state);
            state.tap = nil;
            return;
        }
    }
    // With no logical tap, keep native argument/error handling instead of inventing success.
    SGEngineRemoveTapOriginal(self, selector, bus);
}

static const char *SGEngineUnqualified(const char *type) {
    while (*type && strchr("rnNoORV", *type)) type++;
    return type;
}

static BOOL SGEngineMethod(Class cls, SEL selector, const char *result, NSUInteger count, const char **arguments) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method_getNumberOfArguments(method) != count + 2) return NO;
    char *type = method_copyReturnType(method);
    BOOL matches = strcmp(SGEngineUnqualified(type), result) == 0;
    free(type);
    for (NSUInteger i = 0; matches && i < count; i++) {
        type = method_copyArgumentType(method, (unsigned int)i + 2);
        matches = strcmp(SGEngineUnqualified(type), arguments[i]) == 0;
        free(type);
    }
    return matches;
}

static BOOL SGEngineOwnMethodMatches(Class cls, SEL selector, const char *result, NSUInteger count, const char **arguments) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!SGEngineOwnSystemMethod(cls, method) || !SGEngineMethod(cls, selector, result, count, arguments)) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    return !strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) &&
        !strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL));
}

static BOOL SGEngineInstallManualLifecycle(Class engine) {
    SEL enable = @selector(enableManualRenderingMode:format:maximumFrameCount:error:);
    SEL disable = @selector(disableManualRenderingMode);
    SEL manual = @selector(isInManualRenderingMode);
    const char *arguments[] = {@encode(AVAudioEngineManualRenderingMode), @encode(id),
        @encode(AVAudioFrameCount), @encode(NSError *__autoreleasing *)};
    if (!SGEngineOwnMethodMatches(engine, manual, @encode(BOOL), 0, NULL) ||
        !SGEngineOwnMethodMatches(engine, enable, @encode(BOOL), 4, arguments) ||
        !SGEngineOwnMethodMatches(engine, disable, @encode(void), 0, NULL)) return NO;
    if (!SGInstallInstanceHook(engine, disable, (IMP)SGEngineDisableManual, (IMP *)&SGEngineDisableManualOriginal) ||
        !SGInstallInstanceHook(engine, enable, (IMP)SGEngineEnableManual, (IMP *)&SGEngineEnableManualOriginal)) return NO;
    SGEngineManualRenderingGetter = (BOOL (*)(id, SEL))method_getImplementation(class_getInstanceMethod(engine, manual));
    return YES;
}

void SGInstallEngineHooks(void) {
    Class engine = NSClassFromString(@"AVAudioEngine");
    Class input = NSClassFromString(@"AVAudioInputNode");
    Class node = NSClassFromString(@"AVAudioNode");
    SEL installTap = @selector(installTapOnBus:bufferSize:format:block:);
    const char *object[] = {@encode(id)};
    const char *error[] = {@encode(NSError *__autoreleasing *)};
    const char *bus[] = {@encode(AVAudioNodeBus)};
    const char *connection[] = {@encode(id), @encode(AVAudioNodeBus)};
    const char *tap[] = {@encode(AVAudioNodeBus), @encode(AVAudioFrameCount), @encode(id), @encode(AVAudioNodeTapBlock)};
    BOOL compatible = engine && input;
    for (NSString *name in @[@"inputNode", @"outputNode", @"mainMixerNode"])
        compatible &= SGEngineMethod(engine, NSSelectorFromString(name), @encode(id), 0, NULL);
    for (NSString *name in @[@"prepare", @"stop", @"pause"])
        compatible &= SGEngineMethod(engine, NSSelectorFromString(name), @encode(void), 0, NULL);
    compatible &= SGEngineMethod(engine, @selector(startAndReturnError:), @encode(BOOL), 1, error);
    compatible &= SGEngineMethod(engine, @selector(isRunning), @encode(BOOL), 0, NULL);
    compatible &= SGEngineMethod(engine, @selector(isInManualRenderingMode), @encode(BOOL), 0, NULL);
    compatible &= SGEngineMethod(engine, @selector(attachNode:), @encode(void), 1, object);
    compatible &= SGEngineMethod(engine, @selector(detachNode:), @encode(void), 1, object);
    compatible &= SGEngineMethod(engine, @selector(outputConnectionPointsForNode:outputBus:), @encode(id), 2, connection);
    compatible &= SGEngineMethod(input, @selector(engine), @encode(id), 0, NULL);
    compatible &= SGEngineMethod(input, installTap, @encode(void), 4, tap);
    compatible &= SGEngineMethod(input, @selector(removeTapOnBus:), @encode(void), 1, bus);
    compatible &= SGEngineMethod(input, @selector(outputFormatForBus:), @encode(id), 1, bus);
    compatible &= SGEngineMethod(input, @selector(inputFormatForBus:), @encode(id), 1, bus);
    compatible &= SGEngineMethod(input, @selector(lastRenderTime), @encode(id), 0, NULL);
    atomic_init(&SGEngineNativeAllowed, SGCurrentMode(@"microphone") == SGModeNative);
    NSMutableArray *entries = [NSMutableArray array];
    Class sink = NSClassFromString(@"AVAudioSinkNode");
    SGEngineSinkSelector = sel_registerName("initWithReceiverBlock:");
    if (SGEngineConnectSink(sink, SGEngineSinkSelector, &SGEngineSinkInitOriginal))
        [entries addObject:@"AVAudioSinkNode initWithReceiverBlock:"];
    if (SGEngineConnectSink(sink, sel_registerName("initWithRealtimeSafeReceiverBlock:"), &SGEngineRealtimeSinkInitOriginal))
        [entries addObject:@"AVAudioSinkNode initWithRealtimeSafeReceiverBlock:"];
#define SG_ENGINE_HOOK(cls, selector, replacement, original) \
    if (SGInstallInstanceHook(cls, selector, (IMP)replacement, (IMP *)&original)) [entries addObject:NSStringFromSelector(selector)]
    if (compatible) {
        BOOL canTrackNodeTaps = SGEngineOwnMethodMatches(node, installTap, @encode(void), 4, tap) &&
            SGEngineOwnMethodMatches(node, @selector(engine), @encode(id), 0, NULL) &&
            SGEngineOwnMethodMatches(engine, @selector(inputNode), @encode(id), 0, NULL) &&
            SGEngineOwnMethodMatches(engine, @selector(attachNode:), @encode(void), 1, object) &&
            SGEngineOwnMethodMatches(engine, @selector(detachNode:), @encode(void), 1, object);
        SGEngineRegistryLock = [NSObject new];
        SGEngines = [NSHashTable weakObjectsHashTable];
        SG_ENGINE_HOOK(engine, @selector(inputNode), SGEngineInput, SGEngineInputOriginal);
        SG_ENGINE_HOOK(engine, @selector(outputNode), SGEngineOutput, SGEngineOutputOriginal);
        SG_ENGINE_HOOK(engine, @selector(mainMixerNode), SGEngineOutput, SGEngineMixerOriginal);
        SG_ENGINE_HOOK(engine, @selector(prepare), SGEnginePrepare, SGEnginePrepareOriginal);
        SG_ENGINE_HOOK(engine, @selector(startAndReturnError:), SGEngineStart, SGEngineStartOriginal);
        SG_ENGINE_HOOK(engine, @selector(stop), SGEngineStop, SGEngineStopOriginal);
        SG_ENGINE_HOOK(engine, @selector(pause), SGEnginePause, SGEnginePauseOriginal);
        SG_ENGINE_HOOK(engine, @selector(isRunning), SGEngineRunning, SGEngineRunningOriginal);
        SG_ENGINE_HOOK(engine, @selector(attachNode:), SGEngineAttach, SGEngineAttachOriginal);
        SG_ENGINE_HOOK(engine, @selector(detachNode:), SGEngineDetach, SGEngineDetachOriginal);
        SG_ENGINE_HOOK(input, installTap, SGEngineTapInput, SGEngineTapOriginal);
        SG_ENGINE_HOOK(input, @selector(removeTapOnBus:), SGEngineRemoveTap, SGEngineRemoveTapOriginal);
        SG_ENGINE_HOOK(input, @selector(outputFormatForBus:), SGEngineFormat, SGEngineOutputFormatOriginal);
        SG_ENGINE_HOOK(input, @selector(inputFormatForBus:), SGEngineFormat, SGEngineInputFormatOriginal);
        SG_ENGINE_HOOK(input, @selector(lastRenderTime), SGEngineRenderTime, SGEngineRenderTimeOriginal);
        if (SGEngineInstallManualLifecycle(engine))
            [entries addObject:@"Manual rendering with App-supplied audio"];
        if (canTrackNodeTaps && SGEngineInputOriginal && SGEngineTapOriginal && SGEngineAttachOriginal && SGEngineDetachOriginal &&
            SGEngineOwnSystemMethod(node, class_getInstanceMethod(node, installTap))) {
            SGEngineNodeOwner = (AVAudioEngine *(*)(id, SEL))method_getImplementation(class_getInstanceMethod(node, @selector(engine)));
            if (SGInstallInstanceHook(node, installTap, (IMP)SGEngineTapNode, (IMP *)&SGEngineNodeTapOriginal))
                [entries addObject:@"Taps on downstream audio nodes check for microphone input before delivery"];
        }
    }
#undef SG_ENGINE_HOOK
    SGRegisterModule(@"microphoneEngine", entries.count ? @"partial" : @"unavailable", entries);
    if (!entries.count || (!compatible && SGReadRealtimeMicrophoneMode)) return;
    [[NSNotificationCenter defaultCenter] addObserverForName:@"SGConfigurationDidChange" object:nil queue:nil usingBlock:^(NSNotification *notification) {
        SGMode mode = SGCurrentMode(@"microphone");
        atomic_store_explicit(&SGEngineNativeAllowed, mode == SGModeNative, memory_order_release);
        NSArray *engines;
        @synchronized (SGEngineRegistryLock) { engines = SGEngines.allObjects; }
        for (AVAudioEngine *engine in engines) {
            SGEngineState *state = SGEngineStateForEngine(engine, NO);
            @synchronized (state) {
                if (state.appliedMode == mode) continue;
                state.appliedMode = mode;
                if (!SGEngineHasRequestedInput(state) || state.appSuppliedInput) continue;
                BOOL wasRunning = state.virtualRunning || SGEngineRunningOriginal(engine, @selector(isRunning));
                state.virtualRunning = NO;
                SGEngineCancelTimer(state.tap);
                SGEngineOriginalDepth++;
                @try { SGEngineStopOriginal(engine, @selector(stop)); }
                @finally { SGEngineOriginalDepth--; }
                SGEngineRemoveNativeTap(state);
                state.lastRenderTime = nil;
                if (mode == SGModeSpoof && state.tap) {
                    SGEngineValidateTap(state.tap);
                    if (wasRunning && !state.tap.error && !SGEngineGraphError(state)) {
                        state.virtualRunning = YES;
                        SGEngineStartTimer(state);
                    }
                }
                // Returning to native input remains stopped until the app explicitly starts it;
                // the real start result and errors must have an actual caller to receive them.
            }
        }
    }];
}
