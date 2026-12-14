#import "SGRuntime.h"
#import "SGAudioQueueTap.h"
#import "SGSilentAudioQueue.h"
#import <AudioToolbox/AudioToolbox.h>
#import <dlfcn.h>
#import <os/lock.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>

typedef NS_ENUM(NSInteger, SGAudioQueueSilence) {
    SGAudioQueueWithhold,
    SGAudioQueueZero,
    SGAudioQueueUnsigned8,
};

@interface SGAudioQueueInput : NSObject {
@public
    AudioQueueInputCallback callback;
    void *userData;
    uintptr_t callbackToken;
    SGAudioQueueSilence silence;
    UInt32 frameBytes;
    AudioQueueRef queue;
    NSUInteger starting;
    NSUInteger stopping;
    uint64_t startSequence;
    BOOL mayBeRunning;
    BOOL disposing;
    BOOL protectionStopRequested;
    BOOL protectionStopQueued;
    BOOL protectionStopInFlight;
}
@end
@implementation SGAudioQueueInput
@end

static CFMutableDictionaryRef SGRecordingQueues;
static os_unfair_lock SGRecordingQueuesLock = OS_UNFAIR_LOCK_INIT;
static _Atomic(uintptr_t) SGNextQueueToken = 1;
static _Thread_local BOOL SGCreatingInputQueue;
static void *SGQueueToolboxHandle;
static BOOL SGRecordingProtectionEnabled;
static OSStatus (*SGQueueNewInputOriginal)(const AudioStreamBasicDescription *, AudioQueueInputCallback,
    void *, CFRunLoopRef, CFStringRef, UInt32, AudioQueueRef *);
static OSStatus (*SGQueueNewDispatchInputOriginal)(AudioQueueRef *, const AudioStreamBasicDescription *,
    UInt32, dispatch_queue_t, AudioQueueInputCallbackBlock);
static OSStatus (*SGQueueGetPropertyOriginal)(AudioQueueRef, AudioQueuePropertyID, void *, UInt32 *);
static OSStatus (*SGQueueDisposeOriginal)(AudioQueueRef, Boolean);
static OSStatus (*SGQueueStartOriginal)(AudioQueueRef, const AudioTimeStamp *);
static OSStatus (*SGQueueStopOriginal)(AudioQueueRef, Boolean);

static SGAudioQueueInput *SGRecordingQueueLocked(AudioQueueRef queue) {
    return (__bridge SGAudioQueueInput *)CFDictionaryGetValue(SGRecordingQueues, queue);
}

static SGAudioQueueInput *SGFindRecordingQueue(AudioQueueRef queue) {
    os_unfair_lock_lock(&SGRecordingQueuesLock);
    SGAudioQueueInput *input = SGRecordingQueueLocked(queue);
    os_unfair_lock_unlock(&SGRecordingQueuesLock);
    return input;
}

uintptr_t SGAudioQueueInputIdentity(AudioQueueRef queue) {
    SGAudioQueueInput *input = SGFindRecordingQueue(queue);
    return input ? input->callbackToken : 0;
}

static void SGRegisterRecordingQueue(AudioQueueRef queue, SGAudioQueueInput *input) {
    input->queue = queue;
    AudioStreamBasicDescription format = {0};
    UInt32 size = sizeof(format);
    OSStatus status = SGQueueGetPropertyOriginal ?
        SGQueueGetPropertyOriginal(queue, kAudioQueueProperty_StreamDescription, &format, &size) :
        AudioQueueGetProperty(queue, kAudioQueueProperty_StreamDescription, &format, &size);
    if (status == noErr && size == sizeof(format) && format.mFormatID == kAudioFormatLinearPCM &&
        !(format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) && format.mBytesPerFrame) {
        if (format.mFormatFlags & (kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsFloat)) {
            input->silence = SGAudioQueueZero;
        } else if (format.mBitsPerChannel == 8 && format.mBytesPerFrame == format.mChannelsPerFrame) {
            input->silence = SGAudioQueueUnsigned8;
        }
        input->frameBytes = format.mBytesPerFrame;
    }
    os_unfair_lock_lock(&SGRecordingQueuesLock);
    CFDictionarySetValue(SGRecordingQueues, queue, (__bridge const void *)input);
    os_unfair_lock_unlock(&SGRecordingQueuesLock);
}

static BOOL SGRecordingProtectionIsEnabled(void) {
    SGMode mode = SGReadRealtimeMicrophoneMode ? SGReadRealtimeMicrophoneMode() : SGCurrentMode(@"microphone");
    return mode == SGModeSpoof;
}

// All reservation checks use the registry lock. Neither the stop trampoline
// nor any app callback runs under it.
static BOOL SGCanStopRecordingQueueLocked(SGAudioQueueInput *input) {
    return SGQueueStopOriginal && input->mayBeRunning && input->protectionStopRequested &&
        !input->disposing && !input->starting && !input->stopping && !input->protectionStopInFlight &&
        SGRecordingQueueLocked(input->queue) == input;
}

static void SGScheduleRecordingQueueStopLocked(SGAudioQueueInput *input) {
    if (!input->mayBeRunning && !input->starting) input->protectionStopRequested = NO;
    if (input->protectionStopQueued || !SGCanStopRecordingQueueLocked(input)) return;
    input->protectionStopQueued = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        os_unfair_lock_lock(&SGRecordingQueuesLock);
        input->protectionStopQueued = NO;
        if (!SGCanStopRecordingQueueLocked(input)) {
            os_unfair_lock_unlock(&SGRecordingQueuesLock);
            return;
        }
        input->protectionStopRequested = NO;
        input->protectionStopInFlight = YES;
        os_unfair_lock_unlock(&SGRecordingQueuesLock);

        OSStatus status = SGQueueStopOriginal(input->queue, true);
        BOOL finished = status == noErr || status == kAudioQueueErr_QueueInvalidated ||
            status == kAudioQueueErr_DisposalPending;
        os_unfair_lock_lock(&SGRecordingQueuesLock);
        input->protectionStopInFlight = NO;
        if (finished) input->mayBeRunning = NO;
        SGScheduleRecordingQueueStopLocked(input);
        os_unfair_lock_unlock(&SGRecordingQueuesLock);
        if (!finished) {
            SGRegisterModule(@"microphoneAudioQueueLive", @"stopFailed",
                @[[NSString stringWithFormat:@"AudioQueueStop failed with status %d", (int)status]]);
        }
    });
}

static void SGRequestRecordingQueueStop(const void *key, const void *value, void *context) {
    (void)key;
    (void)context;
    SGAudioQueueInput *input = (__bridge SGAudioQueueInput *)value;
    if (input->mayBeRunning || input->starting) {
        input->protectionStopRequested = YES;
        SGScheduleRecordingQueueStopLocked(input);
    }
}

static void SGRecordingQueuePolicyChanged(void) {
    BOOL enabled = SGRecordingProtectionIsEnabled();
    os_unfair_lock_lock(&SGRecordingQueuesLock);
    if (enabled != SGRecordingProtectionEnabled) {
        SGRecordingProtectionEnabled = enabled;
        if (enabled) CFDictionaryApplyFunction(SGRecordingQueues, SGRequestRecordingQueueStop, NULL);
    }
    os_unfair_lock_unlock(&SGRecordingQueuesLock);
}

static void SGProtectRecordingBuffer(SGAudioQueueInput *input, AudioQueueBufferRef buffer,
    UInt32 *packetCount, const AudioStreamPacketDescription **packets) {
    if (SGCurrentMode(@"microphone") == SGModeNative) return;
    // The audio queue owns the buffer and the app can enqueue it from within
    // the callback. Keep its address and capacity, scrub before handing it off.
    BOOL validPCM = input->silence != SGAudioQueueWithhold &&
        buffer->mAudioData && buffer->mAudioDataByteSize <= buffer->mAudioDataBytesCapacity &&
        buffer->mAudioDataByteSize % input->frameBytes == 0;
    if (buffer->mAudioData) {
        int fill = validPCM && input->silence == SGAudioQueueUnsigned8 ? 0x80 : 0;
        memset(buffer->mAudioData, fill, buffer->mAudioDataBytesCapacity);
    }
    if (!validPCM) {
        // A byte pattern cannot replace an encoded packet. Give back the
        // reusable buffer with no audio bytes or packet descriptions.
        if (buffer->mPacketDescriptions)
            memset(buffer->mPacketDescriptions, 0, (size_t)buffer->mPacketDescriptionCapacity * sizeof(AudioStreamPacketDescription));
        buffer->mAudioDataByteSize = 0;
        buffer->mPacketDescriptionCount = 0;
        *packetCount = 0;
        *packets = NULL;
    }
}

static void SGRecordingQueueCallback(void *token, AudioQueueRef queue, AudioQueueBufferRef buffer,
    const AudioTimeStamp *time, UInt32 packetCount, const AudioStreamPacketDescription *packets) {
    SGAudioQueueInput *input = SGFindRecordingQueue(queue);
    // A reentrant Dispose can leave a callback scheduled. A per-creation
    // token prevents that callback from reaching a later queue at this address.
    if (!input || input->callbackToken != (uintptr_t)token) return;
    SGProtectRecordingBuffer(input, buffer, &packetCount, &packets);
    input->callback(input->userData, queue, buffer, time, packetCount, packets);
}

static OSStatus SGQueueNewInput(const AudioStreamBasicDescription *format, AudioQueueInputCallback callback,
    void *userData, CFRunLoopRef runLoop, CFStringRef runLoopMode, UInt32 flags, AudioQueueRef *queue) {
    if (SGCreatingInputQueue)
        return SGQueueNewInputOriginal(format, callback, userData, runLoop, runLoopMode, flags, queue);
    if (SGCurrentMode(@"microphone") == SGModeSpoof)
        return SGSilentAudioQueueNew(format, callback, userData, runLoop, runLoopMode, nil, nil, flags, queue);
    if (!callback || !queue)
        return SGQueueNewInputOriginal(format, callback, userData, runLoop, runLoopMode, flags, queue);
    SGAudioQueueInput *input = [SGAudioQueueInput new];
    input->callback = callback;
    input->userData = userData;
    input->callbackToken = atomic_fetch_add_explicit(&SGNextQueueToken, 1, memory_order_relaxed);
    OSStatus status;
    SGCreatingInputQueue = YES;
    @try {
        status = SGQueueNewInputOriginal(format, SGRecordingQueueCallback, (void *)input->callbackToken,
            runLoop, runLoopMode, flags, queue);
    } @finally {
        SGCreatingInputQueue = NO;
    }
    if (status == noErr && *queue) SGRegisterRecordingQueue(*queue, input);
    return status;
}

static OSStatus SGQueueNewDispatchInput(AudioQueueRef *queue, const AudioStreamBasicDescription *format,
    UInt32 flags, dispatch_queue_t callbackQueue, AudioQueueInputCallbackBlock callback) {
    if (SGCreatingInputQueue)
        return SGQueueNewDispatchInputOriginal(queue, format, flags, callbackQueue, callback);
    if (SGCurrentMode(@"microphone") == SGModeSpoof)
        return SGSilentAudioQueueNew(format, NULL, NULL, NULL, NULL, callbackQueue, callback, flags, queue);
    if (!callback || !queue)
        return SGQueueNewDispatchInputOriginal(queue, format, flags, callbackQueue, callback);
    SGAudioQueueInput *input = [SGAudioQueueInput new];
    input->callbackToken = atomic_fetch_add_explicit(&SGNextQueueToken, 1, memory_order_relaxed);
    OSStatus status;
    SGCreatingInputQueue = YES;
    @try {
        status = SGQueueNewDispatchInputOriginal(queue, format, flags, callbackQueue,
            ^(AudioQueueRef aq, AudioQueueBufferRef buffer, const AudioTimeStamp *time,
                UInt32 packetCount, const AudioStreamPacketDescription *packets) {
                if (SGAudioQueueInputIdentity(aq) != input->callbackToken) return;
                SGProtectRecordingBuffer(input, buffer, &packetCount, &packets);
                callback(aq, buffer, time, packetCount, packets);
            });
    } @finally {
        SGCreatingInputQueue = NO;
    }
    if (status == noErr && *queue) SGRegisterRecordingQueue(*queue, input);
    return status;
}

static OSStatus SGQueueStart(AudioQueueRef queue, const AudioTimeStamp *time) {
    if (!queue) return SGQueueStartOriginal(queue, time);
    if (SGSilentAudioQueueExists(queue)) return SGSilentAudioQueueStart(queue, time);

    os_unfair_lock_lock(&SGRecordingQueuesLock);
    SGAudioQueueInput *input = SGRecordingQueueLocked(queue);
    if (input) {
        OSStatus blocked = noErr;
        if (input->disposing) blocked = kAudioQueueErr_DisposalPending;
        else if (SGRecordingProtectionIsEnabled()) blocked = kAudioQueueErr_CannotStart;
        else if (input->protectionStopRequested || input->protectionStopInFlight) blocked = kAudioQueueErr_InvalidRunState;
        if (blocked != noErr) {
            os_unfair_lock_unlock(&SGRecordingQueuesLock);
            return blocked;
        }
        input->starting++;
        input->startSequence++;
    }
    os_unfair_lock_unlock(&SGRecordingQueuesLock);

    OSStatus status = SGQueueStartOriginal(queue, time);
    if (input) {
        os_unfair_lock_lock(&SGRecordingQueuesLock);
        input->starting--;
        if (status == noErr) {
            input->mayBeRunning = YES;
            if (SGRecordingProtectionIsEnabled()) input->protectionStopRequested = YES;
        }
        SGScheduleRecordingQueueStopLocked(input);
        os_unfair_lock_unlock(&SGRecordingQueuesLock);
    }
    return status;
}

static OSStatus SGQueueStop(AudioQueueRef queue, Boolean immediate) {
    if (!queue) return SGQueueStopOriginal(queue, immediate);
    if (SGSilentAudioQueueExists(queue)) return SGSilentAudioQueueStop(queue, immediate);

    os_unfair_lock_lock(&SGRecordingQueuesLock);
    SGAudioQueueInput *input = SGRecordingQueueLocked(queue);
    uint64_t startSequence = 0;
    BOOL startInFlight = NO;
    if (input) {
        if (input->disposing || input->protectionStopInFlight) {
            OSStatus blocked = input->disposing ? kAudioQueueErr_DisposalPending : kAudioQueueErr_InvalidRunState;
            os_unfair_lock_unlock(&SGRecordingQueuesLock);
            return blocked;
        }
        startSequence = input->startSequence;
        startInFlight = input->starting != 0;
        input->stopping++;
    }
    os_unfair_lock_unlock(&SGRecordingQueuesLock);

    OSStatus status = SGQueueStopOriginal(queue, immediate);
    if (input) {
        os_unfair_lock_lock(&SGRecordingQueuesLock);
        input->stopping--;
        if (status == noErr && immediate && !startInFlight && input->startSequence == startSequence)
            input->mayBeRunning = NO;
        SGScheduleRecordingQueueStopLocked(input);
        os_unfair_lock_unlock(&SGRecordingQueuesLock);
    }
    return status;
}

static OSStatus SGQueueDispose(AudioQueueRef queue, Boolean immediate) {
    if (!queue) return SGQueueDisposeOriginal(queue, immediate);
    if (SGSilentAudioQueueExists(queue))
        return SGSilentAudioQueueDispose(queue, immediate, SGQueueDisposeOriginal);
    os_unfair_lock_lock(&SGRecordingQueuesLock);
    SGAudioQueueInput *input = SGRecordingQueueLocked(queue);
    if (input) {
        if (input->disposing || input->protectionStopInFlight) {
            // The native stop can wait for the callback calling Dispose.
            // Fail this collision rather than wait or acknowledge a release.
            OSStatus blocked = input->disposing ? kAudioQueueErr_DisposalPending : kAudioQueueErr_InvalidRunState;
            os_unfair_lock_unlock(&SGRecordingQueuesLock);
            return blocked;
        }
        input->disposing = YES;
    }
    os_unfair_lock_unlock(&SGRecordingQueuesLock);
    OSStatus status = SGQueueDisposeOriginal(queue, immediate);
    if (input) {
        os_unfair_lock_lock(&SGRecordingQueuesLock);
        if (status == noErr || status == kAudioQueueErr_QueueInvalidated) {
            if (SGRecordingQueueLocked(queue) == input) CFDictionaryRemoveValue(SGRecordingQueues, queue);
        } else {
            input->disposing = NO;
            SGScheduleRecordingQueueStopLocked(input);
        }
        os_unfair_lock_unlock(&SGRecordingQueuesLock);
        if (status == noErr || status == kAudioQueueErr_QueueInvalidated)
            SGRetireAudioQueueTaps(input->callbackToken);
    }
    return status;
}

static OSStatus SGQueueGetProperty(AudioQueueRef queue, AudioQueuePropertyID property, void *data, UInt32 *size) {
    if (SGSilentAudioQueueExists(queue))
        return SGSilentAudioQueueGetProperty(queue, property, data, size);
    OSStatus status = SGQueueGetPropertyOriginal(queue, property, data, size);
    if (status != noErr || !data || !size ||
        (property != kAudioQueueProperty_CurrentLevelMeter && property != kAudioQueueProperty_CurrentLevelMeterDB))
        return status;
    if (SGFindRecordingQueue(queue) && SGCurrentMode(@"microphone") != SGModeNative) {
        Float32 silence = property == kAudioQueueProperty_CurrentLevelMeterDB ? -160.0f : 0.0f;
        AudioQueueLevelMeterState *levels = data;
        for (UInt32 i = 0; i < *size / sizeof(*levels); i++)
            levels[i] = (AudioQueueLevelMeterState){silence, silence};
    }
    return status;
}

void SGInstallAudioQueueHooks(void) {
    // A framework loaded only into a local dyld scope does not expose its C
    // exports to the loader's RTLD_DEFAULT lookup. Keep the handle alive.
    if (!dlsym(RTLD_DEFAULT, "AudioQueueDispose"))
        SGQueueToolboxHandle = dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_NOW | RTLD_GLOBAL);
    SGRecordingQueues = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, NULL, &kCFTypeDictionaryValueCallBacks);
    if (!SGInstallFunctionHook("AudioQueueDispose", (void *)SGQueueDispose, (void **)&SGQueueDisposeOriginal)) {
        SGRegisterModule(@"microphoneAudioQueue", @"unavailable", @[]);
        return;
    }
    BOOL meters = SGInstallFunctionHook("AudioQueueGetProperty", (void *)SGQueueGetProperty, (void **)&SGQueueGetPropertyOriginal);
    BOOL starts = SGInstallFunctionHook("AudioQueueStart", (void *)SGQueueStart, (void **)&SGQueueStartOriginal);
    BOOL stops = SGInstallFunctionHook("AudioQueueStop", (void *)SGQueueStop, (void **)&SGQueueStopOriginal);
    BOOL guardedTaps = SGInstallAudioQueueTapHooks();
    BOOL silentReady = meters && guardedTaps && starts && stops;
    if (silentReady) silentReady = SGInstallSilentAudioQueueHooks();
    else SGRegisterModule(@"microphoneAudioQueueSilent", @"unavailable", @[]);
    NSMutableArray<NSString *> *entries = [NSMutableArray array];
    if (SGInstallFunctionHook("AudioQueueNewInput", (void *)SGQueueNewInput, (void **)&SGQueueNewInputOriginal))
        [entries addObject:@"AudioQueueNewInput: silence in recording callbacks"];
    if (SGInstallFunctionHook("AudioQueueNewInputWithDispatchQueue", (void *)SGQueueNewDispatchInput, (void **)&SGQueueNewDispatchInputOriginal))
        [entries addObject:@"AudioQueueNewInputWithDispatchQueue: silence in recording callbacks"];
    if (!entries.count) {
        SGRegisterModule(@"microphoneAudioQueue", @"unavailable", @[]);
        return;
    }
    if (starts && stops) {
        SGRecordingProtectionEnabled = SGRecordingProtectionIsEnabled();
        [[NSNotificationCenter defaultCenter] addObserverForName:@"SGConfigurationDidChange" object:nil queue:nil
            usingBlock:^(NSNotification *note) { (void)note; SGRecordingQueuePolicyChanged(); }];
        SGRegisterModule(@"microphoneAudioQueueLive", @"partial",
            @[@"Stops native inputs on enabling silence. Start a new queue for silent samples."]);
    }
    if (meters) [entries addObject:@"AudioQueueGetProperty: silent input levels"];
    if (silentReady)
        [entries addObject:@"New protected queues use offline input. Recreate a queue after changing the input setting."];
    SGRegisterModule(@"microphoneAudioQueue", @"partial", entries);
}
