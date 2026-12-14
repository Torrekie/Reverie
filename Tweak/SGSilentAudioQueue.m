#import "SGRuntime.h"
#import "SGSilentAudioQueue.h"
#import "SGSilentAudioQueueTap.h"
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <os/lock.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>

typedef NS_ENUM(NSUInteger, SGSilentQueueState) {
    SGSilentStopped,
    SGSilentRunning,
    SGSilentPaused,
    SGSilentDraining,
    SGSilentReturningBuffers,
};

@interface SGSilentQueue : NSObject
@property(nonatomic) AudioQueueRef queue;
@property(nonatomic) AudioStreamBasicDescription format;
@property(nonatomic) uint8_t fill;
@property(nonatomic) AudioQueueInputCallback callback;
@property(nonatomic) void *userData;
@property(nonatomic, copy) AudioQueueInputCallbackBlock block;
@property(nonatomic, strong) dispatch_queue_t callbackQueue;
@property(nonatomic) CFRunLoopRef runLoop;
@property(nonatomic) CFRunLoopSourceRef runLoopSource;
@property(nonatomic, copy) NSString *runLoopMode;
@property(nonatomic, strong) NSCondition *lock;
@property(nonatomic, strong) NSMutableSet<NSValue *> *buffers;
@property(nonatomic, strong) NSMutableArray<NSValue *> *pending;
@property(nonatomic, strong) dispatch_source_t timer;
@property(nonatomic, strong) dispatch_queue_t tapQueue;
@property(nonatomic, strong) SGSilentInputTap *tap;
@property(nonatomic) AudioTimeStamp tapTime;
@property(nonatomic) BOOL tapTimeValid;
@property(nonatomic) BOOL tapDiscontinuity;
@property(nonatomic) BOOL processingTap;
@property(nonatomic) UInt32 tapPreparedFrames;
@property(nonatomic) SGSilentQueueState state;
@property(nonatomic) SGSilentQueueState stateAfterReturn;
@property(nonatomic) uint64_t generation;
@property(nonatomic) Float64 sampleTime;
@property(nonatomic) BOOL scheduled;
@property(nonatomic) BOOL inlineReturn;
@property(nonatomic) BOOL ownsCallbackQueue;
@property(nonatomic) AudioQueueBufferRef delivering;
@property(nonatomic) BOOL closing;
@property(nonatomic) BOOL metering;
@property(nonatomic) Boolean disposeImmediately;
@property(nonatomic) OSStatus (*deferredDispose)(AudioQueueRef, Boolean);
@end

@implementation SGSilentQueue
- (void)dealloc {
    if (_runLoopSource) {
        CFRunLoopSourceInvalidate(_runLoopSource);
        CFRelease(_runLoopSource);
    }
    if (_runLoop) CFRelease(_runLoop);
}
@end

static os_unfair_lock SGSilentQueuesLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSValue *, SGSilentQueue *> *SGSilentQueues;
static dispatch_queue_t SGSilentScheduler;
static atomic_bool SGSilentQueuesReady;
static atomic_uint SGSilentQueueCount;
static char SGSilentCallbackQueueKey;
static _Thread_local AudioQueueRef SGSilentCallingBacking;
static _Thread_local const void *SGSilentCallbackContext;

static __typeof__(&AudioQueueNewOutput) SGSilentNewOutput;
static __typeof__(&AudioQueueDispose) SGSilentDisposeBacking;

#define SG_SILENT_ORIGINAL(name) static __typeof__(&name) name##Original;
SG_SILENT_ORIGINAL(AudioQueueAllocateBuffer)
SG_SILENT_ORIGINAL(AudioQueueAllocateBufferWithPacketDescriptions)
SG_SILENT_ORIGINAL(AudioQueueFreeBuffer)
SG_SILENT_ORIGINAL(AudioQueueEnqueueBuffer)
SG_SILENT_ORIGINAL(AudioQueueEnqueueBufferWithParameters)
SG_SILENT_ORIGINAL(AudioQueuePrime)
SG_SILENT_ORIGINAL(AudioQueuePause)
SG_SILENT_ORIGINAL(AudioQueueReset)
SG_SILENT_ORIGINAL(AudioQueueFlush)
SG_SILENT_ORIGINAL(AudioQueueGetPropertySize)
SG_SILENT_ORIGINAL(AudioQueueSetProperty)
SG_SILENT_ORIGINAL(AudioQueueAddPropertyListener)
SG_SILENT_ORIGINAL(AudioQueueRemovePropertyListener)
SG_SILENT_ORIGINAL(AudioQueueSetOfflineRenderFormat)
SG_SILENT_ORIGINAL(AudioQueueOfflineRender)
SG_SILENT_ORIGINAL(AudioQueueCreateTimeline)
SG_SILENT_ORIGINAL(AudioQueueDisposeTimeline)
SG_SILENT_ORIGINAL(AudioQueueGetCurrentTime)
SG_SILENT_ORIGINAL(AudioQueueDeviceGetCurrentTime)
SG_SILENT_ORIGINAL(AudioQueueDeviceTranslateTime)
SG_SILENT_ORIGINAL(AudioQueueDeviceGetNearestStartTime)
SG_SILENT_ORIGINAL(AudioQueueGetParameter)
SG_SILENT_ORIGINAL(AudioQueueSetParameter)
#undef SG_SILENT_ORIGINAL

static SGSilentQueue *SGSilentFind(AudioQueueRef queue) {
    if (!queue || queue == SGSilentCallingBacking || !atomic_load_explicit(&SGSilentQueueCount, memory_order_acquire)) return nil;
    NSValue *key = [NSValue valueWithPointer:queue];
    os_unfair_lock_lock(&SGSilentQueuesLock);
    SGSilentQueue *state = SGSilentQueues[key];
    os_unfair_lock_unlock(&SGSilentQueuesLock);
    return state;
}

BOOL SGSilentAudioQueueExists(AudioQueueRef queue) {
    return SGSilentFind(queue) != nil;
}

static void SGSilentInvalidateSchedule(SGSilentQueue *state) {
    state.generation++;
    state.scheduled = NO;
    state.tapTimeValid = NO;
    state.tapDiscontinuity = YES;
    state.tapPreparedFrames = 0;
    if (state.timer) {
        dispatch_source_cancel(state.timer);
        state.timer = nil;
    }
}

static void SGSilentFinishReturning(SGSilentQueue *state) {
    if (state.pending.count || state.delivering || state.processingTap) return;
    if (state.state == SGSilentDraining) state.state = SGSilentStopped;
    else if (state.state == SGSilentReturningBuffers) state.state = state.stateAfterReturn;
}

static OSStatus SGSilentFinishDispose(SGSilentQueue *state, Boolean immediate,
    OSStatus (*original)(AudioQueueRef, Boolean), BOOL deferred);
static void SGSilentSchedule(SGSilentQueue *state);

static void SGSilentDeliver(SGSilentQueue *state, uint64_t generation) {
    [state.lock lock];
    if (!state.scheduled || state.generation != generation || state.closing ||
        state.delivering || !state.pending.count) {
        [state.lock unlock];
        return;
    }
    state.scheduled = NO;
    AudioQueueBufferRef buffer = state.pending.firstObject.pointerValue;
    [state.pending removeObjectAtIndex:0];
    state.delivering = buffer;

    UInt32 stride = state.format.mBytesPerFrame;
    UInt32 frames = state.state == SGSilentReturningBuffers ? 0 : buffer->mAudioDataBytesCapacity / stride;
    memset(buffer->mAudioData, state.fill, buffer->mAudioDataBytesCapacity);
    buffer->mAudioDataByteSize = frames * stride;
    if (buffer->mPacketDescriptions)
        memset(buffer->mPacketDescriptions, 0, (size_t)buffer->mPacketDescriptionCapacity * sizeof(AudioStreamPacketDescription));
    buffer->mPacketDescriptionCount = 0;
    AudioTimeStamp time = state.tapTimeValid ? state.tapTime : (AudioTimeStamp){.mSampleTime = state.sampleTime, .mHostTime = mach_absolute_time(),
        .mFlags = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid};
    state.tapTimeValid = NO;
    state.tapPreparedFrames = 0;
    state.sampleTime += frames;
    [state.lock unlock];

    const void *previous = SGSilentCallbackContext;
    SGSilentCallbackContext = (__bridge const void *)state;
    @try {
        if (state.block) state.block(state.queue, buffer, &time, 0, NULL);
        else state.callback(state.userData, state.queue, buffer, &time, 0, NULL);
    } @finally {
        SGSilentCallbackContext = previous;
        [state.lock lock];
        state.delivering = NULL;
        OSStatus (*deferredDispose)(AudioQueueRef, Boolean) = state.deferredDispose;
        Boolean immediate = state.disposeImmediately;
        state.deferredDispose = NULL;
        SGSilentSchedule(state);
        [state.lock broadcast];
        [state.lock unlock];
        if (deferredDispose) SGSilentFinishDispose(state, immediate, deferredDispose, YES);
    }
}

static void SGSilentSubmit(SGSilentQueue *state, uint64_t generation) {
    __weak SGSilentQueue *weakState = state;
    dispatch_block_t deliver = ^{
        SGSilentQueue *owner = weakState;
        if (owner) SGSilentDeliver(owner, generation);
    };
    if (state.runLoop) {
        CFRunLoopPerformBlock(state.runLoop, (__bridge CFStringRef)state.runLoopMode, deliver);
        CFRunLoopWakeUp(state.runLoop);
    } else {
        dispatch_async(state.callbackQueue, deliver);
    }
}

static void SGSilentProcessTap(SGSilentQueue *state, uint64_t generation) {
    [state.lock lock];
    if (!state.scheduled || state.closing || state.generation != generation || !state.pending.count) {
        [state.lock unlock];
        return;
    }
    SGSilentInputTap *tap = state.tap;
    AudioQueueBufferRef buffer = state.pending.firstObject.pointerValue;
    UInt32 total = buffer->mAudioDataBytesCapacity / state.format.mBytesPerFrame;
    UInt32 frames = MIN(total - state.tapPreparedFrames, SGSilentInputTapMaximumFrames);
    AudioTimeStamp time = {.mSampleTime = state.sampleTime + state.tapPreparedFrames, .mHostTime = mach_absolute_time(),
        .mFlags = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid};
    BOOL discontinuity = state.tapDiscontinuity;
    state.processingTap = YES;
    [state.lock unlock];

    const void *previous = SGSilentCallbackContext;
    SGSilentCallbackContext = (__bridge const void *)state;
    @try {
        SGDeliverSilentInputTap(tap, frames, time, discontinuity);
    } @finally {
        SGSilentCallbackContext = previous;
        [state.lock lock];
        state.processingTap = NO;
        OSStatus (*deferredDispose)(AudioQueueRef, Boolean) = state.deferredDispose;
        Boolean immediate = state.disposeImmediately;
        state.deferredDispose = NULL;
        if (state.generation == generation && state.scheduled && !state.closing) {
            state.tapDiscontinuity = NO;
            if (!state.tapPreparedFrames) {
                state.tapTime = time;
                state.tapTimeValid = YES;
            }
            state.tapPreparedFrames += frames;
            if (state.tapPreparedFrames == total) SGSilentSubmit(state, generation);
            else {
                state.scheduled = NO;
                SGSilentSchedule(state);
            }
        } else SGSilentSchedule(state);
        [state.lock broadcast];
        [state.lock unlock];
        if (deferredDispose) SGSilentFinishDispose(state, immediate, deferredDispose, YES);
    }
}

// Called with the state lock held. One buffer can be admitted at a time, including
// when the application's callback queue is concurrent.
static void SGSilentSchedule(SGSilentQueue *state) {
    if (state.closing) return;
    SGSilentFinishReturning(state);
    if (state.inlineReturn || state.scheduled || state.timer || state.delivering || state.processingTap || !state.pending.count) return;
    uint64_t generation = state.generation;
    if (state.state == SGSilentReturningBuffers) {
        state.scheduled = YES;
        SGSilentSubmit(state, generation);
        return;
    }
    if (state.state != SGSilentRunning && state.state != SGSilentDraining) return;

    const AudioQueueBuffer *buffer = state.pending.firstObject.pointerValue;
    UInt32 frames = buffer->mAudioDataBytesCapacity / state.format.mBytesPerFrame;
    if (state.tap) frames = MIN(frames - state.tapPreparedFrames, SGSilentInputTapMaximumFrames);
    int64_t interval = (int64_t)ceil((double)frames * NSEC_PER_SEC / state.format.mSampleRate);
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, SGSilentScheduler);
    state.timer = timer;
    __weak SGSilentQueue *weakState = state;
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, interval), DISPATCH_TIME_FOREVER, interval / 20);
    dispatch_source_set_event_handler(timer, ^{
        SGSilentQueue *owner = weakState;
        if (!owner) return;
        [owner.lock lock];
        if (owner.generation == generation && owner.timer && !owner.closing) {
            dispatch_source_cancel(owner.timer);
            owner.timer = nil;
            owner.scheduled = YES;
            if (owner.tap)
                dispatch_async(owner.tapQueue, ^{ SGSilentProcessTap(owner, generation); });
            else
                SGSilentSubmit(owner, generation);
        }
        [owner.lock unlock];
    });
    dispatch_resume(timer);
}

static BOOL SGSilentOnCallbackExecutor(SGSilentQueue *state) {
    if (!state.runLoop) {
        return (state.ownsCallbackQueue && dispatch_get_specific(&SGSilentCallbackQueueKey) == (__bridge void *)state.callbackQueue) ||
            (state.callbackQueue == dispatch_get_main_queue() && NSThread.isMainThread);
    }
    if (state.runLoop != CFRunLoopGetCurrent()) return NO;
    CFStringRef mode = CFRunLoopCopyCurrentMode(state.runLoop);
    CFStringRef required = (__bridge CFStringRef)state.runLoopMode;
    BOOL matches = mode && (CFEqual(mode, required) ||
        (CFEqual(required, kCFRunLoopCommonModes) && CFEqual(mode, kCFRunLoopDefaultMode)));
    if (mode) CFRelease(mode);
    return matches;
}

// Enter and leave with the state lock held. A supplied executor may be paused
// or targeted at the caller's serial queue, so only wait on our private queue.
static void SGSilentReturnPending(SGSilentQueue *state) {
    SGSilentFinishReturning(state);
    if (state.state == SGSilentReturningBuffers && !state.inlineReturn &&
        !state.delivering && !state.processingTap && SGSilentOnCallbackExecutor(state)) {
        SGSilentInvalidateSchedule(state);
        state.inlineReturn = YES;
        @try {
            while (!state.closing && state.state == SGSilentReturningBuffers && state.pending.count) {
                state.scheduled = YES;
                uint64_t generation = state.generation;
                [state.lock unlock];
                @try {
                    SGSilentDeliver(state, generation);
                } @finally {
                    [state.lock lock];
                }
            }
        } @finally {
            state.inlineReturn = NO;
            SGSilentSchedule(state);
        }
    } else SGSilentSchedule(state);
    if (state.ownsCallbackQueue && SGSilentCallbackContext != (__bridge const void *)state) {
        while (!state.closing && state.state == SGSilentReturningBuffers) [state.lock wait];
    }
}

static void SGSilentRunLoopSource(__unused void *info) {}

static void SGSilentOutputCallback(__unused void *data, __unused AudioQueueRef queue,
    __unused AudioQueueBufferRef buffer) {
    // The backing never receives buffers or starts.
}

OSStatus SGSilentAudioQueueNew(const AudioStreamBasicDescription *format, AudioQueueInputCallback callback,
    void *userData, CFRunLoopRef runLoop, CFStringRef runLoopMode, dispatch_queue_t callbackQueue,
    AudioQueueInputCallbackBlock block, UInt32 flags, AudioQueueRef *queue) {
    if (!queue) return kAudioQueueErr_InvalidParameter;
    *queue = NULL;
    if (!atomic_load_explicit(&SGSilentQueuesReady, memory_order_acquire)) return kAudioQueueErr_CannotStart;
    if (!format || (!callback && !block) || (block && !callbackQueue) || flags) return kAudioQueueErr_InvalidParameter;

    UInt32 formatFlags = format->mFormatFlags;
    BOOL signedOrFloat = (formatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsSignedInteger)) != 0;
    BOOL unsigned8 = !signedOrFloat && format->mBitsPerChannel == 8 &&
        format->mBytesPerFrame == format->mChannelsPerFrame;
    if (format->mFormatID != kAudioFormatLinearPCM || (formatFlags & kAudioFormatFlagIsNonInterleaved) ||
        (!signedOrFloat && !unsigned8) || !format->mChannelsPerFrame || !format->mBytesPerFrame ||
        !format->mBitsPerChannel || format->mFramesPerPacket != 1 || format->mBytesPerPacket != format->mBytesPerFrame ||
        format->mChannelsPerFrame > UINT32_MAX / sizeof(AudioQueueLevelMeterState) ||
        !isfinite(format->mSampleRate) || format->mSampleRate < 1) return kAudioFormatUnsupportedDataFormatError;

    AudioQueueRef backing = NULL;
    OSStatus status = SGSilentNewOutput(format, SGSilentOutputCallback, NULL, NULL, NULL, 0, &backing);
    if (status != noErr) return status;
    if (!backing) return kAudioQueueErr_CannotStart;
    status = AudioQueueSetOfflineRenderFormatOriginal(backing, format, NULL);
    if (status != noErr) {
        SGSilentDisposeBacking(backing, true);
        return status;
    }

    SGSilentQueue *state = [SGSilentQueue new];
    state.queue = backing;
    state.format = *format;
    state.fill = unsigned8 ? 0x80 : 0;
    state.callback = callback;
    state.userData = userData;
    state.block = block;
    // Retain the caller's CF run loop independently of the creator's thread.
    if (runLoop) {
        state.runLoop = (CFRunLoopRef)CFRetain(runLoop);
        state.runLoopMode = (__bridge NSString *)(runLoopMode ?: kCFRunLoopCommonModes);
        // An otherwise empty, dedicated run loop must stay able to receive blocks.
        CFRunLoopSourceContext context = {.perform = SGSilentRunLoopSource};
        state.runLoopSource = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context);
        if (!state.runLoopSource) {
            SGSilentDisposeBacking(backing, true);
            return kAudio_MemFullError;
        }
        CFRunLoopAddSource(runLoop, state.runLoopSource, (__bridge CFStringRef)state.runLoopMode);
    } else {
        state.ownsCallbackQueue = callbackQueue == NULL;
        state.callbackQueue = callbackQueue ?: dispatch_queue_create("dev.torrekie.reverie.audio-queue-input", DISPATCH_QUEUE_SERIAL);
        if (state.ownsCallbackQueue)
            dispatch_queue_set_specific(state.callbackQueue, &SGSilentCallbackQueueKey, (__bridge void *)state.callbackQueue, NULL);
    }
    state.lock = [NSCondition new];
    state.buffers = [NSMutableSet new];
    state.pending = [NSMutableArray new];
    os_unfair_lock_lock(&SGSilentQueuesLock);
    NSValue *key = [NSValue valueWithPointer:backing];
    if (!SGSilentQueues[key]) atomic_fetch_add_explicit(&SGSilentQueueCount, 1, memory_order_release);
    SGSilentQueues[key] = state;
    os_unfair_lock_unlock(&SGSilentQueuesLock);
    *queue = backing;
    return noErr;
}

static OSStatus SGSilentAllocate(AudioQueueRef queue, UInt32 bytes, UInt32 packets,
    AudioQueueBufferRef *buffer, BOOL withPackets) {
    SGSilentQueue *state = SGSilentFind(queue);
    if (!state) {
        return withPackets ? AudioQueueAllocateBufferWithPacketDescriptionsOriginal(queue, bytes, packets, buffer)
            : AudioQueueAllocateBufferOriginal(queue, bytes, buffer);
    }
    if (!buffer || bytes < state.format.mBytesPerFrame) return kAudioQueueErr_InvalidParameter;
    *buffer = NULL;
    [state.lock lock];
    if (state.closing) { [state.lock unlock]; return kAudioQueueErr_DisposalPending; }

    AudioQueueRef previous = SGSilentCallingBacking;
    SGSilentCallingBacking = queue;
    OSStatus status = withPackets ? AudioQueueAllocateBufferWithPacketDescriptionsOriginal(queue, bytes, packets, buffer)
        : AudioQueueAllocateBufferOriginal(queue, bytes, buffer);
    SGSilentCallingBacking = previous;
    if (status == noErr && *buffer) [state.buffers addObject:[NSValue valueWithPointer:*buffer]];
    [state.lock unlock];
    return status;
}

static OSStatus SGSilentAllocateBuffer(AudioQueueRef queue, UInt32 bytes, AudioQueueBufferRef *buffer) {
    return SGSilentAllocate(queue, bytes, 0, buffer, NO);
}

static OSStatus SGSilentAllocateWithPackets(AudioQueueRef queue, UInt32 bytes, UInt32 packets, AudioQueueBufferRef *buffer) {
    return SGSilentAllocate(queue, bytes, packets, buffer, YES);
}

static OSStatus SGSilentFreeBuffer(AudioQueueRef queue, AudioQueueBufferRef buffer) {
    SGSilentQueue *state = SGSilentFind(queue);
    if (!state) return AudioQueueFreeBufferOriginal(queue, buffer);
    NSValue *key = [NSValue valueWithPointer:buffer];
    [state.lock lock];
    OSStatus status;
    if (state.closing) status = kAudioQueueErr_DisposalPending;
    else if (![state.buffers containsObject:key]) status = kAudioQueueErr_InvalidBuffer;
    else if (state.delivering == buffer || [state.pending containsObject:key]) status = kAudioQueueErr_BufferInQueue;
    else if (state.state != SGSilentStopped) status = kAudioQueueErr_InvalidRunState;
    else {
        AudioQueueRef previous = SGSilentCallingBacking;
        SGSilentCallingBacking = queue;
        status = AudioQueueFreeBufferOriginal(queue, buffer);
        SGSilentCallingBacking = previous;
        if (status == noErr) [state.buffers removeObject:key];
    }
    [state.lock unlock];
    return status;
}

static OSStatus SGSilentEnqueue(AudioQueueRef queue, AudioQueueBufferRef buffer, UInt32 packetCount,
    const AudioStreamPacketDescription *packets) {
    SGSilentQueue *state = SGSilentFind(queue);
    if (!state) return AudioQueueEnqueueBufferOriginal(queue, buffer, packetCount, packets);
    if (packetCount || packets) return kAudioQueueErr_InvalidParameter;
    NSValue *key = [NSValue valueWithPointer:buffer];
    [state.lock lock];
    OSStatus status = noErr;
    if (state.closing || state.state == SGSilentDraining || state.state == SGSilentReturningBuffers)
        status = kAudioQueueErr_EnqueueDuringReset;
    else if (![state.buffers containsObject:key]) status = kAudioQueueErr_InvalidBuffer;
    else if ([state.pending containsObject:key] ||
        (state.delivering == buffer && SGSilentCallbackContext != (__bridge const void *)state))
        status = kAudioQueueErr_BufferInQueue;
    else {
        [state.pending addObject:key];
        SGSilentSchedule(state);
    }
    [state.lock unlock];
    return status;
}

OSStatus SGSilentAudioQueueStart(AudioQueueRef queue, const AudioTimeStamp *time) {
    SGSilentQueue *state = SGSilentFind(queue);
    if (!state) return kAudioQueueErr_InvalidParameter;
    if (time) return kAudioQueueErr_InvalidParameter;
    [state.lock lock];
    OSStatus status = noErr;
    if (state.closing) status = kAudioQueueErr_DisposalPending;
    else if (state.state == SGSilentDraining || state.state == SGSilentReturningBuffers)
        status = kAudioQueueErr_InvalidRunState;
    else {
        if (state.state == SGSilentStopped) state.sampleTime = 0;
        state.state = SGSilentRunning;
        SGSilentSchedule(state);
    }
    [state.lock unlock];
    return status;
}

static OSStatus SGSilentPause(AudioQueueRef queue) {
    SGSilentQueue *state = SGSilentFind(queue);
    if (!state) return AudioQueuePauseOriginal(queue);
    [state.lock lock];
    OSStatus status = noErr;
    if (state.closing) status = kAudioQueueErr_DisposalPending;
    else if (state.state != SGSilentRunning && state.state != SGSilentPaused) status = kAudioQueueErr_InvalidRunState;
    else {
        SGSilentInvalidateSchedule(state);
        state.state = SGSilentPaused;
    }
    [state.lock unlock];
    return status;
}

OSStatus SGSilentAudioQueueStop(AudioQueueRef queue, Boolean immediate) {
    SGSilentQueue *state = SGSilentFind(queue);
    if (!state) return kAudioQueueErr_InvalidParameter;
    [state.lock lock];
    if (state.closing) { [state.lock unlock]; return kAudioQueueErr_DisposalPending; }
    if (state.state == SGSilentReturningBuffers) state.stateAfterReturn = SGSilentStopped;
    else if (immediate || state.state == SGSilentStopped) {
        SGSilentInvalidateSchedule(state);
        state.state = SGSilentReturningBuffers;
        state.stateAfterReturn = SGSilentStopped;
    } else state.state = SGSilentDraining;
    @try { SGSilentReturnPending(state); }
    @finally { [state.lock unlock]; }
    return noErr;
}

static OSStatus SGSilentReset(AudioQueueRef queue) {
    SGSilentQueue *state = SGSilentFind(queue);
    if (!state) return AudioQueueResetOriginal(queue);
    [state.lock lock];
    if (state.closing) { [state.lock unlock]; return kAudioQueueErr_DisposalPending; }
    if (state.state != SGSilentReturningBuffers) {
        SGSilentInvalidateSchedule(state);
        state.stateAfterReturn = state.state == SGSilentDraining ? SGSilentStopped : state.state;
        state.state = SGSilentReturningBuffers;
    }
    @try { SGSilentReturnPending(state); }
    @finally { [state.lock unlock]; }
    return noErr;
}

static OSStatus SGSilentFinishDispose(SGSilentQueue *state, Boolean immediate,
    OSStatus (*original)(AudioQueueRef, Boolean), BOOL deferred) {
    AudioQueueRef queue = state.queue;
    AudioQueueRef previous = SGSilentCallingBacking;
    SGSilentCallingBacking = queue;
    OSStatus status = original(queue, immediate);
    SGSilentCallingBacking = previous;
    if (status == noErr) {
        if (state.tap) {
            SGSilentInputTapRetire(state.tap);
            state.tap = nil;
        }
        NSValue *key = [NSValue valueWithPointer:queue];
        os_unfair_lock_lock(&SGSilentQueuesLock);
        if (SGSilentQueues[key] == state) {
            [SGSilentQueues removeObjectForKey:key];
            atomic_fetch_sub_explicit(&SGSilentQueueCount, 1, memory_order_release);
        }
        os_unfair_lock_unlock(&SGSilentQueuesLock);
    } else if (!deferred) {
        [state.lock lock];
        state.closing = NO;
        SGSilentSchedule(state);
        [state.lock unlock];
    } else {
        SGRegisterModule(@"microphoneAudioQueueSilent", @"disposeFailed",
            @[@"A closed silent queue could not release its native backing"]);
    }
    return status;
}

OSStatus SGSilentAudioQueueDispose(AudioQueueRef queue, Boolean immediate,
    OSStatus (*original)(AudioQueueRef, Boolean)) {
    SGSilentQueue *state = SGSilentFind(queue);
    if (!state) return original(queue, immediate);
    [state.lock lock];
    if (state.closing) { [state.lock unlock]; return kAudioQueueErr_DisposalPending; }
    state.closing = YES;
    SGSilentInvalidateSchedule(state);
    [state.lock broadcast];
    // An application can dispose from its own callback. Keep the backing and
    // buffer alive until that callback exits rather than waiting for ourselves.
    if ((state.delivering || state.processingTap) && (!immediate || SGSilentCallbackContext == (__bridge const void *)state)) {
        state.deferredDispose = original;
        state.disposeImmediately = immediate;
        [state.lock unlock];
        return noErr;
    }
    while (state.delivering || state.processingTap) [state.lock wait];
    [state.lock unlock];
    return SGSilentFinishDispose(state, immediate, original, NO);
}

OSStatus SGSilentAudioQueueTapNew(AudioQueueRef queue, AudioQueueProcessingTapCallback callback, void *userData,
    AudioQueueProcessingTapFlags flags, UInt32 *maxFrames, AudioStreamBasicDescription *format,
    AudioQueueProcessingTapRef *ref) {
    SGSilentQueue *state = SGSilentFind(queue);
    if (!state) return kAudioQueueErr_InvalidParameter;
    [state.lock lock];
    OSStatus status;
    if (state.closing) status = kAudioQueueErr_DisposalPending;
    else if (state.state != SGSilentStopped) status = kAudioQueueErr_InvalidRunState;
    else if (state.tap) status = kAudioQueueErr_TooManyTaps;
    else {
        AudioStreamBasicDescription inputFormat = state.format;
        SGSilentInputTap *tap = nil;
        status = SGCreateSilentInputTap(queue, &inputFormat, callback, userData, flags, maxFrames, format, ref, &tap);
        if (status == noErr) {
            state.tap = tap;
            state.tapDiscontinuity = YES;
            if (!state.tapQueue)
                state.tapQueue = dispatch_queue_create("dev.torrekie.reverie.audio-queue-tap", DISPATCH_QUEUE_SERIAL);
        }
    }
    [state.lock unlock];
    return status;
}

OSStatus SGSilentAudioQueueTapDispose(AudioQueueProcessingTapRef ref) {
    AudioQueueRef queue = SGSilentInputTapQueue(ref);
    SGSilentQueue *state = SGSilentFind(queue);
    if (!state) return kAudioQueueErr_InvalidTapContext;
    [state.lock lock];
    OSStatus status = noErr;
    if (state.closing) status = kAudioQueueErr_DisposalPending;
    else if (state.state != SGSilentStopped) status = kAudioQueueErr_InvalidRunState;
    else if (!state.tap || SGSilentInputTapQueue(ref) != queue) status = kAudioQueueErr_InvalidTapContext;
    else {
        SGSilentInputTapRetire(state.tap);
        state.tap = nil;
    }
    [state.lock unlock];
    return status;
}

static UInt32 SGSilentPropertySize(SGSilentQueue *state, AudioQueuePropertyID property) {
    switch (property) {
        case kAudioQueueProperty_StreamDescription: return sizeof(AudioStreamBasicDescription);
        case kAudioQueueDeviceProperty_SampleRate: return sizeof(Float64);
        case kAudioQueueDeviceProperty_NumberChannels:
        case kAudioQueueProperty_MaximumOutputPacketSize:
        case kAudioQueueProperty_IsRunning:
        case kAudioQueueProperty_EnableLevelMetering: return sizeof(UInt32);
        case kAudioQueueProperty_CurrentLevelMeter:
        case kAudioQueueProperty_CurrentLevelMeterDB: return state.format.mChannelsPerFrame * sizeof(AudioQueueLevelMeterState);
        default: return 0;
    }
}

OSStatus SGSilentAudioQueueGetProperty(AudioQueueRef queue, AudioQueuePropertyID property, void *data, UInt32 *size) {
    SGSilentQueue *state = SGSilentFind(queue);
    if (!state) return kAudioQueueErr_InvalidParameter;
    if (!size || !data) return kAudioQueueErr_InvalidParameter;
    UInt32 required = SGSilentPropertySize(state, property);
    if (!required) return kAudioQueueErr_InvalidProperty;
    if (*size < required) return kAudioQueueErr_InvalidPropertySize;
    [state.lock lock];
    if (state.closing) { [state.lock unlock]; return kAudioQueueErr_DisposalPending; }
    OSStatus status = noErr;
    switch (property) {
        case kAudioQueueProperty_StreamDescription: {
            AudioStreamBasicDescription format = state.format;
            memcpy(data, &format, required);
            break;
        }
        case kAudioQueueDeviceProperty_SampleRate: {
            Float64 sampleRate = state.format.mSampleRate;
            memcpy(data, &sampleRate, required);
            break;
        }
        case kAudioQueueProperty_CurrentLevelMeter:
        case kAudioQueueProperty_CurrentLevelMeterDB: {
            if (!state.metering) { status = kAudioQueueErr_InvalidProperty; break; }
            Float32 value = property == kAudioQueueProperty_CurrentLevelMeter ? 0.0f : -160.0f;
            AudioQueueLevelMeterState *levels = data;
            for (UInt32 channel = 0; channel < state.format.mChannelsPerFrame; channel++)
                levels[channel] = (AudioQueueLevelMeterState){value, value};
            break;
        }
        default: {
            UInt32 value;
            if (property == kAudioQueueProperty_IsRunning)
                value = state.state == SGSilentRunning || state.state == SGSilentDraining ||
                    (state.state == SGSilentReturningBuffers && state.stateAfterReturn == SGSilentRunning);
            else if (property == kAudioQueueProperty_EnableLevelMetering) value = state.metering;
            else if (property == kAudioQueueProperty_MaximumOutputPacketSize) value = state.format.mBytesPerPacket;
            else value = state.format.mChannelsPerFrame;
            memcpy(data, &value, required);
            break;
        }
    }
    [state.lock unlock];
    if (status == noErr) *size = required;
    return status;
}

static OSStatus SGSilentGetPropertySize(AudioQueueRef queue, AudioQueuePropertyID property, UInt32 *size) {
    SGSilentQueue *state = SGSilentFind(queue);
    if (!state) return AudioQueueGetPropertySizeOriginal(queue, property, size);
    if (!size) return kAudioQueueErr_InvalidParameter;
    UInt32 required = SGSilentPropertySize(state, property);
    if (!required) return kAudioQueueErr_InvalidProperty;
    [state.lock lock];
    OSStatus status = state.closing ? kAudioQueueErr_DisposalPending : noErr;
    if (status == noErr) *size = required;
    [state.lock unlock];
    return status;
}

static OSStatus SGSilentSetProperty(AudioQueueRef queue, AudioQueuePropertyID property, const void *data, UInt32 size) {
    SGSilentQueue *state = SGSilentFind(queue);
    if (!state) return AudioQueueSetPropertyOriginal(queue, property, data, size);
    if (property != kAudioQueueProperty_EnableLevelMetering) return kAudioQueueErr_InvalidProperty;
    if (size != sizeof(UInt32) || !data) return kAudioQueueErr_InvalidPropertySize;
    UInt32 enabled;
    memcpy(&enabled, data, sizeof(enabled));
    if (enabled > 1) return kAudioQueueErr_InvalidPropertyValue;
    [state.lock lock];
    OSStatus status = state.closing ? kAudioQueueErr_DisposalPending : noErr;
    if (status == noErr) state.metering = enabled;
    [state.lock unlock];
    return status;
}

static OSStatus SGSilentFlush(AudioQueueRef queue) {
    SGSilentQueue *state = SGSilentFind(queue);
    if (!state) return AudioQueueFlushOriginal(queue);
    [state.lock lock];
    OSStatus status = state.closing ? kAudioQueueErr_DisposalPending : noErr;
    [state.lock unlock];
    return status;
}

// Calls outside the virtual input contract must never reach the output backing.
#define SG_SILENT_UNSUPPORTED(name, error, signature, arguments) \
    static OSStatus name##Silent signature { \
        return SGSilentAudioQueueExists(queue) ? error : name##Original arguments; \
    }
SG_SILENT_UNSUPPORTED(AudioQueueEnqueueBufferWithParameters, kAudioQueueErr_InvalidQueueType,
    (AudioQueueRef queue, AudioQueueBufferRef buffer, UInt32 packetCount, const AudioStreamPacketDescription *packets,
        UInt32 trimStart, UInt32 trimEnd, UInt32 parameterCount, const AudioQueueParameterEvent *parameters,
        const AudioTimeStamp *start, AudioTimeStamp *actual),
    (queue, buffer, packetCount, packets, trimStart, trimEnd, parameterCount, parameters, start, actual))
SG_SILENT_UNSUPPORTED(AudioQueuePrime, kAudioQueueErr_InvalidQueueType,
    (AudioQueueRef queue, UInt32 frames, UInt32 *prepared), (queue, frames, prepared))
SG_SILENT_UNSUPPORTED(AudioQueueSetOfflineRenderFormat, kAudioQueueErr_InvalidQueueType,
    (AudioQueueRef queue, const AudioStreamBasicDescription *format, const AudioChannelLayout *layout), (queue, format, layout))
SG_SILENT_UNSUPPORTED(AudioQueueOfflineRender, kAudioQueueErr_InvalidQueueType,
    (AudioQueueRef queue, const AudioTimeStamp *time, AudioQueueBufferRef buffer, UInt32 frames), (queue, time, buffer, frames))
SG_SILENT_UNSUPPORTED(AudioQueueAddPropertyListener, kAudioQueueErr_InvalidProperty,
    (AudioQueueRef queue, AudioQueuePropertyID property, AudioQueuePropertyListenerProc callback, void *data), (queue, property, callback, data))
SG_SILENT_UNSUPPORTED(AudioQueueRemovePropertyListener, kAudioQueueErr_InvalidProperty,
    (AudioQueueRef queue, AudioQueuePropertyID property, AudioQueuePropertyListenerProc callback, void *data), (queue, property, callback, data))
SG_SILENT_UNSUPPORTED(AudioQueueCreateTimeline, kAudioQueueErr_InvalidRunState,
    (AudioQueueRef queue, AudioQueueTimelineRef *timeline), (queue, timeline))
SG_SILENT_UNSUPPORTED(AudioQueueDisposeTimeline, kAudioQueueErr_InvalidParameter,
    (AudioQueueRef queue, AudioQueueTimelineRef timeline), (queue, timeline))
SG_SILENT_UNSUPPORTED(AudioQueueGetCurrentTime, kAudioQueueErr_InvalidRunState,
    (AudioQueueRef queue, AudioQueueTimelineRef timeline, AudioTimeStamp *time, Boolean *discontinuity),
    (queue, timeline, time, discontinuity))
SG_SILENT_UNSUPPORTED(AudioQueueDeviceGetCurrentTime, kAudioQueueErr_InvalidDevice,
    (AudioQueueRef queue, AudioTimeStamp *time), (queue, time))
SG_SILENT_UNSUPPORTED(AudioQueueDeviceTranslateTime, kAudioQueueErr_InvalidDevice,
    (AudioQueueRef queue, const AudioTimeStamp *input, AudioTimeStamp *output), (queue, input, output))
SG_SILENT_UNSUPPORTED(AudioQueueDeviceGetNearestStartTime, kAudioQueueErr_InvalidDevice,
    (AudioQueueRef queue, AudioTimeStamp *time, UInt32 flags), (queue, time, flags))
SG_SILENT_UNSUPPORTED(AudioQueueGetParameter, kAudioQueueErr_InvalidParameter,
    (AudioQueueRef queue, AudioQueueParameterID parameter, AudioQueueParameterValue *value), (queue, parameter, value))
SG_SILENT_UNSUPPORTED(AudioQueueSetParameter, kAudioQueueErr_InvalidParameter,
    (AudioQueueRef queue, AudioQueueParameterID parameter, AudioQueueParameterValue value), (queue, parameter, value))
#undef SG_SILENT_UNSUPPORTED

BOOL SGInstallSilentAudioQueueHooks(void) {
    SGSilentNewOutput = (__typeof__(SGSilentNewOutput))dlsym(RTLD_DEFAULT, "AudioQueueNewOutput");
    SGSilentDisposeBacking = (__typeof__(SGSilentDisposeBacking))dlsym(RTLD_DEFAULT, "AudioQueueDispose");
    SGSilentQueues = [NSMutableDictionary new];
    SGSilentScheduler = dispatch_queue_create("dev.torrekie.reverie.audio-queue-silence", DISPATCH_QUEUE_SERIAL);
    BOOL ready = SGSilentNewOutput && SGSilentDisposeBacking;
#define SG_SILENT_HOOK(name, replacement) ready &= SGInstallFunctionHook(#name, (void *)replacement, (void **)&name##Original)
    SG_SILENT_HOOK(AudioQueueAllocateBuffer, SGSilentAllocateBuffer);
    SG_SILENT_HOOK(AudioQueueAllocateBufferWithPacketDescriptions, SGSilentAllocateWithPackets);
    SG_SILENT_HOOK(AudioQueueFreeBuffer, SGSilentFreeBuffer);
    SG_SILENT_HOOK(AudioQueueEnqueueBuffer, SGSilentEnqueue);
    SG_SILENT_HOOK(AudioQueuePause, SGSilentPause);
    SG_SILENT_HOOK(AudioQueueReset, SGSilentReset);
    SG_SILENT_HOOK(AudioQueueFlush, SGSilentFlush);
    SG_SILENT_HOOK(AudioQueueGetPropertySize, SGSilentGetPropertySize);
    SG_SILENT_HOOK(AudioQueueSetProperty, SGSilentSetProperty);
#define SG_SILENT_GUARD(name) SG_SILENT_HOOK(name, name##Silent)
    SG_SILENT_GUARD(AudioQueueEnqueueBufferWithParameters);
    SG_SILENT_GUARD(AudioQueuePrime);
    SG_SILENT_GUARD(AudioQueueSetOfflineRenderFormat);
    SG_SILENT_GUARD(AudioQueueOfflineRender);
    SG_SILENT_GUARD(AudioQueueAddPropertyListener);
    SG_SILENT_GUARD(AudioQueueRemovePropertyListener);
    SG_SILENT_GUARD(AudioQueueCreateTimeline);
    SG_SILENT_GUARD(AudioQueueDisposeTimeline);
    SG_SILENT_GUARD(AudioQueueGetCurrentTime);
    SG_SILENT_GUARD(AudioQueueDeviceGetCurrentTime);
    SG_SILENT_GUARD(AudioQueueDeviceTranslateTime);
    SG_SILENT_GUARD(AudioQueueDeviceGetNearestStartTime);
    SG_SILENT_GUARD(AudioQueueGetParameter);
    SG_SILENT_GUARD(AudioQueueSetParameter);
#undef SG_SILENT_GUARD
#undef SG_SILENT_HOOK
    atomic_store_explicit(&SGSilentQueuesReady, ready, memory_order_release);
    SGRegisterModule(@"microphoneAudioQueueSilent", ready ? @"partial" : @"unavailable", ready ?
        @[@"Uses a dormant offline queue and delivers silent interleaved PCM without opening microphone input",
          @"Supports ordinary and read-only input taps. Scheduled starts, device time, timelines and property listeners are unavailable",
          @"Flushes synchronously on the internal queue, the main callback queue, or the active matching run loop when possible",
          @"Other caller-provided executors return flushed buffers asynchronously; stop or reset does not release their buffers early",
          @"Recreate the queue to restore original input"]
        : @[@"Required Audio Queue symbols could not all be connected"]);
    return ready;
}
