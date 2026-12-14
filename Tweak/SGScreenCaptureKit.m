#import "SGRuntime.h"
#import "SGFrameworkHooks.h"
#import "SGAudioSample.h"
#import <CoreMedia/CoreMedia.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdatomic.h>
#import <string.h>

// ScreenCaptureKit is discovered at runtime. The iPhoneOS SDK used for the
// current build predates its iOS surface, so this file deliberately carries
// no framework header or link dependency.
static const NSInteger SGScreenCaptureMicrophoneType = 2;
static const void *SGScreenCaptureOutputMapKey = &SGScreenCaptureOutputMapKey;

typedef BOOL (*SGScreenCaptureAddOutputIMP)(id, SEL, id, NSInteger, dispatch_queue_t, NSError **);
typedef BOOL (*SGScreenCaptureRemoveOutputIMP)(id, SEL, id, NSInteger, NSError **);
typedef id (*SGScreenCaptureInitIMP)(id __attribute__((ns_consumed)), SEL, id, id, id)
    __attribute__((ns_returns_retained));
typedef void (*SGScreenCaptureUpdateConfigurationIMP)(id, SEL, id, void (^)(NSError *));
typedef void (*SGScreenCaptureStartIMP)(id, SEL, void (^)(NSError *));
typedef void (*SGScreenCaptureSubmitIMP)(id, SEL, NSString *, NSDictionary *, NSDictionary *, NSString *,
                                         NSDictionary *, NSString *, void (^)(NSError *));
typedef BOOL (*SGScreenCaptureMicrophoneGetter)(id, SEL);
typedef void (*SGScreenCaptureMicrophoneSetter)(id, SEL, BOOL);
typedef BOOL (*SGScreenCaptureFileOutputIMP)(id, SEL, id, NSError **);
typedef void (*SGScreenCaptureExportIMP)(id, SEL, NSURL *, NSTimeInterval, void (^)(NSError *));

static _Atomic(IMP) SGScreenCaptureAddOutputOriginal, SGScreenCaptureRemoveOutputOriginal;
static _Atomic(IMP) SGScreenCaptureInitOriginal, SGScreenCaptureUpdateConfigurationOriginal;
static _Atomic(IMP) SGScreenCaptureStartOriginal, SGScreenCaptureStopOriginal;
static _Atomic(IMP) SGScreenCaptureSerializeOriginal, SGScreenCaptureSubmitOriginal;
static BOOL SGScreenCaptureSerializeReady;
static SGScreenCaptureStreamConfigIMP SGScreenCaptureStreamConfiguration;
static _Atomic(IMP) SGScreenCaptureMicrophoneOriginal, SGScreenCaptureSetMicrophoneOriginal;
static _Atomic(IMP) SGScreenCaptureAddRecordingOriginal, SGScreenCaptureRemoveRecordingOriginal;
static _Atomic(IMP) SGScreenCaptureAddClipOriginal, SGScreenCaptureRemoveClipOriginal;
static _Atomic(IMP) SGScreenCaptureExportOriginal;
static atomic_bool SGScreenCaptureReady;
static atomic_bool SGScreenCaptureConfigurationReady;
static atomic_bool SGScreenCaptureFilesReady;
typedef NS_ENUM(int, SGScreenCaptureExportHookState) {
    SGScreenCaptureExportWaiting, SGScreenCaptureExportInstalled, SGScreenCaptureExportFailed
};
static atomic_int SGScreenCaptureExportHook;
static NSString *const SGScreenCaptureModule = @"microphoneScreenCaptureKit";

static BOOL SGScreenCaptureInstallPublishedHook(__unsafe_unretained Class cls, const char *name,
                                                IMP replacement, _Atomic(IMP) *slot) {
    SEL selector = sel_registerName(name);
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;
    IMP current = method_getImplementation(method);
    if (!current || current == replacement) return NO;
    // The replacement can receive calls before the backend writes its predecessor.
    atomic_store_explicit(slot, current, memory_order_release);
    IMP predecessor = NULL;
    if (!SGInstallInstanceHook(cls, selector, replacement, &predecessor)) return NO;
    atomic_store_explicit(slot, predecessor, memory_order_release);
    return YES;
}

static SGMode SGScreenCaptureMode(void) {
    return SGCurrentMode(@"microphone");
}

typedef NS_ENUM(NSUInteger, SGScreenCaptureMicrophoneState) {
    SGScreenCaptureMicrophoneUnknown, SGScreenCaptureMicrophoneOff, SGScreenCaptureMicrophoneOn
};

@interface SGScreenCaptureStartRequest : NSObject
@property(atomic) SGScreenCaptureMicrophoneState microphone;
@property(nonatomic) BOOL protectedDuringStart;
@end
@implementation SGScreenCaptureStartRequest
@end

// Keep the serializer result only until this synchronous start unwinds.
// Neither the properties nor the stream identity escape to an async reply.
typedef struct {
    __unsafe_unretained id stream;
    __strong id configuration;
    __strong NSDictionary *properties;
    __strong SGScreenCaptureStartRequest *request;
    BOOL serializing;
    unsigned serializations, reads, submissions;
    SGScreenCaptureMicrophoneState initial, read, encoded;
} SGScreenCaptureSubmission;
static _Thread_local SGScreenCaptureSubmission *SGScreenCaptureCurrentSubmission;

static void SGScreenCaptureSetMicrophone(id configuration, SEL selector, BOOL enabled) {
    if (atomic_load_explicit(&SGScreenCaptureConfigurationReady, memory_order_acquire) &&
        SGScreenCaptureMode() != SGModeNative) enabled = NO;
    SGScreenCaptureMicrophoneSetter original = (SGScreenCaptureMicrophoneSetter)
        atomic_load_explicit(&SGScreenCaptureSetMicrophoneOriginal, memory_order_acquire);
    original(configuration, selector, enabled);
}

static BOOL SGScreenCaptureMicrophone(id configuration, SEL selector) {
    BOOL ready = atomic_load_explicit(&SGScreenCaptureConfigurationReady, memory_order_acquire);
    SGScreenCaptureMicrophoneGetter original = (SGScreenCaptureMicrophoneGetter)
        atomic_load_explicit(&SGScreenCaptureMicrophoneOriginal, memory_order_acquire);
    if (!ready) return original(configuration, selector);
    BOOL enabled = SGScreenCaptureMode() != SGModeUnavailable && original(configuration, selector) &&
        SGScreenCaptureMode() != SGModeUnavailable;
    SGScreenCaptureSubmission *scope = SGScreenCaptureCurrentSubmission;
    if (scope && scope->serializing) {
        scope->reads++;
        if (scope->configuration == configuration)
            scope->read = enabled ? SGScreenCaptureMicrophoneOn : SGScreenCaptureMicrophoneOff;
    }
    return enabled;
}

@interface SGScreenCaptureOutputProxy : NSObject
@property(nonatomic, strong) id target;
@property(atomic, getter=isRetired) BOOL retired;
- (void)stream:(id)stream didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer ofType:(NSInteger)type;
@end

@implementation SGScreenCaptureOutputProxy

- (BOOL)respondsToSelector:(SEL)selector {
    if (selector == @selector(stream:didOutputSampleBuffer:ofType:))
        return [self.target respondsToSelector:selector];
    return [super respondsToSelector:selector] || [self.target respondsToSelector:selector];
}

- (BOOL)conformsToProtocol:(Protocol *)protocol {
    const char *name = protocol ? protocol_getName(protocol) : NULL;
    if (name && !strcmp(name, "SCStreamOutput")) return YES;
    return [super conformsToProtocol:protocol] || [self.target conformsToProtocol:protocol];
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector {
    return [super methodSignatureForSelector:selector] ?: [self.target methodSignatureForSelector:selector];
}

- (void)forwardInvocation:(NSInvocation *)invocation {
    if ([self.target respondsToSelector:invocation.selector]) {
        [invocation invokeWithTarget:self.target];
        return;
    }
    [self doesNotRecognizeSelector:invocation.selector];
}

- (void)stream:(id)stream didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer ofType:(NSInteger)type {
    if (self.isRetired) return;
    SGMode mode = SGScreenCaptureMode();
    if (mode != SGModeNative && (type != SGScreenCaptureMicrophoneType || mode == SGModeUnavailable)) return;
    id target = self.target;
    if (![target respondsToSelector:_cmd]) return;
    // The output can be removed during the capability lookup or while reading the rule.
    SGMode current = SGScreenCaptureMode();
    if (self.isRetired) return;
    void (*send)(id, SEL, id, CMSampleBufferRef, NSInteger) =
        (void (*)(id, SEL, id, CMSampleBufferRef, NSInteger))objc_msgSend;
    if (mode == SGModeNative && current == SGModeNative) {
        send(target, _cmd, stream, sampleBuffer, type);
        return;
    }
    if (type != SGScreenCaptureMicrophoneType || current == SGModeUnavailable) return;
    CMSampleBufferRef silence = SGCreateSilentPCMSample(sampleBuffer);
    if (!silence) return;
    @try {
        if (SGScreenCaptureMode() != SGModeUnavailable && !self.isRetired) send(target, _cmd, stream, silence, type);
    } @finally {
        CFRelease(silence);
    }
}

@end

static NSMapTable<id, SGScreenCaptureOutputProxy *> *SGScreenCaptureOutputMap(id stream) {
    @synchronized (stream) {
        NSMapTable *map = objc_getAssociatedObject(stream, SGScreenCaptureOutputMapKey);
        if (!map) {
            map = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsStrongMemory | NSPointerFunctionsObjectPointerPersonality
                                       valueOptions:NSPointerFunctionsStrongMemory];
            objc_setAssociatedObject(stream, SGScreenCaptureOutputMapKey, map, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return map;
    }
}

static BOOL SGScreenCaptureAddOutput(id stream, SEL selector, id output, NSInteger type,
                                     dispatch_queue_t queue, NSError **error) {
    BOOL ready = atomic_load_explicit(&SGScreenCaptureReady, memory_order_acquire);
    SGScreenCaptureAddOutputIMP original = (SGScreenCaptureAddOutputIMP)
        atomic_load_explicit(&SGScreenCaptureAddOutputOriginal, memory_order_acquire);
    if (type != SGScreenCaptureMicrophoneType || !output || !ready)
        return original(stream, selector, output, type, queue, error);

    // Keep every microphone output behind a policy-aware proxy from its first
    // registration. This also protects an output that was added while the
    // rule was native and changed to protected later.
    NSMapTable<id, SGScreenCaptureOutputProxy *> *map = SGScreenCaptureOutputMap(stream);
    @synchronized (map) {
        SGScreenCaptureOutputProxy *proxy = [map objectForKey:output];
        if (proxy) return original(stream, selector, proxy, type, queue, error);

        proxy = [SGScreenCaptureOutputProxy new];
        proxy.target = output;
        BOOL added = original(stream, selector, proxy, type, queue, error);
        if (added) [map setObject:proxy forKey:output];
        return added;
    }
}

static BOOL SGScreenCaptureRemoveOutput(id stream, SEL selector, id output, NSInteger type, NSError **error) {
    BOOL ready = atomic_load_explicit(&SGScreenCaptureReady, memory_order_acquire);
    SGScreenCaptureRemoveOutputIMP original = (SGScreenCaptureRemoveOutputIMP)
        atomic_load_explicit(&SGScreenCaptureRemoveOutputOriginal, memory_order_acquire);
    if (type != SGScreenCaptureMicrophoneType || !output || !ready)
        return original(stream, selector, output, type, error);

    NSMapTable<id, SGScreenCaptureOutputProxy *> *map = SGScreenCaptureOutputMap(stream);
    @synchronized (map) {
        SGScreenCaptureOutputProxy *proxy = [map objectForKey:output];
        BOOL removed = original(stream, selector, proxy ?: output, type, error);
        if (removed && proxy) {
            proxy.retired = YES;
            if ([map objectForKey:output] == proxy) [map removeObjectForKey:output];
        }
        return removed;
    }
}

static BOOL SGScreenCaptureShouldCloseConfigurationMicrophone(void) {
    return atomic_load_explicit(&SGScreenCaptureConfigurationReady, memory_order_acquire) &&
        SGScreenCaptureMode() != SGModeNative;
}

static const SGScreenCaptureSupport *SGScreenCaptureInspect(void);
static void SGScreenCaptureReport(const SGScreenCaptureSupport *capabilities, __unsafe_unretained Class finishedClass,
                                  BOOL installedInit, BOOL installedUpdate, BOOL installedStart);

static BOOL SGScreenCaptureIsConfiguration(id configuration) {
    __unsafe_unretained Class configurationClass = SGScreenCaptureInspect()->configuration;
    for (__unsafe_unretained Class cls = object_getClass(configuration); cls; cls = class_getSuperclass(cls)) {
        if (cls == configurationClass) return YES;
    }
    return NO;
}

static void SGScreenCaptureCloseConfigurationMicrophone(id configuration) {
    if (SGScreenCaptureIsConfiguration(configuration)) {
        SGScreenCaptureMicrophoneSetter original = (SGScreenCaptureMicrophoneSetter)
            atomic_load_explicit(&SGScreenCaptureSetMicrophoneOriginal, memory_order_acquire);
        original(configuration, sel_registerName("setCaptureMicrophone:"), NO);
    }
}

static id SGScreenCaptureInit(id stream __attribute__((ns_consumed)), SEL selector,
                              id filter, id configuration, id delegate) __attribute__((ns_returns_retained));
static id SGScreenCaptureInit(id stream __attribute__((ns_consumed)), SEL selector, id filter, id configuration, id delegate) {
    // An App can reuse a configuration from before the rule changed.
    if (SGScreenCaptureShouldCloseConfigurationMicrophone()) SGScreenCaptureCloseConfigurationMicrophone(configuration);
    SGScreenCaptureInitIMP original = (SGScreenCaptureInitIMP)
        atomic_load_explicit(&SGScreenCaptureInitOriginal, memory_order_acquire);
    return original(stream, selector, filter, configuration, delegate);
}

static void SGScreenCaptureUpdateConfiguration(id stream, SEL selector, id configuration,
                                                void (^completion)(NSError *)) {
    if (SGScreenCaptureShouldCloseConfigurationMicrophone()) SGScreenCaptureCloseConfigurationMicrophone(configuration);
    SGScreenCaptureUpdateConfigurationIMP original = (SGScreenCaptureUpdateConfigurationIMP)
        atomic_load_explicit(&SGScreenCaptureUpdateConfigurationOriginal, memory_order_acquire);
    original(stream, selector, configuration, completion);
}

typedef NS_ENUM(NSUInteger, SGScreenCapturePhase) {
    SGScreenCaptureIdle, SGScreenCaptureStarting, SGScreenCaptureRunning
};

@class SGScreenCaptureAttachment;
@interface SGScreenCaptureClipEvent : NSObject
@property(nonatomic) uint64_t sequence;
@property(nonatomic) BOOL restrictsExport;
@end
@implementation SGScreenCaptureClipEvent
@end

@interface SGScreenCaptureFiles : NSObject
@property(nonatomic, weak) id stream;
@property(nonatomic) NSUInteger generation;
@property(nonatomic) NSUInteger clipRegistrationEpoch; // A successful stop or replacement ends clip registrations.
@property(nonatomic, strong) NSMutableArray<SGScreenCaptureStartRequest *> *pendingStarts;
@property(nonatomic, strong) NSMutableArray<SGScreenCaptureAttachment *> *pendingClips;
@property(nonatomic) SGScreenCapturePhase phase;
@property(nonatomic) SGScreenCaptureMicrophoneState microphone;
@property(nonatomic) BOOL blocked;
@property(nonatomic) BOOL removalScheduled;
@property(nonatomic, strong) SGScreenCaptureAttachment *recording;
@property(nonatomic, strong) SGScreenCaptureAttachment *clip;
@property(nonatomic, strong) SGScreenCaptureClipEvent *clipEvent;
@end

@implementation SGScreenCaptureFiles
@end

@interface SGScreenCaptureAttachment : NSObject
@property(nonatomic, weak) SGScreenCaptureFiles *files;
@property(nonatomic, weak) id output;
@property(nonatomic) NSUInteger clipRegistrationEpoch;
@property(nonatomic, strong) SGScreenCaptureClipEvent *pendingRestriction;
@property(atomic) BOOL detached;
@end

@implementation SGScreenCaptureAttachment
@end

static const void *SGScreenCaptureFilesKey = &SGScreenCaptureFilesKey;
static const void *SGScreenCaptureAttachmentsKey = &SGScreenCaptureAttachmentsKey;
static const void *SGScreenCaptureClipEventKey = &SGScreenCaptureClipEventKey;
static NSHashTable<SGScreenCaptureFiles *> *SGScreenCaptureFileStreams;
static __unsafe_unretained Class SGScreenCaptureClipClass;

// Native streams can accept the same clip before starting. Compare actual
// starts and policy transitions across streams; an add or a stop is neither.
static SGScreenCaptureClipEvent *SGScreenCaptureNewClipEvent(BOOL restrictsExport) {
    static atomic_uint_fast64_t sequence;
    SGScreenCaptureClipEvent *event = [SGScreenCaptureClipEvent new];
    event.sequence = atomic_fetch_add_explicit(&sequence, 1, memory_order_relaxed) + 1;
    event.restrictsExport = restrictsExport;
    return event;
}

static void SGScreenCaptureRecordClipEvent(id output, SGScreenCaptureClipEvent *event) {
    if (!output || !event) return;
    @synchronized (output) {
        SGScreenCaptureClipEvent *previous = objc_getAssociatedObject(output, SGScreenCaptureClipEventKey);
        if (previous.sequence < event.sequence)
            objc_setAssociatedObject(output, SGScreenCaptureClipEventKey, event, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void SGScreenCapturePublishClipEvent(SGScreenCaptureFiles *files) {
    // The stream lock protects both committed and still-pending registrations.
    SGScreenCaptureClipEvent *event = files.clipEvent;
    SGScreenCaptureRecordClipEvent(files.clip.output, event);
    if (!event.restrictsExport) return;
    for (SGScreenCaptureAttachment *attachment in files.pendingClips) {
        if (!attachment.detached && attachment.clipRegistrationEpoch == files.clipRegistrationEpoch)
            attachment.pendingRestriction = event;
    }
}

static void SGScreenCaptureForgetAttachment(id output, SGScreenCaptureAttachment *attachment) {
    @synchronized (output) {
        NSMutableArray *attachments = objc_getAssociatedObject(output, SGScreenCaptureAttachmentsKey);
        [attachments removeObjectIdenticalTo:attachment];
    }
}

static SGScreenCaptureFiles *SGScreenCaptureFilesForStream(id stream) {
    @synchronized (stream) {
        SGScreenCaptureFiles *files = objc_getAssociatedObject(stream, SGScreenCaptureFilesKey);
        if (!files) {
            files = [SGScreenCaptureFiles new];
            files.stream = stream;
            files.pendingStarts = [NSMutableArray array];
            files.pendingClips = [NSMutableArray array];
            objc_setAssociatedObject(stream, SGScreenCaptureFilesKey, files, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            @synchronized (SGScreenCaptureFileStreams) { [SGScreenCaptureFileStreams addObject:files]; }
        }
        return files;
    }
}

static BOOL SGScreenCaptureBlockFileOutputs(SGScreenCaptureFiles *files);

static BOOL SGScreenCaptureRemoveAttachment(id stream, SEL selector, id output, NSError **error, BOOL clip,
                                             SGScreenCaptureFiles *files, SGScreenCaptureAttachment *attachment) {
    _Atomic(IMP) *slot = clip ? &SGScreenCaptureRemoveClipOriginal : &SGScreenCaptureRemoveRecordingOriginal;
    SGScreenCaptureFileOutputIMP remove = (SGScreenCaptureFileOutputIMP)
        atomic_load_explicit(slot, memory_order_acquire);
    if (!remove(stream, selector, output, error)) return NO;
    if (!attachment) return YES;
    @synchronized (files) {
        if (clip) {
            // The native removal can finish before the policy observer runs.
            // Give the current registration a chance to keep its restriction.
            if (!attachment.detached && files.clipRegistrationEpoch == attachment.clipRegistrationEpoch)
                SGScreenCaptureBlockFileOutputs(files);
            if (files.phase == SGScreenCaptureRunning && files.blocked &&
                files.clipRegistrationEpoch == attachment.clipRegistrationEpoch)
                SGScreenCaptureRecordClipEvent(output, files.clipEvent);
            // Successful removal also confirms a registration whose add has not returned yet.
            SGScreenCaptureRecordClipEvent(output, attachment.pendingRestriction);
        }
        attachment.detached = YES;
        if (clip && files.clip == attachment) files.clip = nil;
        if (!clip && files.recording == attachment) files.recording = nil;
    }
    SGScreenCaptureForgetAttachment(output, attachment);
    return YES;
}

static BOOL SGScreenCaptureRemoveFile(id stream, SEL selector, id output, NSError **error) {
    BOOL clip = selector == sel_registerName("removeClipBufferingOutput:error:");
    SGScreenCaptureFiles *files = objc_getAssociatedObject(stream, SGScreenCaptureFilesKey);
    SGScreenCaptureAttachment *attachment;
    @synchronized (files) {
        attachment = clip ? files.clip : files.recording;
        if (files && (attachment.output != output || !attachment)) {
            // The native start callback can remove an output before its add call returns.
            attachment = nil;
            @synchronized (output) {
                NSArray *attachments = objc_getAssociatedObject(output, SGScreenCaptureAttachmentsKey);
                for (SGScreenCaptureAttachment *candidate in attachments.reverseObjectEnumerator) {
                    if (candidate.files == files && !candidate.detached &&
                        (!clip || candidate.clipRegistrationEpoch == files.clipRegistrationEpoch)) {
                        attachment = candidate;
                        break;
                    }
                }
            }
        }
    }
    return SGScreenCaptureRemoveAttachment(stream, selector, output, error, clip, files, attachment);
}

static void SGScreenCaptureRemoveBlockedOutput(SGScreenCaptureFiles *files, NSUInteger generation, BOOL clip) {
    id output, stream;
    SGScreenCaptureAttachment *attachment;
    @synchronized (files) {
        if (files.generation != generation || files.phase != SGScreenCaptureRunning || !files.blocked) return;
        attachment = clip ? files.clip : files.recording;
        output = attachment.output;
        stream = files.stream;
    }
    if (!output || !stream) return;
    NSError *error = nil;
    SEL remove = sel_registerName(clip ? "removeClipBufferingOutput:error:" : "removeRecordingOutput:error:");
    if (!SGScreenCaptureRemoveAttachment(stream, remove, output, &error, clip, files, attachment)) {
        NSLog(@"[Reverie] Screen sharing %@ removal failed (%@ %ld)",
              clip ? @"clip buffer" : @"recording", error.domain, (long)error.code);
    }
}

static void SGScreenCaptureScheduleFileRemoval(SGScreenCaptureFiles *files) {
    // The caller holds the state lock. Remove outside the lock so the native
    // completion/delegate can call back into the same stream.
    if (!files.blocked || files.phase != SGScreenCaptureRunning || files.removalScheduled ||
        (!files.recording && !files.clip)) return;
    files.removalScheduled = YES;
    NSUInteger generation = files.generation;
    dispatch_async(dispatch_get_main_queue(), ^{
        @synchronized (files) {
            if (files.generation != generation) return;
            files.removalScheduled = NO;
        }
        SGScreenCaptureRemoveBlockedOutput(files, generation, YES);
        SGScreenCaptureRemoveBlockedOutput(files, generation, NO);
    });
}

static BOOL SGScreenCaptureLatchFilePolicy(SGScreenCaptureFiles *files) {
    // The caller holds the state lock. Latch through the end of this share,
    // even if the rule switches back before the framework completes removal.
    BOOL protected = SGScreenCaptureMode() != SGModeNative;
    BOOL pendingBlocked = NO;
    for (SGScreenCaptureStartRequest *request in files.pendingStarts) {
        if (protected) request.protectedDuringStart = YES;
        pendingBlocked |= request.protectedDuringStart && request.microphone != SGScreenCaptureMicrophoneOff;
    }
    if (!files.blocked && files.phase == SGScreenCaptureRunning &&
        files.microphone != SGScreenCaptureMicrophoneOff && protected) {
        files.blocked = YES;
        files.clipEvent = SGScreenCaptureNewClipEvent(YES);
        SGScreenCapturePublishClipEvent(files);
    }
    // Pending restrictions may deny a new file operation, but cannot remove
    // outputs belonging to the current successful share before a start wins.
    return files.blocked || pendingBlocked;
}

static BOOL SGScreenCaptureBlockFileOutputs(SGScreenCaptureFiles *files) {
    BOOL wasBlocked = files.blocked;
    BOOL blocked = SGScreenCaptureLatchFilePolicy(files);
    if (!wasBlocked && files.blocked) SGScreenCaptureScheduleFileRemoval(files);
    return blocked;
}

static void SGScreenCaptureFilePolicyChanged(void) {
    if (SGScreenCaptureMode() == SGModeNative) return;
    NSArray<SGScreenCaptureFiles *> *streams;
    @synchronized (SGScreenCaptureFileStreams) { streams = SGScreenCaptureFileStreams.allObjects; }
    for (SGScreenCaptureFiles *files in streams) {
        @synchronized (files) { SGScreenCaptureBlockFileOutputs(files); }
    }
}

static NSError *SGScreenCaptureBlockedOutputError(void) {
    return [NSError errorWithDomain:@"dev.torrekie.reverie.screenCapture" code:1 userInfo:nil];
}

static void SGScreenCaptureExportClip(id clip, SEL selector, NSURL *url, NSTimeInterval duration,
                                      void (^completion)(NSError *)) {
    NSArray<SGScreenCaptureAttachment *> *attachments;
    @synchronized (clip) {
        attachments = [objc_getAssociatedObject(clip, SGScreenCaptureAttachmentsKey) copy];
    }
    BOOL blocked = NO;
    SGScreenCaptureClipEvent *pendingRestriction = nil;
    for (SGScreenCaptureAttachment *attachment in attachments) {
        SGScreenCaptureFiles *files = attachment.files;
        @synchronized (files) {
            if (!files || attachment.detached) continue;
            if (files.clipRegistrationEpoch == attachment.clipRegistrationEpoch && SGScreenCaptureBlockFileOutputs(files)) {
                blocked = YES;
                break;
            }
            if (attachment.pendingRestriction.sequence > pendingRestriction.sequence)
                pendingRestriction = attachment.pendingRestriction;
        }
    }
    @synchronized (clip) {
        SGScreenCaptureClipEvent *event = objc_getAssociatedObject(clip, SGScreenCaptureClipEventKey);
        blocked |= event.restrictsExport || pendingRestriction.sequence > event.sequence;
    }
    if (blocked) {
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(SGScreenCaptureBlockedOutputError()); });
        return;
    }
    SGScreenCaptureExportIMP original = (SGScreenCaptureExportIMP)
        atomic_load_explicit(&SGScreenCaptureExportOriginal, memory_order_acquire);
    original(clip, selector, url, duration, completion);
}

static BOOL SGScreenCaptureAddFile(id stream, SEL selector, id output, NSError **error) {
    BOOL clip = selector == sel_registerName("addClipBufferingOutput:error:");
    BOOL ready = atomic_load_explicit(&SGScreenCaptureFilesReady, memory_order_acquire);
    _Atomic(IMP) *slot = clip ? &SGScreenCaptureAddClipOriginal : &SGScreenCaptureAddRecordingOriginal;
    SGScreenCaptureFileOutputIMP add = (SGScreenCaptureFileOutputIMP)
        atomic_load_explicit(slot, memory_order_acquire);
    if (!output || !ready)
        return add(stream, selector, output, error);
    SGScreenCaptureFiles *files = SGScreenCaptureFilesForStream(stream);
    SGScreenCaptureAttachment *attachment = [SGScreenCaptureAttachment new];
    attachment.files = files;
    attachment.output = output;
    @synchronized (files) {
        if (SGScreenCaptureBlockFileOutputs(files)) {
            if (error) *error = SGScreenCaptureBlockedOutputError();
            return NO;
        }
        attachment.clipRegistrationEpoch = files.clipRegistrationEpoch;
        if (clip) [files.pendingClips addObject:attachment];
    }
    if (clip) {
        static dispatch_once_t once;
        // The caller has already initialized the clip output. Do not message
        // that class from SCStream's class initialization callback.
        for (__unsafe_unretained Class cls = object_getClass(output); cls; cls = class_getSuperclass(cls)) {
            if (cls != SGScreenCaptureClipClass) continue;
            dispatch_once(&once, ^{
                BOOL installed = SGScreenCaptureInstallPublishedHook(SGScreenCaptureClipClass,
                    "exportClipToURL:duration:completionHandler:", (IMP)SGScreenCaptureExportClip,
                    &SGScreenCaptureExportOriginal);
                atomic_store_explicit(&SGScreenCaptureExportHook,
                    installed ? SGScreenCaptureExportInstalled : SGScreenCaptureExportFailed, memory_order_release);
                SGScreenCaptureReport(SGScreenCaptureInspect(), Nil, NO, NO, NO);
                if (!installed)
                    NSLog(@"[Reverie] The screen sharing clip export hook could not be installed");
            });
            break;
        }
    }
    NSMutableArray<SGScreenCaptureAttachment *> *attachments;
    @synchronized (output) {
        attachments = objc_getAssociatedObject(output, SGScreenCaptureAttachmentsKey);
        if (!attachments) {
            attachments = [NSMutableArray array];
            objc_setAssociatedObject(output, SGScreenCaptureAttachmentsKey, attachments, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        for (SGScreenCaptureAttachment *prior in [attachments copy]) {
            if (prior.detached || !prior.files) [attachments removeObjectIdenticalTo:prior];
        }
        [attachments addObject:attachment];
    }
    BOOL added = add(stream, selector, output, error);
    @synchronized (files) {
        if (clip) {
            [files.pendingClips removeObjectIdenticalTo:attachment];
            // A stop can retire the registration before the native add returns.
            // Commit its restriction only when the system actually accepted it.
            if (added) SGScreenCaptureRecordClipEvent(output, attachment.pendingRestriction);
            attachment.pendingRestriction = nil;
        }
        if (!added || attachment.detached || (clip && files.clipRegistrationEpoch != attachment.clipRegistrationEpoch)) {
            attachment.detached = YES;
            SGScreenCaptureForgetAttachment(output, attachment);
            return added;
        }
        if (clip) files.clip = attachment;
        else files.recording = attachment;
        // The rule can change while an accepted add is in the framework.
        if (SGScreenCaptureBlockFileOutputs(files)) SGScreenCaptureScheduleFileRemoval(files);
        if (clip && files.phase == SGScreenCaptureRunning) SGScreenCaptureRecordClipEvent(output, files.clipEvent);
    }
    return YES;
}

static const SGScreenCaptureSupport *SGScreenCaptureInspect(void) {
    static SGScreenCaptureSupport capabilities;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SGReadScreenCaptureSupport(&capabilities);
    });
    return &capabilities;
}

static SGScreenCaptureMicrophoneState SGScreenCaptureProperty(NSDictionary *properties) {
    if (![properties isKindOfClass:NSDictionary.class]) return SGScreenCaptureMicrophoneUnknown;
    NSNumber *flag = properties[@"SCStreamPropertiesMicrophoneEnabled"];
    if (![flag isKindOfClass:NSNumber.class]) return SGScreenCaptureMicrophoneUnknown;
    if ([flag isEqualToNumber:@NO]) return SGScreenCaptureMicrophoneOff;
    if ([flag isEqualToNumber:@YES]) return SGScreenCaptureMicrophoneOn;
    return SGScreenCaptureMicrophoneUnknown;
}

static id SGScreenCaptureSerialize(id stream, SEL selector) {
    SGScreenCaptureStreamConfigIMP original = (SGScreenCaptureStreamConfigIMP)
        atomic_load_explicit(&SGScreenCaptureSerializeOriginal, memory_order_acquire);
    SGScreenCaptureSubmission *scope = SGScreenCaptureCurrentSubmission;
    if (!scope || scope->stream != stream) return original(stream, selector);
    if (++scope->serializations != 1) {
        scope->request.microphone = SGScreenCaptureMicrophoneUnknown;
        return original(stream, selector);
    }
    scope->serializing = YES;
    @try { scope->properties = original(stream, selector); }
    @finally { scope->serializing = NO; }
    scope->encoded = SGScreenCaptureProperty(scope->properties);
    return scope->properties;
}

static void SGScreenCaptureSubmit(id proxy, SEL selector, NSString *streamID, NSDictionary *filter,
                                  NSDictionary *preserved, NSString *transaction, NSDictionary *properties,
                                  NSString *token, void (^completion)(NSError *)) {
    SGScreenCaptureSubmitIMP original = (SGScreenCaptureSubmitIMP)
        atomic_load_explicit(&SGScreenCaptureSubmitOriginal, memory_order_acquire);
    SGScreenCaptureSubmission *scope = SGScreenCaptureCurrentSubmission;
    if (scope) {
        // A late mute may have closed a previously enabled configuration. Do
        // not release that start's latched restriction on a conflicting read.
        BOOL matches = ++scope->submissions == 1 && scope->serializations == 1 && scope->reads == 1 &&
            properties && properties == scope->properties && !scope->serializing &&
            scope->read == scope->initial && scope->read == scope->encoded &&
            scope->read == SGScreenCaptureProperty(properties) &&
            class_getInstanceMethod(object_getClass(proxy), selector) ==
                class_getInstanceMethod(SGScreenCaptureInspect()->startProxy, selector);
        scope->request.microphone = matches ? scope->read : SGScreenCaptureMicrophoneUnknown;
    }
    original(proxy, selector, streamID, filter, preserved, transaction, properties, token, completion);
}

static void SGScreenCapturePrepareSubmission(void) {
    // Installing a hook can initialize its class. Wait for the first real
    // start rather than initializing ReplayKit from SCStream's +initialize.
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const SGScreenCaptureSupport *support = SGScreenCaptureInspect();
        Method method = class_getInstanceMethod(support->startProxy, sel_registerName(SGScreenCaptureStartRequestName));
        if (method && method_getImplementation(method) == support->submitStart &&
            SGScreenCaptureInstallPublishedHook(support->startProxy, SGScreenCaptureStartRequestName,
                (IMP)SGScreenCaptureSubmit, &SGScreenCaptureSubmitOriginal)) return;
        NSLog(@"[Reverie] Unable to confirm the microphone setting submitted by screen sharing");
    });
}

static void SGScreenCaptureStart(id stream, SEL selector, void (^completion)(NSError *)) {
    BOOL close = SGScreenCaptureShouldCloseConfigurationMicrophone();
    BOOL observeFiles = atomic_load_explicit(&SGScreenCaptureFilesReady, memory_order_acquire) &&
        atomic_load_explicit(&SGScreenCaptureConfigurationReady, memory_order_acquire);
    SGScreenCaptureStartIMP original = (SGScreenCaptureStartIMP)
        atomic_load_explicit(&SGScreenCaptureStartOriginal, memory_order_acquire);
    id configuration = nil;
    if (close || observeFiles) {
        // The configuration can be replaced during initialization by the system picker.
        configuration = SGScreenCaptureStreamConfiguration(stream, sel_registerName("streamConfig"));
        close = close || SGScreenCaptureShouldCloseConfigurationMicrophone();
        if (close) SGScreenCaptureCloseConfigurationMicrophone(configuration);
    }
    if (!observeFiles) {
        original(stream, selector, completion);
        return;
    }

    if (SGScreenCaptureSerializeReady) SGScreenCapturePrepareSubmission();
    SGScreenCaptureFiles *files = SGScreenCaptureFilesForStream(stream);
    SGScreenCaptureMicrophoneState microphone = SGScreenCaptureMicrophoneUnknown;
    if (SGScreenCaptureIsConfiguration(configuration)) {
        SEL getter = sel_registerName("captureMicrophone");
        // A subclass override can report a different value from the base implementation.
        if (class_getInstanceMethod(object_getClass(configuration), getter) ==
            class_getInstanceMethod(SGScreenCaptureInspect()->configuration, getter)) {
            SGScreenCaptureMicrophoneGetter originalGetter = (SGScreenCaptureMicrophoneGetter)
                atomic_load_explicit(&SGScreenCaptureMicrophoneOriginal, memory_order_acquire);
            microphone = originalGetter(configuration, getter) ?
                SGScreenCaptureMicrophoneOn : SGScreenCaptureMicrophoneOff;
        }
    }
    SGScreenCapturePhase previousPhase;
    NSUInteger generation;
    BOOL closeBeforeSubmission;
    SGScreenCaptureStartRequest *request = [SGScreenCaptureStartRequest new];
    @synchronized (files) {
        // A new rule may be published while start waits for the file state.
        closeBeforeSubmission = !close && SGScreenCaptureShouldCloseConfigurationMicrophone();
        request.protectedDuringStart = close || closeBeforeSubmission;
        previousPhase = files.phase;
        if (previousPhase == SGScreenCaptureIdle) {
            files.phase = SGScreenCaptureStarting;
            files.generation++;
        }
        [files.pendingStarts addObject:request];
        SGScreenCaptureBlockFileOutputs(files);
        if (!close && request.protectedDuringStart) closeBeforeSubmission = YES;
        generation = files.generation;
    }
    if (closeBeforeSubmission) SGScreenCaptureCloseConfigurationMicrophone(configuration);
    void (^reply)(NSError *) = ^(NSError *error) {
        @synchronized (files) {
            if (files.generation == generation && [files.pendingStarts containsObject:request]) {
                [files.pendingStarts removeObjectIdenticalTo:request];
                BOOL started = NO;
                if (files.phase == SGScreenCaptureStarting) {
                    if (!error) {
                        files.phase = SGScreenCaptureRunning;
                        started = YES;
                    } else if (!files.pendingStarts.count) {
                        files.phase = SGScreenCaptureIdle;
                        files.blocked = NO;
                    }
                } else if (previousPhase == SGScreenCaptureRunning && !error && files.phase == SGScreenCaptureRunning) {
                    // A native start can succeed here if the system ended
                    // the previous share without an App-issued stop.
                    SGScreenCaptureLatchFilePolicy(files);
                    files.generation++;
                    files.clipRegistrationEpoch++;
                    started = YES;
                    files.removalScheduled = NO;
                    files.clip.detached = YES;
                    files.clip = nil;
                }
                if (started) {
                    // Only the successful request establishes the new share.
                    // Retire siblings without changing their original replies.
                    [files.pendingStarts removeAllObjects];
                    files.microphone = request.microphone;
                    files.blocked = request.protectedDuringStart && files.microphone != SGScreenCaptureMicrophoneOff;
                    files.clipEvent = SGScreenCaptureNewClipEvent(files.blocked);
                }
                if (SGScreenCaptureBlockFileOutputs(files)) SGScreenCaptureScheduleFileRemoval(files);
                if (started) SGScreenCapturePublishClipEvent(files);
            }
        }
        if (completion) completion(error);
    };
    SGScreenCaptureSubmission scope = {
        .stream = stream, .configuration = configuration, .request = request, .initial = microphone
    };
    SGScreenCaptureSubmission *previous = SGScreenCaptureCurrentSubmission;
    SGScreenCaptureCurrentSubmission = &scope;
    @try { original(stream, selector, reply); }
    @finally { SGScreenCaptureCurrentSubmission = previous; }
}

static void SGScreenCaptureStop(id stream, SEL selector, void (^completion)(NSError *)) {
    SGScreenCaptureStartIMP original = (SGScreenCaptureStartIMP)
        atomic_load_explicit(&SGScreenCaptureStopOriginal, memory_order_acquire);
    SGScreenCaptureFiles *files = objc_getAssociatedObject(stream, SGScreenCaptureFilesKey);
    if (!files) {
        original(stream, selector, completion);
        return;
    }
    NSUInteger generation;
    @synchronized (files) { generation = files.generation; }
    original(stream, selector, ^(NSError *error) {
        @synchronized (files) {
            if (!error && files.generation == generation) {
                // The rule can already be effective before its observer runs.
                // Preserve the clip restriction while this share still owns it.
                SGScreenCaptureLatchFilePolicy(files);
                files.generation++;
                files.clipRegistrationEpoch++;
                files.phase = SGScreenCaptureIdle;
                [files.pendingStarts removeAllObjects];
                files.blocked = NO;
                files.removalScheduled = NO;
                files.clip.detached = YES;
                files.clip = nil;
            }
        }
        if (completion) completion(error);
    });
}

static BOOL SGScreenCaptureInstallFileHooks(const SGScreenCaptureSupport *capabilities, __unsafe_unretained Class stream) {
    if (!capabilities->fileOutputs) return NO;
    SGScreenCaptureClipClass = capabilities->clip;
    if (!SGScreenCaptureInstallPublishedHook(stream, "stopCaptureWithCompletionHandler:",
                                             (IMP)SGScreenCaptureStop, &SGScreenCaptureStopOriginal) ||
        !SGScreenCaptureInstallPublishedHook(stream, "removeRecordingOutput:error:",
                                             (IMP)SGScreenCaptureRemoveFile, &SGScreenCaptureRemoveRecordingOriginal) ||
        !SGScreenCaptureInstallPublishedHook(stream, "removeClipBufferingOutput:error:",
                                             (IMP)SGScreenCaptureRemoveFile, &SGScreenCaptureRemoveClipOriginal) ||
        !SGScreenCaptureInstallPublishedHook(stream, "addRecordingOutput:error:",
                                             (IMP)SGScreenCaptureAddFile, &SGScreenCaptureAddRecordingOriginal) ||
        !SGScreenCaptureInstallPublishedHook(stream, "addClipBufferingOutput:error:",
                                             (IMP)SGScreenCaptureAddFile, &SGScreenCaptureAddClipOriginal)) return NO;
    // Published with FilesReady. Unverified starts keep the file restriction
    // when protected, without installing an untyped proxy hook.
    SGScreenCaptureSerializeReady = capabilities->submitStart &&
        SGScreenCaptureInstallPublishedHook(stream, "serializeStreamProperties",
                                            (IMP)SGScreenCaptureSerialize, &SGScreenCaptureSerializeOriginal);
    SGScreenCaptureFileStreams = NSHashTable.weakObjectsHashTable;
    [NSNotificationCenter.defaultCenter addObserverForName:@"SGConfigurationDidChange" object:nil queue:nil
        usingBlock:^(NSNotification *notification) { (void)notification; SGScreenCaptureFilePolicyChanged(); }];
    return YES;
}

static void SGScreenCaptureReport(const SGScreenCaptureSupport *capabilities, __unsafe_unretained Class finishedClass,
                                  BOOL installedInit, BOOL installedUpdate, BOOL installedStart) {
    static BOOL checkedConfiguration, checkedStream, hasInit, hasUpdate, hasStart;
    @synchronized (SGScreenCaptureModule) {
        if (finishedClass && finishedClass == capabilities->configuration) checkedConfiguration = YES;
        if (finishedClass && finishedClass == capabilities->stream) {
            checkedStream = YES;
            hasInit = installedInit;
            hasUpdate = installedUpdate;
            hasStart = installedStart;
        }
        BOOL configurationReady = atomic_load_explicit(&SGScreenCaptureConfigurationReady, memory_order_acquire);
        NSMutableArray *entries = [NSMutableArray new];
        if (configurationReady) [entries addObject:@"SCStreamConfiguration.captureMicrophone"];
        if (atomic_load_explicit(&SGScreenCaptureReady, memory_order_acquire)) [entries addObjectsFromArray:@[
            @"SCStream microphone output is filtered at add/remove boundaries",
            @"Protected microphone samples are dropped or replaced with silence"
        ]];
        if (configurationReady && hasInit) [entries addObject:@"SCStream applies the microphone rule before initialization"];
        if (configurationReady && hasUpdate) [entries addObject:@"SCStream configuration updates reapply the microphone rule"];
        if (configurationReady && hasStart) [entries addObject:@"SCStream applies the microphone rule to its internal configuration before start"];
        if (atomic_load_explicit(&SGScreenCaptureFilesReady, memory_order_acquire)) {
            if (configurationReady)
                [entries addObject:@"SCStream file and clip output boundaries are monitored for microphone policy changes"];
            switch (atomic_load_explicit(&SGScreenCaptureExportHook, memory_order_acquire)) {
                case SGScreenCaptureExportWaiting:
                    [entries addObject:@"Waiting for this app to add its first compatible clip output"];
                    break;
                case SGScreenCaptureExportInstalled:
                    [entries addObject:@"Clip export hook installed"];
                    break;
                case SGScreenCaptureExportFailed:
                    [entries addObject:@"Clip export hook could not be installed"];
                    break;
            }
        }
        BOOL waiting = (capabilities->configurationMicrophone && !checkedConfiguration) ||
                       ((capabilities->streamOutput || capabilities->streamInit || capabilities->streamUpdate ||
                         capabilities->streamConfiguration) && !checkedStream);
        NSString *state = @"unavailable";
        if (entries.count) state = @"partial";
        else if (waiting) state = @"waitingForFramework";
        SGRegisterModule(SGScreenCaptureModule, state, entries);
    }
}

void SGInstallScreenCaptureKitClassHooks(__unsafe_unretained Class cls) {
    const SGScreenCaptureSupport *capabilities = SGScreenCaptureInspect();
    // Each class must finish its own installation before returning to its
    // first caller, including when the two classes initialize on different threads.
    if (cls == capabilities->configuration) {
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            BOOL ready = capabilities->configurationMicrophone &&
                SGScreenCaptureInstallPublishedHook(cls, "captureMicrophone",
                    (IMP)SGScreenCaptureMicrophone, &SGScreenCaptureMicrophoneOriginal) &&
                SGScreenCaptureInstallPublishedHook(cls, "setCaptureMicrophone:",
                    (IMP)SGScreenCaptureSetMicrophone, &SGScreenCaptureSetMicrophoneOriginal);
            atomic_store_explicit(&SGScreenCaptureConfigurationReady, ready, memory_order_release);
            SGScreenCaptureReport(capabilities, cls, NO, NO, NO);
        });
    } else if (cls == capabilities->stream) {
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            BOOL ready = capabilities->streamOutput &&
                SGScreenCaptureInstallPublishedHook(cls, "addStreamOutput:type:sampleHandlerQueue:error:",
                    (IMP)SGScreenCaptureAddOutput, &SGScreenCaptureAddOutputOriginal) &&
                SGScreenCaptureInstallPublishedHook(cls, "removeStreamOutput:type:error:",
                    (IMP)SGScreenCaptureRemoveOutput, &SGScreenCaptureRemoveOutputOriginal);
            atomic_store_explicit(&SGScreenCaptureReady, ready, memory_order_release);
            BOOL initialized = capabilities->streamInit &&
                SGScreenCaptureInstallPublishedHook(cls, "initWithFilter:configuration:delegate:",
                    (IMP)SGScreenCaptureInit, &SGScreenCaptureInitOriginal);
            BOOL update = capabilities->streamUpdate &&
                SGScreenCaptureInstallPublishedHook(cls, "updateConfiguration:completionHandler:",
                    (IMP)SGScreenCaptureUpdateConfiguration, &SGScreenCaptureUpdateConfigurationOriginal);
            SGScreenCaptureStreamConfiguration = capabilities->streamConfiguration;
            BOOL start = SGScreenCaptureStreamConfiguration &&
                SGScreenCaptureInstallPublishedHook(cls, "startCaptureWithCompletionHandler:",
                    (IMP)SGScreenCaptureStart, &SGScreenCaptureStartOriginal);
            BOOL files = start && SGScreenCaptureInstallFileHooks(capabilities, cls);
            atomic_store_explicit(&SGScreenCaptureFilesReady, files, memory_order_release);
            SGScreenCaptureReport(capabilities, cls, initialized, update, start);
        });
    }
}

void SGInstallScreenCaptureKitHooks(void) {
    const SGScreenCaptureSupport *capabilities = SGScreenCaptureInspect();
    if (!capabilities->configuration && !capabilities->stream) {
        SGRegisterModule(SGScreenCaptureModule, @"unavailable", @[@"ScreenCaptureKit runtime unavailable"]);
        return;
    }
    if (capabilities->configuration) SGInstallScreenCaptureKitClassHooks(capabilities->configuration);
    if (capabilities->stream) SGInstallScreenCaptureKitClassHooks(capabilities->stream);
}
