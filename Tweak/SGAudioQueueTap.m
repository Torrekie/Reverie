#import "SGRuntime.h"
#import "SGAudioQueueTap.h"
#import "SGSilentAudioQueue.h"
#import "SGSilentAudioQueueTap.h"
#import <dlfcn.h>
#import <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

_Static_assert(ATOMIC_POINTER_LOCK_FREE == 2 && ATOMIC_LONG_LOCK_FREE == 2 && ATOMIC_INT_LOCK_FREE == 2,
    "Audio Queue tap callbacks require lock-free atomics");

typedef struct {
    _Atomic(uintptr_t) token;
    atomic_uint readers;
    _Atomic(uintptr_t) callbackThread;
    _Atomic(AudioQueueProcessingTapRef) callbackRef;
    // The remainder is immutable while the token is visible to callbacks.
    uintptr_t queueIdentity;
    AudioQueueProcessingTapRef ref;
    AudioQueueProcessingTapCallback callback;
    void *userData;
    AudioBufferList *shadow;
    void *silence;
    UInt32 channelsPerBuffer;
    UInt32 bufferCount;
    UInt32 maxFrames;
    UInt32 bytesPerFrame;
    int fill;
    BOOL siphon;
    BOOL preparing;
    BOOL retired;
} SGAudioQueueTap;

enum { SGTapsPerPage = 8 };
typedef struct SGAudioQueueTapPage {
    _Atomic(struct SGAudioQueueTapPage *) next;
    SGAudioQueueTap taps[SGTapsPerPage];
} SGAudioQueueTapPage;

// Pages are reused and kept at the concurrent high-water mark. A late callback
// receives only a token and never dereferences a freed context or a reused tap.
static SGAudioQueueTapPage SGFirstTapPage;
static os_unfair_lock SGAudioQueueTapsLock = OS_UNFAIR_LOCK_INIT;
static uintptr_t SGNextTapToken = 1;
static BOOL SGTapReclaimScheduled;
static __typeof__(&AudioQueueProcessingTapNew) SGTapNewOriginal;
static __typeof__(&AudioQueueProcessingTapDispose) SGTapDisposeOriginal;
static __typeof__(&AudioQueueProcessingTapGetSourceAudio) SGTapGetSourceOriginal;
static __typeof__(&AudioQueueProcessingTapGetQueueTime) SGTapGetQueueTimeOriginal;
static BOOL SGSilentTapsReady;

static SGAudioQueueTapPage *SGNextTapPage(SGAudioQueueTapPage *page) {
    return atomic_load_explicit(&page->next, memory_order_acquire);
}

static BOOL SGPinTap(SGAudioQueueTap *tap, uintptr_t token) {
    // Pin the slot before rechecking identity. Retirement clears the
    // token before it checks readers or reuses any payload memory.
    atomic_fetch_add(&tap->readers, 1);
    if (atomic_load(&tap->token) == token) return YES;
    atomic_fetch_sub(&tap->readers, 1);
    return NO;
}

static SGAudioQueueTap *SGAcquireAudioQueueTap(uintptr_t token) {
    for (SGAudioQueueTapPage *page = &SGFirstTapPage; page; page = SGNextTapPage(page)) {
        for (size_t i = 0; i < SGTapsPerPage; i++) {
            SGAudioQueueTap *tap = &page->taps[i];
            if (atomic_load_explicit(&tap->token, memory_order_relaxed) != token) continue;
            return SGPinTap(tap, token) ? tap : NULL;
        }
    }
    return NULL;
}

static SGAudioQueueTap *SGAcquireAudioQueueTapByRef(AudioQueueProcessingTapRef ref, BOOL *inFlight) {
    for (SGAudioQueueTapPage *page = &SGFirstTapPage; page; page = SGNextTapPage(page)) {
        for (size_t i = 0; i < SGTapsPerPage; i++) {
            SGAudioQueueTap *tap = &page->taps[i];
            if (atomic_load_explicit(&tap->callbackRef, memory_order_acquire) == ref) *inFlight = YES;
            uintptr_t token = atomic_load_explicit(&tap->token, memory_order_relaxed);
            if (!token || !SGPinTap(tap, token)) continue;
            if (tap->ref == ref) return tap;
            atomic_fetch_sub(&tap->readers, 1);
        }
    }
    return NULL;
}

static void SGReclaimRetiredTaps(void) {
    BOOL pending = NO;
    for (SGAudioQueueTapPage *page = &SGFirstTapPage; page; page = SGNextTapPage(page)) {
        for (size_t i = 0; i < SGTapsPerPage; i++) {
            SGAudioQueueTap *tap = &page->taps[i];
            if (!tap->retired || tap->preparing) continue;
            if (atomic_load(&tap->readers)) {
                pending = YES;
                continue;
            }
            free(tap->shadow);
            free(tap->silence);
            tap->shadow = NULL;
            tap->silence = NULL;
            tap->ref = NULL;
            tap->queueIdentity = 0;
            tap->retired = NO;
        }
    }
    if (!pending || SGTapReclaimScheduled) return;
    SGTapReclaimScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC),
        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            os_unfair_lock_lock(&SGAudioQueueTapsLock);
            SGTapReclaimScheduled = NO;
            SGReclaimRetiredTaps();
            os_unfair_lock_unlock(&SGAudioQueueTapsLock);
        });
}

static SGAudioQueueTap *SGReserveTap(uintptr_t queueIdentity, uintptr_t *token) {
    SGAudioQueueTap *tap = NULL;
    os_unfair_lock_lock(&SGAudioQueueTapsLock);
    for (SGAudioQueueTapPage *page = &SGFirstTapPage; page && !tap; ) {
        for (size_t i = 0; i < SGTapsPerPage; i++) {
            if (!page->taps[i].queueIdentity) {
                tap = &page->taps[i];
                break;
            }
        }
        if (tap) break;
        SGAudioQueueTapPage *next = SGNextTapPage(page);
        if (!next) {
            next = calloc(1, sizeof(*next));
            if (!next) break;
            atomic_init(&next->next, NULL);
            for (size_t i = 0; i < SGTapsPerPage; i++) {
                atomic_init(&next->taps[i].token, 0);
                atomic_init(&next->taps[i].readers, 0);
                atomic_init(&next->taps[i].callbackThread, 0);
                atomic_init(&next->taps[i].callbackRef, NULL);
            }
            atomic_store_explicit(&page->next, next, memory_order_release);
        }
        page = next;
    }
    if (tap) {
        tap->queueIdentity = queueIdentity;
        tap->preparing = YES;
        *token = SGNextTapToken++;
    }
    os_unfair_lock_unlock(&SGAudioQueueTapsLock);
    return tap;
}

static void SGRetireTap(SGAudioQueueTap *tap) {
    atomic_store(&tap->token, 0);
    tap->retired = YES;
}

void SGRetireAudioQueueTaps(uintptr_t queueIdentity) {
    os_unfair_lock_lock(&SGAudioQueueTapsLock);
    for (SGAudioQueueTapPage *page = &SGFirstTapPage; page; page = SGNextTapPage(page)) {
        for (size_t i = 0; i < SGTapsPerPage; i++) {
            SGAudioQueueTap *tap = &page->taps[i];
            if (tap->queueIdentity == queueIdentity) SGRetireTap(tap);
        }
    }
    SGReclaimRetiredTaps();
    os_unfair_lock_unlock(&SGAudioQueueTapsLock);
}

static void SGPrepareTapBuffers(SGAudioQueueTap *tap, const AudioStreamBasicDescription *format, UInt32 maxFrames) {
    BOOL planar = (format->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    tap->bufferCount = planar ? format->mChannelsPerFrame : 1;
    tap->channelsPerBuffer = planar ? 1 : format->mChannelsPerFrame;
    tap->maxFrames = maxFrames;
    tap->bytesPerFrame = 0;
    if (!tap->bufferCount || !tap->channelsPerBuffer) return;
    tap->shadow = calloc(1, offsetof(AudioBufferList, mBuffers) + (size_t)tap->bufferCount * sizeof(AudioBuffer));
    if (!tap->shadow || format->mFormatID != kAudioFormatLinearPCM || !maxFrames ||
        !format->mBytesPerFrame || format->mBytesPerFrame > UINT32_MAX / maxFrames) return;
    if (format->mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsSignedInteger))
        tap->fill = 0;
    else if (format->mBitsPerChannel == 8 && format->mBytesPerFrame == tap->channelsPerBuffer)
        tap->fill = 0x80;
    else
        return;
    tap->bytesPerFrame = format->mBytesPerFrame;
    if (tap->siphon) tap->silence = calloc(tap->bufferCount, (size_t)maxFrames * tap->bytesPerFrame);
}

static void SGRecordingTapCallback(void *token, AudioQueueProcessingTapRef ref, UInt32 frames,
    AudioTimeStamp *time, AudioQueueProcessingTapFlags *flags, UInt32 *outFrames, AudioBufferList *data) {
    SGAudioQueueTap *tap = SGAcquireAudioQueueTap((uintptr_t)token);
    if (!tap) {
        if (!(*flags & kAudioQueueProcessingTap_Siphon)) *outFrames = 0;
        return;
    }
    uintptr_t previousThread = atomic_exchange_explicit(&tap->callbackThread, (uintptr_t)pthread_self(), memory_order_relaxed);
    AudioQueueProcessingTapRef previousRef = atomic_exchange_explicit(&tap->callbackRef, ref, memory_order_release);
    if (tap->siphon && SGReadRealtimeMicrophoneMode() != SGModeNative) {
        // Siphon receives borrowed, read-only buffers. The replacement is
        // visible only to the application and never becomes native output.
        AudioBufferList empty = {0};
        AudioBufferList *silence = tap->shadow ?: &empty;
        UInt32 delivered = tap->silence && frames <= tap->maxFrames && data->mNumberBuffers == tap->bufferCount ? frames : 0;
        for (UInt32 i = 0; delivered && i < tap->bufferCount; i++) {
            const AudioBuffer *source = &data->mBuffers[i];
            if (!source->mData || source->mNumberChannels != tap->channelsPerBuffer ||
                source->mDataByteSize < delivered * tap->bytesPerFrame) delivered = 0;
        }
        UInt32 bytes = delivered * tap->bytesPerFrame;
        size_t stride = (size_t)tap->maxFrames * tap->bytesPerFrame;
        silence->mNumberBuffers = tap->shadow ? tap->bufferCount : 0;
        for (UInt32 i = 0; i < silence->mNumberBuffers; i++) {
            void *samples = tap->silence ? (char *)tap->silence + i * stride : NULL;
            if (bytes) memset(samples, tap->fill, bytes);
            silence->mBuffers[i] = (AudioBuffer){tap->channelsPerBuffer, bytes, samples};
        }
        if (atomic_load(&tap->token) == (uintptr_t)token)
            tap->callback(tap->userData, ref, delivered, time, flags, outFrames, silence);
    } else if (atomic_load(&tap->token) == (uintptr_t)token) {
        tap->callback(tap->userData, ref, frames, time, flags, outFrames, data);
    } else if (!tap->siphon) {
        *outFrames = 0;
    }
    atomic_store_explicit(&tap->callbackRef, previousRef, memory_order_release);
    atomic_store_explicit(&tap->callbackThread, previousThread, memory_order_relaxed);
    atomic_fetch_sub(&tap->readers, 1);
}

static OSStatus SGGetRecordingTapSource(SGAudioQueueTap *tap, AudioQueueProcessingTapRef ref, UInt32 frames, AudioTimeStamp *time,
    AudioQueueProcessingTapFlags *flags, UInt32 *outFrames, AudioBufferList *data) {
    if (tap->siphon || atomic_load_explicit(&tap->callbackThread, memory_order_relaxed) != (uintptr_t)pthread_self()) {
        if (SGReadRealtimeMicrophoneMode() != SGModeNative) return kAudioQueueErr_InvalidParameter;
        return SGTapGetSourceOriginal(ref, frames, time, flags, outFrames, data);
    }
    if (!time || !flags || !outFrames || !data) {
        if (SGReadRealtimeMicrophoneMode() != SGModeNative) return kAudioQueueErr_InvalidParameter;
        return SGTapGetSourceOriginal(ref, frames, time, flags, outFrames, data);
    }
    UInt32 count = MIN(data->mNumberBuffers, tap->bufferCount);
    AudioBufferList *shadow = tap->shadow;
    if (!shadow && SGReadRealtimeMicrophoneMode() == SGModeNative)
        return SGTapGetSourceOriginal(ref, frames, time, flags, outFrames, data);
    if (shadow) {
        shadow->mNumberBuffers = count;
        for (UInt32 i = 0; i < count; i++)
            shadow->mBuffers[i] = (AudioBuffer){.mNumberChannels = data->mBuffers[i].mNumberChannels};
        // Ask for native-owned buffers first. Caller-owned memory must never
        // hold the source bytes, even if the app reads it on another thread.
        OSStatus status = SGTapGetSourceOriginal(ref, frames, time, flags, outFrames, shadow);
        if (status != noErr) return status;
        count = MIN(count, shadow->mNumberBuffers);
        if (SGReadRealtimeMicrophoneMode() == SGModeNative) {
            for (UInt32 i = 0; i < count; i++) {
                AudioBuffer source = shadow->mBuffers[i];
                AudioBuffer *buffer = &data->mBuffers[i];
                if (!buffer->mData) buffer->mData = source.mData;
                else if (source.mDataByteSize) memmove(buffer->mData, source.mData, source.mDataByteSize);
                buffer->mNumberChannels = source.mNumberChannels;
                buffer->mDataByteSize = source.mDataByteSize;
            }
            return noErr;
        }
        if (count && tap->bytesPerFrame && *outFrames <= tap->maxFrames) {
            UInt32 bytes = *outFrames * tap->bytesPerFrame;
            BOOL valid = YES;
            for (UInt32 i = 0; i < count; i++) {
                AudioBuffer source = shadow->mBuffers[i];
                if (source.mDataByteSize != bytes || (bytes && !source.mData)) {
                    valid = NO;
                    break;
                }
            }
            if (valid) {
                for (UInt32 i = 0; i < count; i++) {
                    AudioBuffer *buffer = &data->mBuffers[i];
                    // In-place processing is supported for normal taps. A
                    // nonnull caller buffer has capacity for the request.
                    AudioBuffer source = shadow->mBuffers[i];
                    void *samples = buffer->mData ?: (bytes ? source.mData : NULL);
                    if (bytes) memset(samples, tap->fill, bytes);
                    buffer->mData = samples;
                    buffer->mNumberChannels = source.mNumberChannels;
                    buffer->mDataByteSize = bytes;
                }
                return noErr;
            }
        }
    }
    *outFrames = 0;
    for (UInt32 i = 0; i < count; i++) data->mBuffers[i].mDataByteSize = 0;
    return noErr;
}

static OSStatus SGTapGetSource(AudioQueueProcessingTapRef ref, UInt32 frames, AudioTimeStamp *time,
    AudioQueueProcessingTapFlags *flags, UInt32 *outFrames, AudioBufferList *data) {
    if (SGIsSilentInputTap(ref)) return SGSilentInputTapGetSource(ref, frames, time, flags, outFrames, data);
    if (!SGReadRealtimeMicrophoneMode) return SGTapGetSourceOriginal(ref, frames, time, flags, outFrames, data);
    BOOL inFlight = NO;
    SGAudioQueueTap *tap = ref ? SGAcquireAudioQueueTapByRef(ref, &inFlight) : NULL;
    if (!tap) {
        // A callback can outlive successful disposal. Its native source is
        // no longer a live tracked tap and must not escape by the fallback.
        if (inFlight && SGReadRealtimeMicrophoneMode() != SGModeNative) return kAudioQueueErr_InvalidParameter;
        return SGTapGetSourceOriginal(ref, frames, time, flags, outFrames, data);
    }
    OSStatus status = SGGetRecordingTapSource(tap, ref, frames, time, flags, outFrames, data);
    atomic_fetch_sub(&tap->readers, 1);
    return status;
}

static OSStatus SGTapNew(AudioQueueRef queue, AudioQueueProcessingTapCallback callback, void *userData,
    AudioQueueProcessingTapFlags flags, UInt32 *maxFrames, AudioStreamBasicDescription *format,
    AudioQueueProcessingTapRef *ref) {
    if (SGSilentAudioQueueExists(queue))
        return SGSilentTapsReady ? SGSilentAudioQueueTapNew(queue, callback, userData, flags, maxFrames, format, ref) :
            kAudioQueueErr_InvalidTapType;
    uintptr_t queueIdentity = SGAudioQueueInputIdentity(queue);
    if (!SGReadRealtimeMicrophoneMode || !SGTapGetSourceOriginal || !SGTapDisposeOriginal ||
        !queueIdentity || !callback || !maxFrames || !format || !ref)
        return SGTapNewOriginal(queue, callback, userData, flags, maxFrames, format, ref);
    uintptr_t token;
    SGAudioQueueTap *tap = SGReserveTap(queueIdentity, &token);
    if (!tap) return kAudio_MemFullError;
    OSStatus status = SGTapNewOriginal(queue, SGRecordingTapCallback, (void *)token, flags, maxFrames, format, ref);
    if (status == noErr && *ref) {
        tap->callback = callback;
        tap->userData = userData;
        tap->siphon = (flags & kAudioQueueProcessingTap_Siphon) != 0;
        SGPrepareTapBuffers(tap, format, *maxFrames);
    }
    os_unfair_lock_lock(&SGAudioQueueTapsLock);
    tap->preparing = NO;
    if (status == noErr && *ref && !tap->retired) {
        tap->ref = *ref;
        atomic_store(&tap->token, token);
    } else {
        SGRetireTap(tap);
        SGReclaimRetiredTaps();
    }
    os_unfair_lock_unlock(&SGAudioQueueTapsLock);
    return status;
}

static OSStatus SGTapDispose(AudioQueueProcessingTapRef ref) {
    if (SGIsSilentInputTap(ref)) return SGSilentAudioQueueTapDispose(ref);
    SGAudioQueueTap *found = NULL;
    uintptr_t token = 0;
    os_unfair_lock_lock(&SGAudioQueueTapsLock);
    for (SGAudioQueueTapPage *page = &SGFirstTapPage; page && !found; page = SGNextTapPage(page)) {
        for (size_t i = 0; i < SGTapsPerPage; i++) {
            SGAudioQueueTap *tap = &page->taps[i];
            if (tap->ref == ref && !tap->retired && (token = atomic_load(&tap->token))) {
                found = tap;
                break;
            }
        }
    }
    os_unfair_lock_unlock(&SGAudioQueueTapsLock);
    OSStatus status = SGTapDisposeOriginal(ref);
    if ((status == noErr || status == kAudioQueueErr_QueueInvalidated) && found) {
        os_unfair_lock_lock(&SGAudioQueueTapsLock);
        if (atomic_load(&found->token) == token) {
            SGRetireTap(found);
            SGReclaimRetiredTaps();
        }
        os_unfair_lock_unlock(&SGAudioQueueTapsLock);
    }
    return status;
}

static OSStatus SGTapGetQueueTime(AudioQueueProcessingTapRef ref, Float64 *sampleTime, UInt32 *frames) {
    if (SGIsSilentInputTap(ref)) return kAudioQueueErr_InvalidQueueType;
    return SGTapGetQueueTimeOriginal(ref, sampleTime, frames);
}

BOOL SGInstallAudioQueueTapHooks(void) {
    BOOL source = SGInstallFunctionHook("AudioQueueProcessingTapGetSourceAudio", (void *)SGTapGetSource, (void **)&SGTapGetSourceOriginal);
    BOOL dispose = SGInstallFunctionHook("AudioQueueProcessingTapDispose", (void *)SGTapDispose, (void **)&SGTapDisposeOriginal);
    BOOL queueTimeGuarded = !dlsym(RTLD_DEFAULT, "AudioQueueProcessingTapGetQueueTime") ||
        SGInstallFunctionHook("AudioQueueProcessingTapGetQueueTime", (void *)SGTapGetQueueTime, (void **)&SGTapGetQueueTimeOriginal);
    SGSilentTapsReady = source && dispose && queueTimeGuarded;
    BOOL hasTapNew = dlsym(RTLD_DEFAULT, "AudioQueueProcessingTapNew") != NULL;
    BOOL guarded = hasTapNew && SGInstallFunctionHook("AudioQueueProcessingTapNew", (void *)SGTapNew, (void **)&SGTapNewOriginal);
    NSMutableArray<NSString *> *entries = [NSMutableArray array];
    if (guarded && SGSilentTapsReady) [entries addObject:@"Ordinary and read-only taps on offline input queues"];
    if (guarded && source && dispose && SGReadRealtimeMicrophoneMode)
        [entries addObject:@"Filters source samples on previously created native input queues"];
    SGRegisterModule(@"microphoneAudioQueueTaps", entries.count ? @"partial" : @"unavailable", entries);
    return !hasTapNew || guarded;
}
