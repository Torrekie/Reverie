#import "SGRuntime.h"
#import <AudioToolbox/AudioToolbox.h>
#import <mach/mach_time.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <os/lock.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

typedef struct SGPCMFormat {
    AudioStreamBasicDescription asbd;
    UInt32 maximumFrames;
    UInt32 buffers;
    size_t bytesPerBuffer;
    void *storage;
    struct SGPCMFormat *previous;
} SGPCMFormat;

typedef struct SGInputCallback {
    AURenderCallbackStruct value;
    AudioUnitElement element;
    BOOL blockRefCon; // Registration observed during the bridge's public setter, not a refCon type.
    struct SGInputCallback *previous;
} SGInputCallback;

typedef struct SGUnitRecord {
    _Atomic(AudioUnit) unit;
    _Atomic(SGPCMFormat *) format;
    _Atomic(SGInputCallback *) callback;
    _Atomic(bool) initialized;
    _Atomic(bool) inputRequested;
    _Atomic(bool) started;
    _Atomic(bool) spoof;
    _Atomic(bool) policyQueued;
    _Atomic(unsigned) bridgeInputSequence;
    _Atomic(unsigned) bridgeHandlerSequence;
    _Atomic(UInt32) nativeInputBuffers;
    _Atomic(unsigned) generation;
    struct SGUnitRecord *next;
} SGUnitRecord;

typedef struct SGRenderNotifier {
    _Atomic(uintptr_t) token;
    _Atomic(unsigned) readers;
    SGUnitRecord *unit;
    AURenderCallback callback;
    void *context;
    struct SGRenderNotifier *next;
} SGRenderNotifier;

typedef struct SGRenderNotifierPage {
    SGRenderNotifier slots[16];
    struct SGRenderNotifierPage *next;
} SGRenderNotifierPage;

@interface SGAudioUnitState : NSObject
@property(nonatomic, assign) SGUnitRecord *record;
@property(nonatomic, assign) SGInputCallback *callbacks;
@property(nonatomic, assign) SGPCMFormat *formats;
@property(nonatomic, assign) SGRenderNotifier *renderNotifiers;
@property(nonatomic) BOOL disposing;
@property(nonatomic) BOOL inputEnabled;
@property(nonatomic) BOOL outputEnabled;
@property(nonatomic) BOOL voiceProcessing;
@property(nonatomic) BOOL virtualInitialized;
@property(nonatomic, strong) NSRecursiveLock *control;
@property(nonatomic) BOOL bridged;
@property(nonatomic, weak) id bridgeOwner;
@property(nonatomic, strong) dispatch_source_t timer;
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic) Float64 sampleTime;
@end
@implementation SGAudioUnitState
@end

static _Atomic(SGUnitRecord *) SGUnits;
static _Atomic(bool) SGAudioSpoof;
static _Atomic(bool) SGAudioControlTrackingReady;
static _Atomic(SGRenderNotifierPage *) SGRenderNotifierPages;
static os_unfair_lock SGRenderNotifierLock = OS_UNFAIR_LOCK_INIT;
static uintptr_t SGNextRenderNotifierToken = 1;
static char SGInputQueueKey;
static NSMutableDictionary<NSValue *, SGAudioUnitState *> *SGAudioStates;
static OSStatus (*SGNewOriginal)(AudioComponent, AudioComponentInstance *);
static OSStatus (*SGDisposeOriginal)(AudioComponentInstance);
static OSStatus (*SGSetOriginal)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32);
static OSStatus (*SGGetOriginal)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, void *, UInt32 *);
static OSStatus (*SGPropertyInfo)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, UInt32 *, Boolean *);
static OSStatus (*SGInitializeOriginal)(AudioUnit);
static OSStatus (*SGUninitializeOriginal)(AudioUnit);
static OSStatus (*SGStartOriginal)(AudioUnit);
static OSStatus (*SGStopOriginal)(AudioUnit);
static OSStatus (*SGRenderOriginal)(AudioUnit, AudioUnitRenderActionFlags *, const AudioTimeStamp *, UInt32, UInt32, AudioBufferList *);
static OSStatus (*SGAddRenderNotifyOriginal)(AudioUnit, AURenderCallback, void *);
static OSStatus (*SGRemoveRenderNotifyOriginal)(AudioUnit, AURenderCallback, void *);
static Class SGBridgeClass;
static _Atomic(IMP) SGBridgeInitPredecessor;
static _Atomic(IMP) SGBridgeSetInputPredecessor;
static _Atomic(IMP) SGBridgeDeallocPredecessor;
static AudioUnit (*SGBridgeAudioUnit)(id, SEL);
static char SGBridgeInputHandlerKey;
static const char SGBridgeFrameworkPath[] = "/System/Library/PrivateFrameworks/AudioToolboxCore.framework/AudioToolboxCore";

typedef id (*SGBridgeInitFunction)(id __attribute__((ns_consumed)), SEL, AudioComponentDescription, AudioComponentInstantiationOptions, NSError **) __attribute__((ns_returns_retained));
typedef struct SGBridgeSetterContext {
    AudioUnit unit;
    BOOL callbackSet;
} SGBridgeSetterContext;
static _Thread_local SGBridgeSetterContext *SGBridgeSetter;
static pthread_key_t SGRenderCallbackKey;
static _Thread_local SGUnitRecord *SGDeallocatingBridge;

static SGUnitRecord *SGFindUnit(AudioUnit unit) {
    for (SGUnitRecord *record = atomic_load(&SGUnits); record; record = record->next) {
        if (atomic_load(&record->unit) == unit) return record;
    }
    return NULL;
}
static SGAudioUnitState *SGUnitState(AudioUnit unit) {
    @synchronized (SGAudioStates) { return SGAudioStates[[NSValue valueWithPointer:unit]]; }
}
static bool SGAudioInputProtected(void) {
    return SGReadRealtimeMicrophoneMode ? SGReadRealtimeMicrophoneMode() == SGModeSpoof : atomic_load(&SGAudioSpoof);
}

// AudioUnitProperties.h defines the write-only listener as a block pointer
// with a UInt32 event. Keep its C ABI available to older build SDKs.
enum { SGVoiceIOSpeechActivityProperty = 2106 };
typedef void (^SGVoiceIOSpeechActivityListener)(UInt32 event);

static void SGScheduleUnitPolicy(SGAudioUnitState *state);
static OSStatus SGPrepareUnit(AudioUnit unit, SGAudioUnitState * __strong *state);

static OSStatus SGControlUnit(SGAudioUnitState *state, OSStatus (NS_NOESCAPE ^operation)(void)) {
    if (!state) return operation();
    // Pin a live bridge through a synchronous drain. Otherwise the callback
    // being drained could release the bridge and enter its blocking teardown.
    __attribute__((objc_precise_lifetime)) id owner = state.bridgeOwner;
    if (state.bridged && !owner && SGDeallocatingBridge != state.record) return kAudioComponentErr_InstanceInvalidated;
    // A native render or synthetic input callback must not wait on a control
    // call that can itself be waiting for the callback to return.
    if (pthread_getspecific(SGRenderCallbackKey) || dispatch_get_specific(&SGInputQueueKey)) {
        if (![state.control tryLock]) return kAudioUnitErr_CannotDoInCurrentContext;
    } else {
        [state.control lock];
    }
    @try {
        return atomic_load(&state.record->unit) ? operation() : kAudioComponentErr_InstanceInvalidated;
    } @finally {
        [state.control unlock];
        if (atomic_load(&state.record->spoof) != SGAudioInputProtected()) SGScheduleUnitPolicy(state);
    }
}

static void SGCancelInputTimer(SGAudioUnitState *state) {
    atomic_fetch_add(&state.record->generation, 1);
    if (state.timer) { dispatch_source_cancel(state.timer); state.timer = nil; }
    // Cancellation alone does not wait for a callback already using the app's
    // refCon. Match the synchronous stop/dispose boundary before it can be freed.
    if (dispatch_get_specific(&SGInputQueueKey) != state.record) dispatch_sync(state.queue, ^{});
}
static OSStatus SGDeliverRenderCallback(AURenderCallback callback, void *context, AudioUnitRenderActionFlags *flags,
                                        const AudioTimeStamp *time, UInt32 bus, UInt32 frames, AudioBufferList *data) {
    // The key is allocated at installation. Darwin stores its value in the
    // pthread's existing storage, including on the first render callback.
    void *previous = pthread_getspecific(SGRenderCallbackKey);
    char active = 0;
    if (!previous) pthread_setspecific(SGRenderCallbackKey, &active);
    OSStatus result = callback(context, flags, time, bus, frames, data);
    if (!previous) pthread_setspecific(SGRenderCallbackKey, NULL);
    return result;
}

// Native removal applies between renders. Keep the mapped identity through
// disposal so callbacks in the current native snapshot still reach the app.
// A numeric token keeps late callbacks from referencing reused slot storage.
static SGRenderNotifier *SGReserveRenderNotifier(SGUnitRecord *unit, AURenderCallback callback, void *context) {
    SGRenderNotifier *entry = NULL;
    os_unfair_lock_lock(&SGRenderNotifierLock);
    for (SGRenderNotifierPage *page = atomic_load(&SGRenderNotifierPages); page && !entry; page = page->next) {
        for (NSUInteger i = 0; i < sizeof(page->slots) / sizeof(*page->slots); i++) {
            SGRenderNotifier *slot = &page->slots[i];
            if (!atomic_load(&slot->token) && !atomic_load(&slot->readers)) {
                entry = slot;
                break;
            }
        }
    }
    if (!entry && SGNextRenderNotifierToken) {
        SGRenderNotifierPage *page = calloc(1, sizeof(*page));
        if (page) {
            page->next = atomic_load(&SGRenderNotifierPages);
            atomic_store(&SGRenderNotifierPages, page);
            entry = page->slots;
        }
    }
    if (entry && SGNextRenderNotifierToken) {
        entry->unit = unit;
        entry->callback = callback;
        entry->context = context;
        entry->next = NULL;
        atomic_store(&entry->token, SGNextRenderNotifierToken++);
    } else entry = NULL;
    os_unfair_lock_unlock(&SGRenderNotifierLock);
    return entry;
}

static OSStatus SGRenderNotification(void *opaqueToken, AudioUnitRenderActionFlags *flags,
                                     const AudioTimeStamp *time, UInt32 bus, UInt32 frames, AudioBufferList *data) {
    uintptr_t token = (uintptr_t)opaqueToken;
    if (bus == 1 && SGAudioInputProtected()) return noErr;
    for (SGRenderNotifierPage *page = atomic_load(&SGRenderNotifierPages); page; page = page->next) {
        for (NSUInteger i = 0; i < sizeof(page->slots) / sizeof(*page->slots); i++) {
            SGRenderNotifier *entry = &page->slots[i];
            if (atomic_load_explicit(&entry->token, memory_order_relaxed) != token) continue;
            atomic_fetch_add(&entry->readers, 1);
            OSStatus result = noErr;
            if (atomic_load(&entry->token) == token && atomic_load(&entry->unit->unit) &&
                (bus != 1 || !SGAudioInputProtected()))
                result = SGDeliverRenderCallback(entry->callback, entry->context, flags, time, bus, frames, data);
            atomic_fetch_sub(&entry->readers, 1);
            return result;
        }
    }
    return noErr;
}

static OSStatus SGAddRenderNotify(AudioUnit unit, AURenderCallback callback, void *context) {
    if (!callback) return SGAddRenderNotifyOriginal(unit, callback, context);
    SGAudioUnitState *state = nil;
    OSStatus preparation = SGPrepareUnit(unit, &state);
    if (preparation) return preparation;
    if (!state) return SGAddRenderNotifyOriginal(unit, callback, context);
    // The native registry queues edits without draining the render thread.
    // Serialize the original registration pair and its translation together.
    @synchronized (state) {
        if (state.disposing) return kAudioUnitErr_CannotDoInCurrentContext;
        for (SGRenderNotifier *entry = state.renderNotifiers; entry; entry = entry->next) {
            if (entry->callback == callback && entry->context == context)
                return SGAddRenderNotifyOriginal(unit, SGRenderNotification, (void *)atomic_load(&entry->token));
        }
        SGRenderNotifier *entry = SGReserveRenderNotifier(state.record, callback, context);
        if (!entry) return kAudio_MemFullError;
        OSStatus result = SGAddRenderNotifyOriginal(unit, SGRenderNotification, (void *)atomic_load(&entry->token));
        if (result) atomic_store(&entry->token, 0);
        else {
            entry->next = state.renderNotifiers;
            state.renderNotifiers = entry;
        }
        return result;
    }
}

static OSStatus SGRemoveRenderNotify(AudioUnit unit, AURenderCallback callback, void *context) {
    SGAudioUnitState *state = SGUnitState(unit);
    if (!state) return SGRemoveRenderNotifyOriginal(unit, callback, context);
    @synchronized (state) {
        if (state.disposing) return kAudioUnitErr_CannotDoInCurrentContext;
        for (SGRenderNotifier *entry = state.renderNotifiers; entry; entry = entry->next) {
            if (entry->callback == callback && entry->context == context)
                return SGRemoveRenderNotifyOriginal(unit, SGRenderNotification, (void *)atomic_load(&entry->token));
        }
        return SGRemoveRenderNotifyOriginal(unit, callback, context);
    }
}

static void SGRetireRenderNotifiers(SGAudioUnitState *state) {
    @synchronized (state) {
        SGRenderNotifier *entry = state.renderNotifiers;
        state.renderNotifiers = NULL;
        while (entry) {
            SGRenderNotifier *next = entry->next;
            atomic_store(&entry->token, 0);
            entry = next;
        }
    }
}

static void SGCacheNativeInputBuffers(SGUnitRecord *record, AudioUnit unit) {
    AudioStreamBasicDescription asbd = {0};
    UInt32 size = sizeof(asbd);
    OSStatus status = SGGetOriginal(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &asbd, &size);
    UInt32 buffers = !status && size == sizeof(asbd) && asbd.mChannelsPerFrame ?
        ((asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? asbd.mChannelsPerFrame : 1) : 0;
    atomic_store(&record->nativeInputBuffers, buffers);
}

static OSStatus SGCacheFormat(SGAudioUnitState *state) {
    AudioUnit unit = atomic_load(&state.record->unit);
    AudioStreamBasicDescription asbd = {0};
    UInt32 size = sizeof(asbd);
    OSStatus result = SGGetOriginal(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &asbd, &size);
    if (result) return result;
    if (asbd.mFormatID != kAudioFormatLinearPCM || !asbd.mBytesPerFrame || !asbd.mChannelsPerFrame ||
        !isfinite(asbd.mSampleRate) || asbd.mSampleRate <= 0) return kAudioUnitErr_FormatNotSupported;
    BOOL unsignedPCM = !(asbd.mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsSignedInteger));
    if (unsignedPCM && asbd.mBitsPerChannel != 8) return kAudioUnitErr_FormatNotSupported;
    UInt32 maximumFrames = 0;
    size = sizeof(maximumFrames);
    result = SGGetOriginal(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maximumFrames, &size);
    if (result) return result;
    if (!maximumFrames) return kAudioUnitErr_InvalidPropertyValue;
    UInt32 buffers = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? asbd.mChannelsPerFrame : 1;
    size_t bytes = (size_t)maximumFrames * asbd.mBytesPerFrame;
    if (bytes / asbd.mBytesPerFrame != maximumFrames || bytes > UINT32_MAX || bytes > SIZE_MAX / buffers) return kAudio_MemFullError;
    for (SGPCMFormat *candidate = state.formats; candidate; candidate = candidate->previous) {
        if (candidate->maximumFrames == maximumFrames && !memcmp(&candidate->asbd, &asbd, sizeof(asbd))) {
            atomic_store(&state.record->format, candidate);
            return noErr;
        }
    }
    SGPCMFormat *format = calloc(1, sizeof(*format));
    if (!format) return kAudio_MemFullError;
    format->asbd = asbd;
    format->maximumFrames = maximumFrames;
    format->buffers = buffers;
    format->bytesPerBuffer = bytes;
    format->storage = malloc(bytes * buffers);
    if (!format->storage) { free(format); return kAudio_MemFullError; }
    memset(format->storage, unsignedPCM ? 128 : 0, bytes * buffers);
    // A render can still be using the previous shape or its borrowed buffers
    // after a system route change. Reuse matching allocations until disposal.
    format->previous = state.formats;
    state.formats = format;
    atomic_store(&state.record->format, format);
    return noErr;
}
static OSStatus SGRenderSilence(SGUnitRecord *record, AudioUnitRenderActionFlags *flags,
                                UInt32 frames, AudioBufferList *data) {
    if (!atomic_load(&record->initialized)) return kAudioUnitErr_Uninitialized;
    SGPCMFormat *format = atomic_load(&record->format);
    if (!format) return kAudioUnitErr_FormatNotSupported;
    if (frames > format->maximumFrames) return kAudioUnitErr_TooManyFramesToProcess;
    if (!data || data->mNumberBuffers != format->buffers) return kAudio_ParamError;
    UInt32 bytes = frames * format->asbd.mBytesPerFrame;
    BOOL unsignedPCM = !(format->asbd.mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsSignedInteger));
    for (UInt32 i = 0; i < data->mNumberBuffers; i++) {
        AudioBuffer *buffer = &data->mBuffers[i];
        if (buffer->mData) {
            if (buffer->mDataByteSize < bytes) return kAudio_ParamError;
        } else buffer->mData = (char *)format->storage + i * format->bytesPerBuffer;
        memset(buffer->mData, unsignedPCM ? 128 : 0, bytes);
        buffer->mDataByteSize = bytes;
        buffer->mNumberChannels = format->buffers == 1 ? format->asbd.mChannelsPerFrame : 1;
    }
    if (flags) *flags |= kAudioUnitRenderAction_OutputIsSilence;
    return noErr;
}

static OSStatus SGRender(AudioUnit unit, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                         UInt32 bus, UInt32 frames, AudioBufferList *data) {
    SGUnitRecord *record = bus == 1 ? SGFindUnit(unit) : NULL;
    if (!record) return SGRenderOriginal(unit, flags, time, bus, frames, data);
    if (SGAudioInputProtected()) return SGRenderSilence(record, flags, frames, data);
    // Snapshot caller ownership, using the negotiated input topology to bound
    // stack use. NULL slots can be replaced by borrowed native pointers.
    UInt32 count = data ? data->mNumberBuffers : 0;
    UInt32 saved = count <= atomic_load(&record->nativeInputBuffers) ? count : 0;
    AudioBuffer original[saved ?: 1];
    if (saved) memcpy(original, data->mBuffers, sizeof(AudioBuffer) * saved);
    if (SGAudioInputProtected()) return SGRenderSilence(record, flags, frames, data);

    OSStatus result = SGRenderOriginal(unit, flags, time, bus, frames, data);
    if (!SGAudioInputProtected()) return result;

    if (data) {
        UInt32 returned = data->mNumberBuffers;
        for (UInt32 i = 0; i < saved; i++) {
            AudioBuffer before = original[i];
            AudioBuffer *after = &data->mBuffers[i];
            if (!result && i < returned && before.mData && after->mData == before.mData)
                memset(before.mData, 0, MIN(before.mDataByteSize, after->mDataByteSize));
            *after = before;
            after->mDataByteSize = 0;
        }
        if (!saved && !result) {
            for (UInt32 i = 0; i < MIN(count, returned); i++) {
                data->mBuffers[i].mData = NULL;
                data->mBuffers[i].mDataByteSize = 0;
            }
        }
        data->mNumberBuffers = saved;
    }
    return result ?: kAudioUnitErr_CannotDoInCurrentContext;
}
static void SGStartInputTimer(SGAudioUnitState *state) {
    SGCancelInputTimer(state);
    SGUnitRecord *record = state.record;
    SGPCMFormat *format = atomic_load(&record->format);
    SGInputCallback *input = atomic_load(&record->callback);
    if (!state.inputEnabled || !format || !input || !input->value.inputProc || !atomic_load(&record->started)) return;
    UInt32 frames = MIN(512u, format->maximumFrames);
    uint64_t interval = (uint64_t)(NSEC_PER_SEC * frames / format->asbd.mSampleRate);
    unsigned generation = atomic_load(&record->generation);
    state.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, state.queue);
    dispatch_source_set_timer(state.timer, dispatch_time(DISPATCH_TIME_NOW, interval), interval, interval / 10);
    dispatch_source_set_event_handler(state.timer, ^{
        if (atomic_load(&record->generation) != generation || !SGAudioInputProtected() || !atomic_load(&record->started)) return;
        SGInputCallback *callback = atomic_load(&record->callback);
        if (!callback || !callback->value.inputProc) return;
        BOOL bridged = state.bridged && callback->blockRefCon;
        unsigned handlerSequence = bridged ? atomic_load(&record->bridgeHandlerSequence) : 0;
        if (bridged && handlerSequence != atomic_load(&record->bridgeInputSequence)) return;
        // This dispatch timer is not the native realtime render callback. Obtain
        // the copied setter argument from its live owner, never a borrowed refCon.
        __attribute__((objc_precise_lifetime)) id owner = bridged ? state.bridgeOwner : nil;
        __attribute__((objc_precise_lifetime)) AUInputHandler handler = bridged && owner ?
            objc_getAssociatedObject(owner, &SGBridgeInputHandlerKey) : nil;
        if (bridged && !handler) return;
        AudioTimeStamp stamp = {0};
        stamp.mSampleTime = state.sampleTime;
        stamp.mHostTime = mach_absolute_time();
        stamp.mFlags = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid;
        AudioUnitRenderActionFlags flags = kAudioUnitRenderAction_OutputIsSilence;
        state.sampleTime += frames;
        if (bridged) {
            if (handlerSequence != atomic_load(&record->bridgeHandlerSequence) ||
                handlerSequence != atomic_load(&record->bridgeInputSequence)) return;
            void *previous = pthread_getspecific(SGRenderCallbackKey);
            char active = 0;
            if (!previous) pthread_setspecific(SGRenderCallbackKey, &active);
            @try {
                handler(&flags, &stamp, frames, 1);
            } @finally {
                if (!previous) pthread_setspecific(SGRenderCallbackKey, NULL);
            }
        } else {
            callback->value.inputProc(callback->value.inputProcRefCon, &flags, &stamp, 1, frames, NULL);
        }
    });
    dispatch_resume(state.timer);
}
static OSStatus SGTrackUnit(AudioComponent component, AudioUnit unit, id bridgeOwner) {
    AudioComponentDescription description = {0};
    if (AudioComponentGetDescription(component, &description) || description.componentType != kAudioUnitType_Output ||
        (description.componentSubType != kAudioUnitSubType_RemoteIO && description.componentSubType != kAudioUnitSubType_VoiceProcessingIO)) return noErr;
    @synchronized (SGAudioStates) {
        SGAudioUnitState *existing = SGAudioStates[[NSValue valueWithPointer:unit]];
        if (existing) {
            // The bridge's native initializer can first reach the C creation hook.
            if (bridgeOwner && !existing.bridged) {
                existing.bridgeOwner = bridgeOwner;
                existing.bridged = YES;
            }
            return noErr;
        }
        SGUnitRecord *record = calloc(1, sizeof(*record));
        if (!record) return kAudio_MemFullError;
        atomic_store(&record->unit, unit);
        SGAudioUnitState *state = [SGAudioUnitState new];
        state.record = record;
        state.voiceProcessing = description.componentManufacturer == kAudioUnitManufacturer_Apple &&
            description.componentSubType == kAudioUnitSubType_VoiceProcessingIO;
        state.bridged = bridgeOwner != nil;
        state.bridgeOwner = bridgeOwner;
        state.control = [NSRecursiveLock new];
        state.queue = dispatch_queue_create("dev.torrekie.reverie.audio-input", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(state.queue, &SGInputQueueKey, record, NULL);
        atomic_store(&record->spoof, SGAudioInputProtected());
        UInt32 enabled = 0, size = sizeof(enabled);
        SGGetOriginal(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enabled, &size);
        state.inputEnabled = enabled != 0;
        atomic_store(&record->inputRequested, state.inputEnabled);
        enabled = 1; size = sizeof(enabled);
        SGGetOriginal(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &enabled, &size);
        state.outputEnabled = enabled != 0;
        record->next = atomic_load(&SGUnits);
        atomic_store(&SGUnits, record);
        SGAudioStates[[NSValue valueWithPointer:unit]] = state;
        if (atomic_load(&record->spoof)) {
            UInt32 disabled = 0;
            SGSetOriginal(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &disabled, sizeof(disabled));
        }
    }
    return noErr;
}
static OSStatus SGPrepareUnit(AudioUnit unit, SGAudioUnitState * __strong *state) {
    *state = SGUnitState(unit);
    if (*state || !unit || !atomic_load_explicit(&SGAudioControlTrackingReady, memory_order_acquire)) return noErr;
    AudioComponent component = AudioComponentInstanceGetComponent(unit);
    if (!component) return noErr;
    if (pthread_getspecific(SGRenderCallbackKey) || dispatch_get_specific(&SGInputQueueKey)) {
        // A first registration allocates state. Existing units keep their
        // control tryLock behavior, but a render callback cannot create it.
        AudioComponentDescription description = {0};
        if (AudioComponentGetDescription(component, &description) || description.componentType != kAudioUnitType_Output ||
            (description.componentSubType != kAudioUnitSubType_RemoteIO && description.componentSubType != kAudioUnitSubType_VoiceProcessingIO))
            return noErr;
        return kAudioUnitErr_CannotDoInCurrentContext;
    }
    OSStatus result = SGTrackUnit(component, unit, nil);
    if (!result) *state = SGUnitState(unit);
    return result;
}
static OSStatus SGNew(AudioComponent component, AudioComponentInstance *instance) {
    OSStatus result = SGNewOriginal(component, instance);
    if (result || !instance || !*instance) return result;
    result = SGTrackUnit(component, *instance, nil);
    if (result) { SGDisposeOriginal(*instance); *instance = NULL; }
    return result;
}
static OSStatus SGNativeInputCallback(void *context, AudioUnitRenderActionFlags *flags,
                                      const AudioTimeStamp *time, UInt32 bus, UInt32 frames, AudioBufferList *data) {
    if (SGAudioInputProtected()) return noErr;
    AURenderCallbackStruct callback = ((SGInputCallback *)context)->value;
    return SGDeliverRenderCallback(callback.inputProc, callback.inputProcRefCon, flags, time, bus, frames, data);
}
static OSStatus SGInstallNativeInputCallback(AudioUnit unit, SGInputCallback *callback) {
    AURenderCallbackStruct value = callback->value;
    if (value.inputProc) value = (AURenderCallbackStruct){SGNativeInputCallback, callback};
    return SGSetOriginal(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, callback->element, &value, sizeof(value));
}
static BOOL SGCanStoreInputCallback(AudioUnit unit, AudioUnitElement element, BOOL spoof) {
    if (!spoof || element == 0) return YES;
    UInt32 size = 0;
    Boolean writable = false;
    return SGPropertyInfo && !SGPropertyInfo(unit, kAudioOutputUnitProperty_SetInputCallback,
        kAudioUnitScope_Global, element, &size, &writable) && writable && size == sizeof(AURenderCallbackStruct);
}
static OSStatus SGSetControlled(SGAudioUnitState *state, AudioUnit unit, AudioUnitPropertyID property,
                                AudioUnitScope scope, AudioUnitElement element, const void *data, UInt32 size) {
    BOOL spoof = state && atomic_load(&state.record->spoof);
    if (state.voiceProcessing && property == SGVoiceIOSpeechActivityProperty &&
        scope == kAudioUnitScope_Global && element == 0 && data && size == sizeof(SGVoiceIOSpeechActivityListener)) {
        UInt32 propertySize = 0;
        Boolean writable = false;
        if (SGPropertyInfo && !SGPropertyInfo(unit, property, scope, element, &propertySize, &writable) &&
            writable && propertySize == size) {
            SGVoiceIOSpeechActivityListener listener = *(__unsafe_unretained SGVoiceIOSpeechActivityListener const *)data;
            if (listener) {
                SGVoiceIOSpeechActivityListener gated = ^(UInt32 event) {
                    if (!SGAudioInputProtected()) listener(event);
                };
                return SGSetOriginal(unit, property, scope, element, &gated, size);
            }
        }
    }
    if (state && property == kAudioOutputUnitProperty_SetInputCallback && scope == kAudioUnitScope_Global &&
        size == sizeof(AURenderCallbackStruct) && data && SGCanStoreInputCallback(unit, element, spoof)) {
        BOOL bridge = SGBridgeSetter && SGBridgeSetter->unit == unit;
        if (bridge) SGBridgeSetter->callbackSet = YES;
        SGInputCallback *callback = calloc(1, sizeof(*callback));
        if (!callback) return kAudio_MemFullError;
        callback->value = *(const AURenderCallbackStruct *)data;
        callback->element = element;
        callback->blockRefCon = bridge;
        OSStatus result = spoof ? noErr : SGInstallNativeInputCallback(unit, callback);
        if (result) { free(callback); return result; }
        // Older callback records remain alive while a render callback may reference them.
        callback->previous = state.callbacks;
        state.callbacks = callback;
        atomic_store(&state.record->callback, callback);
        if (spoof && !bridge) SGStartInputTimer(state);
        return noErr;
    }
    if (state && property == kAudioOutputUnitProperty_EnableIO && size == sizeof(UInt32) && data) {
        if (scope == kAudioUnitScope_Input && element == 1) {
            UInt32 actual = spoof ? 0 : *(const UInt32 *)data;
            OSStatus result = SGSetOriginal(unit, property, scope, element, &actual, size);
            if (!result) {
                state.inputEnabled = *(const UInt32 *)data != 0;
                atomic_store(&state.record->inputRequested, state.inputEnabled);
            }
            return result;
        }
        if (scope == kAudioUnitScope_Output && element == 0) {
            OSStatus result = SGSetOriginal(unit, property, scope, element, data, size);
            if (!result) state.outputEnabled = *(const UInt32 *)data != 0;
            return result;
        }
    }
    BOOL inputFormat = property == kAudioUnitProperty_StreamFormat && scope == kAudioUnitScope_Output && element == 1;
    BOOL maximumFrames = property == kAudioUnitProperty_MaximumFramesPerSlice && scope == kAudioUnitScope_Global;
    if (state.virtualInitialized && property == kAudioUnitProperty_StreamFormat)
        return kAudioUnitErr_Initialized;
    OSStatus result = SGSetOriginal(unit, property, scope, element, data, size);
    if (!result && state && (inputFormat || maximumFrames)) {
        if (inputFormat) SGCacheNativeInputBuffers(state.record, unit);
        SGCancelInputTimer(state);
        atomic_store(&state.record->format, NULL);
        if (state.inputEnabled && atomic_load(&state.record->initialized)) {
            OSStatus formatResult = SGCacheFormat(state);
            if (spoof) {
                result = formatResult;
                if (!result && atomic_load(&state.record->started)) SGStartInputTimer(state);
            }
        }
    }
    return result;
}
static OSStatus SGSet(AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope,
                       AudioUnitElement element, const void *data, UInt32 size) {
    SGAudioUnitState *state = nil;
    OSStatus preparation = SGPrepareUnit(unit, &state);
    if (preparation) return preparation;
    return SGControlUnit(state, ^{ return SGSetControlled(state, unit, property, scope, element, data, size); });
}
static OSStatus SGGet(AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope,
                       AudioUnitElement element, void *data, UInt32 *size) {
    SGUnitRecord *record = SGFindUnit(unit);
    BOOL spoof = record && atomic_load(&record->spoof);
    BOOL inputCallback = record && property == kAudioOutputUnitProperty_SetInputCallback &&
        scope == kAudioUnitScope_Global && data && size && *size >= sizeof(AURenderCallbackStruct);
    SGInputCallback *stored = spoof && inputCallback ? atomic_load(&record->callback) : NULL;
    if (stored && (element == 0 || element == stored->element)) {
        *(AURenderCallbackStruct *)data = stored->value;
        *size = sizeof(stored->value);
        return noErr;
    }
    if (spoof && data && size && *size >= sizeof(UInt32)) {
        if (property == kAudioOutputUnitProperty_EnableIO && scope == kAudioUnitScope_Input && element == 1) {
            *(UInt32 *)data = atomic_load(&record->inputRequested); *size = sizeof(UInt32); return noErr;
        }
        if (property == kAudioOutputUnitProperty_IsRunning && atomic_load(&record->inputRequested)) {
            *(UInt32 *)data = atomic_load(&record->started); *size = sizeof(UInt32); return noErr;
        }
    }
    OSStatus result = SGGetOriginal(unit, property, scope, element, data, size);
    if (!result && inputCallback && *size == sizeof(AURenderCallbackStruct)) {
        AURenderCallbackStruct *callback = data;
        // Native RemoteIO and VoiceProcessingIO expose a single Global input
        // callback. Honor aliases the native getter actually accepts.
        if (stored) *callback = stored->value;
        else if (callback->inputProc == SGNativeInputCallback) *callback = ((SGInputCallback *)callback->inputProcRefCon)->value;
    }
    return result;
}
static OSStatus SGInitializeControlled(SGAudioUnitState *state, AudioUnit unit) {
    if (state.virtualInitialized) return noErr;
    if (state && state.inputEnabled && atomic_load(&state.record->spoof) && !atomic_load(&state.record->initialized)) {
        UInt32 disabled = 0;
        OSStatus result = SGSetOriginal(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &disabled, sizeof(disabled));
        if (result) return result;
        result = SGCacheFormat(state);
        if (result) return result;
        if (!state.outputEnabled) {
            // RemoteIO rejects native initialization with both directions
            // disabled. This input-only unit has no native stream to start.
            state.virtualInitialized = YES;
            atomic_store(&state.record->initialized, true);
            return noErr;
        }
    }
    OSStatus result = SGInitializeOriginal(unit);
    if (state && !result) {
        SGCacheNativeInputBuffers(state.record, unit);
        if (state.inputEnabled) SGCacheFormat(state);
        atomic_store(&state.record->initialized, true);
    }
    return result;
}
static OSStatus SGUninitializeControlled(SGAudioUnitState *state, AudioUnit unit) {
    OSStatus result = state.virtualInitialized ? noErr : SGUninitializeOriginal(unit);
    if (state && !result) {
        atomic_store(&state.record->started, false);
        SGCancelInputTimer(state);
        state.virtualInitialized = NO;
        atomic_store(&state.record->initialized, false);
    }
    return result;
}
static OSStatus SGStartControlled(SGAudioUnitState *state, AudioUnit unit) {
    if (!state || !atomic_load(&state.record->spoof)) {
        OSStatus result = SGStartOriginal(unit);
        if (!result && state) atomic_store(&state.record->started, true);
        return result;
    }
    if (!atomic_load(&state.record->initialized)) return kAudioUnitErr_Uninitialized;
    if (state.outputEnabled && state.virtualInitialized) {
        OSStatus result = SGInitializeOriginal(unit);
        if (result) return result;
        state.virtualInitialized = NO;
    }
    OSStatus result = state.outputEnabled ? SGStartOriginal(unit) : noErr;
    if (result) return result;
    atomic_store(&state.record->started, true);
    SGStartInputTimer(state);
    return noErr;
}
static OSStatus SGStopControlled(SGAudioUnitState *state, AudioUnit unit) {
    OSStatus result = state.virtualInitialized ? noErr : SGStopOriginal(unit);
    if (state && !result) {
        atomic_store(&state.record->started, false);
        SGCancelInputTimer(state);
    }
    return result;
}
static OSStatus SGApplyUnitPolicy(SGAudioUnitState *state, AudioUnit unit, bool spoof) {
    if (atomic_load(&state.record->spoof) == spoof) return noErr;
    if (!state.inputEnabled && !state.virtualInitialized) {
        // A virtual registration can precede EnableIO. Restore it even when
        // this transition has no native input stream to reconfigure.
        SGInputCallback *callback = !spoof ? atomic_load(&state.record->callback) : NULL;
        if (callback) {
            OSStatus result = SGInstallNativeInputCallback(unit, callback);
            if (result) return result;
        }
        atomic_store(&state.record->spoof, spoof);
        return noErr;
    }
    BOOL started = atomic_load(&state.record->started);
    BOOL initialized = atomic_load(&state.record->initialized);
    OSStatus result = started ? SGStopControlled(state, unit) : noErr;
    if (!result && initialized) result = SGUninitializeControlled(state, unit);
    UInt32 input = !spoof && state.inputEnabled;
    if (!result) result = SGSetOriginal(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &input, sizeof(input));
    if (!result && !spoof) {
        SGInputCallback *callback = atomic_load(&state.record->callback);
        if (callback) result = SGInstallNativeInputCallback(unit, callback);
    }
    if (result) return result;
    atomic_store(&state.record->spoof, spoof);
    if (initialized) result = SGInitializeControlled(state, unit);
    if (!result && started) result = SGStartControlled(state, unit);
    return result;
}
static void SGScheduleUnitPolicy(SGAudioUnitState *state) {
    SGUnitRecord *record = state.record;
    if (!atomic_load(&record->unit) || atomic_exchange(&record->policyQueued, true)) return;
    dispatch_async(state.queue, ^{
        atomic_store(&record->policyQueued, false);
        __attribute__((objc_precise_lifetime)) id owner = state.bridgeOwner;
        if (state.bridged && !owner) return;
        // An app control call can be draining this queue. If it holds the
        // lock, its completion schedules another pass after releasing it.
        if (![state.control tryLock]) return;
        AudioUnit unit = atomic_load(&record->unit);
        OSStatus result = unit ? SGApplyUnitPolicy(state, unit, SGAudioInputProtected()) : noErr;
        [state.control unlock];
        if (result) SGRegisterModule(@"microphone", @"restartRequired", @[@"Audio Unit could not resume after its input setting changed"]);
    });
}

static OSStatus SGInitialize(AudioUnit unit) {
    SGAudioUnitState *state = nil;
    OSStatus preparation = SGPrepareUnit(unit, &state);
    if (preparation) return preparation;
    return SGControlUnit(state, ^{
        if (state && !atomic_load(&state.record->initialized)) {
            OSStatus result = SGApplyUnitPolicy(state, unit, SGAudioInputProtected());
            if (result) return result;
        }
        return SGInitializeControlled(state, unit);
    });
}
static OSStatus SGUninitialize(AudioUnit unit) {
    SGAudioUnitState *state = SGUnitState(unit);
    return SGControlUnit(state, ^{ return SGUninitializeControlled(state, unit); });
}
static OSStatus SGStart(AudioUnit unit) {
    SGAudioUnitState *state = nil;
    OSStatus preparation = SGPrepareUnit(unit, &state);
    if (preparation) return preparation;
    return SGControlUnit(state, ^{
        if (state && !atomic_load(&state.record->started)) {
            // An explicit restart may beat the asynchronous rule observer in
            // either direction. Restore the actual input before starting.
            OSStatus result = SGApplyUnitPolicy(state, unit, SGAudioInputProtected());
            if (result) return result;
        }
        return SGStartControlled(state, unit);
    });
}
static OSStatus SGStop(AudioUnit unit) {
    SGAudioUnitState *state = SGUnitState(unit);
    return SGControlUnit(state, ^{ return SGStopControlled(state, unit); });
}
static OSStatus SGDisposeControlled(SGAudioUnitState *state, AudioComponentInstance unit) {
    if (state) {
        @synchronized (state) {
            if (state.disposing) return kAudioUnitErr_CannotDoInCurrentContext;
            state.disposing = YES;
        }
        SGCancelInputTimer(state);
    }
    OSStatus result = SGDisposeOriginal(unit);
    if (!result && state) {
        atomic_store(&state.record->unit, NULL);
        atomic_store(&state.record->started, false);
        SGRetireRenderNotifiers(state);
        atomic_store(&state.record->format, NULL);
        SGPCMFormat *format = state.formats;
        while (format) {
            SGPCMFormat *previous = format->previous;
            free(format->storage);
            free(format);
            format = previous;
        }
        state.formats = NULL;
        atomic_store(&state.record->callback, NULL);
        SGInputCallback *callback = state.callbacks;
        state.callbacks = NULL;
        while (callback) { SGInputCallback *previous = callback->previous; free(callback); callback = previous; }
        @synchronized (SGAudioStates) { [SGAudioStates removeObjectForKey:[NSValue valueWithPointer:unit]]; }
        // Keep the small tombstone linked: other units' realtime lookups use this list.
    } else if (state) {
        @synchronized (state) { state.disposing = NO; }
        if (atomic_load(&state.record->spoof)) SGStartInputTimer(state);
    }
    return result;
}
static OSStatus SGDispose(AudioComponentInstance unit) {
    SGAudioUnitState *state = SGUnitState(unit);
    return SGControlUnit(state, ^{ return SGDisposeControlled(state, unit); });
}

static id SGBridgeInit(id self __attribute__((ns_consumed)), SEL selector, AudioComponentDescription description,
                       AudioComponentInstantiationOptions options, NSError **error) __attribute__((ns_returns_retained));
static id SGBridgeInit(id self __attribute__((ns_consumed)), SEL selector, AudioComponentDescription description,
                       AudioComponentInstantiationOptions options, NSError **error) {
    SGBridgeInitFunction original = (SGBridgeInitFunction)atomic_load_explicit(&SGBridgeInitPredecessor, memory_order_acquire);
    id object = original(self, selector, description, options, error);
    if (object && object_getClass(object) == SGBridgeClass) {
        AudioUnit unit = SGBridgeAudioUnit(object, sel_registerName("audioUnit"));
        OSStatus result = SGTrackUnit(AudioComponentInstanceGetComponent(unit), unit, object);
        if (result) {
            if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:result userInfo:nil];
            return nil;
        }
    }
    return object;
}

static void SGBridgeSetInput(id self, SEL selector, AUInputHandler handler) {
    __typeof__(&SGBridgeSetInput) original = (__typeof__(&SGBridgeSetInput))
        atomic_load_explicit(&SGBridgeSetInputPredecessor, memory_order_acquire);
    AudioUnit unit = SGBridgeAudioUnit(self, sel_registerName("audioUnit"));
    // An output unit can predate our initializer hook. If the C setter
    // registers it first, that registration has no owner or copied block.
    BOOL bindOwner = handler && object_getClass(self) == SGBridgeClass;
    SGAudioUnitState *state = nil;
    if (bindOwner) SGPrepareUnit(unit, &state);
    else state = SGUnitState(unit);
    if (!state) { original(self, selector, handler); return; }
    unsigned sequence = atomic_fetch_add(&state.record->bridgeInputSequence, 1) + 1;
    OSStatus (^setHandler)(void) = ^{
        if (sequence != atomic_load(&state.record->bridgeInputSequence)) return noErr;
        SGCancelInputTimer(state);
        if (bindOwner && !state.bridged) {
            state.bridgeOwner = self;
            state.bridged = YES;
        }
        // A public handler replacement can release the previous block. Drain its
        // delivery and retire the current registration before entering the setter.
        SGInputCallback *before = atomic_exchange(&state.record->callback, NULL);
        SGBridgeSetterContext context = {unit, NO};
        SGBridgeSetterContext *previous = SGBridgeSetter;
        SGBridgeSetter = &context;
        @try {
            original(self, selector, handler);
            // Preserve the previous association on an exception or when a newer
            // setter superseded this call. A nil accepted handler clears it.
            if (sequence == atomic_load(&state.record->bridgeInputSequence)) {
                objc_setAssociatedObject(self, &SGBridgeInputHandlerKey, handler, OBJC_ASSOCIATION_COPY_NONATOMIC);
                // Releasing the previous association may reenter a newer setter.
                if (sequence == atomic_load(&state.record->bridgeInputSequence))
                    atomic_store(&state.record->bridgeHandlerSequence, sequence);
            }
        } @finally {
            SGBridgeSetter = previous;
            // Without a C registration change, keep its existing marker. A C
            // setter failure must not resurrect a retired registration.
            if (!context.callbackSet) atomic_store(&state.record->callback, before);
            if (atomic_load(&state.record->spoof)) SGStartInputTimer(state);
        }
        return noErr;
    };
    if (SGControlUnit(state, setHandler) == kAudioUnitErr_CannotDoInCurrentContext) {
        // This setter has no status return. Apply a callback's contended
        // request after the active control, unless a newer setter superseded it.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ SGControlUnit(state, setHandler); });
    }
}

static void SGBridgeDealloc(__unsafe_unretained id self, SEL selector) {
    __typeof__(&SGBridgeDealloc) original = (__typeof__(&SGBridgeDealloc))
        atomic_load_explicit(&SGBridgeDeallocPredecessor, memory_order_acquire);
    AudioUnit unit = SGBridgeAudioUnit(self, sel_registerName("audioUnit"));
    SGAudioUnitState *state = SGUnitState(unit);
    if (!state) { original(self, selector); return; }
    [state.control lock];
    SGUnitRecord *previous = SGDeallocatingBridge;
    SGDeallocatingBridge = state.record;
    @try {
        SGCancelInputTimer(state);
        atomic_store(&state.record->callback, NULL);
        original(self, selector);
    } @finally {
        SGDeallocatingBridge = previous;
        [state.control unlock];
    }
}

static const void *SGBridgeMethodImage(IMP implementation) {
    const void *address = (const void *)implementation;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    return dladdr(address, &image) && image.dli_fname && !strcmp(image.dli_fname, SGBridgeFrameworkPath) ?
        image.dli_fbase : NULL;
}

static Method SGBridgeMethod(Class cls, SEL selector, const char *result, NSUInteger count, const char **arguments, const void *image) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || SGBridgeMethodImage(method_getImplementation(method)) != image) return NULL;
    Class owner = cls;
    while (class_getSuperclass(owner) && method == class_getInstanceMethod(class_getSuperclass(owner), selector))
        owner = class_getSuperclass(owner);
    const char *path = class_getImageName(owner);
    if (!path || strcmp(path, SGBridgeFrameworkPath)) return NULL;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (signature.numberOfArguments != count + 2) return NULL;
    const char *actual = signature.methodReturnType;
    if (!strcmp(result, @encode(id)) ? (actual[0] != '@' || actual[1] == '?') : strcmp(actual, result)) return NULL;
    if (strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) || strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NULL;
    for (NSUInteger i = 0; i < count; i++) if (strcmp([signature getArgumentTypeAtIndex:i + 2], arguments[i])) return NULL;
    return method;
}

static BOOL SGInstallBridgeMethod(Method method, IMP replacement, _Atomic(IMP) *predecessor) {
    // The bridge can receive a message before the backend returns the original IMP.
    atomic_store_explicit(predecessor, method_getImplementation(method), memory_order_release);
    IMP original = NULL;
    if (!SGInstallInstanceHook(SGBridgeClass, method_getName(method), replacement, &original)) return NO;
    atomic_store_explicit(predecessor, original, memory_order_release);
    return YES;
}

static void SGInstallBridgeHooks(void) {
    Class cls = NSClassFromString(@"AUHALOutputUnit"), bridge = NSClassFromString(@"AUAudioUnitV2Bridge");
    Class unit = NSClassFromString(@"AUAudioUnit");
    if (!cls || !bridge || !unit || class_getSuperclass(cls) != bridge || class_getSuperclass(bridge) != unit) {
        SGRegisterModule(@"microphoneAudioUnit", @"unavailable", @[@"AUAudioUnit bridge class hierarchy unavailable"]); return;
    }
    Class requiredClasses[] = {cls, bridge, unit};
    for (NSUInteger i = 0; i < sizeof(requiredClasses) / sizeof(requiredClasses[0]); i++) {
        const char *path = class_getImageName(requiredClasses[i]);
        if (!path || strcmp(path, SGBridgeFrameworkPath)) {
            SGRegisterModule(@"microphoneAudioUnit", @"unavailable", @[@"AUAudioUnit bridge class is not owned by the system AudioToolboxCore image"]); return;
        }
    }
    SEL initialize = @selector(initWithComponentDescription:options:error:), getter = sel_registerName("audioUnit");
    Method initial = class_getInstanceMethod(cls, initialize);
    const void *image = initial ? SGBridgeMethodImage(method_getImplementation(initial)) : NULL;
    const char *initArguments[] = {@encode(AudioComponentDescription), @encode(AudioComponentInstantiationOptions), @encode(NSError * __autoreleasing *)};
    const char *inputArguments[] = {@encode(AUInputHandler)};
    Method audioUnit = image ? SGBridgeMethod(bridge, getter, @encode(AudioUnit), 0, NULL, image) : NULL;
    Method setter = image ? SGBridgeMethod(cls, @selector(setInputHandler:), @encode(void), 1, inputArguments, image) : NULL;
    Method cleanup = image ? SGBridgeMethod(cls, sel_registerName("dealloc"), @encode(void), 0, NULL, image) : NULL;
    if (!audioUnit || !setter || !cleanup || !SGBridgeMethod(cls, initialize, @encode(id), 3, initArguments, image) ||
        !SGBridgeMethod(bridge, initialize, @encode(id), 3, initArguments, image)) {
        SGRegisterModule(@"microphoneAudioUnit", @"unavailable", @[@"AUAudioUnit bridge system ownership or complete method ABI does not match"]); return;
    }
    SGBridgeClass = cls;
    SGBridgeAudioUnit = (AudioUnit (*)(id, SEL))method_getImplementation(audioUnit);
    // Public V2Bridge.audioUnit identifies the wrapped unit. The setter argument
    // supplies AUInputHandler's complete SDK block contract even without a getter.
    BOOL inputInstalled = SGInstallBridgeMethod(setter, (IMP)SGBridgeSetInput, &SGBridgeSetInputPredecessor);
    BOOL cleanupInstalled = SGInstallBridgeMethod(cleanup, (IMP)SGBridgeDealloc, &SGBridgeDeallocPredecessor);
    // Publish tracking only after handler replacement and destruction are covered.
    BOOL installed = inputInstalled && cleanupInstalled &&
        SGInstallBridgeMethod(initial, (IMP)SGBridgeInit, &SGBridgeInitPredecessor);
    SGRegisterModule(@"microphoneAudioUnit", installed ? @"partial" : @"unavailable",
                     @[@"System AUHALOutputUnit RemoteIO/VoiceProcessingIO creation, input handler replacement and destruction",
                       @"Reuses C input-bus PCM silence, resource allocation, render and hardware start/stop hooks",
                       @"Other classes, subclasses, Audio Unit types and internal direct calls remain unverified"]);
}

void SGInstallAudioHooks(void) {
    SGAudioStates = [NSMutableDictionary new];
    SGPropertyInfo = dlsym(RTLD_DEFAULT, "AudioUnitGetPropertyInfo");
    atomic_store(&SGAudioSpoof, SGCurrentMode(@"microphone") == SGModeSpoof);
    NSArray *symbols = @[@"AudioComponentInstanceNew", @"AudioComponentInstanceDispose", @"AudioUnitSetProperty", @"AudioUnitGetProperty", @"AudioUnitInitialize", @"AudioUnitUninitialize", @"AudioOutputUnitStart", @"AudioOutputUnitStop", @"AudioUnitRender"];
    for (NSString *symbol in symbols) if (!dlsym(RTLD_DEFAULT, symbol.UTF8String)) {
        SGRegisterModule(@"microphone", @"unavailable", @[]);
        SGRegisterModule(@"microphoneAudioUnit", @"unavailable", @[@"Required C Audio Unit symbol unavailable"]); return;
    }
    if (pthread_key_create(&SGRenderCallbackKey, NULL)) {
        SGRegisterModule(@"microphone", @"unavailable", @[@"Could not reserve Audio Unit callback thread state"]);
        SGRegisterModule(@"microphoneAudioUnit", @"unavailable", @[@"Could not reserve Audio Unit callback thread state"]);
        return;
    }
    SGInstallFunctionHook("AudioComponentInstanceDispose", (void *)SGDispose, (void **)&SGDisposeOriginal);
    SGInstallFunctionHook("AudioUnitSetProperty", (void *)SGSet, (void **)&SGSetOriginal);
    SGInstallFunctionHook("AudioUnitGetProperty", (void *)SGGet, (void **)&SGGetOriginal);
    SGInstallFunctionHook("AudioUnitInitialize", (void *)SGInitialize, (void **)&SGInitializeOriginal);
    SGInstallFunctionHook("AudioUnitUninitialize", (void *)SGUninitialize, (void **)&SGUninitializeOriginal);
    SGInstallFunctionHook("AudioOutputUnitStart", (void *)SGStart, (void **)&SGStartOriginal);
    SGInstallFunctionHook("AudioOutputUnitStop", (void *)SGStop, (void **)&SGStopOriginal);
    SGInstallFunctionHook("AudioUnitRender", (void *)SGRender, (void **)&SGRenderOriginal);
    if (!SGDisposeOriginal || !SGSetOriginal || !SGGetOriginal || !SGInitializeOriginal || !SGUninitializeOriginal ||
        !SGStartOriginal || !SGStopOriginal || !SGRenderOriginal) {
        SGRegisterModule(@"microphone", @"unavailable", @[@"Required C Audio Unit hooks could not be installed"]);
        SGRegisterModule(@"microphoneAudioUnit", @"unavailable", @[@"Required C Audio Unit hooks could not be installed"]); return;
    }
    // Control hooks are installed individually; they must not register a unit
    // until every original function used by tracking and control is available.
    atomic_store_explicit(&SGAudioControlTrackingReady, true, memory_order_release);
    // Publish factory tracking after every helper trampoline needed by new units exists.
    SGInstallFunctionHook("AudioComponentInstanceNew", (void *)SGNew, (void **)&SGNewOriginal);
    if (dlsym(RTLD_DEFAULT, "AudioUnitAddRenderNotify") && dlsym(RTLD_DEFAULT, "AudioUnitRemoveRenderNotify") &&
        SGInstallFunctionHook("AudioUnitRemoveRenderNotify", (void *)SGRemoveRenderNotify, (void **)&SGRemoveRenderNotifyOriginal))
        SGInstallFunctionHook("AudioUnitAddRenderNotify", (void *)SGAddRenderNotify, (void **)&SGAddRenderNotifyOriginal);
    SGInstallBridgeHooks();
    NSMutableArray<NSString *> *entries = [NSMutableArray new];
    [entries addObject:@"RemoteIO/VoiceProcessingIO input bus 1, PCM render and input callbacks"];
    [entries addObject:@"Untracked input units are registered before property changes, initialization and start"];
    if (SGNewOriginal) [entries addObject:@"AudioComponentInstanceNew synchronous creation"];
    if (SGAddRenderNotifyOriginal) {
        [entries addObject:@"Untracked input units are registered before the first render notification"];
        [entries addObject:@"Native input render notifications are withheld while silent"];
    }
    if (SGPropertyInfo)
        [entries addObject:@"VoiceProcessingIO speech listeners are protected when the unit confirms the writable property"];
    SGRegisterModule(@"microphone", entries.count ? @"partial" : @"unavailable", entries);
    [NSNotificationCenter.defaultCenter addObserverForName:@"SGConfigurationDidChange" object:nil queue:nil usingBlock:^(NSNotification *note) {
        BOOL spoof = SGCurrentMode(@"microphone") == SGModeSpoof;
        if (spoof == atomic_exchange(&SGAudioSpoof, spoof)) return;
        NSArray *states;
        @synchronized (SGAudioStates) { states = SGAudioStates.allValues; }
        for (SGAudioUnitState *state in states) SGScheduleUnitPolicy(state);
    }];
}
