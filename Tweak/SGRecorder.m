#import "SGRuntime.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <math.h>
#import <string.h>
#import <errno.h>
#import <limits.h>

@class SGRecorderDelegate;
@interface SGRecorderState : NSObject
@property(nonatomic, weak) AVAudioRecorder *recorder;
@property(nonatomic, copy) NSURL *url;
@property(nonatomic, copy) NSDictionary *inputSettings;
@property(nonatomic, weak) id<AVAudioRecorderDelegate> delegate;
@property(nonatomic, strong) SGRecorderDelegate *proxy;
// Clear this only on an explicit native stop: an older asynchronous completion can
// arrive after a later scheduled start on the same recorder.
@property(nonatomic) BOOL nativePrepared;
@property(nonatomic) BOOL nativeSession;
@property(nonatomic) BOOL virtualSession;
@property(nonatomic) BOOL virtualFile;
@property(nonatomic) BOOL requested;
@property(nonatomic) BOOL hasRecorded;
@property(nonatomic) BOOL meteringEnabled;
@property(nonatomic) uint64_t generation;
@property(nonatomic, strong) AVAudioFile *file;
@property(nonatomic, strong) AVAudioPCMBuffer *silence;
@property(nonatomic, strong) AVAudioFormat *outputFormat;
@property(nonatomic, copy) NSDictionary *outputSettings;
@property(nonatomic, strong) dispatch_source_t timer;
@property(nonatomic) AVAudioFramePosition frames;
@property(nonatomic) AVAudioFramePosition segmentFrames;
@property(nonatomic) AVAudioFramePosition limitFrames;
@property(nonatomic) double sampleRate;
@property(nonatomic) NSTimeInterval startUptime;
@end

@implementation SGRecorderState
- (void)dealloc { if (_timer) dispatch_source_cancel(_timer); }
@end

static char SGRecorderStateKey;
static NSHashTable<SGRecorderState *> *SGRecorders;
static dispatch_queue_t SGRecorderScheduler;
static _Thread_local unsigned SGRecorderOriginalDepth;
static IMP SGRecorderOriginalInitSettings;
static IMP SGRecorderOriginalInitFormat;
static IMP SGRecorderOriginalPrepare;
static IMP SGRecorderOriginalRecord;
static IMP SGRecorderOriginalRecordDuration;
static IMP SGRecorderOriginalRecordTime;
static IMP SGRecorderOriginalRecordTimeDuration;
static IMP SGRecorderOriginalPause;
static IMP SGRecorderOriginalStop;
static IMP SGRecorderOriginalDelete;
static IMP SGRecorderOriginalIsRecording;
static IMP SGRecorderOriginalCurrentTime;
static IMP SGRecorderOriginalSettings;
static IMP SGRecorderOriginalFormat;
static IMP SGRecorderOriginalSetDelegate;
static IMP SGRecorderOriginalDelegate;
static IMP SGRecorderOriginalSetMetering;
static IMP SGRecorderOriginalMetering;
static IMP SGRecorderOriginalUpdateMeters;
static IMP SGRecorderOriginalPeak;
static IMP SGRecorderOriginalAverage;

@interface SGRecorderDelegate : NSObject <AVAudioRecorderDelegate>
@property(nonatomic, weak) SGRecorderState *state;
@end

@implementation SGRecorderDelegate
- (BOOL)respondsToSelector:(SEL)selector { return [super respondsToSelector:selector] || [self.state.delegate respondsToSelector:selector]; }
- (id)forwardingTargetForSelector:(SEL)selector {
    id target = self.state.delegate;
    return [target respondsToSelector:selector] ? target : [super forwardingTargetForSelector:selector];
}
- (void)audioRecorderDidFinishRecording:(AVAudioRecorder *)recorder successfully:(BOOL)success {
    SGRecorderState *state = self.state;
    @synchronized (state) {
        state.nativeSession = NO;
        id<AVAudioRecorderDelegate> target = state.delegate;
        unsigned depth = SGRecorderOriginalDepth; SGRecorderOriginalDepth = 0;
        @try { if ([target respondsToSelector:_cmd]) [target audioRecorderDidFinishRecording:recorder successfully:success]; }
        @finally { SGRecorderOriginalDepth = depth; }
    }
}
- (void)audioRecorderEncodeErrorDidOccur:(AVAudioRecorder *)recorder error:(NSError *)error {
    SGRecorderState *state = self.state;
    @synchronized (state) {
        id<AVAudioRecorderDelegate> target = state.delegate;
        unsigned depth = SGRecorderOriginalDepth; SGRecorderOriginalDepth = 0;
        @try { if ([target respondsToSelector:_cmd]) [target audioRecorderEncodeErrorDidOccur:recorder error:error]; }
        @finally { SGRecorderOriginalDepth = depth; }
    }
}
@end

static SGRecorderState *SGRecorderGetState(AVAudioRecorder *recorder) {
    @synchronized (recorder) {
        SGRecorderState *state = objc_getAssociatedObject(recorder, &SGRecorderStateKey);
        if (!state) {
            state = [SGRecorderState new]; state.recorder = recorder; state.limitFrames = -1;
            state.proxy = [SGRecorderDelegate new]; state.proxy.state = state;
            objc_setAssociatedObject(recorder, &SGRecorderStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            @synchronized (SGRecorders) { [SGRecorders addObject:state]; }
        }
        return state;
    }
}

static void SGRecorderCancelTimer(SGRecorderState *state) {
    if (state.timer) { dispatch_source_cancel(state.timer); state.timer = nil; }
}

static void SGRecorderNotify(SGRecorderState *state, NSError *error, BOOL finished, BOOL success) {
    __weak SGRecorderState *weakState = state;
    // The virtual file source delivers its own completion events on the main queue.
    // Native recorder callbacks retain their original delivery context and are forwarded.
    dispatch_async(dispatch_get_main_queue(), ^{
        SGRecorderState *s = weakState;
        AVAudioRecorder *recorder = s.recorder;
        if (!recorder) return;
        id<AVAudioRecorderDelegate> target = s.delegate;
        if (!success && [target respondsToSelector:@selector(audioRecorderEncodeErrorDidOccur:error:)]) [target audioRecorderEncodeErrorDidOccur:recorder error:error];
        if (finished && [target respondsToSelector:@selector(audioRecorderDidFinishRecording:successfully:)]) [target audioRecorderDidFinishRecording:recorder successfully:success];
    });
}

static void SGRecorderStopNative(SGRecorderState *state) {
    if (!state.nativeSession && !state.nativePrepared && !((BOOL (*)(id, SEL))SGRecorderOriginalIsRecording)(state.recorder, @selector(isRecording))) return;
    state.nativeSession = NO; state.nativePrepared = NO;
    SGRecorderOriginalDepth++;
    ((void (*)(id, SEL))SGRecorderOriginalStop)(state.recorder, @selector(stop));
    SGRecorderOriginalDepth--;
    // This is a real stop. Its completion/error callbacks are never suppressed.
}

static BOOL SGRecorderPrepareVirtual(SGRecorderState *state) {
    if (state.virtualSession) return YES;
    if (!state.url || !state.inputSettings) return NO;
    SGRecorderStopNative(state);
    if (state.virtualSession) return YES; // A native completion delegate may have started a new session.
    NSError *error = nil;
    AVAudioFile *file = [[AVAudioFile alloc] initForWriting:state.url settings:state.inputSettings
                                             commonFormat:AVAudioPCMFormatFloat32 interleaved:NO error:&error];
    if (!file) { SGRecorderNotify(state, error, NO, NO); return NO; }
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:4096];
    if (!buffer) {
        SGRecorderNotify(state, [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOMEM userInfo:nil], NO, NO);
        return NO;
    }
    // Float32 zero is silence. AVAudioFile performs the conversion to the requested on-disk encoding.
    AudioBufferList *list = buffer.mutableAudioBufferList;
    for (UInt32 i = 0; i < list->mNumberBuffers; i++) memset(list->mBuffers[i].mData, 0, list->mBuffers[i].mDataByteSize);
    state.file = file; state.silence = buffer; state.sampleRate = file.processingFormat.sampleRate;
    state.outputFormat = file.fileFormat; state.outputSettings = file.fileFormat.settings;
    state.frames = 0; state.segmentFrames = 0; state.limitFrames = -1;
    state.virtualSession = YES; state.virtualFile = YES; state.hasRecorded = NO; state.requested = NO;
    return YES;
}

static AVAudioFramePosition SGRecorderDesiredFrames(SGRecorderState *state) {
    if (!state.requested) return state.frames;
    NSTimeInterval elapsed = NSProcessInfo.processInfo.systemUptime - state.startUptime;
    if (elapsed <= 0) return state.segmentFrames;
    AVAudioFramePosition target = state.segmentFrames + (AVAudioFramePosition)floor(elapsed * state.sampleRate);
    return state.limitFrames >= 0 && target > state.limitFrames ? state.limitFrames : target;
}

static BOOL SGRecorderWriteFrames(SGRecorderState *state, AVAudioFramePosition target, NSError **error) {
    while (state.frames < target) {
        AVAudioFramePosition remaining = target - state.frames;
        state.silence.frameLength = (AVAudioFrameCount)(remaining > state.silence.frameCapacity ? state.silence.frameCapacity : remaining);
        if (![state.file writeFromBuffer:state.silence error:error]) return NO;
        state.frames += state.silence.frameLength;
    }
    return YES;
}

static void SGRecorderFinishVirtual(SGRecorderState *state, NSError *error, BOOL success) {
    BOOL notify = state.hasRecorded;
    state.requested = NO; state.virtualSession = NO; state.hasRecorded = NO; state.generation++;
    SGRecorderCancelTimer(state);
    // Releasing the file closes the encoder before the delegate can read the finished file.
    state.file = nil; state.silence = nil;
    SGRecorderNotify(state, error, notify, success);
}

static BOOL SGRecorderFlushVirtual(SGRecorderState *state) {
    NSError *error = nil;
    if (!SGRecorderWriteFrames(state, SGRecorderDesiredFrames(state), &error)) { SGRecorderFinishVirtual(state, error, NO); return NO; }
    return YES;
}

static void SGRecorderSchedule(SGRecorderState *state) {
    SGRecorderCancelTimer(state);
    uint64_t generation = state.generation;
    __weak SGRecorderState *weakState = state;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, SGRecorderScheduler);
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC, 5 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        @autoreleasepool {
            SGRecorderState *s = weakState;
            if (!s) return;
            @synchronized (s) {
                if (s.generation != generation || !s.virtualSession || !s.requested) return;
                if (!SGRecorderFlushVirtual(s)) return;
                if (s.limitFrames >= 0 && s.frames >= s.limitFrames) SGRecorderFinishVirtual(s, nil, YES);
            }
        }
    });
    state.timer = timer; dispatch_resume(timer);
}

static BOOL SGRecorderBeginVirtual(SGRecorderState *state, BOOL timed, NSTimeInterval time, BOOL limited, NSTimeInterval duration) {
    if ((limited && (!isfinite(duration) || duration <= 0)) || (timed && !isfinite(time))) return NO;
    NSTimeInterval delay = 0;
    if (timed) {
        delay = time - state.recorder.deviceCurrentTime;
        if (delay <= 0) return NO;
    }
    if (!SGRecorderPrepareVirtual(state)) return NO;
    if (limited && duration * state.sampleRate >= (double)LLONG_MAX) return NO;
    if (state.requested && !SGRecorderFlushVirtual(state)) return NO;
    state.generation++; state.segmentFrames = state.frames;
    // The duration limit is the total recorded length, excluding pauses and a scheduled delay.
    state.limitFrames = limited ? (AVAudioFramePosition)floor(duration * state.sampleRate) : -1;
    state.startUptime = NSProcessInfo.processInfo.systemUptime + delay;
    state.requested = YES; state.hasRecorded = YES;
    SGRecorderSchedule(state);
    return YES;
}

typedef id (*SGRecorderSettingsInit)(id __attribute__((ns_consumed)), SEL, NSURL *, NSDictionary *, NSError *__autoreleasing *) __attribute__((ns_returns_retained));
typedef id (*SGRecorderFormatInit)(id __attribute__((ns_consumed)), SEL, NSURL *, AVAudioFormat *, NSError *__autoreleasing *) __attribute__((ns_returns_retained));
static id SGRecorderInitSettings(id self __attribute__((ns_consumed)), SEL selector, NSURL *url, NSDictionary *settings, NSError *__autoreleasing *error) __attribute__((ns_returns_retained));
static id SGRecorderInitSettings(id self __attribute__((ns_consumed)), SEL selector, NSURL *url, NSDictionary *settings, NSError *__autoreleasing *error) {
    id recorder = ((SGRecorderSettingsInit)SGRecorderOriginalInitSettings)(self, selector, url, settings, error);
    if (recorder) { SGRecorderState *state = SGRecorderGetState(recorder); state.url = url; state.inputSettings = settings; }
    return recorder;
}
static id SGRecorderInitFormat(id self __attribute__((ns_consumed)), SEL selector, NSURL *url, AVAudioFormat *format, NSError *__autoreleasing *error) __attribute__((ns_returns_retained));
static id SGRecorderInitFormat(id self __attribute__((ns_consumed)), SEL selector, NSURL *url, AVAudioFormat *format, NSError *__autoreleasing *error) {
    id recorder = ((SGRecorderFormatInit)SGRecorderOriginalInitFormat)(self, selector, url, format, error);
    if (recorder) { SGRecorderState *state = SGRecorderGetState(recorder); state.url = url; state.inputSettings = format.settings; }
    return recorder;
}

static BOOL SGRecorderPrepare(AVAudioRecorder *self, SEL selector) {
    if (SGRecorderOriginalDepth) return ((BOOL (*)(id, SEL))SGRecorderOriginalPrepare)(self, selector);
    SGRecorderState *state = SGRecorderGetState(self);
    @synchronized (state) {
        if (state.virtualSession || SGCurrentMode(@"microphone") == SGModeSpoof) return SGRecorderPrepareVirtual(state);
        if (SGCurrentMode(@"microphone") != SGModeNative) return NO;
        state.virtualFile = NO;
        SGRecorderOriginalDepth++;
        ((void (*)(id, SEL, BOOL))SGRecorderOriginalSetMetering)(self, @selector(setMeteringEnabled:), state.meteringEnabled);
        BOOL result = ((BOOL (*)(id, SEL))SGRecorderOriginalPrepare)(self, selector);
        SGRecorderOriginalDepth--;
        state.nativePrepared = result;
        return result;
    }
}

static BOOL SGRecorderBegin(AVAudioRecorder *self, SEL selector, BOOL timed, NSTimeInterval time, BOOL limited, NSTimeInterval duration) {
    SGRecorderState *state = SGRecorderGetState(self);
    @synchronized (state) {
        SGMode mode = SGCurrentMode(@"microphone");
        if (state.virtualSession || mode == SGModeSpoof) return SGRecorderBeginVirtual(state, timed, time, limited, duration);
        if (mode != SGModeNative) return NO;
        state.virtualFile = NO;
        SGRecorderOriginalDepth++;
        ((void (*)(id, SEL, BOOL))SGRecorderOriginalSetMetering)(self, @selector(setMeteringEnabled:), state.meteringEnabled);
        BOOL result;
        if (timed && limited) result = ((BOOL (*)(id, SEL, NSTimeInterval, NSTimeInterval))SGRecorderOriginalRecordTimeDuration)(self, selector, time, duration);
        else if (timed) result = ((BOOL (*)(id, SEL, NSTimeInterval))SGRecorderOriginalRecordTime)(self, selector, time);
        else if (limited) result = ((BOOL (*)(id, SEL, NSTimeInterval))SGRecorderOriginalRecordDuration)(self, selector, duration);
        else result = ((BOOL (*)(id, SEL))SGRecorderOriginalRecord)(self, selector);
        SGRecorderOriginalDepth--;
        if (result) { state.nativePrepared = YES; state.nativeSession = YES; }
        return result;
    }
}

static BOOL SGRecorderRecord(AVAudioRecorder *self, SEL selector) {
    if (SGRecorderOriginalDepth) return ((BOOL (*)(id, SEL))SGRecorderOriginalRecord)(self, selector);
    return SGRecorderBegin(self, selector, NO, 0, NO, 0);
}
static BOOL SGRecorderRecordDuration(AVAudioRecorder *self, SEL selector, NSTimeInterval duration) {
    if (SGRecorderOriginalDepth) return ((BOOL (*)(id, SEL, NSTimeInterval))SGRecorderOriginalRecordDuration)(self, selector, duration);
    return SGRecorderBegin(self, selector, NO, 0, YES, duration);
}
static BOOL SGRecorderRecordTime(AVAudioRecorder *self, SEL selector, NSTimeInterval time) {
    if (SGRecorderOriginalDepth) return ((BOOL (*)(id, SEL, NSTimeInterval))SGRecorderOriginalRecordTime)(self, selector, time);
    return SGRecorderBegin(self, selector, YES, time, NO, 0);
}
static BOOL SGRecorderRecordTimeDuration(AVAudioRecorder *self, SEL selector, NSTimeInterval time, NSTimeInterval duration) {
    if (SGRecorderOriginalDepth) return ((BOOL (*)(id, SEL, NSTimeInterval, NSTimeInterval))SGRecorderOriginalRecordTimeDuration)(self, selector, time, duration);
    return SGRecorderBegin(self, selector, YES, time, YES, duration);
}

static void SGRecorderPause(AVAudioRecorder *self, SEL selector) {
    if (SGRecorderOriginalDepth) { ((void (*)(id, SEL))SGRecorderOriginalPause)(self, selector); return; }
    SGRecorderState *state = SGRecorderGetState(self);
    @synchronized (state) {
        if (state.virtualSession) {
            if (state.requested && !SGRecorderFlushVirtual(state)) return;
            state.requested = NO; state.generation++; SGRecorderCancelTimer(state); return;
        }
        if (state.virtualFile) return;
        SGRecorderOriginalDepth++; ((void (*)(id, SEL))SGRecorderOriginalPause)(self, selector); SGRecorderOriginalDepth--;
    }
}

static void SGRecorderStop(AVAudioRecorder *self, SEL selector) {
    if (SGRecorderOriginalDepth) { ((void (*)(id, SEL))SGRecorderOriginalStop)(self, selector); return; }
    SGRecorderState *state = SGRecorderGetState(self);
    @synchronized (state) {
        if (state.virtualSession) {
            if (state.requested && !SGRecorderFlushVirtual(state)) return;
            SGRecorderFinishVirtual(state, nil, YES); return;
        }
        if (state.virtualFile) return;
        state.nativeSession = NO; state.nativePrepared = NO;
        SGRecorderOriginalDepth++; ((void (*)(id, SEL))SGRecorderOriginalStop)(self, selector); SGRecorderOriginalDepth--;
    }
}

static BOOL SGRecorderDelete(AVAudioRecorder *self, SEL selector) {
    if (SGRecorderOriginalDepth) return ((BOOL (*)(id, SEL))SGRecorderOriginalDelete)(self, selector);
    SGRecorderState *state = SGRecorderGetState(self);
    @synchronized (state) {
        if (state.virtualSession) return NO;
        if (!state.virtualFile) return ((BOOL (*)(id, SEL))SGRecorderOriginalDelete)(self, selector);
        BOOL removed = [NSFileManager.defaultManager removeItemAtURL:state.url error:NULL];
        if (removed) { state.virtualFile = NO; state.frames = 0; }
        return removed;
    }
}

static BOOL SGRecorderIsRecording(AVAudioRecorder *self, SEL selector) {
    SGRecorderState *state = SGRecorderGetState(self);
    @synchronized (state) {
        if (!state.virtualFile) return ((BOOL (*)(id, SEL))SGRecorderOriginalIsRecording)(self, selector);
        return state.virtualSession && state.requested && NSProcessInfo.processInfo.systemUptime >= state.startUptime && (state.limitFrames < 0 || SGRecorderDesiredFrames(state) < state.limitFrames);
    }
}
static NSTimeInterval SGRecorderCurrentTime(AVAudioRecorder *self, SEL selector) {
    SGRecorderState *state = SGRecorderGetState(self);
    @synchronized (state) {
        if (!state.virtualFile) return ((NSTimeInterval (*)(id, SEL))SGRecorderOriginalCurrentTime)(self, selector);
        if (!state.virtualSession) return 0;
        return (double)SGRecorderDesiredFrames(state) / state.sampleRate;
    }
}
static id SGRecorderSettings(AVAudioRecorder *self, SEL selector) {
    SGRecorderState *state = SGRecorderGetState(self);
    @synchronized (state) {
        if (!state.virtualFile) return ((id (*)(id, SEL))SGRecorderOriginalSettings)(self, selector);
        return state.outputSettings;
    }
}
static id SGRecorderFormat(AVAudioRecorder *self, SEL selector) {
    SGRecorderState *state = SGRecorderGetState(self);
    @synchronized (state) {
        if (!state.virtualFile) return ((id (*)(id, SEL))SGRecorderOriginalFormat)(self, selector);
        return state.outputFormat;
    }
}

static void SGRecorderSetDelegate(AVAudioRecorder *self, SEL selector, id<AVAudioRecorderDelegate> delegate) {
    SGRecorderState *state = SGRecorderGetState(self);
    @synchronized (state) {
        if ((id)delegate == state.proxy) { ((void (*)(id, SEL, id))SGRecorderOriginalSetDelegate)(self, selector, delegate); return; }
        state.delegate = delegate;
        ((void (*)(id, SEL, id))SGRecorderOriginalSetDelegate)(self, selector, delegate ? state.proxy : nil);
    }
}
static id SGRecorderGetDelegate(AVAudioRecorder *self, SEL selector) {
    SGRecorderState *state = objc_getAssociatedObject(self, &SGRecorderStateKey);
    if (!state) return ((id (*)(id, SEL))SGRecorderOriginalDelegate)(self, selector);
    @synchronized (state) { return state.delegate; }
}

static BOOL SGRecorderMetering(AVAudioRecorder *self, SEL selector) {
    SGRecorderState *state = SGRecorderGetState(self);
    @synchronized (state) {
        if (!state.virtualFile && SGCurrentMode(@"microphone") == SGModeNative) return ((BOOL (*)(id, SEL))SGRecorderOriginalMetering)(self, selector);
        return state.meteringEnabled;
    }
}
static void SGRecorderSetMetering(AVAudioRecorder *self, SEL selector, BOOL enabled) {
    SGRecorderState *state = SGRecorderGetState(self);
    @synchronized (state) {
        state.meteringEnabled = enabled;
        if (!state.virtualFile && SGCurrentMode(@"microphone") == SGModeNative) ((void (*)(id, SEL, BOOL))SGRecorderOriginalSetMetering)(self, selector, enabled);
    }
}
static void SGRecorderUpdateMeters(AVAudioRecorder *self, SEL selector) {
    SGRecorderState *state = SGRecorderGetState(self);
    @synchronized (state) {
        if (!state.virtualFile && SGCurrentMode(@"microphone") == SGModeNative) ((void (*)(id, SEL))SGRecorderOriginalUpdateMeters)(self, selector);
    }
}
static float SGRecorderPower(AVAudioRecorder *self, SEL selector, NSUInteger channel) {
    SGRecorderState *state = SGRecorderGetState(self);
    @synchronized (state) {
        if (state.virtualFile || SGCurrentMode(@"microphone") != SGModeNative) return -160.0f;
        IMP original = selector == @selector(peakPowerForChannel:) ? SGRecorderOriginalPeak : SGRecorderOriginalAverage;
        return ((float (*)(id, SEL, NSUInteger))original)(self, selector, channel);
    }
}

static BOOL SGRecorderHasMethod(Class cls, SEL selector, const char *result, NSUInteger count, const char **arguments) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method_getNumberOfArguments(method) != count + 2) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (strcmp(signature.methodReturnType, result)) return NO;
    for (NSUInteger i = 0; i < count; i++) {
        const char *actual = [signature getArgumentTypeAtIndex:i + 2];
        while (*actual && strchr("rnNoORV", *actual)) actual++;
        if (arguments[i][0] == '@' && actual[0] == '@') continue;
        if (strcmp(actual, arguments[i])) return NO;
    }
    return YES;
}

void SGInstallRecorderHooks(void) {
    Class cls = NSClassFromString(@"AVAudioRecorder");
    Class fileClass = NSClassFromString(@"AVAudioFile");
    Class bufferClass = NSClassFromString(@"AVAudioPCMBuffer");
    const char *object[] = {@encode(id)};
    const char *interval[] = {@encode(NSTimeInterval)};
    const char *intervals[] = {@encode(NSTimeInterval), @encode(NSTimeInterval)};
    const char *boolean[] = {@encode(BOOL)};
    const char *channel[] = {@encode(NSUInteger)};
    const char *init[] = {@encode(id), @encode(id), @encode(NSError *__autoreleasing *)};
    const char *fileInit[] = {@encode(id), @encode(id), @encode(AVAudioCommonFormat), @encode(BOOL), @encode(NSError *__autoreleasing *)};
    const char *bufferInit[] = {@encode(id), @encode(AVAudioFrameCount)};
    BOOL complete = SGRecorderHasMethod(fileClass, @selector(initForWriting:settings:commonFormat:interleaved:error:), @encode(id), 5, fileInit) &&
        SGRecorderHasMethod(bufferClass, @selector(initWithPCMFormat:frameCapacity:), @encode(id), 2, bufferInit) &&
        SGRecorderHasMethod(cls, @selector(initWithURL:settings:error:), @encode(id), 3, init) &&
        SGRecorderHasMethod(cls, @selector(initWithURL:format:error:), @encode(id), 3, init) &&
        SGRecorderHasMethod(cls, @selector(prepareToRecord), @encode(BOOL), 0, NULL) &&
        SGRecorderHasMethod(cls, @selector(record), @encode(BOOL), 0, NULL) &&
        SGRecorderHasMethod(cls, @selector(recordForDuration:), @encode(BOOL), 1, interval) &&
        SGRecorderHasMethod(cls, @selector(recordAtTime:), @encode(BOOL), 1, interval) &&
        SGRecorderHasMethod(cls, @selector(recordAtTime:forDuration:), @encode(BOOL), 2, intervals) &&
        SGRecorderHasMethod(cls, @selector(pause), @encode(void), 0, NULL) &&
        SGRecorderHasMethod(cls, @selector(stop), @encode(void), 0, NULL) &&
        SGRecorderHasMethod(cls, @selector(deleteRecording), @encode(BOOL), 0, NULL) &&
        SGRecorderHasMethod(cls, @selector(isRecording), @encode(BOOL), 0, NULL) &&
        SGRecorderHasMethod(cls, @selector(currentTime), @encode(NSTimeInterval), 0, NULL) &&
        SGRecorderHasMethod(cls, @selector(deviceCurrentTime), @encode(NSTimeInterval), 0, NULL) &&
        SGRecorderHasMethod(cls, @selector(settings), @encode(id), 0, NULL) &&
        SGRecorderHasMethod(cls, @selector(format), @encode(id), 0, NULL) &&
        SGRecorderHasMethod(cls, @selector(setDelegate:), @encode(void), 1, object) &&
        SGRecorderHasMethod(cls, @selector(delegate), @encode(id), 0, NULL) &&
        SGRecorderHasMethod(cls, @selector(setMeteringEnabled:), @encode(void), 1, boolean) &&
        SGRecorderHasMethod(cls, @selector(isMeteringEnabled), @encode(BOOL), 0, NULL) &&
        SGRecorderHasMethod(cls, @selector(updateMeters), @encode(void), 0, NULL) &&
        SGRecorderHasMethod(cls, @selector(peakPowerForChannel:), @encode(float), 1, channel) &&
        SGRecorderHasMethod(cls, @selector(averagePowerForChannel:), @encode(float), 1, channel);
    if (!complete) { SGRegisterModule(@"microphoneRecorder", @"unavailable", @[]); return; }
    SGRecorders = [NSHashTable weakObjectsHashTable];
    SGRecorderScheduler = dispatch_queue_create("dev.torrekie.reverie.recorder", DISPATCH_QUEUE_SERIAL);
    NSMutableArray *entries = [NSMutableArray array];
#define SG_RECORDER_HOOK(name, replacement, original) \
    if (SGInstallInstanceHook(cls, @selector(name), (IMP)replacement, &original)) [entries addObject:NSStringFromSelector(@selector(name))]
    SG_RECORDER_HOOK(initWithURL:settings:error:, SGRecorderInitSettings, SGRecorderOriginalInitSettings);
    SG_RECORDER_HOOK(initWithURL:format:error:, SGRecorderInitFormat, SGRecorderOriginalInitFormat);
    SG_RECORDER_HOOK(prepareToRecord, SGRecorderPrepare, SGRecorderOriginalPrepare);
    SG_RECORDER_HOOK(record, SGRecorderRecord, SGRecorderOriginalRecord);
    SG_RECORDER_HOOK(recordForDuration:, SGRecorderRecordDuration, SGRecorderOriginalRecordDuration);
    SG_RECORDER_HOOK(recordAtTime:, SGRecorderRecordTime, SGRecorderOriginalRecordTime);
    SG_RECORDER_HOOK(recordAtTime:forDuration:, SGRecorderRecordTimeDuration, SGRecorderOriginalRecordTimeDuration);
    SG_RECORDER_HOOK(pause, SGRecorderPause, SGRecorderOriginalPause);
    SG_RECORDER_HOOK(stop, SGRecorderStop, SGRecorderOriginalStop);
    SG_RECORDER_HOOK(deleteRecording, SGRecorderDelete, SGRecorderOriginalDelete);
    SG_RECORDER_HOOK(isRecording, SGRecorderIsRecording, SGRecorderOriginalIsRecording);
    SG_RECORDER_HOOK(currentTime, SGRecorderCurrentTime, SGRecorderOriginalCurrentTime);
    SG_RECORDER_HOOK(settings, SGRecorderSettings, SGRecorderOriginalSettings);
    SG_RECORDER_HOOK(format, SGRecorderFormat, SGRecorderOriginalFormat);
    SG_RECORDER_HOOK(setDelegate:, SGRecorderSetDelegate, SGRecorderOriginalSetDelegate);
    SG_RECORDER_HOOK(delegate, SGRecorderGetDelegate, SGRecorderOriginalDelegate);
    SG_RECORDER_HOOK(setMeteringEnabled:, SGRecorderSetMetering, SGRecorderOriginalSetMetering);
    SG_RECORDER_HOOK(isMeteringEnabled, SGRecorderMetering, SGRecorderOriginalMetering);
    SG_RECORDER_HOOK(updateMeters, SGRecorderUpdateMeters, SGRecorderOriginalUpdateMeters);
    SG_RECORDER_HOOK(peakPowerForChannel:, SGRecorderPower, SGRecorderOriginalPeak);
    SG_RECORDER_HOOK(averagePowerForChannel:, SGRecorderPower, SGRecorderOriginalAverage);
#undef SG_RECORDER_HOOK
    [[NSNotificationCenter defaultCenter] addObserverForName:@"SGConfigurationDidChange" object:nil queue:nil usingBlock:^(NSNotification *note) {
        (void)note;
        if (SGCurrentMode(@"microphone") == SGModeNative) return;
        NSArray *recorders; @synchronized (SGRecorders) { recorders = SGRecorders.allObjects; }
        for (SGRecorderState *state in recorders) @synchronized (state) {
            if (!state.virtualSession) SGRecorderStopNative(state);
        }
    }];
    // No seamless native/virtual append is claimed. Enabling protection normally stops a native
    // recording, retaining its file and real delegate events. A virtual session remains virtual
    // until stop/duration completion; a later session can use the newly selected native policy.
    // Native initialization failures and AVAudioFile encoder/URL failures remain real failures.
    SGRegisterModule(@"microphoneRecorder", @"partial", entries);
}
