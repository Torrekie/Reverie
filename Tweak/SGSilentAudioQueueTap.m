#import "SGSilentAudioQueueTap.h"
#import <mach/mach_time.h>
#import <os/lock.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

enum { SGSilentTapsPerPage = 8 };
_Static_assert(ATOMIC_POINTER_LOCK_FREE == 2, "Processing tap type checks require lock-free pointers");

typedef struct {
    AudioQueueRef queue;
    BOOL reserved;
} SGSilentTapSlot;

typedef struct SGSilentTapPage {
    _Atomic(struct SGSilentTapPage *) next;
    SGSilentTapSlot slots[SGSilentTapsPerPage];
} SGSilentTapPage;

// The address identifies a virtual tap even after retirement. Only the slot
// payload is reused, after the previous tap object has finished its deliveries.
static SGSilentTapPage SGSilentTapFirstPage;
static os_unfair_lock SGSilentTapSlotsLock = OS_UNFAIR_LOCK_INIT;

@interface SGSilentInputTap () {
@public
    SGSilentTapSlot *_slot;
    AudioQueueProcessingTapCallback _callback;
    void *_userData;
    AudioQueueProcessingTapFlags _flags;
    UInt32 _channels;
    UInt32 _frameBytes;
    int _fill;
    uint8_t *_samples;
    double _hostTicksPerFrame;
    atomic_bool _retired;
}
@end

@implementation SGSilentInputTap
- (void)dealloc {
    if (_slot) {
        os_unfair_lock_lock(&SGSilentTapSlotsLock);
        _slot->queue = NULL;
        _slot->reserved = NO;
        os_unfair_lock_unlock(&SGSilentTapSlotsLock);
    }
    free(_samples);
}
@end

typedef struct {
    __unsafe_unretained SGSilentInputTap *tap;
    AudioTimeStamp time;
    UInt32 frames;
    UInt32 offset;
    BOOL discontinuity;
} SGSilentTapSource;

static _Thread_local SGSilentTapSource *SGSilentCurrentSource;

static SGSilentTapSlot *SGSilentSlotForRef(AudioQueueProcessingTapRef ref) {
    for (SGSilentTapPage *page = &SGSilentTapFirstPage; page;
        page = atomic_load_explicit(&page->next, memory_order_acquire)) {
        uintptr_t offset = (uintptr_t)ref - (uintptr_t)page->slots;
        if (offset < sizeof(page->slots) && offset % sizeof(SGSilentTapSlot) == 0)
            return &page->slots[offset / sizeof(SGSilentTapSlot)];
    }
    return NULL;
}

BOOL SGIsSilentInputTap(AudioQueueProcessingTapRef ref) {
    return SGSilentSlotForRef(ref) != NULL;
}

AudioQueueRef SGSilentInputTapQueue(AudioQueueProcessingTapRef ref) {
    SGSilentTapSlot *slot = SGSilentSlotForRef(ref);
    if (!slot) return NULL;
    os_unfair_lock_lock(&SGSilentTapSlotsLock);
    AudioQueueRef queue = slot->queue;
    os_unfair_lock_unlock(&SGSilentTapSlotsLock);
    return queue;
}

static SGSilentTapSlot *SGSilentReserveTapSlot(AudioQueueRef queue) {
    SGSilentTapSlot *slot = NULL;
    os_unfair_lock_lock(&SGSilentTapSlotsLock);
    for (SGSilentTapPage *page = &SGSilentTapFirstPage; page && !slot; ) {
        for (NSUInteger i = 0; i < SGSilentTapsPerPage; i++) {
            if (!page->slots[i].reserved) {
                slot = &page->slots[i];
                slot->reserved = YES;
                slot->queue = queue;
                break;
            }
        }
        if (slot) break;
        SGSilentTapPage *next = atomic_load_explicit(&page->next, memory_order_relaxed);
        if (!next) {
            next = calloc(1, sizeof(*next));
            if (!next) break;
            atomic_init(&next->next, NULL);
            atomic_store_explicit(&page->next, next, memory_order_release);
        }
        page = next;
    }
    os_unfair_lock_unlock(&SGSilentTapSlotsLock);
    return slot;
}

OSStatus SGCreateSilentInputTap(AudioQueueRef queue, const AudioStreamBasicDescription *format,
    AudioQueueProcessingTapCallback callback, void *userData, AudioQueueProcessingTapFlags flags,
    UInt32 *maxFrames, AudioStreamBasicDescription *outFormat, AudioQueueProcessingTapRef *ref,
    SGSilentInputTap *__strong *tap) {
    if (!queue || !format || !callback || !maxFrames || !outFormat || !ref || !tap)
        return kAudioQueueErr_InvalidParameter;
    *ref = NULL;
    *tap = nil;

    AudioQueueProcessingTapFlags position = flags & (kAudioQueueProcessingTap_PreEffects | kAudioQueueProcessingTap_PostEffects);
    if ((position != kAudioQueueProcessingTap_PreEffects && position != kAudioQueueProcessingTap_PostEffects) ||
        (flags & ~(position | kAudioQueueProcessingTap_Siphon)))
        return kAudioQueueErr_InvalidParameter;

    BOOL signedOrFloat = (format->mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsSignedInteger)) != 0;
    BOOL unsigned8 = !signedOrFloat && format->mBitsPerChannel == 8 &&
        format->mBytesPerFrame == format->mChannelsPerFrame;
    if (format->mFormatID != kAudioFormatLinearPCM || (format->mFormatFlags & kAudioFormatFlagIsNonInterleaved) ||
        (!signedOrFloat && !unsigned8) || !format->mChannelsPerFrame || !format->mBytesPerFrame ||
        format->mBytesPerFrame > UINT32_MAX / SGSilentInputTapMaximumFrames ||
        !isfinite(format->mSampleRate) || format->mSampleRate < 1)
        return kAudioFormatUnsupportedDataFormatError;

    mach_timebase_info_data_t timebase;
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || !timebase.numer)
        return kAudioQueueErr_CannotStart;

    SGSilentInputTap *input = [SGSilentInputTap new];
    size_t capacity = (size_t)SGSilentInputTapMaximumFrames * format->mBytesPerFrame;
    input->_samples = malloc(capacity);
    if (!input->_samples) return kAudio_MemFullError;
    input->_slot = SGSilentReserveTapSlot(queue);
    if (!input->_slot) return kAudio_MemFullError;
    input->_callback = callback;
    input->_userData = userData;
    input->_flags = flags;
    input->_channels = format->mChannelsPerFrame;
    input->_frameBytes = format->mBytesPerFrame;
    input->_fill = unsigned8 ? 0x80 : 0;
    input->_hostTicksPerFrame = ((double)NSEC_PER_SEC / format->mSampleRate) * timebase.denom / timebase.numer;
    atomic_init(&input->_retired, false);

    *maxFrames = SGSilentInputTapMaximumFrames;
    *outFormat = *format;
    *ref = (AudioQueueProcessingTapRef)input->_slot;
    *tap = input;
    return noErr;
}

void SGSilentInputTapRetire(SGSilentInputTap *tap) {
    if (!tap) return;
    atomic_store_explicit(&tap->_retired, true, memory_order_release);
    os_unfair_lock_lock(&SGSilentTapSlotsLock);
    tap->_slot->queue = NULL;
    os_unfair_lock_unlock(&SGSilentTapSlotsLock);
}

void SGDeliverSilentInputTap(SGSilentInputTap *tap, UInt32 frames, AudioTimeStamp time, BOOL discontinuity) {
    __attribute__((objc_precise_lifetime)) SGSilentInputTap *owner = tap;
    if (!owner || !frames || frames > SGSilentInputTapMaximumFrames ||
        atomic_load_explicit(&owner->_retired, memory_order_acquire)) return;

    SGSilentTapSource source = {.tap = owner, .time = time, .frames = frames, .discontinuity = discontinuity};
    SGSilentTapSource *previous = SGSilentCurrentSource;
    SGSilentCurrentSource = &source;
    AudioQueueProcessingTapFlags flags = owner->_flags;
    if (discontinuity) flags |= kAudioQueueProcessingTap_StartOfStream;
    UInt32 outFrames = 0;
    AudioBufferList buffer = {.mNumberBuffers = 1, .mBuffers = {{.mNumberChannels = owner->_channels}}};
    if (flags & kAudioQueueProcessingTap_Siphon) {
        UInt32 bytes = frames * owner->_frameBytes;
        memset(owner->_samples, owner->_fill, bytes);
        buffer.mBuffers[0].mDataByteSize = bytes;
        buffer.mBuffers[0].mData = owner->_samples;
        outFrames = frames;
    }
    // These callbacks observe only the fixed source. The recording queue never
    // consumes buffers, frame counts, or timestamps written back by the tap.
    @try {
        owner->_callback(owner->_userData, (AudioQueueProcessingTapRef)owner->_slot, frames, &time, &flags, &outFrames, &buffer);
    } @finally {
        SGSilentCurrentSource = previous;
    }
}

OSStatus SGSilentInputTapGetSource(AudioQueueProcessingTapRef ref, UInt32 frames, AudioTimeStamp *time,
    AudioQueueProcessingTapFlags *flags, UInt32 *outFrames, AudioBufferList *data) {
    SGSilentTapSource *source = SGSilentCurrentSource;
    if (!source || (AudioQueueProcessingTapRef)source->tap->_slot != ref)
        return kAudioQueueErr_InvalidTapContext;
    __unsafe_unretained SGSilentInputTap *tap = source->tap;
    if (tap->_flags & kAudioQueueProcessingTap_Siphon) return kAudioQueueErr_InvalidTapType;
    if (!time || !flags || !outFrames || !data || data->mNumberBuffers != 1)
        return kAudioQueueErr_InvalidParameter;

    UInt32 available = MIN(frames, source->frames - source->offset);
    UInt32 bytes = available * tap->_frameBytes;
    AudioBuffer *buffer = &data->mBuffers[0];
    if (buffer->mData && buffer->mDataByteSize < bytes) return kAudioQueueErr_InvalidParameter;
    if (!buffer->mData && bytes) buffer->mData = tap->_samples + (size_t)source->offset * tap->_frameBytes;
    if (bytes) memset(buffer->mData, tap->_fill, bytes);
    buffer->mNumberChannels = tap->_channels;
    buffer->mDataByteSize = bytes;

    *time = source->time;
    if (time->mFlags & kAudioTimeStampSampleTimeValid) time->mSampleTime += source->offset;
    if (time->mFlags & kAudioTimeStampHostTimeValid)
        time->mHostTime += (UInt64)(source->offset * tap->_hostTicksPerFrame);
    *flags = available && !source->offset && source->discontinuity ? kAudioQueueProcessingTap_StartOfStream : 0;
    *outFrames = available;
    // The virtual input does not invent native processing latency or an end-of-stream frame.
    source->offset += available;
    return noErr;
}
