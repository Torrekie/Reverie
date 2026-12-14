#import "SGRuntime.h"
#import "SGAppCaller.h"
#import "SGAudioSample.h"
#import "../Shared/SGFunctionRange.h"
#import <CoreGraphics/CGGeometry.h>
#import <CoreMedia/CoreMedia.h>
#import <ReplayKit/RPBroadcastExtension.h>
#import <ReplayKit/RPScreenRecorder.h>
#import <dlfcn.h>
#import <mach-o/loader.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

typedef void (^SGReplayKitCaptureHandler)(CMSampleBufferRef, RPSampleBufferType, NSError *);
typedef void (^SGReplayKitCompletion)(NSError *);
typedef void (^SGReplayKitInAppReply)(NSError *, BOOL, BOOL);
typedef void (*SGReplayKitInAppRequest)(id, SEL, id, CGSize, BOOL, BOOL, SGReplayKitInAppReply);
typedef void (^SGReplayKitPreviewReply)(RPPreviewViewController *, NSError *);
typedef void (^SGReplayKitFileReply)(NSURL *, NSError *);

@interface SGReplayKitFileRecording : NSObject {
    id _observedRecorder;
}
@property(nonatomic, weak) id proxy;
@property(nonatomic, weak) id recorder;
@property(nonatomic) BOOL ready;
@property(nonatomic) BOOL stopNeeded;
@property(nonatomic) BOOL stopSubmitted;
- (void)observeRecorder;
@end

typedef struct {
    __unsafe_unretained SGReplayKitFileRecording *file;
    SGFunctionRange reply;
    unsigned consentWrites;
    BOOL consent;
} SGReplayKitFileConsent;

static const char SGReplayKitPath[] = "/System/Library/Frameworks/ReplayKit.framework/ReplayKit";
static void *SGReplayKitFrameworkHandle;
static _Atomic(IMP) SGReplayKitStartCaptureOriginal;
static _Atomic(IMP) SGReplayKitStartRecordingOriginal;
static _Atomic(IMP) SGReplayKitCaptureRequestOriginal;
static id (*SGReplayKitSharedRecorder)(Class, SEL);
static BOOL (*SGReplayKitIsRecording)(id, SEL);
static void (*SGReplayKitStopRecording)(id, SEL, SGReplayKitPreviewReply);
static _Atomic(IMP) SGReplayKitStopFileOriginal;
static _Atomic(IMP) SGReplayKitStopFileToURLOriginal;
static Class SGReplayKitRecorderClass;
static atomic_bool SGReplayKitFileInterruptionReady;
static Class SGReplayKitDaemonProxyClass;
static id (*SGReplayKitDaemonProxy)(Class, SEL);
static _Atomic(IMP) SGReplayKitSetMicrophoneConsentOriginal;
static const struct mach_header_64 *SGReplayKitFileImage;
static NSMutableDictionary<NSValue *, NSValue *> *SGReplayKitFileReplyRanges;
static NSHashTable<SGReplayKitFileRecording *> *SGReplayKitPendingFiles;
static SGReplayKitFileRecording *SGReplayKitActiveFile;
static _Thread_local SGReplayKitFileConsent *SGReplayKitCurrentFileConsent;
static _Thread_local const void *SGReplayKitPolicyStopFile;
static _Atomic(IMP) SGReplayKitCameraPreviewOriginal;
static _Atomic(IMP) SGReplayKitCreatePipOriginal;
static _Atomic(IMP) SGReplayKitStartPipOriginal;
static _Atomic(IMP) SGReplayKitBroadcastAudioOriginal;
static Class SGReplayKitBroadcastClass;
static NSMapTable<Class, NSValue *> *SGReplayKitBroadcastDeliveries;
static SGFunctionRange SGReplayKitBroadcastDispatchRange, SGReplayKitBroadcastAudioRange;
static _Thread_local const void *SGReplayKitBroadcastDeliveryReceiver;
static char SGReplayKitRecordingObservationContext;

@implementation SGReplayKitFileRecording
- (void)observeRecorder {
    id recorder = self.recorder;
    [recorder addObserver:self forKeyPath:@"recording"
                 options:NSKeyValueObservingOptionInitial | NSKeyValueObservingOptionNew
                 context:&SGReplayKitRecordingObservationContext];
    _observedRecorder = recorder;
}
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                       change:(NSDictionary *)change context:(void *)context {
    if (context != &SGReplayKitRecordingObservationContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    if (object != self.recorder || [change[NSKeyValueChangeNewKey] boolValue]) return;
    @synchronized (SGReplayKitPendingFiles) {
        if (SGReplayKitActiveFile == self) SGReplayKitActiveFile = nil;
    }
}
- (void)dealloc {
    [_observedRecorder removeObserver:self forKeyPath:@"recording" context:&SGReplayKitRecordingObservationContext];
}
@end

static const struct mach_header_64 *SGReplayKitMethodImage(Method method) {
    if (!method) return NULL;
    const void *implementation = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    implementation = ptrauth_strip(implementation, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    if (!dladdr(implementation, &image) || !image.dli_fname || strcmp(image.dli_fname, SGReplayKitPath)) return NULL;
    const struct mach_header_64 *header = image.dli_fbase;
    return header && header->magic == MH_MAGIC_64 ? header : NULL;
}

static NSMethodSignature *SGReplayKitMethodSignature(Method method) {
    return SGReplayKitMethodImage(method) ? [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)] : nil;
}

static BOOL SGReplayKitAudioSignature(NSMethodSignature *signature, const char *sampleType) {
    return signature.numberOfArguments == 4 && !strcmp(signature.methodReturnType, @encode(void)) &&
        !strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) &&
        !strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL)) &&
        !strcmp([signature getArgumentTypeAtIndex:2], sampleType) &&
        !strcmp([signature getArgumentTypeAtIndex:3], @encode(RPSampleBufferType));
}

static SGMode SGReplayKitMicrophoneMode(void) {
    return SGReadRealtimeMicrophoneMode ? SGReadRealtimeMicrophoneMode() : SGCurrentMode(@"microphone");
}

static CMSampleBufferRef SGReplayKitSelectMicrophoneSample(CMSampleBufferRef sample, CMSampleBufferRef silence) {
    // The rule can return to Native even if Core Media could not create a replacement.
    SGMode mode = SGReplayKitMicrophoneMode();
    if (mode == SGModeNative) return sample;
    return mode == SGModeSpoof ? silence : NULL;
}

static SGFunctionRange SGReplayKitNativeFileReply(id proxy, SGReplayKitInAppReply reply, const void *caller) {
    SGFunctionRange range = {0};
    if (!SGReplayKitFileImage || object_getClass(proxy) != SGReplayKitDaemonProxyClass) return range;
#if __has_feature(ptrauth_calls)
    caller = ptrauth_strip(caller, ptrauth_key_return_address);
#endif
    Dl_info info = {0};
    if (!caller || !dladdr((const void *)((uintptr_t)caller - 1), &info) ||
        info.dli_fbase != SGReplayKitFileImage) return range;
    const char *encoding = SGAppBlockTypeEncoding(reply);
    if (!encoding || strcmp(encoding, "v24@?0@\"NSError\"8B16B20")) return range;

    // Use only the fixed Blocks ABI header. The native reply owns its captures.
    const struct { const void *isa; int32_t flags, reserved; const void *invoke; } *header = (__bridge const void *)reply;
    const void *invoke = header->invoke;
#if __has_feature(ptrauth_calls)
    invoke = ptrauth_strip(invoke, ptrauth_key_block_function);
#endif
    if (!invoke || !dladdr(invoke, &info) || info.dli_fbase != SGReplayKitFileImage ||
        proxy != SGReplayKitDaemonProxy(SGReplayKitDaemonProxyClass, sel_registerName("daemonProxy"))) return range;

    NSValue *key = [NSValue valueWithPointer:invoke];
    @synchronized (SGReplayKitPendingFiles) {
        NSValue *cached = SGReplayKitFileReplyRanges[key];
        if (cached) [cached getValue:&range size:sizeof(range)];
        else if (SGResolveFunctionRanges(SGReplayKitFileImage, &invoke, &range, 1))
            SGReplayKitFileReplyRanges[key] = [NSValue valueWithBytes:&range objCType:@encode(SGFunctionRange)];
        else range = (SGFunctionRange){0};
    }
    return range;
}

static void SGReplayKitSetMicrophoneConsent(id recorder, SEL selector, BOOL consent) {
    IMP predecessor = atomic_load_explicit(&SGReplayKitSetMicrophoneConsentOriginal, memory_order_acquire);
    SGReplayKitFileConsent *scope = SGReplayKitCurrentFileConsent;
    if (scope && scope->file.recorder == recorder) {
        const void *returnAddress = __builtin_return_address(0);
#if __has_feature(ptrauth_calls)
        returnAddress = ptrauth_strip(returnAddress, ptrauth_key_return_address);
#endif
        uintptr_t caller = (uintptr_t)returnAddress - 1;
        if (caller >= scope->reply.begin && caller < scope->reply.end && ++scope->consentWrites == 1) {
            scope->consent = consent;
            // The App can stop in its completion. Publish before forwarding the
            // write, but do not allow a policy stop until the reply has finished.
            if (consent) @synchronized (SGReplayKitPendingFiles) {
                SGReplayKitFileRecording *file = scope->file;
                [SGReplayKitPendingFiles removeObject:file];
                if (SGReplayKitMicrophoneMode() != SGModeNative) file.stopNeeded = YES;
                SGReplayKitActiveFile = file;
            }
        }
    }
    ((void (*)(id, SEL, BOOL))predecessor)(recorder, selector, consent);
}

static void SGReplayKitInterruptFile(SGReplayKitFileRecording *file) {
    @synchronized (SGReplayKitPendingFiles) {
        if (SGReplayKitActiveFile != file || !file.ready || !file.stopNeeded || file.stopSubmitted) return;
    }
    id recorder = file.recorder;
    if (!recorder || !SGReplayKitIsRecording(recorder, @selector(isRecording))) return;
    // Check ownership again at the outgoing RPC, where an App's stop may
    // already have won. ReplayKit 405 can invoke the reply on early failure.
    const void *previous = SGReplayKitPolicyStopFile;
    SGReplayKitPolicyStopFile = (__bridge const void *)file;
    @try {
        SGReplayKitStopRecording(recorder, @selector(stopRecordingWithHandler:),
            ^(__unused RPPreviewViewController *preview, __unused NSError *error) {});
    } @finally {
        SGReplayKitPolicyStopFile = previous;
    }
}

static void SGReplayKitFilePolicyChanged(void) {
    if (SGReplayKitMicrophoneMode() == SGModeNative) return;
    SGReplayKitFileRecording *file;
    @synchronized (SGReplayKitPendingFiles) {
        for (SGReplayKitFileRecording *pending in SGReplayKitPendingFiles) pending.stopNeeded = YES;
        file = SGReplayKitActiveFile;
        file.stopNeeded = YES;
    }
    if (file) dispatch_async(dispatch_get_main_queue(), ^{ SGReplayKitInterruptFile(file); });
}

static SGReplayKitInAppReply SGReplayKitTrackFileStart(id proxy, SGReplayKitInAppReply reply, SGFunctionRange nativeReply) {
    id recorder = SGReplayKitSharedRecorder(SGReplayKitRecorderClass, @selector(sharedRecorder));
    if (!recorder) return reply;
    SGReplayKitFileRecording *file = [SGReplayKitFileRecording new];
    file.proxy = proxy;
    file.recorder = recorder;
    @synchronized (SGReplayKitPendingFiles) {
        file.stopNeeded = SGReplayKitMicrophoneMode() != SGModeNative;
        [SGReplayKitPendingFiles addObject:file];
    }
    return ^(NSError *error, BOOL cameraEnabled, BOOL microphoneEnabled) {
        SGReplayKitFileConsent scope = {.file = file, .reply = nativeReply};
        BOOL active = NO;
        SGReplayKitFileConsent *previous = SGReplayKitCurrentFileConsent;
        SGReplayKitCurrentFileConsent = error ? NULL : &scope;
        @try {
            reply(error, cameraEnabled, microphoneEnabled);
        } @finally {
            SGReplayKitCurrentFileConsent = previous;
            @synchronized (SGReplayKitPendingFiles) {
                [SGReplayKitPendingFiles removeObject:file];
                if (SGReplayKitActiveFile == file) {
                    active = scope.consentWrites == 1 && scope.consent;
                    if (!active) SGReplayKitActiveFile = nil;
                }
            }
        }
        if (!active) return;
        // Let the native state update and App completion run first. KVO's
        // initial value also catches an App stop from that completion.
        dispatch_async(dispatch_get_main_queue(), ^{
            @synchronized (SGReplayKitPendingFiles) {
                if (SGReplayKitActiveFile != file) return;
                file.ready = YES;
            }
            [file observeRecorder];
            SGReplayKitInterruptFile(file);
        });
    };
}

static BOOL SGReplayKitAdmitFileStop(id proxy, const void *policyFile) {
    @synchronized (SGReplayKitPendingFiles) {
        SGReplayKitFileRecording *file = SGReplayKitActiveFile;
        BOOL sameProxy = file && file.proxy == proxy;
        if (policyFile && (!sameProxy || policyFile != (__bridge const void *)file || file.stopSubmitted)) return NO;
        if (sameProxy) file.stopSubmitted = YES;
    }
    return YES;
}

static void SGReplayKitStopFile(id proxy, SEL selector, SGReplayKitFileReply reply) {
    IMP predecessor = atomic_load_explicit(&SGReplayKitStopFileOriginal, memory_order_acquire);
    const void *policyFile = SGReplayKitPolicyStopFile;
    if (!SGReplayKitAdmitFileStop(proxy, policyFile)) return;

    // The admitted RPC owns this marker. A reentrant App stop has its own reply.
    SGReplayKitPolicyStopFile = NULL;
    @try {
        ((void (*)(id, SEL, SGReplayKitFileReply))predecessor)(proxy, selector, reply);
    } @finally {
        SGReplayKitPolicyStopFile = policyFile;
    }
}

static void SGReplayKitStopFileToURL(id proxy, SEL selector, NSURL *url, SGReplayKitCompletion reply) {
    IMP predecessor = atomic_load_explicit(&SGReplayKitStopFileToURLOriginal, memory_order_acquire);
    // Policy uses the preview stop path. A URL stop is the App's own request,
    // including when it reenters while that policy call is still on the stack.
    SGReplayKitAdmitFileStop(proxy, NULL);
    ((void (*)(id, SEL, NSURL *, SGReplayKitCompletion))predecessor)(proxy, selector, url, reply);
}

static void SGReplayKitReadCaptureModes(SGMode *camera, SGMode *microphone) {
    if (SGReadCaptureModes) {
        SGReadCaptureModes(camera, microphone);
    } else {
        *camera = SGCurrentMode(@"camera");
        *microphone = SGReplayKitMicrophoneMode();
    }
}

static void SGReplayKitStartRecording(id proxy, SEL selector, id context, CGSize windowSize,
    BOOL microphoneEnabled, BOOL cameraEnabled, SGReplayKitInAppReply reply) {
    IMP predecessor = atomic_load_explicit(&SGReplayKitStartRecordingOriginal, memory_order_acquire);
    // Both in-app file start methods reach this RPC with the requested options.
    SGMode camera, microphone;
    SGReplayKitReadCaptureModes(&camera, &microphone);
    BOOL sendsMicrophone = microphoneEnabled && microphone == SGModeNative;
    BOOL sendsCamera = cameraEnabled && camera == SGModeNative;
    if (sendsMicrophone && atomic_load_explicit(&SGReplayKitFileInterruptionReady, memory_order_acquire) &&
        reply && NSThread.isMainThread) {
        SGFunctionRange nativeReply = SGReplayKitNativeFileReply(proxy, reply, __builtin_return_address(0));
        if (nativeReply.begin) reply = SGReplayKitTrackFileStart(proxy, reply, nativeReply);
        // Reply attribution and registration can run across a policy change.
        SGReplayKitReadCaptureModes(&camera, &microphone);
        sendsMicrophone = sendsMicrophone && microphone == SGModeNative;
        sendsCamera = sendsCamera && camera == SGModeNative;
    }
    ((SGReplayKitInAppRequest)predecessor)(proxy, selector, context, windowSize,
        sendsMicrophone, sendsCamera, reply);
}

static void SGReplayKitCaptureRequest(id proxy, SEL selector, id context, CGSize windowSize,
    BOOL microphoneEnabled, BOOL cameraEnabled, SGReplayKitInAppReply reply) {
    // Microphone samples from this API can be silenced at delivery time.
    IMP predecessor = atomic_load_explicit(&SGReplayKitCaptureRequestOriginal, memory_order_acquire);
    ((SGReplayKitInAppRequest)predecessor)(proxy, selector, context, windowSize, microphoneEnabled,
        cameraEnabled && SGCurrentMode(@"camera") == SGModeNative, reply);
}

static Method SGReplayKitProtocolMethod(Class proxy, SEL selector, const char *basic, const char *full) {
    const char *classPath = proxy ? class_getImageName(proxy) : NULL;
    if (!classPath || strcmp(classPath, SGReplayKitPath)) return NULL;
    Method method = class_getInstanceMethod(proxy, selector);
    if (!SGReplayKitMethodImage(method) || strcmp(method_getTypeEncoding(method), basic)) return NULL;
    Class owner = proxy;
    while (class_getSuperclass(owner) && method == class_getInstanceMethod(class_getSuperclass(owner), selector))
        owner = class_getSuperclass(owner);
    const char *ownerPath = class_getImageName(owner);
    if (!ownerPath || strcmp(ownerPath, SGReplayKitPath)) return NULL;

    Protocol *protocol = objc_getProtocol("RPDaemonProtocol");
    if (!protocol || !class_conformsToProtocol(proxy, protocol)) return NULL;
    struct objc_method_description declaration = protocol_getMethodDescription(protocol, selector, YES, YES);
    if (declaration.name != selector || !declaration.types || strcmp(declaration.types, basic)) return NULL;

    typedef const char *(*ExtendedTypes)(Protocol *, SEL, BOOL, BOOL);
    ExtendedTypes extendedTypes = (ExtendedTypes)dlsym(RTLD_DEFAULT, "_protocol_getMethodTypeEncoding");
    const void *address = (const void *)extendedTypes;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info runtime = {0};
    if (!address || !dladdr(address, &runtime) || !runtime.dli_fname ||
        strcmp(runtime.dli_fname, "/usr/lib/libobjc.A.dylib")) return NULL;
    // libobjc can canonicalize protocol storage outside its defining image.
    // The adopted protocol's full declaration, not its address, types this RPC reply.
    const char *extended = extendedTypes(protocol, selector, YES, YES);
    return extended && !strcmp(extended, full) ? method : NULL;
}

static Method SGReplayKitInAppRequestMethod(Class proxy, SEL selector) {
    return SGReplayKitProtocolMethod(proxy, selector, "Vv56@0:8@16{CGSize=dd}24B40B44@?48",
        "Vv56@0:8@\"NSNumber\"16{CGSize=dd}24B40B44@?<v@?@\"NSError\"BB>48");
}

static BOOL SGReplayKitInstallPublishedHook(Class cls, Method method, IMP replacement, _Atomic(IMP) *predecessor) {
    if (!method) return NO;
    IMP current = method_getImplementation(method);
    if (!current || current == replacement) return NO;
    // The backend can publish the replacement before returning its predecessor.
    atomic_store_explicit(predecessor, current, memory_order_release);
    IMP original = NULL;
    if (!SGInstallInstanceHook(cls, method_getName(method), replacement, &original)) return NO;
    atomic_store_explicit(predecessor, original, memory_order_release);
    return YES;
}

static Method SGReplayKitFileMethod(Class cls, SEL selector, const char *types,
                                    const struct mach_header_64 *image) {
    Method method = class_getInstanceMethod(cls, selector);
    return SGReplayKitMethodImage(method) == image &&
        !strcmp(method_getTypeEncoding(method), types) ? method : NULL;
}

static BOOL SGInstallReplayKitFileInterruption(Class recorder, Class proxy, const struct mach_header_64 *image) {
    const char *recorderPath = class_getImageName(recorder);
    if (!image || !recorderPath || strcmp(recorderPath, SGReplayKitPath)) return NO;
    Method shared = SGReplayKitFileMethod(object_getClass(recorder), @selector(sharedRecorder), "@16@0:8", image);
    Method recording = SGReplayKitFileMethod(recorder, @selector(isRecording), "B16@0:8", image);
    Method stop = SGReplayKitFileMethod(recorder, @selector(stopRecordingWithHandler:), "v24@0:8@?16", image);
    if (!shared || !recording || !stop) return NO;
    SEL stopFile = sel_registerName("stopInAppRecordingWithHandler:");
    SEL stopURL = sel_registerName("stopInAppRecordingWithUrl:handler:");
    SEL consentSetter = sel_registerName("setHasUserConsentForMicrophone:");
    SEL consentGetter = sel_registerName("hasUserConsentForMicrophone");
    SEL daemonSelector = sel_registerName("daemonProxy");
    Class parent = class_getSuperclass(recorder);
    Class proxyMeta = object_getClass(proxy);
    Method consent = SGReplayKitFileMethod(recorder, consentSetter, "v20@0:8B16", image);
    Method readsConsent = SGReplayKitFileMethod(recorder, consentGetter, "B16@0:8", image);
    Method daemon = SGReplayKitFileMethod(proxyMeta, daemonSelector, "@16@0:8", image);
    BOOL ownedDaemon = daemon && daemon != class_getInstanceMethod(class_getSuperclass(proxyMeta), daemonSelector);
    objc_property_t property = class_getProperty(recorder, "hasUserConsentForMicrophone");
    char *type = property ? property_copyAttributeValue(property, "T") : NULL;
    BOOL nativeConsent = type && !strcmp(type, @encode(BOOL)) && consent && readsConsent && ownedDaemon &&
        consent != class_getInstanceMethod(parent, consentSetter) &&
        readsConsent != class_getInstanceMethod(parent, consentGetter);
    free(type);
    if (!nativeConsent) return NO;
    Method file = SGReplayKitProtocolMethod(proxy, stopFile, "Vv24@0:8@?16",
        "Vv24@0:8@?<v@?@\"NSURL\"@\"NSError\">16");
    Method url = SGReplayKitProtocolMethod(proxy, stopURL, "Vv32@0:8@16@?24",
        "Vv32@0:8@\"NSURL\"16@?<v@?@\"NSError\">24");
    if (!file || !url) return NO;

    SGReplayKitRecorderClass = recorder;
    SGReplayKitSharedRecorder = (id (*)(Class, SEL))method_getImplementation(shared);
    SGReplayKitIsRecording = (BOOL (*)(id, SEL))method_getImplementation(recording);
    SGReplayKitStopRecording = (void (*)(id, SEL, SGReplayKitPreviewReply))method_getImplementation(stop);
    SGReplayKitDaemonProxyClass = proxy;
    SGReplayKitDaemonProxy = (id (*)(Class, SEL))method_getImplementation(daemon);
    SGReplayKitPendingFiles = NSHashTable.weakObjectsHashTable;
    if (!SGReplayKitInstallPublishedHook(proxy, file, (IMP)SGReplayKitStopFile, &SGReplayKitStopFileOriginal) ||
        !SGReplayKitInstallPublishedHook(proxy, url, (IMP)SGReplayKitStopFileToURL, &SGReplayKitStopFileToURLOriginal)) return NO;

    if (!SGReplayKitInstallPublishedHook(recorder, consent, (IMP)SGReplayKitSetMicrophoneConsent,
        &SGReplayKitSetMicrophoneConsentOriginal)) return NO;
    SGReplayKitFileReplyRanges = [NSMutableDictionary new];
    SGReplayKitFileImage = image;

    [NSNotificationCenter.defaultCenter addObserverForName:@"SGConfigurationDidChange" object:nil queue:nil
        usingBlock:^(NSNotification *notification) { (void)notification; SGReplayKitFilePolicyChanged(); }];
    return YES;
}

static void SGInstallReplayKitInAppRequests(Class recorder) {
    Class proxy = NSClassFromString(@"RPDaemonProxy");
    SEL startRecording = sel_registerName("startInAppRecordingWithContextID:windowSize:microphoneEnabled:cameraEnabled:withHandler:");
    SEL startCapture = sel_registerName("startInAppCaptureWithContextID:windowSize:microphoneEnabled:cameraEnabled:withHandler:");
    Method recordingMethod = SGReplayKitInAppRequestMethod(proxy, startRecording);
    const struct mach_header_64 *recordingImage = SGReplayKitMethodImage(recordingMethod);
    // The first intercepted start must see the prepared file state.
    BOOL interruption = recordingMethod && SGInstallReplayKitFileInterruption(recorder, proxy, recordingImage);
    atomic_store_explicit(&SGReplayKitFileInterruptionReady, interruption, memory_order_release);
    BOOL recording = SGReplayKitInstallPublishedHook(proxy, recordingMethod,
        (IMP)SGReplayKitStartRecording, &SGReplayKitStartRecordingOriginal);
    if (!recording) atomic_store_explicit(&SGReplayKitFileInterruptionReady, false, memory_order_release);
    BOOL capture = SGReplayKitInstallPublishedHook(proxy, SGReplayKitInAppRequestMethod(proxy, startCapture),
        (IMP)SGReplayKitCaptureRequest, &SGReplayKitCaptureRequestOriginal);
    NSArray<NSString *> *microphoneEntries = recording ?
        @[@"New in-app screen recordings request no microphone input while protection is active"] :
        @[@"Unverified ReplayKit in-app recording request"];
    if (recording && interruption)
        microphoneEntries = [microphoneEntries arrayByAddingObject:@"Turning on Silence can stop an app’s screen recording that is using the microphone"];
    SGRegisterModule(@"microphoneReplayKitRecording", recording ? @"partial" : @"unavailable", microphoneEntries);
    NSMutableArray<NSString *> *entries = [NSMutableArray array];
    if (recording) [entries addObject:@"New in-app recordings request no camera input while camera protection is active"];
    if (capture) [entries addObject:@"New in-app sample captures request no camera input while camera protection is active"];
    if (!entries.count) [entries addObject:@"Unverified ReplayKit camera options for new in-app requests"];
    SGRegisterModule(@"cameraReplayKitRequests", recording || capture ? @"partial" : @"unavailable", entries);
}

static void SGReplayKitStartCapture(id recorder, SEL selector, SGReplayKitCaptureHandler capture, SGReplayKitCompletion completion) {
    void (*original)(id, SEL, SGReplayKitCaptureHandler, SGReplayKitCompletion) =
        (void *)atomic_load_explicit(&SGReplayKitStartCaptureOriginal, memory_order_acquire);
    if (!capture) {
        original(recorder, selector, nil, completion);
        return;
    }
    // Keep wrapping in original mode so existing captures observe changes.
    original(recorder, selector, ^(CMSampleBufferRef sample, RPSampleBufferType type, NSError *error) {
        if (!sample || type != RPSampleBufferTypeAudioMic) {
            capture(sample, type, error);
            return;
        }
        SGMode mode = SGReplayKitMicrophoneMode();
        if (mode == SGModeNative) {
            capture(sample, type, error);
            return;
        }

        CMSampleBufferRef silence = mode == SGModeSpoof ? SGCreateSilentPCMSample(sample) : NULL;
        @try {
            CMSampleBufferRef delivery = SGReplayKitSelectMicrophoneSample(sample, silence);
            if (delivery || error) capture(delivery, type, error);
        } @finally {
            if (silence) CFRelease(silence);
        }
    }, completion);
}

typedef void (*SGReplayKitBroadcastDelivery)(id, SEL, CMSampleBufferRef, RPSampleBufferType);

static BOOL SGReplayKitReturnInRange(const void *caller, SGFunctionRange range) {
#if __has_feature(ptrauth_calls)
    caller = ptrauth_strip(caller, ptrauth_key_return_address);
#endif
    // The return address follows the call being attributed.
    return (uintptr_t)caller > range.begin && (uintptr_t)caller <= range.end;
}

static BOOL SGReplayKitPrepareBroadcastDelivery(id handler) {
    SEL selector = @selector(processSampleBuffer:withType:);
    @synchronized (SGReplayKitBroadcastDeliveries) {
        Class receiverClass = object_getClass(handler);
        Class owner = receiverClass;
        Method method = class_getInstanceMethod(owner, selector);
        if (!method) return NO;
        while (owner != SGReplayKitBroadcastClass &&
            method == class_getInstanceMethod(class_getSuperclass(owner), selector))
            owner = class_getSuperclass(owner);
        NSValue *previous = [SGReplayKitBroadcastDeliveries objectForKey:owner];
        if (previous) {
            const void *installed = previous.pointerValue;
            return installed && installed == (const void *)method_getImplementation(method);
        }
        NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
        if (!SGReplayKitAudioSignature(signature, @encode(CMSampleBufferRef))) {
            [SGReplayKitBroadcastDeliveries setObject:[NSValue valueWithPointer:NULL] forKey:owner];
            return NO;
        }
        __block IMP original = NULL;
        IMP replacement = imp_implementationWithBlock(^(id receiver, CMSampleBufferRef sample, RPSampleBufferType type) {
            SGReplayKitBroadcastDelivery deliver;
            @synchronized (SGReplayKitBroadcastDeliveries) { deliver = (SGReplayKitBroadcastDelivery)original; }
            if (!deliver) return;
            const void *source = SGReplayKitBroadcastDeliveryReceiver;
            if (type != RPSampleBufferTypeAudioMic || source != (__bridge const void *)receiver ||
                !SGReplayKitReturnInRange(__builtin_return_address(0), SGReplayKitBroadcastAudioRange)) {
                deliver(receiver, selector, sample, type);
                return;
            }
            // Only the first method entered by the system dispatcher is filtered.
            // A subclass calling super must keep running with the same arguments.
            SGReplayKitBroadcastDeliveryReceiver = NULL;
            CMSampleBufferRef silence = NULL;
            @try {
                SGMode mode = SGReplayKitMicrophoneMode();
                if (!sample || mode == SGModeNative) deliver(receiver, selector, sample, type);
                else if (mode == SGModeSpoof) {
                    silence = SGCreateSilentPCMSample(sample);
                    CMSampleBufferRef delivery = SGReplayKitSelectMicrophoneSample(sample, silence);
                    if (delivery) deliver(receiver, selector, delivery, type);
                }
            } @finally {
                if (silence) CFRelease(silence);
                SGReplayKitBroadcastDeliveryReceiver = source;
            }
        });
        BOOL connected = SGInstallInstanceHook(owner, selector, replacement, &original);
        IMP installed = connected ? method_getImplementation(class_getInstanceMethod(owner, selector)) : NULL;
        [SGReplayKitBroadcastDeliveries setObject:[NSValue valueWithPointer:(const void *)installed] forKey:owner];
        return installed && installed == class_getMethodImplementation(receiverClass, selector);
    }
}

static void SGReplayKitBroadcastAudio(id handler, SEL selector, id payload, RPSampleBufferType type) {
    void (*original)(id, SEL, id, RPSampleBufferType) =
        (void *)atomic_load_explicit(&SGReplayKitBroadcastAudioOriginal, memory_order_acquire);
    if (type != RPSampleBufferTypeAudioMic ||
        !SGReplayKitReturnInRange(__builtin_return_address(0), SGReplayKitBroadcastDispatchRange)) {
        original(handler, selector, payload, type);
        return;
    }
    if (!SGReplayKitPrepareBroadcastDelivery(handler)) {
        // The native decoder would send the original microphone sample to the
        // now unprotected callback. The outer dispatcher still acknowledges it.
        if (SGReplayKitMicrophoneMode() == SGModeNative)
            original(handler, selector, payload, type);
        return;
    }
    // The verified ReplayKit helper calls the subclass synchronously with a
    // decoded sample, and the separate XPC handler acknowledges the payload.
    const void *previous = SGReplayKitBroadcastDeliveryReceiver;
    SGReplayKitBroadcastDeliveryReceiver = (__bridge const void *)handler;
    @try {
        original(handler, selector, payload, type);
    } @finally {
        SGReplayKitBroadcastDeliveryReceiver = previous;
    }
}

static BOOL SGReplayKitResolveBroadcastSource(Class cls, Method audio, const struct mach_header_64 *image) {
    SEL dispatchSelector = sel_registerName("_processPayload:");
    SEL deliverySelector = @selector(processSampleBuffer:withType:);
    Class parent = class_getSuperclass(cls);
    Method dispatch = class_getInstanceMethod(cls, dispatchSelector);
    Method delivery = class_getInstanceMethod(cls, deliverySelector);
    if (!dispatch || dispatch == class_getInstanceMethod(parent, dispatchSelector) ||
        SGReplayKitMethodImage(dispatch) != image || strcmp(method_getTypeEncoding(dispatch), "v24@0:8@16") ||
        !delivery || delivery == class_getInstanceMethod(parent, deliverySelector) ||
        SGReplayKitMethodImage(delivery) != image ||
        !SGReplayKitAudioSignature(SGReplayKitMethodSignature(delivery), @encode(CMSampleBufferRef))) return NO;
    const void *starts[] = {(const void *)method_getImplementation(dispatch), (const void *)method_getImplementation(audio)};
#if __has_feature(ptrauth_calls)
    starts[0] = ptrauth_strip(starts[0], ptrauth_key_function_pointer);
    starts[1] = ptrauth_strip(starts[1], ptrauth_key_function_pointer);
#endif
    SGFunctionRange ranges[2];
    if (!SGResolveFunctionRanges(image, starts, ranges, 2)) return NO;
    SGReplayKitBroadcastDispatchRange = ranges[0];
    SGReplayKitBroadcastAudioRange = ranges[1];
    return YES;
}

static void SGInstallReplayKitBroadcastAudio(void) {
    NSDictionary *extension = NSBundle.mainBundle.infoDictionary[@"NSExtension"];
    if (![extension[@"NSExtensionPointIdentifier"] isEqual:@"com.apple.broadcast-services-upload"]) return;
    Class cls = NSClassFromString(@"RPBroadcastSampleHandler");
    SEL selector = sel_registerName("_processPayloadWithAudioSample:type:");
    Method method = class_getInstanceMethod(cls, selector);
    const struct mach_header_64 *image = SGReplayKitMethodImage(method);
    BOOL connected = NO;
    const char *path = cls ? class_getImageName(cls) : NULL;
    if (image && path && !strcmp(path, SGReplayKitPath) &&
        method != class_getInstanceMethod(class_getSuperclass(cls), selector) &&
        SGReplayKitAudioSignature(SGReplayKitMethodSignature(method), @encode(id)) &&
        SGReplayKitResolveBroadcastSource(cls, method, image)) {
        SGReplayKitBroadcastClass = cls;
        SGReplayKitBroadcastDeliveries = NSMapTable.strongToStrongObjectsMapTable;
        connected = SGReplayKitInstallPublishedHook(cls, method, (IMP)SGReplayKitBroadcastAudio,
            &SGReplayKitBroadcastAudioOriginal);
    }
    SGRegisterModule(@"microphoneReplayKitBroadcast", connected ? @"partial" : @"unavailable",
        connected ? @[@"ReplayKit broadcast microphone filtering requires a matching native sample delivery"] :
            @[@"Unverified ReplayKit broadcast microphone dispatch"]);
}

static id SGReplayKitCameraPreview(id recorder, SEL selector) {
    if (SGCurrentMode(@"camera") != SGModeNative) return nil;
    id (*original)(id, SEL) = (void *)atomic_load_explicit(&SGReplayKitCameraPreviewOriginal, memory_order_acquire);
    id preview = original(recorder, selector);
    return SGCurrentMode(@"camera") == SGModeNative ? preview : nil;
}

static void SGReplayKitCreatePip(id recorder, SEL selector) {
    if (SGCurrentMode(@"camera") != SGModeNative) return;
    void (*original)(id, SEL) = (void *)atomic_load_explicit(&SGReplayKitCreatePipOriginal, memory_order_acquire);
    original(recorder, selector);
}

static void SGReplayKitStartPip(id controller, SEL selector) {
    if (SGCurrentMode(@"camera") != SGModeNative) return;
    void (*original)(id, SEL) = (void *)atomic_load_explicit(&SGReplayKitStartPipOriginal, memory_order_acquire);
    original(controller, selector);
}

static BOOL SGReplayKitPipResource(Class cls, const char *name, const char *type, const char *storage,
                                  const struct mach_header_64 *image) {
    SEL selector = sel_registerName(name);
    Method getter = class_getInstanceMethod(cls, selector);
    Class parent = class_getSuperclass(cls);
    Ivar ivar = class_getInstanceVariable(cls, storage);
    if (!getter || getter == class_getInstanceMethod(parent, selector) ||
        strcmp(method_getTypeEncoding(getter), "@16@0:8") || SGReplayKitMethodImage(getter) != image ||
        !ivar || ivar == class_getInstanceVariable(parent, storage) ||
        strcmp(ivar_getTypeEncoding(ivar), type)) return NO;

    objc_property_t property = class_getProperty(cls, name);
    if (!property) return NO;
    char *declaredType = property_copyAttributeValue(property, "T");
    char *declaredStorage = property_copyAttributeValue(property, "V");
    char *customGetter = property_copyAttributeValue(property, "G");
    char *retained = property_copyAttributeValue(property, "&");
    BOOL matches = declaredType && !strcmp(declaredType, type) && declaredStorage && !strcmp(declaredStorage, storage) &&
        (!customGetter || !strcmp(customGetter, name)) && retained;
    free(declaredType);
    free(declaredStorage);
    free(customGetter);
    free(retained);
    return matches;
}

static void SGInstallReplayKitCameraPreview(Class recorder) {
    Class controller = objc_lookUpClass("RPPipViewController");
    Class viewController = objc_lookUpClass("UIViewController");
    const char *controllerPath = controller ? class_getImageName(controller) : NULL;
    BOOL typedController = controllerPath && !strcmp(controllerPath, SGReplayKitPath) &&
        viewController && [controller isSubclassOfClass:viewController];
    SEL selector = @selector(cameraPreviewView);
    Method method = class_getInstanceMethod(recorder, selector);
    NSMethodSignature *signature = SGReplayKitMethodSignature(method);
    // Read the original preview getter's provenance before installing its hook.
    const struct mach_header_64 *previewImage = SGReplayKitMethodImage(method);
    BOOL typedPreview = typedController && previewImage &&
        SGReplayKitPipResource(recorder, "cameraPreviewView", "@\"UIView\"", "_cameraPreviewView", previewImage);
    BOOL matches = signature.numberOfArguments == 2 && !strcmp(signature.methodReturnType, @encode(id)) &&
        !strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) &&
        !strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL));
    BOOL connected = matches && SGReplayKitInstallPublishedHook(recorder, method, (IMP)SGReplayKitCameraPreview,
        &SGReplayKitCameraPreviewOriginal);
    NSMutableArray<NSString *> *entries = [NSMutableArray array];
    if (connected) [entries addObject:@"Hides newly requested ReplayKit camera previews while camera protection is active"];
    const struct { Class cls; const char *name, *property, *type, *storage;
        IMP replacement; _Atomic(IMP) *original; NSString *__unsafe_unretained entry; } pip[] = {
        {recorder, "instantiatePipView", "pipViewController", "@\"RPPipViewController\"", "_pipViewController",
            (IMP)SGReplayKitCreatePip, &SGReplayKitCreatePipOriginal,
            @"Prevents ReplayKit from creating a camera preview while camera protection is active"},
        {controller, "startPipSession", "pipSession", "@\"AVCaptureSession\"", "_pipSession",
            (IMP)SGReplayKitStartPip, &SGReplayKitStartPipOriginal,
            @"Prevents ReplayKit from starting the local camera preview session while camera protection is active"},
    };
    for (NSUInteger i = 0; i < sizeof(pip) / sizeof(*pip); i++) {
        Class owner = pip[i].cls;
        SEL operation = sel_registerName(pip[i].name);
        Method native = class_getInstanceMethod(owner, operation);
        const struct mach_header_64 *image = SGReplayKitMethodImage(native);
        if (!image || strcmp(method_getTypeEncoding(native), "v16@0:8")) continue;
        const char *ownerPath = class_getImageName(owner);
        BOOL typed = typedController && ownerPath && !strcmp(ownerPath, SGReplayKitPath) &&
            native != class_getInstanceMethod(class_getSuperclass(owner), operation) &&
            (owner != recorder || (typedPreview && previewImage == image)) &&
            SGReplayKitPipResource(owner, pip[i].property, pip[i].type, pip[i].storage, image);
        if (typed && SGReplayKitInstallPublishedHook(owner, native, pip[i].replacement, pip[i].original))
            [entries addObject:pip[i].entry];
    }
    SGRegisterModule(@"cameraReplayKit", entries.count ? @"partial" : @"unavailable", entries);
}

void SGInstallReplayKitHooks(void) {
    Class recorder = NSClassFromString(@"RPScreenRecorder");
    if (!recorder) {
        SGReplayKitFrameworkHandle = dlopen(SGReplayKitPath, RTLD_LAZY | RTLD_LOCAL);
        recorder = NSClassFromString(@"RPScreenRecorder");
    }
    SGInstallReplayKitCameraPreview(recorder);
    SGInstallReplayKitInAppRequests(recorder);
    SGInstallReplayKitBroadcastAudio();
    SEL selector = @selector(startCaptureWithHandler:completionHandler:);
    Method method = class_getInstanceMethod(recorder, selector);
    if (!method) {
        SGRegisterModule(@"microphoneReplayKit", @"unavailable", @[@"ReplayKit in-app capture method unavailable"]);
        return;
    }
    NSMethodSignature *signature = SGReplayKitMethodSignature(method);
    if (signature.numberOfArguments != 4 || strcmp(signature.methodReturnType, @encode(void)) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL)) ||
        strcmp([signature getArgumentTypeAtIndex:2], @encode(SGReplayKitCaptureHandler)) ||
        strcmp([signature getArgumentTypeAtIndex:3], @encode(SGReplayKitCompletion))) {
        SGRegisterModule(@"microphoneReplayKit", @"unavailable", @[@"Unrecognized ReplayKit capture implementation or method signature"]);
        return;
    }
    BOOL connected = SGReplayKitInstallPublishedHook(recorder, method, (IMP)SGReplayKitStartCapture,
        &SGReplayKitStartCaptureOriginal);
    SGRegisterModule(@"microphoneReplayKit", connected ? @"partial" : @"unavailable",
        connected ? @[@"In-app ReplayKit microphone sample delivery", @"Silent interleaved PCM or withheld microphone payload"] :
            @[@"ReplayKit capture hook could not be installed"]);
}
