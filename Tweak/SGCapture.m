#import "SGRuntime.h"
#import "SGAppCaller.h"
#import "SGSystemCameraPickerResults.h"
#import "SGCaptureFigTerminal.h"
#import "SGMetadataConnection.h"
#import "SGPhotoObjects.h"
#import "SGDepthAccess.h"
#import "SGMovieCapture.h"
#import "SGPreviewCapture.h"
#import "SGSynchronizedObjects.h"
#import "SGAudioSample.h"
#import "SGCaptureGraphSupport.h"
#import "../Shared/SGARWorldTrackingSupport.h"
#import "../Shared/SGFunctionRange.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#include <math.h>
#include <stdatomic.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

@class SGCaptureSessionState;
@class SGCaptureSynchronizerState;

@interface SGCaptureSynchronizerProxy : NSObject
@property (nonatomic, weak) SGCaptureSynchronizerState *state;
@property (nonatomic, weak) id delegate;
@property (nonatomic, strong) dispatch_queue_t queue;
@end

@interface SGCaptureStream : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, AVCaptureMetadataOutputObjectsDelegate, AVCaptureDepthDataOutputDelegate>
@property (nonatomic, weak) AVCaptureOutput *output;
@property (nonatomic, weak) SGCaptureSessionState *owner;
@property (nonatomic, weak) id delegate;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) dispatch_source_t timer;
@property (nonatomic, weak) AVCaptureConnection *connection;
@property (nonatomic, strong) NSHashTable<AVCaptureInputPort *> *metadataPorts;
@property (nonatomic, strong) NSHashTable<AVCaptureInputPort *> *deferredMetadataPorts;
@property (nonatomic, copy) NSString *module;
@property (nonatomic, strong) NSMutableSet<NSObject *> *synchronizers;
@property (nonatomic) NSUInteger generation;
@property (nonatomic) BOOL pending;
@end

@interface SGCaptureSynchronizerState : NSObject
@property (nonatomic, weak) AVCaptureDataOutputSynchronizer *synchronizer;
@property (nonatomic, weak) SGCaptureSessionState *owner;
@property (nonatomic, strong) AVCaptureDataOutputSynchronizer *nativeSynchronizer;
@property (nonatomic, weak) AVCaptureDataOutputSynchronizer *retiringBacking;
@property (nonatomic, copy) NSArray<AVCaptureOutput *> *nativeOutputs;
@property (nonatomic, strong) NSObject *token;
@property (nonatomic, strong) NSHashTable<SGCaptureStream *> *streams;
@property (nonatomic, copy) NSArray<AVCaptureOutput *> *outputs;
@property (nonatomic, weak) id delegate;
@property (nonatomic, strong) SGCaptureSynchronizerProxy *proxy;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) dispatch_source_t timer;
@property (nonatomic) NSUInteger generation;
@property (nonatomic) BOOL pending;
@property (nonatomic) BOOL active;
@property (nonatomic) BOOL virtualized;
@property (nonatomic) BOOL replacingBacking;
@property (nonatomic) BOOL deferredDelegateChange;
@property (nonatomic) NSUInteger delegateSetDepth;
@end

@interface SGInputlessSynchronizerMethods : NSObject
- (NSArray *)dataOutputs;
- (void)setDelegate:(id)delegate queue:(dispatch_queue_t)queue;
- (id)delegate;
- (dispatch_queue_t)delegateCallbackQueue;
@end

@interface SGCaptureSessionState : NSObject
@property (nonatomic, weak) AVCaptureSession *session;
@property (nonatomic, strong) NSMutableArray<AVCaptureInput *> *inputs;
@property (nonatomic, strong) NSHashTable<AVCaptureInput *> *unconnectedInputs;
@property (nonatomic, strong) NSHashTable<AVCaptureInput *> *withheldInputs;
@property (nonatomic, strong) NSMutableArray<AVCaptureConnection *> *retainedConnections;
@property (nonatomic, strong) NSHashTable<AVCaptureConnection *> *restorableConnections;
@property (nonatomic, strong) NSMutableArray<AVCaptureConnection *> *isolatedConnections;
@property (nonatomic) NSUInteger configurationDepth;
@property (nonatomic) BOOL requested;
@property (nonatomic) BOOL virtualNotification;
@property (atomic) BOOL admittedAudio;
@property (nonatomic, weak) id arOwner;
@property (atomic) const SGARCaptureMethods *arCapture;
@property (nonatomic) BOOL arPreparing;
@property (atomic, strong) dispatch_source_t arTimer;
@property (nonatomic, copy) NSDictionary *appliedCamera;
@property (nonatomic, copy) NSDictionary *appliedMicrophone;
@end

@implementation SGCaptureSessionState
- (void)dealloc {
    if (_arTimer) dispatch_source_cancel(_arTimer);
}
@end

@class SGCaptureStillRequest;
@interface SGCaptureStillState : NSObject
@property (nonatomic, weak) SGCaptureSessionState *owner;
@property (nonatomic, weak) AVCaptureConnection *connection;
@property (nonatomic, strong) NSHashTable<SGCaptureStillRequest *> *requests;
@property (nonatomic) NSUInteger virtualCount;
@end
@implementation SGCaptureStillState
// Native completion ownership stays with AVFoundation; our queue owns virtual work.
- (instancetype)init { self = [super init]; if (self) _requests = [NSHashTable weakObjectsHashTable]; return self; }
@end

@interface SGCaptureStillRequest : NSObject
@property (nonatomic, weak) AVCaptureOutput *output;
@property (nonatomic, strong) AVCaptureOutput *virtualOutput;
@property (nonatomic, weak) SGCaptureStillState *state;
@property (nonatomic, copy) void (^handler)(CMSampleBufferRef, NSError *);
@property (nonatomic, copy) NSDictionary *settings;
@property (nonatomic) CMVideoDimensions dimensions;
@property (nonatomic) CMTime timestamp;
@property (nonatomic) BOOL virtualized;
@property (nonatomic) BOOL counted;
@property (nonatomic) BOOL completed;
@property (nonatomic, strong) NSError *cancelError;
@end
@implementation SGCaptureStillRequest
@end

@class SGCapturePhotoRequest;
@interface SGCapturePhotoState : NSObject
@property (nonatomic, weak) SGCaptureSessionState *owner;
@property (nonatomic, weak) AVCaptureConnection *connection;
@property (nonatomic, strong) NSHashTable<SGCapturePhotoRequest *> *requests;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *usedIdentifiers;
@end
@implementation SGCapturePhotoState
- (instancetype)init {
    self = [super init];
    if (self) { _requests = [NSHashTable hashTableWithOptions:NSPointerFunctionsStrongMemory | NSPointerFunctionsObjectPointerPersonality]; _usedIdentifiers = [NSMutableSet new]; }
    return self;
}
@end

@interface SGCapturePhotoRequest : NSObject <AVCapturePhotoCaptureDelegate>
@property (nonatomic, weak) AVCapturePhotoOutput *output;
@property (nonatomic, strong) AVCapturePhotoOutput *virtualOutput;
@property (nonatomic, weak) SGCapturePhotoState *state;
// Native proxy queries can read the delegate while the completion queue releases it.
@property (atomic, strong) id<AVCapturePhotoCaptureDelegate> delegate;
@property (nonatomic, copy) AVCapturePhotoSettings *settings;
@property (nonatomic, strong) AVCaptureResolvedPhotoSettings *resolved;
@property (nonatomic, strong) dispatch_group_t deliveries;
@property (nonatomic, copy) NSArray<AVCaptureBracketedStillImageSettings *> *brackets;
@property (nonatomic) NSUInteger expectedCount;
@property (nonatomic) NSUInteger deliveredCount;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *deliveredResults;
@property (nonatomic, strong) NSMutableIndexSet *deliveredPhotoIndices;
@property (nonatomic) CMVideoDimensions dimensions;
@property (nonatomic) BOOL began;
@property (nonatomic) BOOL willCapture;
@property (nonatomic) BOOL didCapture;
@property (nonatomic) BOOL virtualized;
@property (nonatomic) BOOL completed;
@property (nonatomic) BOOL liveMovie;
@property (nonatomic) BOOL liveMovieFinished;
@property (nonatomic, weak) SGCaptureSessionState *liveAudioSession;
@property (nonatomic, strong) NSError *cancelError;
@end

static char SGSessionKey, SGStreamKey, SGStillKey, SGPhotoKey, SGSynchronizerKey, SGSynchronizedCollectionKey;
static char SGSynchronizedSampleKey;
static NSHashTable<SGCaptureSessionState *> *SGSessions;
static NSHashTable<SGCaptureSynchronizerState *> *SGSynchronizers;
static dispatch_queue_t SGCaptureClockQueue;
static atomic_bool SGCaptureReady;
static atomic_bool SGCanAddConnectionReady;
static atomic_bool SGMetadataReady;
static Class SGMetadataClass;
static NSArray *(*SGMetadataConnectionTypes)(AVCaptureOutput *, SEL);
typedef NSArray *(*SGCaptureMediaTypes)(AVCaptureOutput *, SEL);
typedef struct {
    Class outputClass;
    SGCaptureMediaTypes connectionTypes;
} SGCameraAuxiliaryOutput;
static SGCameraAuxiliaryOutput SGCameraCalibrationOutput, SGCameraVisionOutput;
static char SGCameraObservationClassKey;
static const char *SGCaptureMethodImagePath(Method method);
static atomic_bool SGDepthReady;
static atomic_bool SGSynchronizerReady;
static BOOL SGSynchronizedCollectionReady;
static BOOL SGSynchronizedObjectsReady;
static Class SGSynchronizedCollectionClass;
static Class SGSynchronizedSampleClass;
static _Atomic(IMP) SGSynchronizedSamplePredecessor, SGSynchronizedSampleWasDroppedPredecessor;
static _Atomic(IMP) SGSynchronizedDroppedReasonPredecessor, SGSynchronizedSampleValueForKeyPredecessor;
static _Atomic(IMP) SGSynchronizedCollectionValueForKeyPredecessor;
static BOOL SGInputlessSynchronizerReady;
static atomic_bool SGStillReady;
static Class SGStillClass;
static dispatch_queue_t SGStillQueue;
static atomic_bool SGPhotoReady;
static Class SGPhotoOutputClass;
static dispatch_queue_t SGPhotoQueue;
static NSArray<NSString *> *SGCaptureEntries;
__thread NSUInteger SGCaptureOriginalDepth;
static __thread NSUInteger SGCaptureSynchronizerDepth;
static __thread NSUInteger SGCaptureSynchronizerDelegateDepth;

typedef void (*SGCaptureSessionAction)(id, SEL);
typedef BOOL (*SGCaptureSessionRunning)(id, SEL);
typedef NSArray *(*SGCaptureSessionInputs)(id, SEL);
typedef BOOL (*SGCaptureGraphCanAdd)(id, SEL, id);
typedef void (*SGCaptureGraphMutation)(id, SEL, id);
typedef void (*SGCaptureDelegateSetter)(id, SEL, id, dispatch_queue_t);
typedef id (*SGCaptureDelegateGetter)(id, SEL);
typedef dispatch_queue_t (*SGCaptureDelegateQueue)(id, SEL);
typedef AVCaptureConnection *(*SGCaptureConnectionGetter)(id, SEL, NSString *);

#define SG_CAPTURE_PREDECESSOR(type, entry) ((type)atomic_load_explicit(&entry##Predecessor, memory_order_acquire))

static _Atomic(IMP) SGStartPredecessor;
static _Atomic(IMP) SGStopPredecessor;
static _Atomic(IMP) SGRunningPredecessor;
static _Atomic(IMP) SGInputsPredecessor;
static SGSynchronizerConnectionsGetter SGSessionConnections;
static _Atomic(IMP) SGBeginConfigurationPredecessor;
static _Atomic(IMP) SGCommitConfigurationPredecessor;
static _Atomic(IMP) SGCanAddInputPredecessor;
static _Atomic(IMP) SGAddInputPredecessor;
static _Atomic(IMP) SGInputConnectionCandidatesPredecessor;
static atomic_bool SGInputConnectionCandidatesReady;
static SGFunctionRange SGAddInputCallerRange;
static NSArray *(*SGMetadataOutputCandidates)(AVCaptureSession *, SEL, AVCaptureOutput *);
static BOOL (*SGMayAddMetadataOutputCandidate)(AVCaptureSession *, SEL, AVCaptureConnection *);
static SEL SGMetadataOutputCandidatesSelector, SGMayAddMetadataOutputCandidateSelector;
typedef struct {
    AVCaptureSession *__unsafe_unretained session;
    AVCaptureInput *__unsafe_unretained input;
    NSMapTable<AVCaptureOutput *, NSHashTable<AVCaptureInputPort *> *> *__unsafe_unretained metadataPorts;
    NSArray<AVCaptureConnection *> *__unsafe_unretained isolatedConnections;
} SGCaptureInputRestoration;
static _Thread_local const SGCaptureInputRestoration *SGRestoringInput;
static _Atomic(IMP) SGAddUnconnectedInputPredecessor;
static _Atomic(IMP) SGRemoveInputPredecessor;
static _Atomic(IMP) SGAddOutputPredecessor;
static _Atomic(IMP) SGAddUnconnectedOutputPredecessor;
static _Atomic(IMP) SGRemoveOutputPredecessor;
static _Atomic(IMP) SGAddConnectionPredecessor;
static _Atomic(IMP) SGCanAddConnectionPredecessor;
static _Atomic(IMP) SGRemoveConnectionPredecessor;
static _Atomic(IMP) SGVideoDelegatePredecessor;
static _Atomic(IMP) SGAudioDelegatePredecessor;
static _Atomic(IMP) SGMetadataDelegatePredecessor;
static _Atomic(IMP) SGDepthDelegatePredecessor;
static _Atomic(IMP) SGVideoGetDelegatePredecessor;
static _Atomic(IMP) SGAudioGetDelegatePredecessor;
static _Atomic(IMP) SGMetadataGetDelegatePredecessor;
static _Atomic(IMP) SGDepthGetDelegatePredecessor;
static _Atomic(IMP) SGMetadataGetQueuePredecessor;
static _Atomic(IMP) SGDepthGetQueuePredecessor;
typedef id (*SGCaptureSynchronizerInitializer)(id __attribute__((ns_consumed)), SEL, NSArray *) __attribute__((ns_returns_retained));
static _Atomic(IMP) SGSynchronizerInitPredecessor;
static NSArray<AVCaptureOutput *> *(*SGSynchronizerOutputsOriginal)(id, SEL);
static _Atomic(IMP) SGSynchronizerDelegatePredecessor;
static _Atomic(IMP) SGSynchronizerDelegateGetterPredecessor;
static _Atomic(IMP) SGSynchronizedLookupPredecessor, SGSynchronizedSubscriptPredecessor, SGSynchronizedCountPredecessor;
static _Atomic(IMP) SGSynchronizedEnumerationPredecessor, SGSynchronizedDescriptionPredecessor, SGSynchronizedDebugDescriptionPredecessor;
static _Atomic(IMP) SGConnectionPredecessor;
static _Atomic(IMP) SGExposureTargetOffsetPredecessor, SGExposureISOPredecessor, SGExposureDurationPredecessor;
static _Atomic(IMP) SGAdjustingExposurePredecessor, SGAdjustingFocusPredecessor, SGAdjustingWhiteBalancePredecessor;
static _Atomic(IMP) SGFocusModePredecessor;
static const void *SGFocusModeImage;
static _Atomic(IMP) SGLensPositionPredecessor, SGDeviceWhiteBalancePredecessor, SGGrayWorldWhiteBalancePredecessor;
static _Atomic(IMP) SGCaptureFigNotificationPredecessor;
static BOOL SGCaptureFigNotificationInstalled;
static CFStringRef SGCaptureSubjectAreaChanged;
typedef void (*SGCaptureAdjustmentSetter)(id, SEL, BOOL);
typedef void (*SGCaptureFigNotificationHandler)(id, SEL, CFStringRef, id);
typedef struct {
    const char *eventSymbol;
    const char *setterName;
    NSString *__unsafe_unretained key;
    CFStringRef event;
    SEL selector;
    SGCaptureAdjustmentSetter setter;
} SGCaptureAdjustment;
typedef struct {
    SGCaptureAdjustment adjustment;
    CFStringRef propertyKey;
    Class observedClass;
    _Atomic(IMP) observedPredecessor;
} SGCaptureTerminalAdjustment;
static SGCaptureTerminalAdjustment SGCaptureTerminalAdjustments[] = {
    {{"kFigCaptureSourceProperty_AdjustingExposure", "_setAdjustingExposure:", @"adjustingExposure"}},
    {{"kFigCaptureSourceProperty_AdjustingWhiteBalance", "_setAdjustingWhiteBalance:", @"adjustingWhiteBalance"}},
};
static SGCaptureAdjustment SGCaptureFocusAdjustment = {
    "kFigCaptureSourceProperty_AdjustingFocus", "_setAdjustingFocus:", @"adjustingFocus",
};
static Class SGCaptureAdjustmentDeviceClass;
static Class SGCaptureFocusObservedClass;
static _Atomic(IMP) SGCaptureFocusObservedSetterPredecessor;
static SGFunctionRange SGCaptureFigHandlerRange, SGCaptureTerminalEventCallRange;
static _Thread_local const void *SGCaptureProtectedFocusDevice;
typedef struct {
    const void *device;
    const SGCaptureTerminalAdjustment *adjustment;
} SGCaptureTerminalEvent;
static _Thread_local const SGCaptureTerminalEvent *SGCaptureProtectedTerminalEvent;
static _Atomic(IMP) SGCaptureWillChangePredecessor, SGCaptureDidChangePredecessor;
static BOOL SGCaptureMeasurementPairReady;
typedef struct {
    NSString *__unsafe_unretained key;
    NSUInteger depth;
    NSUInteger suppressedDepth;
} SGCaptureMeasurementKeyPair;
typedef struct {
    const void *device;
    SGFunctionRange source;
    // The frame-duration notification can be nested inside exposure duration.
    SGCaptureMeasurementKeyPair keys[2];
} SGCaptureMeasurementPair;
static _Thread_local SGCaptureMeasurementPair *SGCaptureProtectedMeasurementPair;
typedef struct {
    const char *symbol;
    NSString *__unsafe_unretained key;
    NSString *__unsafe_unretained nestedKey;
    CFStringRef event;
} SGCaptureMeasurementEvent;
static SGCaptureMeasurementEvent SGCaptureMeasurementEvents[] = {
    {"kFigCaptureSourceProperty_ISO", @"ISO", nil, NULL},
    {"kFigCaptureSourceProperty_ExposureDuration", @"exposureDuration", @"activeVideoMaxFrameDuration", NULL},
    {"kFigCaptureSourceProperty_ExposureTargetOffset", @"exposureTargetOffset", nil, NULL},
    {"kFigCaptureSourceProperty_FocusLensPosition", @"lensPosition", nil, NULL},
    {"kFigCaptureSourceProperty_AdjustingFocus", @"focusMode", nil, NULL},
    {"kFigCaptureSourceProperty_DeviceWhiteBalanceGains", @"deviceWhiteBalanceGains", nil, NULL},
    {"kFigCaptureSourceProperty_GrayWorldDeviceWhiteBalanceGains", @"grayWorldDeviceWhiteBalanceGains", nil, NULL},
};
static SGCaptureMeasurementEvent SGCapturePressureEvent = {
    "kFigCaptureSourceProperty_SystemPressureState", @"systemPressureState", nil, NULL,
};
static _Atomic(IMP) SGAudioChannelAveragePredecessor, SGAudioChannelPeakPredecessor;
typedef void (*SGStillSubmission)(id, SEL, AVCaptureConnection *, void (^)(CMSampleBufferRef, NSError *));
typedef void (^SGStillBracketHandler)(CMSampleBufferRef, AVCaptureBracketedStillImageSettings *, NSError *);
typedef void (*SGStillBracketSubmission)(id, SEL, AVCaptureConnection *, NSArray<AVCaptureBracketedStillImageSettings *> *, SGStillBracketHandler);
typedef void (*SGPhotoSubmission)(id, SEL, AVCapturePhotoSettings *, id<AVCapturePhotoCaptureDelegate>);
static _Atomic(IMP) SGStillCapturePredecessor, SGStillBracketCapturePredecessor;
static _Atomic(IMP) SGStillCapturingPredecessor, SGPhotoCapturePredecessor;
static _Atomic(IMP) SGSynchronizedMetadataPredecessor;
static BOOL SGStillMethod(Class cls, SEL selector, const char *result, NSUInteger count, const char **arguments);
static CMTime SGCaptureCurrentTimestamp(SGCaptureSessionState *state);
static void SGRefreshSynchronizer(SGCaptureSynchronizerState *state);
static void SGRestoreSynchronizers(SGCaptureSessionState *owner);
static void SGSetTrackedSynchronizerDelegate(SGCaptureSynchronizerState *state, AVCaptureDataOutputSynchronizer *nativeSynchronizer,
                                            id delegate, dispatch_queue_t queue);

static SGCaptureStillState *SGStill(AVCaptureOutput *output) {
    if (!SGStillReady || ![output isKindOfClass:SGStillClass]) return nil;
    @synchronized (output) {
        SGCaptureStillState *state = objc_getAssociatedObject(output, &SGStillKey);
        if (!state) { state = [SGCaptureStillState new]; objc_setAssociatedObject(output, &SGStillKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
        return state;
    }
}

static SGCapturePhotoState *SGPhoto(AVCaptureOutput *output) {
    if (!SGPhotoReady || ![output isKindOfClass:SGPhotoOutputClass]) return nil;
    @synchronized (output) {
        SGCapturePhotoState *state = objc_getAssociatedObject(output, &SGPhotoKey);
        if (!state) { state = [SGCapturePhotoState new]; objc_setAssociatedObject(output, &SGPhotoKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
        return state;
    }
}

static BOOL SGVideoOutput(AVCaptureOutput *output) {
    return [output isKindOfClass:NSClassFromString(@"AVCaptureVideoDataOutput")];
}

static BOOL SGAudioOutput(AVCaptureOutput *output) {
    return [output isKindOfClass:NSClassFromString(@"AVCaptureAudioDataOutput")];
}

static BOOL SGMetadataOutput(AVCaptureOutput *output) {
    return SGMetadataClass && [output isKindOfClass:SGMetadataClass];
}

static BOOL SGDepthOutput(AVCaptureOutput *output) {
    Class cls = NSClassFromString(@"AVCaptureDepthDataOutput");
    return cls && [output isKindOfClass:cls];
}

static AVMediaType SGCaptureConnectionMediaType(AVCaptureOutput *output) {
    if (SGAudioOutput(output)) return AVMediaTypeAudio;
    if (SGDepthOutput(output)) return AVMediaTypeDepthData;
    if (SGMetadataConnectionTypes && SGMetadataOutput(output)) {
        SEL selector = sel_registerName("connectionMediaTypes");
        if (class_getMethodImplementation(object_getClass(output), selector) == (IMP)SGMetadataConnectionTypes) {
            // AVFoundation selects the object metadata port type for the host's linkage.
            NSArray *types = SGMetadataConnectionTypes(output, selector);
            if ([types isKindOfClass:NSArray.class] && types.count == 1) {
                if ([AVMediaTypeMetadataObject isEqual:types.firstObject]) return AVMediaTypeMetadataObject;
                if ([AVMediaTypeMetadata isEqual:types.firstObject]) return AVMediaTypeMetadata;
            }
        }
    }
    return AVMediaTypeVideo;
}

static Class SGCameraAuxiliaryClass(AVCaptureOutput *output) {
    Class cls = object_getClass(output);
    if (!cls || cls == SGCameraCalibrationOutput.outputClass || cls == SGCameraVisionOutput.outputClass) return cls;
    Class base = class_getSuperclass(cls);
    if (!base || (base != SGCameraCalibrationOutput.outputClass && base != SGCameraVisionOutput.outputClass)) return Nil;
    // KVO creates the notifying class after the graph is built. Verify its Foundation class accessor once.
    if (objc_getAssociatedObject(cls, &SGCameraObservationClassKey) == base) return base;
    Method accessor = class_getInstanceMethod(cls, @selector(class));
    if (!accessor || accessor == class_getInstanceMethod(base, @selector(class)) ||
        !SGStillMethod(cls, @selector(class), @encode(Class), 0, NULL)) return Nil;
    const char *path = SGCaptureMethodImagePath(accessor);
    if (!path || strcmp(path, "/System/Library/Frameworks/Foundation.framework/Foundation") ||
        [output class] != base) return Nil;
    objc_setAssociatedObject(cls, &SGCameraObservationClassKey, base, OBJC_ASSOCIATION_ASSIGN);
    return base;
}

static NSString *SGSynchronizedModule(AVCaptureOutput *output) {
    if (SGAudioOutput(output)) return @"microphone";
    if (SGVideoOutput(output) || SGMetadataOutput(output) || SGDepthOutput(output)) return @"camera";
    // ARKit needs calibration and vision alongside its video frames during microphone muting.
    Class cls = SGCameraAuxiliaryClass(output);
    SGCaptureMediaTypes getter;
    NSString *mediaType;
    if (cls && cls == SGCameraCalibrationOutput.outputClass) {
        getter = SGCameraCalibrationOutput.connectionTypes;
        mediaType = @"cacd";
    } else if (cls && cls == SGCameraVisionOutput.outputClass) {
        getter = SGCameraVisionOutput.connectionTypes;
        mediaType = @"visn";
    } else return nil;
    SEL selector = sel_registerName("connectionMediaTypes");
    if (class_getMethodImplementation(object_getClass(output), selector) != (IMP)getter) return nil;
    NSArray *types = getter(output, selector);
    return [types isKindOfClass:NSArray.class] && types.count == 1 && [mediaType isEqual:types.firstObject] ? @"camera" : nil;
}

static void SGCancelStream(SGCaptureStream *stream) {
    @synchronized (stream) {
        stream.generation++;
        stream.pending = NO;
        if (stream.timer) dispatch_source_cancel(stream.timer);
        stream.timer = nil;
    }
}

static SGCaptureStream *SGStream(AVCaptureOutput *output) {
    if (!SGVideoOutput(output) && !SGAudioOutput(output) && !(SGMetadataReady && SGMetadataOutput(output)) &&
        !(SGDepthReady && SGDepthOutput(output))) return nil;
    @synchronized (output) {
        SGCaptureStream *stream = objc_getAssociatedObject(output, &SGStreamKey);
        if (!stream) {
            stream = [SGCaptureStream new];
            stream.output = output;
            stream.module = SGAudioOutput(output) ? @"microphone" : @"camera";
            objc_setAssociatedObject(output, &SGStreamKey, stream, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return stream;
    }
}

static BOOL SGInputMaySupplyAudio(AVCaptureInput *input) {
    if ([input isKindOfClass:AVCaptureDeviceInput.class] &&
        [((AVCaptureDeviceInput *)input).device hasMediaType:AVMediaTypeAudio]) return YES;
    NSArray<AVCaptureInputPort *> *ports = input.ports;
    if (!ports.count) return YES;
    for (AVCaptureInputPort *port in ports) {
        NSString *type = port.mediaType;
        if (!type || [type isEqual:AVMediaTypeAudio]) return YES;
    }
    return NO;
}

static void SGRememberNativeAudio(SGCaptureSessionState *state, NSArray<AVCaptureInput *> *inputs) {
    if (state.admittedAudio) return;
    for (AVCaptureInput *input in inputs) {
        if (SGInputMaySupplyAudio(input)) {
            state.admittedAudio = YES;
            break;
        }
    }
}

static void SGTrackRegisteredMetadataPorts(SGCaptureStream *stream, AVCaptureOutput *output) {
    stream.metadataPorts = [NSHashTable hashTableWithOptions:NSPointerFunctionsWeakMemory |
        NSPointerFunctionsObjectPointerPersonality];
    for (AVCaptureConnection *connection in output.connections)
        for (AVCaptureInputPort *port in connection.inputPorts) [stream.metadataPorts addObject:port];
}

static void SGTrackRestorableConnection(SGCaptureSessionState *state, SGCaptureStream *stream,
                                        AVCaptureConnection *connection) {
    if (stream.metadataPorts) {
        for (AVCaptureInputPort *port in connection.inputPorts) {
            [stream.metadataPorts addObject:port];
            [stream.deferredMetadataPorts removeObject:port];
        }
    }
    if (!state.restorableConnections) state.restorableConnections = [NSHashTable hashTableWithOptions:
        NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality];
    [state.restorableConnections addObject:connection];
}

static SGCaptureSessionState *SGSession(AVCaptureSession *session) {
    @synchronized (session) {
        SGCaptureSessionState *state = objc_getAssociatedObject(session, &SGSessionKey);
        if (!state) {
            state = [SGCaptureSessionState new];
            state.session = session;
            state.inputs = [SG_CAPTURE_PREDECESSOR(SGCaptureSessionInputs, SGInputs)(session, @selector(inputs)) mutableCopy];
            SGRememberNativeAudio(state, state.inputs);
            state.unconnectedInputs = [NSHashTable hashTableWithOptions:NSPointerFunctionsStrongMemory | NSPointerFunctionsObjectPointerPersonality];
            state.withheldInputs = [NSHashTable hashTableWithOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality];
            state.retainedConnections = [NSMutableArray new];
            state.requested = SG_CAPTURE_PREDECESSOR(SGCaptureSessionRunning, SGRunning)(session, @selector(isRunning));
            state.appliedCamera = SGRule(@"camera");
            state.appliedMicrophone = SGRule(@"microphone");
            objc_setAssociatedObject(session, &SGSessionKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            for (AVCaptureOutput *output in session.outputs) {
                SGCaptureStream *stream = SGStream(output);
                if (stream && SGMetadataOutput(output)) SGTrackRegisteredMetadataPorts(stream, output);
                stream.owner = state;
                SGStill(output).owner = state;
                SGPhoto(output).owner = state;
            }
            @synchronized (SGSessions) { [SGSessions addObject:state]; }
        }
        return state;
    }
}

BOOL SGCaptureSupportsARFrames(void) {
    return SGCaptureReady && SGCanAddConnectionReady && SGSynchronizerReady && SGPrepareDroppedCalibration();
}

static AVCaptureSession *SGARVideoReceiverSession(SGCaptureSessionState *state, id delegate) {
    const SGARCaptureMethods *access = state.arCapture;
    if (!access || object_getClass(delegate) != access->receiverClass) return nil;
    AVCaptureSession *session = state.session;
    id owner = state.arOwner;
    if (!session || !owner || object_getIvar(owner, access->ownerSession) != session ||
        object_getIvar(delegate, access->receiverSession) != session) return nil;
    return access->receiverCaptureSession(delegate, sel_registerName("captureSession")) == session ? session : nil;
}

static BOOL SGARAudioOnlyInput(AVCaptureInput *input) {
    if (![input isKindOfClass:AVCaptureDeviceInput.class]) return NO;
    AVCaptureDevice *device = ((AVCaptureDeviceInput *)input).device;
    return [device hasMediaType:AVMediaTypeAudio] && ![device hasMediaType:AVMediaTypeVideo];
}

static BOOL SGProtectedInput(SGCaptureSessionState *state, AVCaptureInput *input) {
    if (state.arCapture && state.arOwner) {
        // ARKit validates its explicit connections against the idle session's actual inputs.
        // startRunning sets requested before applying the rules to that same graph.
        if (!state.requested && !SG_CAPTURE_PREDECESSOR(SGCaptureSessionRunning, SGRunning)(state.session, @selector(isRunning)))
            return NO;
        if (SGCurrentMode(@"camera") != SGModeNative)
            return SGCurrentMode(@"microphone") != SGModeNative || !SGARAudioOnlyInput(input);
    }
    for (AVCaptureInputPort *port in input.ports) {
        if (([port.mediaType isEqual:AVMediaTypeVideo] || [port.mediaType isEqual:AVMediaTypeDepthData]) &&
            SGCurrentMode(@"camera") != SGModeNative) return YES;
        if ([port.mediaType isEqual:AVMediaTypeAudio] && SGCurrentMode(@"microphone") != SGModeNative) return YES;
    }
    return NO;
}

static BOOL SGVirtualOutputs(SGCaptureSessionState *state) {
    if (state.arCapture && state.arOwner && SGCurrentMode(@"camera") != SGModeNative) return YES;
    for (AVCaptureOutput *output in state.session.outputs) {
        SGCaptureStream *stream = SGStream(output);
        if (stream && !SGDepthOutput(output) && SGCurrentMode(stream.module) == SGModeSpoof) {
            if (!SGMetadataOutput(output)) return YES;
            @synchronized (stream) {
                // Direct metadata delivery needs a connection; synthetic synchronized metadata does not.
                if (stream.connection || (SGSynchronizedObjectsReady && stream.synchronizers.count)) return YES;
            }
        }
        if (SGStill(output) && SGCurrentMode(@"camera") == SGModeSpoof) return YES;
        if (SGPhoto(output) && SGCurrentMode(@"camera") == SGModeSpoof) return YES;
    }
    return NO;
}

static BOOL SGCaptureProtectionApplies(SGCaptureSessionState *state) {
    for (AVCaptureInput *input in state.inputs) if (SGProtectedInput(state, input)) return YES;
    for (AVCaptureOutput *output in state.session.outputs) {
        SGCaptureStream *stream = SGStream(output);
        if (stream && SGCurrentMode(stream.module) != SGModeNative) return YES;
        if (SGStill(output) && SGCurrentMode(@"camera") != SGModeNative) return YES;
        if (SGPhoto(output) && SGCurrentMode(@"camera") != SGModeNative) return YES;
        if (SGDepthOutput(output) && SGCurrentMode(@"camera") != SGModeNative) return YES;
    }
    return NO;
}

static void SGRememberConnections(SGCaptureSessionState *state) {
    NSMutableArray *connections = [NSMutableArray new];
    for (AVCaptureOutput *output in state.session.outputs) {
        SGCaptureStream *stream = SGStream(output);
        SGCaptureStillState *still = SGStill(output);
        SGCapturePhotoState *photo = SGPhoto(output);
        if (!stream && !still && !photo) continue;
        AVMediaType mediaType = SGCaptureConnectionMediaType(output);
        AVCaptureConnection *connection = SG_CAPTURE_PREDECESSOR(SGCaptureConnectionGetter, SGConnection)(output, @selector(connectionWithMediaType:), mediaType);
        NSHashTable<AVCaptureInputPort *> *metadataPorts = stream.metadataPorts;
        AVCaptureConnection *cached = stream ? stream.connection : (still ? still.connection : photo.connection);
        if (!connection && cached && metadataPorts) {
            // A removed port also invalidates a detached connection with a different identity.
            NSArray<AVCaptureInputPort *> *ports = cached.inputPorts;
            if (ports.count) {
                connection = cached;
                for (AVCaptureInputPort *port in ports) if (![metadataPorts containsObject:port]) {
                    connection = nil;
                    break;
                }
            }
        } else if (!connection) connection = cached;
        BOOL hasMatchingPort = NO;
        if (!connection) {
            for (AVCaptureInput *input in state.inputs) {
                NSMutableArray *ports = [NSMutableArray new];
                for (AVCaptureInputPort *port in input.ports) if ([port.mediaType isEqual:mediaType]) {
                    hasMatchingPort = YES;
                    if (!metadataPorts || [metadataPorts containsObject:port]) [ports addObject:port];
                }
                if (ports.count) {
                    connection = [AVCaptureConnection connectionWithInputPorts:ports output:output];
                    break;
                }
            }
        }
        if (!connection && SGMetadataOutput(output)) {
            if (cached && !cached.inputPorts.count) connection = cached;
            else if (!hasMatchingPort && SGMetadataReady && SGCurrentMode(@"camera") == SGModeSpoof &&
                     SGMetadataEmptyConnectionAllowed(output) && SGCurrentMode(@"camera") == SGModeSpoof) {
                connection = [AVCaptureConnection connectionWithInputPorts:@[] output:output];
            }
        }
        stream.connection = connection;
        still.connection = connection;
        photo.connection = connection;
        if (connection) [connections addObject:connection];
    }
    state.retainedConnections = connections;
}

static BOOL SGUnrequestedMetadataConnection(AVCaptureConnection *connection, AVCaptureInput *input,
                                            NSHashTable<AVCaptureInputPort *> *requestedPorts) {
    if (!requestedPorts) return NO;
    NSArray<AVCaptureInputPort *> *ports = connection.inputPorts;
    if (!ports.count) return NO;
    for (AVCaptureInputPort *port in ports)
        if (port.input != input || [requestedPorts containsObject:port]) return NO;
    return YES;
}

static BOOL SGConnectionUsesInput(AVCaptureConnection *connection, AVCaptureInput *input) {
    for (AVCaptureInputPort *port in connection.inputPorts) if (port.input == input) return YES;
    return NO;
}

static BOOL SGConnectionWouldReplaceIsolated(AVCaptureConnection *connection,
                                             NSArray<AVCaptureConnection *> *isolated) {
                                             AVCaptureOutput *output = connection.output;
    if (!output || !isolated.count) return NO;
    NSArray<AVCaptureInputPort *> *ports = connection.inputPorts;
    if (!ports.count) return NO;
    for (AVCaptureConnection *original in isolated) {
        if (original == connection || original.output != output) continue;
        NSArray<AVCaptureInputPort *> *originalPorts = original.inputPorts;
        if (originalPorts.count != ports.count) continue;
        BOOL same = YES;
        for (NSUInteger i = 0; i < ports.count; i++) if (ports[i] != originalPorts[i]) {
            same = NO;
            break;
        }
        if (same) return YES;
    }
    return NO;
}

static NSArray *SGInputConnectionCandidates(AVCaptureSession *session, SEL selector, AVCaptureInputPort *port) {
    NSArray *(*original)(AVCaptureSession *, SEL, AVCaptureInputPort *) = (void *)
        atomic_load_explicit(&SGInputConnectionCandidatesPredecessor, memory_order_acquire);
    const SGCaptureInputRestoration *scope = SGRestoringInput;
    if (!SGInputConnectionCandidatesReady || !scope || scope->session != session) return original(session, selector, port);
    const void *caller = __builtin_return_address(0);
#if __has_feature(ptrauth_calls)
    caller = ptrauth_strip(caller, ptrauth_key_return_address);
#endif
    uintptr_t pc = (uintptr_t)caller;
    if (pc <= SGAddInputCallerRange.begin || pc > SGAddInputCallerRange.end)
        return original(session, selector, port);

    SGRestoringInput = NULL;
    @try {
        NSArray *candidates = original(session, selector, port);
        if (port.input != scope->input || ![candidates isKindOfClass:NSArray.class]) return candidates;
        NSMutableArray *accepted = nil;
        for (NSUInteger i = 0; i < candidates.count; i++) {
            AVCaptureConnection *connection = candidates[i];
            AVCaptureOutput *output = [connection isKindOfClass:AVCaptureConnection.class] ? connection.output : nil;
            if (output && (SGUnrequestedMetadataConnection(connection, scope->input, [scope->metadataPorts objectForKey:output]) ||
                SGConnectionWouldReplaceIsolated(connection, scope->isolatedConnections))) {
                if (!accepted) accepted = [[candidates subarrayWithRange:NSMakeRange(0, i)] mutableCopy];
            } else if (accepted) [accepted addObject:connection];
        }
        return accepted ?: candidates;
    } @finally {
        SGRestoringInput = scope;
    }
}

static BOOL SGRestoreRegularInput(SGCaptureSessionState *state, AVCaptureSession *session, AVCaptureInput *input, BOOL admitsAudio) {
    // Use only the outputs we acquired before entering the framework's graph lock.
    __attribute__((objc_precise_lifetime)) NSMapTable<AVCaptureOutput *, NSHashTable<AVCaptureInputPort *> *> *metadataPorts = nil;
    if (SGInputConnectionCandidatesReady) {
        for (AVCaptureOutput *output in session.outputs) {
            SGCaptureStream *stream = objc_getAssociatedObject(output, &SGStreamKey);
            if (!stream.metadataPorts) continue;
            if (!metadataPorts) metadataPorts = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsStrongMemory |
                NSPointerFunctionsObjectPointerPersonality valueOptions:NSPointerFunctionsStrongMemory];
            [metadataPorts setObject:stream.metadataPorts forKey:output];
        }
    }
    __attribute__((objc_precise_lifetime)) NSArray<AVCaptureConnection *> *isolated = [state.isolatedConnections copy];
    if (SGProtectedInput(state, input)) return NO;
    SGCaptureInputRestoration scope = {session, input, metadataPorts, isolated};
    const SGCaptureInputRestoration *previous = SGRestoringInput;
    SGRestoringInput = metadataPorts.count || isolated.count ? &scope : NULL;
    if (admitsAudio) state.admittedAudio = YES;
    @try { SG_CAPTURE_PREDECESSOR(SGCaptureGraphMutation, SGAddInput)(session, @selector(addInput:), input); }
    @finally { SGRestoringInput = previous; }

    // An implementation can form connections through a different native path.
    for (AVCaptureOutput *output in session.outputs) {
        if (!SGMetadataOutput(output)) continue;
        NSHashTable<AVCaptureInputPort *> *requestedPorts = SGStream(output).metadataPorts;
        if (!requestedPorts) continue;
        for (AVCaptureConnection *connection in output.connections)
            if (SGUnrequestedMetadataConnection(connection, input, requestedPorts) ||
                (state.isolatedConnections.count && SGConnectionUsesInput(connection, input) &&
                 SGConnectionWouldReplaceIsolated(connection, state.isolatedConnections)))
                SG_CAPTURE_PREDECESSOR(SGCaptureGraphMutation, SGRemoveConnection)(session, @selector(removeConnection:), connection);
    }
    return YES;
}

static void SGParkConnections(SGCaptureSessionState *state, AVCaptureInput *input) {
    if (!SGCanAddConnectionReady) return;
    NSArray *outputs = state.session.outputs;
    for (AVCaptureConnection *connection in state.restorableConnections.allObjects) {
        AVCaptureOutput *output = connection.output;
        if (!output || [outputs indexOfObjectIdenticalTo:output] == NSNotFound ||
            [output.connections indexOfObjectIdenticalTo:connection] == NSNotFound ||
            !SGConnectionUsesInput(connection, input)) continue;
        if (!state.isolatedConnections) state.isolatedConnections = [NSMutableArray new];
        if ([state.isolatedConnections indexOfObjectIdenticalTo:connection] == NSNotFound)
            [state.isolatedConnections addObject:connection];
    }
}

static BOOL SGConnectionEndpointsAreAvailable(SGCaptureSessionState *state, AVCaptureSession *session,
                                              AVCaptureConnection *connection) {
                                              AVCaptureOutput *output = connection.output;
    if (!output || [session.outputs indexOfObjectIdenticalTo:output] == NSNotFound) return NO;
    NSArray<AVCaptureInput *> *inputs = SG_CAPTURE_PREDECESSOR(SGCaptureSessionInputs, SGInputs)(session, @selector(inputs));
    NSArray<AVCaptureInputPort *> *ports = connection.inputPorts;
    for (AVCaptureInputPort *port in ports) {
        AVCaptureInput *input = port.input;
        if (!input || [inputs indexOfObjectIdenticalTo:input] == NSNotFound || SGProtectedInput(state, input)) return NO;
    }
    return ports.count != 0;
}

static void SGForgetRemovedConnection(SGCaptureSessionState *state, SGCaptureStream *stream,
                                      AVCaptureOutput *output, AVCaptureConnection *connection,
                                      NSArray<AVCaptureInputPort *> *ports) {
    [state.restorableConnections removeObject:connection];
    [state.isolatedConnections removeObjectIdenticalTo:connection];
    if (stream.connection == connection) stream.connection = nil;
    if (!ports.count) return;

    NSArray *registered = output.connections;
    for (AVCaptureInputPort *port in ports) {
        BOOL shared = NO;
        for (AVCaptureConnection *remaining in registered)
            if ([remaining.inputPorts indexOfObjectIdenticalTo:port] != NSNotFound) { shared = YES; break; }
        if (!shared) for (AVCaptureConnection *remaining in state.isolatedConnections)
            if (remaining.output == output && [remaining.inputPorts indexOfObjectIdenticalTo:port] != NSNotFound) {
                shared = YES;
                break;
            }
        if (!shared) {
            [stream.metadataPorts removeObject:port];
            [stream.deferredMetadataPorts removeObject:port];
        }
    }
}

static void SGAddRestoredConnection(SGCaptureSessionState *state, AVCaptureSession *session,
                                    AVCaptureConnection *connection) {
                                    AVCaptureOutput *output = connection.output;
    SGCaptureStream *stream = objc_getAssociatedObject(output, &SGStreamKey);
    NSArray<AVCaptureInputPort *> *ports = connection.inputPorts;
    [state.isolatedConnections removeObjectIdenticalTo:connection];
    SG_CAPTURE_PREDECESSOR(SGCaptureGraphMutation, SGAddConnection)(session, @selector(addConnection:), connection);
    // An output's notification observer may have removed the edge during native add.
    NSArray *registered = output.connections;
    if (registered.count && [registered indexOfObjectIdenticalTo:connection] != NSNotFound)
        SGTrackRestorableConnection(state, stream, connection);
    else
        SGForgetRemovedConnection(state, stream, output, connection, ports);
}

static void SGRestoreIsolatedConnections(SGCaptureSessionState *state, AVCaptureSession *session,
                                         NSArray<AVCaptureInput *> *restoredInputs) {
    for (AVCaptureConnection *connection in [state.isolatedConnections copy]) {
        if (restoredInputs) {
            BOOL usesRestoredInput = NO;
            for (AVCaptureInput *input in restoredInputs)
                if (SGConnectionUsesInput(connection, input)) { usesRestoredInput = YES; break; }
            if (!usesRestoredInput) continue;
        }
        NSArray *registered = connection.output.connections;
        if (registered.count && [registered indexOfObjectIdenticalTo:connection] != NSNotFound) {
            [state.isolatedConnections removeObjectIdenticalTo:connection];
            continue;
        }
        if (!SGConnectionEndpointsAreAvailable(state, session, connection) ||
            !SG_CAPTURE_PREDECESSOR(SGCaptureGraphCanAdd, SGCanAddConnection)(session, @selector(canAddConnection:), connection) ||
            [state.isolatedConnections indexOfObjectIdenticalTo:connection] == NSNotFound ||
            !SGConnectionEndpointsAreAvailable(state, session, connection)) continue;
        SGAddRestoredConnection(state, session, connection);
    }
}

static BOOL SGDeferredMetadataCandidateIsRequested(SGCaptureStream *stream, AVCaptureConnection *connection,
                                                  NSArray<AVCaptureInput *> *restoredInputs) {
    NSArray<AVCaptureInputPort *> *ports = connection.inputPorts;
    if (!ports.count) return NO;
    for (AVCaptureInputPort *port in ports) {
        AVCaptureInput *input = port.input;
        if (!input || [restoredInputs indexOfObjectIdenticalTo:input] == NSNotFound ||
            ![stream.deferredMetadataPorts containsObject:port]) return NO;
    }
    return YES;
}

static void SGRestoreDeferredMetadataConnections(SGCaptureSessionState *state, AVCaptureSession *session,
                                                NSArray<AVCaptureInput *> *restoredInputs) {
    if (!restoredInputs.count || !SGCanAddConnectionReady || !SGMetadataOutputCandidates) return;
    Class cls = object_getClass(session);
    if (class_getInstanceMethod(cls, @selector(addOutput:)) != class_getInstanceMethod(AVCaptureSession.class, @selector(addOutput:)) ||
        class_getMethodImplementation(cls, SGMetadataOutputCandidatesSelector) != (IMP)SGMetadataOutputCandidates ||
        class_getMethodImplementation(cls, SGMayAddMetadataOutputCandidateSelector) != (IMP)SGMayAddMetadataOutputCandidate) return;

    for (AVCaptureOutput *output in session.outputs) {
        if (!SGMetadataOutput(output)) continue;
        SGCaptureStream *stream = objc_getAssociatedObject(output, &SGStreamKey);
        if (!stream.deferredMetadataPorts.count) continue;
        NSArray *candidates = SGMetadataOutputCandidates(session, SGMetadataOutputCandidatesSelector, output);
        if (![candidates isKindOfClass:NSArray.class]) continue;
        for (AVCaptureConnection *connection in candidates) {
            if (![connection isKindOfClass:AVCaptureConnection.class] || connection.output != output ||
                !SGDeferredMetadataCandidateIsRequested(stream, connection, restoredInputs) ||
                SGConnectionWouldReplaceIsolated(connection, state.isolatedConnections) ||
                !SGMayAddMetadataOutputCandidate(session, SGMayAddMetadataOutputCandidateSelector, connection) ||
                !SG_CAPTURE_PREDECESSOR(SGCaptureGraphCanAdd, SGCanAddConnection)(session, @selector(canAddConnection:), connection) ||
                !SGDeferredMetadataCandidateIsRequested(stream, connection, restoredInputs) ||
                !SGConnectionEndpointsAreAvailable(state, session, connection)) continue;
            SGAddRestoredConnection(state, session, connection);
        }
    }
}

static void SGForgetConnections(SGCaptureSessionState *state, AVCaptureInput *input, AVCaptureOutput *output) {
    for (AVCaptureConnection *connection in state.restorableConnections.allObjects) {
        if (output ? connection.output != output : !SGConnectionUsesInput(connection, input)) continue;
        [state.restorableConnections removeObject:connection];
        [state.isolatedConnections removeObjectIdenticalTo:connection];
    }
}

// Keep the app's requested graph separately. Only permitted inputs enter the running native graph.
static NSArray<AVCaptureInput *> *SGApplyInputs(SGCaptureSessionState *state, BOOL restoreWithheldOnly) {
    AVCaptureSession *session = state.session;
    SGRememberConnections(state);
    NSArray *actual = SG_CAPTURE_PREDECESSOR(SGCaptureSessionInputs, SGInputs)(session, @selector(inputs));
    SGRememberNativeAudio(state, actual);
    NSMutableArray<AVCaptureInput *> *restored = restoreWithheldOnly ? [NSMutableArray new] : nil;
    SGCaptureOriginalDepth++;
    @try {
        for (AVCaptureInput *input in actual) {
            if (SGProtectedInput(state, input)) {
                SGParkConnections(state, input);
                SGPreviewCaptureWillIsolateInput(session, input);
                SG_CAPTURE_PREDECESSOR(SGCaptureGraphMutation, SGRemoveInput)(session, @selector(removeInput:), input);
                if ([state.inputs indexOfObjectIdenticalTo:input] != NSNotFound) [state.withheldInputs addObject:input];
            }
        }
        actual = SG_CAPTURE_PREDECESSOR(SGCaptureSessionInputs, SGInputs)(session, @selector(inputs));
        NSMutableArray<AVCaptureInput *> *restoredUnconnected = nil;
        for (AVCaptureInput *input in state.inputs) {
            if ([actual indexOfObjectIdenticalTo:input] != NSNotFound) {
                [state.withheldInputs removeObject:input];
                continue;
            }
            if ((restoreWithheldOnly && ![state.withheldInputs containsObject:input]) || SGProtectedInput(state, input)) continue;
            if (!SG_CAPTURE_PREDECESSOR(SGCaptureGraphCanAdd, SGCanAddInput)(session, @selector(canAddInput:), input)) {
                // Leave a native admission failure to the next App operation or real policy change.
                if (!SGProtectedInput(state, input)) [state.withheldInputs removeObject:input];
                continue;
            }
            BOOL admitsAudio = !state.admittedAudio && SGInputMaySupplyAudio(input);
            if ([state.unconnectedInputs containsObject:input]) {
                if (SGProtectedInput(state, input)) continue;
                if (admitsAudio) state.admittedAudio = YES;
                SG_CAPTURE_PREDECESSOR(SGCaptureGraphMutation, SGAddUnconnectedInput)(session, @selector(addInputWithNoConnections:), input);
                if (SGMetadataOutputCandidates) {
                    if (!restoredUnconnected) restoredUnconnected = [NSMutableArray new];
                    [restoredUnconnected addObject:input];
                }
            } else if (!SGRestoreRegularInput(state, session, input, admitsAudio)) continue;
            [restored addObject:input];
            [state.withheldInputs removeObject:input];
        }
        if (!restoreWithheldOnly || restored.count) SGRestoreIsolatedConnections(state, session, restored);
        SGRestoreDeferredMetadataConnections(state, session, restoredUnconnected);
    } @finally {
        SGCaptureOriginalDepth--;
    }
    return restored;
}

static CMFormatDescriptionRef SGCopyPortFormat(AVCaptureConnection *connection, CMMediaType type) CF_RETURNS_RETAINED {
    for (AVCaptureInputPort *port in connection.inputPorts) {
        CMFormatDescriptionRef format = port.formatDescription;
        if (!format) continue;
        CFRetain(format);
        if (CMFormatDescriptionGetMediaType(format) == type) return format;
        CFRelease(format);
    }
    return NULL;
}

static CMSampleBufferRef SGBlackRawSample(NSDictionary *settings, CMVideoDimensions dimensions, CMSampleTimingInfo timing,
                                         NSString **failure) CF_RETURNS_RETAINED {
    // Compressed output requires an encoder; never substitute an unrelated byte layout.
    if (settings[AVVideoCodecKey]) {
        if (failure) *failure = @"The requested output uses a video codec";
        return NULL;
    }
    NSNumber *width = settings[(__bridge id)kCVPixelBufferWidthKey];
    NSNumber *height = settings[(__bridge id)kCVPixelBufferHeightKey];
    if (width) dimensions.width = width.intValue;
    if (height) dimensions.height = height.intValue;
    if (dimensions.width <= 0 || dimensions.height <= 0) {
        if (failure) *failure = [NSString stringWithFormat:@"Invalid video dimensions: %d × %d", dimensions.width, dimensions.height];
        return NULL;
    }
    OSType pixelFormat = settings[(__bridge id)kCVPixelBufferPixelFormatTypeKey] ? [settings[(__bridge id)kCVPixelBufferPixelFormatTypeKey] unsignedIntValue] : kCVPixelFormatType_32BGRA;
    BOOL biPlanar = pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    BOOL planar = pixelFormat == kCVPixelFormatType_420YpCbCr8Planar || pixelFormat == kCVPixelFormatType_420YpCbCr8PlanarFullRange;
    BOOL rgb = pixelFormat == kCVPixelFormatType_32BGRA || pixelFormat == kCVPixelFormatType_32ARGB;
    if (!biPlanar && !planar && !rgb) {
        if (failure) *failure = [NSString stringWithFormat:@"Unsupported video pixel format: 0x%08x", (unsigned int)pixelFormat];
        return NULL;
    }
    CVPixelBufferRef image = NULL;
    CVReturn result = CVPixelBufferCreate(kCFAllocatorDefault, dimensions.width, dimensions.height, pixelFormat,
                                          (__bridge CFDictionaryRef)@{(__bridge id)kCVPixelBufferIOSurfacePropertiesKey:@{}}, &image);
    // An app can consume the same format and dimensions from a local pixel
    // buffer when the IOSurface allocation fails in its process.
    if (result == kCVReturnAllocationFailed)
        result = CVPixelBufferCreate(kCFAllocatorDefault, dimensions.width, dimensions.height, pixelFormat, NULL, &image);
    if (result != kCVReturnSuccess) {
        if (failure) *failure = [NSString stringWithFormat:@"CVPixelBufferCreate returned %d", result];
        return NULL;
    }
    result = CVPixelBufferLockBaseAddress(image, 0);
    if (result != kCVReturnSuccess) {
        if (failure) *failure = [NSString stringWithFormat:@"CVPixelBufferLockBaseAddress returned %d", result];
        CVPixelBufferRelease(image);
        return NULL;
    }
    if (biPlanar || planar) {
        BOOL fullRange = pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || pixelFormat == kCVPixelFormatType_420YpCbCr8PlanarFullRange;
        for (size_t plane = 0; plane < CVPixelBufferGetPlaneCount(image); plane++) {
            memset(CVPixelBufferGetBaseAddressOfPlane(image, plane), plane ? 128 : (fullRange ? 0 : 16),
                   CVPixelBufferGetBytesPerRowOfPlane(image, plane) * CVPixelBufferGetHeightOfPlane(image, plane));
        }
    } else {
        uint8_t *base = CVPixelBufferGetBaseAddress(image);
        size_t stride = CVPixelBufferGetBytesPerRow(image);
        memset(base, 0, stride * CVPixelBufferGetHeight(image));
        size_t alpha = pixelFormat == kCVPixelFormatType_32ARGB ? 0 : 3;
        for (size_t y = 0; y < (size_t)dimensions.height; y++) for (size_t x = 0; x < (size_t)dimensions.width; x++) base[y * stride + x * 4 + alpha] = 255;
    }
    CVPixelBufferUnlockBaseAddress(image, 0);
    CMVideoFormatDescriptionRef format = NULL;
    CMSampleBufferRef buffer = NULL;
    OSStatus status = CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, image, &format);
    if (status == noErr) {
        status = CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, image, format, &timing, &buffer);
        if (status != noErr && failure) *failure = [NSString stringWithFormat:@"CMSampleBufferCreateReadyWithImageBuffer returned %d", status];
        CFRelease(format);
    } else if (failure) *failure = [NSString stringWithFormat:@"CMVideoFormatDescriptionCreateForImageBuffer returned %d", status];
    CVPixelBufferRelease(image);
    return buffer;
}

static CMSampleBufferRef SGBlackFrame(AVCaptureVideoDataOutput *output, AVCaptureConnection *connection,
                                     CMTime timestamp, NSString **failure) CF_RETURNS_RETAINED {
    CMFormatDescriptionRef source = SGCopyPortFormat(connection, kCMMediaType_Video);
    CMVideoDimensions dimensions = source ? CMVideoFormatDescriptionGetDimensions(source) : (CMVideoDimensions){640, 480};
    if (source) CFRelease(source);
    CMSampleTimingInfo timing = {CMTimeMake(1, 30), timestamp, kCMTimeInvalid};
    return SGBlackRawSample(output.videoSettings, dimensions, timing, failure);
}

static NSError *SGStillError(NSInteger code) {
    NSString *message = code == 2 ? @"The photo request was stopped." :
        code == 3 ? @"The camera is not ready to take a photo." :
        code == 4 ? @"This Live Photo may include sound while microphone protection is on." :
        code == 5 ? @"Exposure bracketing is unavailable while camera protection is on." :
        @"Reverie could not create a black photo with these settings.";
    return [NSError errorWithDomain:@"dev.torrekie.reverie.capture" code:code userInfo:@{NSLocalizedDescriptionKey:message}];
}

static NSData *SGBlackJPEG(NSDictionary *settings, CMVideoDimensions dimensions) {
    if (dimensions.width <= 0 || dimensions.height <= 0) return nil;
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    if (!colorSpace) return nil;
    CGContextRef context = CGBitmapContextCreate(NULL, dimensions.width, dimensions.height, 8, 0,
        colorSpace, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(colorSpace);
    if (!context) return nil;
    CGContextSetRGBFillColor(context, 0, 0, 0, 1);
    CGContextFillRect(context, CGRectMake(0, 0, dimensions.width, dimensions.height));
    CGImageRef image = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    if (!image) return nil;
    NSMutableData *bytes = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)bytes, CFSTR("public.jpeg"), 1, NULL);
    NSNumber *quality = settings[AVVideoQualityKey];
    NSDictionary *properties = quality ? @{(__bridge id)kCGImageDestinationLossyCompressionQuality:quality} : nil;
    BOOL encoded = NO;
    if (destination) {
        CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)properties);
        encoded = CGImageDestinationFinalize(destination);
    }
    if (destination) CFRelease(destination);
    CGImageRelease(image);
    return encoded ? [bytes copy] : nil;
}

static CMSampleBufferRef SGBlackStillSample(SGCaptureStillRequest *request) CF_RETURNS_RETAINED {
    NSDictionary *settings = request.settings;
    NSString *codec = settings[AVVideoCodecKey];
    if (!codec) {
        CMSampleTimingInfo timing = {CMTimeMake(1, 30), request.timestamp, kCMTimeInvalid};
        return SGBlackRawSample(settings, request.dimensions, timing, NULL);
    }
    if (![codec isEqual:AVVideoCodecTypeJPEG]) return NULL;
    NSData *bytes = SGBlackJPEG(settings, request.dimensions);
    if (!bytes) return NULL;
    CMBlockBufferRef data = NULL;
    CMVideoFormatDescriptionRef format = NULL;
    CMSampleBufferRef sample = NULL;
    size_t size = bytes.length;
    if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, size, kCFAllocatorDefault, NULL, 0, size, 0, &data) == noErr &&
        CMBlockBufferReplaceDataBytes(bytes.bytes, data, 0, size) == noErr &&
        CMVideoFormatDescriptionCreate(kCFAllocatorDefault, kCMVideoCodecType_JPEG, request.dimensions.width, request.dimensions.height, NULL, &format) == noErr) {
        CMSampleTimingInfo timing = {kCMTimeInvalid, request.timestamp, kCMTimeInvalid};
        CMSampleBufferCreateReady(kCFAllocatorDefault, data, format, 1, 1, &timing, 1, &size, &sample);
    }
    if (format) CFRelease(format);
    if (data) CFRelease(data);
    return sample;
}

// Only SGStillQueue changes the virtual count. Observers run without our state lock.
static void SGStillCount(SGCaptureStillRequest *request, BOOL begin) {
    if (request.counted == begin) return;
    SGCaptureStillState *state = request.state;
    AVCaptureOutput *output = request.virtualOutput;
    if (!output || !state) return;
    NSUInteger count; @synchronized (state) { count = state.virtualCount; }
    BOOL notify = (begin ? count == 0 : count == 1) &&
        !SG_CAPTURE_PREDECESSOR(SGCaptureSessionRunning, SGStillCapturing)(output, @selector(isCapturingStillImage));
    if (notify) [output willChangeValueForKey:@"capturingStillImage"];
    @synchronized (state) { state.virtualCount = begin ? count + 1 : count - 1; }
    request.counted = begin;
    if (notify) [output didChangeValueForKey:@"capturingStillImage"];
}

static void SGStillSchedule(SGCaptureStillRequest *request);

static void SGStillDeliver(SGCaptureStillRequest *request, CMSampleBufferRef sample, NSError *error, BOOL native) {
    void (^handler)(CMSampleBufferRef, NSError *);
    BOOL replace = NO;
    @synchronized (request) {
        if (request.completed) return;
        // Never retain or copy an in-flight real sample for protected delivery.
        replace = native && (request.virtualized || request.cancelError || SGCurrentMode(@"camera") != SGModeNative);
        if (!replace) {
            request.completed = YES;
            handler = request.handler; request.handler = nil;
            if (request.cancelError) { error = request.cancelError; sample = NULL; }
        }
    }
    if (replace) { SGStillSchedule(request); return; }
    // Keep native delivery on its original callback thread, immediately after the rule check.
    if (native && handler) { handler(sample, error); handler = nil; }
    SGCaptureStillState *state = request.state;
    @synchronized (state) { [state.requests removeObject:request]; }
    if (request.counted) SGStillCount(request, NO);
    request.virtualOutput = nil; request.settings = nil;
    if (handler) handler(sample, error);
}

static void SGStillSchedule(SGCaptureStillRequest *request) {
    @synchronized (request) {
        if (request.completed || request.virtualized) return;
        request.virtualized = YES;
        request.virtualOutput = request.output;
    }
    dispatch_async(SGStillQueue, ^{
        NSError *error; @synchronized (request) { error = request.cancelError; }
        if (!error && !request.state.owner.requested) error = SGStillError(2);
        if (!error) SGStillCount(request, YES);
        @synchronized (request) { if (request.cancelError) error = request.cancelError; }
        CMSampleBufferRef sample = error ? NULL : SGBlackStillSample(request);
        if (!sample && !error) {
            error = SGStillError(1);
            SGRegisterModule(@"camera", @"partial", [SGCaptureEntries arrayByAddingObject:@"still photo format or encoding could not be synthesized"]);
        }
        SGStillDeliver(request, sample, error, NO);
        if (sample) CFRelease(sample);
    });
}

static void SGStillCancel(SGCaptureStillState *state) {
    NSArray *requests; @synchronized (state) { requests = state.requests.allObjects; }
    for (SGCaptureStillRequest *request in requests) {
        BOOL protectedRequest;
        @synchronized (request) {
            protectedRequest = !request.completed && (request.virtualized || SGCurrentMode(@"camera") != SGModeNative);
            if (protectedRequest) request.cancelError = SGStillError(2);
        }
        if (protectedRequest) SGStillSchedule(request);
    }
}

static void SGStillSessionChanged(SGCaptureSessionState *state, BOOL stopped) {
    for (AVCaptureOutput *output in state.session.outputs) {
        SGCaptureStillState *still = SGStill(output);
        if (!still) continue;
        if (stopped) SGStillCancel(still);
        else if (SGCurrentMode(@"camera") != SGModeNative) {
            NSArray *requests; @synchronized (still) { requests = still.requests.allObjects; }
            for (SGCaptureStillRequest *request in requests) SGStillSchedule(request);
        }
    }
}

static BOOL SGStillCapturing(AVCaptureOutput *output, SEL selector) {
    BOOL native = SG_CAPTURE_PREDECESSOR(SGCaptureSessionRunning, SGStillCapturing)(output, selector);
    if (!SGStillReady) return native;
    SGCaptureStillState *state = SGStill(output);
    @synchronized (state) { return native || state.virtualCount != 0; }
}

static void SGStillCapture(AVCaptureOutput *output, SEL selector, AVCaptureConnection *connection, void (^handler)(CMSampleBufferRef, NSError *)) {
    SGStillSubmission original = SG_CAPTURE_PREDECESSOR(SGStillSubmission, SGStillCapture);
    if (!SGStillReady) { original(output, selector, connection, handler); return; }
    SGCaptureStillState *state = SGStill(output);
    SGCaptureStillRequest *request = [SGCaptureStillRequest new];
    request.output = output; request.state = state; request.handler = handler;
    request.settings = [(id)output outputSettings];
    request.timestamp = SGCaptureCurrentTimestamp(state.owner);
    request.dimensions = (CMVideoDimensions){640, 480};
    for (AVCaptureInputPort *port in connection.inputPorts) {
        CMFormatDescriptionRef format = port.formatDescription;
        if (format && CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video) { request.dimensions = CMVideoFormatDescriptionGetDimensions(format); break; }
    }
    @synchronized (state) { [state.requests addObject:request]; }
    @synchronized (state.owner) {
        if (SGCurrentMode(@"camera") == SGModeNative) {
            @try { original(output, selector, connection, ^(CMSampleBufferRef sample, NSError *error) { SGStillDeliver(request, sample, error, YES); }); }
            @catch (NSException *exception) {
                (void)exception;
                @synchronized (state) { [state.requests removeObject:request]; }
                request.handler = nil; request.settings = nil;
                @throw;
            }
        } else {
            if (!state.owner.requested || !connection || !connection.enabled) request.cancelError = SGStillError(3);
            SGStillSchedule(request);
        }
    }
}

static id SGPhotoSettingObject(id settings, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (!SGStillMethod(object_getClass(settings), selector, @encode(id), 0, NULL)) return nil;
    return ((id (*)(id, SEL))class_getMethodImplementation(object_getClass(settings), selector))(settings, selector);
}

static BOOL SGPhotoSettingFlag(id settings, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (!SGStillMethod(object_getClass(settings), selector, @encode(BOOL), 0, NULL)) return NO;
    return ((BOOL (*)(id, SEL))class_getMethodImplementation(object_getClass(settings), selector))(settings, selector);
}

static BOOL SGPhotoMayHaveLiveMovie(AVCapturePhotoSettings *settings) {
    if (!settings) return NO;
    SEL selector = @selector(livePhotoMovieFileURL);
    return !SGStillMethod(object_getClass(settings), selector, @encode(id), 0, NULL) || settings.livePhotoMovieFileURL != nil;
}

static void SGCaptureModes(SGMode *camera, SGMode *microphone) {
    if (SGReadCaptureModes) SGReadCaptureModes(camera, microphone);
    else {
        *camera = SGCurrentMode(@"camera");
        *microphone = SGCurrentMode(@"microphone");
    }
}

static BOOL SGCaptureModesAreCurrent(SGMode camera, SGMode microphone) {
    SGMode currentCamera, currentMicrophone;
    SGCaptureModes(&currentCamera, &currentMicrophone);
    return currentCamera == camera && currentMicrophone == microphone;
}

static BOOL SGStillBracketProtected(void) {
    SGMode camera, microphone;
    SGCaptureModes(&camera, &microphone);
    return camera != SGModeNative;
}

static void SGStillBracketCapture(AVCaptureOutput *output, SEL selector, AVCaptureConnection *connection,
                                  NSArray<AVCaptureBracketedStillImageSettings *> *settings, SGStillBracketHandler handler) {
    if (!SGStillBracketProtected()) {
        SGStillBracketHandler callback = nil;
        if (handler) callback = ^(CMSampleBufferRef sample, AVCaptureBracketedStillImageSettings *setting, NSError *error) {
            if (sample && SGStillBracketProtected()) handler(NULL, setting, error ?: SGStillError(5));
            else handler(sample, setting, error);
        };
        SG_CAPTURE_PREDECESSOR(SGStillBracketSubmission, SGStillBracketCapture)(output, selector, connection, settings, callback);
        return;
    }

    if (!handler || ![settings isKindOfClass:NSArray.class] || settings.count == 0)
        [NSException raise:NSInvalidArgumentException format:@"Exposure bracketing requires settings and a completion handler."];
    NSArray<AVCaptureBracketedStillImageSettings *> *requested = [settings copy];
    Class settingsClass = [requested.firstObject class];
    for (AVCaptureBracketedStillImageSettings *setting in requested) {
        if (![setting isKindOfClass:AVCaptureBracketedStillImageSettings.class] || [setting class] != settingsClass)
            [NSException raise:NSInvalidArgumentException format:@"All exposure bracket settings must use the same settings class."];
    }

    // A failed bracket may complete with a null sample for each requested setting.
    NSError *error = SGStillError(5);
    dispatch_async(dispatch_get_main_queue(), ^{
        for (AVCaptureBracketedStillImageSettings *setting in requested) handler(NULL, setting, error);
    });
}

typedef NS_ENUM(NSUInteger, SGPhotoProtection) {
    SGPhotoAllowed,
    SGPhotoCameraProtected,
    SGPhotoLiveAudioProtected,
};

static SGPhotoProtection SGPhotoProtectionForRequest(SGCapturePhotoRequest *request) {
    SGMode camera, microphone;
    SGCaptureModes(&camera, &microphone);
    if (camera != SGModeNative) return SGPhotoCameraProtected;
    if (!request.liveMovie || microphone == SGModeNative) return SGPhotoAllowed;
    SGCaptureSessionState *session = request.liveAudioSession;
    // An input removal is no proof that the Live Photo's buffered audio has been cleared.
    return !session || session.admittedAudio ? SGPhotoLiveAudioProtected : SGPhotoAllowed;
}

static BOOL SGPhotoSimpleJPEG(SGCapturePhotoRequest *request) {
    AVCapturePhotoSettings *settings = request.settings;
    if (settings.rawPhotoPixelFormatType || request.brackets.count || request.expectedCount != 1 ||
        ![settings.format[AVVideoCodecKey] isEqual:AVVideoCodecTypeJPEG] ||
        (settings.processedFileType && ![settings.processedFileType isEqual:AVFileTypeJPEG]) ||
        settings.previewPhotoFormat || settings.embeddedThumbnailPhotoFormat || settings.livePhotoMovieFileURL || settings.highResolutionPhotoEnabled) return NO;
    for (NSString *flag in @[@"isDepthDataDeliveryEnabled", @"isPortraitEffectsMatteDeliveryEnabled", @"isCameraCalibrationDataDeliveryEnabled", @"isDualCameraDualPhotoDeliveryEnabled"])
        if (SGPhotoSettingFlag(settings, flag)) return NO;
    return ![SGPhotoSettingObject(settings, @"enabledSemanticSegmentationMatteTypes") count] &&
        ![SGPhotoSettingObject(settings, @"virtualDeviceConstituentPhotoDeliveryEnabledDevices") count];
}

static void SGPhotoFinish(SGCapturePhotoRequest *request) {
    SGCapturePhotoState *state = request.state;
    @synchronized (state) { [state.requests removeObject:request]; }
    @synchronized (request) {
        request.delegate = nil; request.settings = nil; request.resolved = nil;
        request.brackets = nil; request.virtualOutput = nil;
    }
}

static void SGPhotoSchedule(SGCapturePhotoRequest *request, SGPhotoProtection protection);

// Only the request lock changes delivery bookkeeping. A group lets an accepted
// native callback finish on its original thread before synthetic callbacks begin.
static BOOL SGPhotoAcceptNative(SGCapturePhotoRequest *request, SEL selector, AVCaptureResolvedPhotoSettings *resolved, NSDictionary *result) {
    @synchronized (request) {
        if (request.completed || request.virtualized) return NO;
        SGPhotoProtection protection = SGPhotoProtectionForRequest(request);
        if (protection != SGPhotoAllowed) {
            SGPhotoSchedule(request, protection);
            return NO;
        }
        if (resolved) { request.resolved = resolved; request.expectedCount = resolved.expectedPhotoCount; }
        if (selector == @selector(captureOutput:willBeginCaptureForResolvedSettings:)) request.began = YES;
        if (selector == @selector(captureOutput:willCapturePhotoForResolvedSettings:)) request.willCapture = YES;
        if (selector == @selector(captureOutput:didCapturePhotoForResolvedSettings:)) request.didCapture = YES;
        if (selector == @selector(captureOutput:didFinishProcessingLivePhotoToMovieFileAtURL:duration:photoDisplayTime:resolvedSettings:error:))
            request.liveMovieFinished = YES;
        if (result) {
            request.deliveredCount++;
            NSString *key = result[@"key"];
            request.deliveredResults[key] = @([request.deliveredResults[key] unsignedIntegerValue] + 1);
            NSUInteger index = [result[@"index"] unsignedIntegerValue];
            if (index) [request.deliveredPhotoIndices addIndex:index];
        }
        if (selector == @selector(captureOutput:didFinishCaptureForResolvedSettings:error:)) request.completed = YES;
        dispatch_group_enter(request.deliveries);
        return YES;
    }
}

// AVFCapture can deliver a deferred result even when the process registered
// an older SDK's copy of AVCapturePhotoCaptureDelegate.
static BOOL SGPhotoHasDeferredResult(SEL selector) {
    if (selector != sel_registerName("captureOutput:didFinishCapturingDeferredPhotoProxy:error:")) return NO;
    if (protocol_getMethodDescription(@protocol(AVCapturePhotoCaptureDelegate), selector, NO, YES).types) return YES;
    Class proxy = objc_lookUpClass("AVCaptureDeferredPhotoProxy");
    const char *path = proxy ? class_getImageName(proxy) : NULL;
    return path && class_getSuperclass(proxy) == AVCapturePhoto.class && SGPhotoCaptureImage(path);
}

static BOOL SGPhotoResultSignatureMatches(NSMethodSignature *signature) {
    if (signature.numberOfArguments != 5 || strcmp(signature.methodReturnType, @encode(void)) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    for (NSUInteger i = 2; i < 5; i++) {
        const char *argument = [signature getArgumentTypeAtIndex:i];
        if (argument[0] != '@' || argument[1] == '?') return NO;
    }
    return YES;
}

@implementation SGCapturePhotoRequest
- (BOOL)respondsToSelector:(SEL)selector {
    // The framework chooses modern versus sample-buffer processing from these
    // answers. Do not advertise callbacks the application's delegate omits.
    if (selector == @selector(captureOutput:didFinishCaptureForResolvedSettings:error:)) return YES;
    return [super respondsToSelector:selector] || [self.delegate respondsToSelector:selector];
}
- (BOOL)conformsToProtocol:(Protocol *)protocol {
    return [super conformsToProtocol:protocol] || [self.delegate conformsToProtocol:protocol];
}
- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector {
    NSMethodSignature *signature = [super methodSignatureForSelector:selector] ?: [(NSObject *)self.delegate methodSignatureForSelector:selector];
    if (signature) return signature;
    // AVFoundation can already have selected a callback when virtual work ends.
    // Keep its void ABI available after releasing the application's delegate.
    struct objc_method_description description = protocol_getMethodDescription(@protocol(AVCapturePhotoCaptureDelegate), selector, NO, YES);
    if (description.types) return [NSMethodSignature signatureWithObjCTypes:description.types];
    // The concrete terminal callback has the same void, three-object ABI.
    if (SGPhotoHasDeferredResult(selector))
        return [super methodSignatureForSelector:@selector(captureOutput:didFinishCaptureForResolvedSettings:error:)];
    return nil;
}
- (void)forwardInvocation:(NSInvocation *)invocation {
    id delegate;
    NSArray<AVCaptureBracketedStillImageSettings *> *brackets;
    @synchronized (self) {
        if (self.completed || self.virtualized) return;
        delegate = self.delegate;
        // Synthetic completion may clear the request while the delegate answers the selector query.
        brackets = self.brackets;
    }
    if (![delegate respondsToSelector:invocation.selector]) { [super forwardInvocation:invocation]; return; }
    // Extract only the settings needed for request identity. Never retain a real
    // photo, sample buffer, preview or file callback beyond native delivery.
    AVCaptureResolvedPhotoSettings *resolved;
    NSDictionary *result;
    // The request lock in SGPhotoAcceptNative decides whether to deliver and
    // records the accepted callback together, even if protection changes here.
    NSUInteger index = 0;
    SEL selector = invocation.selector;
    if (selector == @selector(captureOutput:willBeginCaptureForResolvedSettings:) ||
        selector == @selector(captureOutput:willCapturePhotoForResolvedSettings:) ||
        selector == @selector(captureOutput:didCapturePhotoForResolvedSettings:)) index = 3;
    else if (selector == @selector(captureOutput:didFinishProcessingPhotoSampleBuffer:previewPhotoSampleBuffer:resolvedSettings:bracketSettings:error:) ||
             selector == @selector(captureOutput:didFinishProcessingRawPhotoSampleBuffer:previewPhotoSampleBuffer:resolvedSettings:bracketSettings:error:)) index = 5;
    else if (selector == @selector(captureOutput:didFinishRecordingLivePhotoMovieForEventualFileAtURL:resolvedSettings:)) index = 4;
    else if (selector == @selector(captureOutput:didFinishProcessingLivePhotoToMovieFileAtURL:duration:photoDisplayTime:resolvedSettings:error:)) index = 6;
    if (index) {
        __unsafe_unretained AVCaptureResolvedPhotoSettings *value;
        [invocation getArgument:&value atIndex:index]; resolved = value;
        if (index == 5) {
            __unsafe_unretained AVCaptureBracketedStillImageSettings *bracket;
            [invocation getArgument:&bracket atIndex:6];
            BOOL raw = selector == @selector(captureOutput:didFinishProcessingRawPhotoSampleBuffer:previewPhotoSampleBuffer:resolvedSettings:bracketSettings:error:);
            BOOL knownBracket = bracket && brackets && [brackets indexOfObjectIdenticalTo:bracket] != NSNotFound;
            // Legacy callbacks have no sequence number. Repeated references
            // to one requested bracket share a bucket and retain its count.
            NSString *key = knownBracket ? [NSString stringWithFormat:@"%d:legacy:%p", raw, (__bridge void *)bracket] :
                [NSString stringWithFormat:@"%d:0", raw];
            result = @{@"key": key, @"index": @0};
        }
    } else if (selector == @selector(captureOutput:didFinishProcessingPhoto:error:) ||
               (SGPhotoHasDeferredResult(selector) && SGPhotoResultSignatureMatches(invocation.methodSignature))) {
        // A deferred proxy replaces a processed result, including when
        // the framework reports a failed proxy with a nil photo.
        __unsafe_unretained AVCapturePhoto *photo;
        [invocation getArgument:&photo atIndex:3]; resolved = photo.resolvedSettings;
        result = @{@"key": [NSString stringWithFormat:@"%d:%ld", photo.rawPhoto, (long)photo.sequenceCount], @"index": @(photo.photoCount)};
    }
    if (!SGPhotoAcceptNative(self, invocation.selector, resolved, result)) return;
    @try { [invocation invokeWithTarget:delegate]; }
    @finally { dispatch_group_leave(self.deliveries); }
}
- (void)captureOutput:(AVCapturePhotoOutput *)output didFinishCaptureForResolvedSettings:(AVCaptureResolvedPhotoSettings *)resolved error:(NSError *)error {
    id<AVCapturePhotoCaptureDelegate> delegate;
    @synchronized (self) {
        if (self.completed || self.virtualized) return;
        SGPhotoProtection protection = SGPhotoProtectionForRequest(self);
        if (protection != SGPhotoAllowed) {
            SGPhotoSchedule(self, protection);
            return;
        }
        delegate = self.delegate;
    }
    // An App's optional-method lookup can change the rule before delivery.
    BOOL deliversCompletion = [delegate respondsToSelector:_cmd];
    if (!SGPhotoAcceptNative(self, _cmd, resolved, nil)) return;
    @try {
        if (deliversCompletion) [delegate captureOutput:output didFinishCaptureForResolvedSettings:resolved error:error];
    } @finally { dispatch_group_leave(self.deliveries); SGPhotoFinish(self); }
}
@end

static NSError *SGPhotoCurrentError(SGCapturePhotoRequest *request, NSError *error) {
    @synchronized (request) { if (request.cancelError) return request.cancelError; }
    if (!request.state.owner.requested) return SGStillError(2);
    if (SGCurrentMode(@"camera") == SGModeUnavailable) return SGStillError(1);
    return error;
}

static void SGPhotoSchedule(SGCapturePhotoRequest *request, SGPhotoProtection protection) {
    @synchronized (request) {
        if (request.completed || request.virtualized) return;
        if (!request.cancelError && protection == SGPhotoLiveAudioProtected)
            request.cancelError = SGStillError(4);
        request.virtualized = YES;
        request.virtualOutput = request.output;
    }
    dispatch_group_notify(request.deliveries, SGPhotoQueue, ^{
        AVCapturePhotoOutput *output = request.virtualOutput;
        id<AVCapturePhotoCaptureDelegate> delegate = request.delegate;
        NSError *error = SGPhotoCurrentError(request, nil);
        BOOL simple = SGPhotoSimpleJPEG(request);
        if (!simple && !error) error = SGStillError(1);
        CMVideoDimensions dimensions = request.resolved ? request.resolved.photoDimensions : request.dimensions;
        NSDictionary *format = request.settings.format;
        NSDictionary *encoding = format[AVVideoCompressionPropertiesKey];
        NSData *jpeg = error ? nil : SGBlackJPEG(encoding, dimensions);
        if (!error && !jpeg) error = SGStillError(1);
        if (!request.resolved) request.resolved = SGCreatePhotoResolvedSettings(request.settings.uniqueID,
            error ? (CMVideoDimensions){0, 0} : dimensions, request.expectedCount);
        AVCaptureResolvedPhotoSettings *resolved = request.resolved;
        if (!request.began) {
            request.began = YES;
            if ([delegate respondsToSelector:@selector(captureOutput:willBeginCaptureForResolvedSettings:)])
                [delegate captureOutput:output willBeginCaptureForResolvedSettings:resolved];
        }
        error = SGPhotoCurrentError(request, error);
        if (!error && !request.willCapture) {
            request.willCapture = YES;
            BOOL deliversWillCapture = [delegate respondsToSelector:@selector(captureOutput:willCapturePhotoForResolvedSettings:)];
            // The App can stop the session while answering the selector query.
            error = SGPhotoCurrentError(request, error);
            if (!error && deliversWillCapture)
                [delegate captureOutput:output willCapturePhotoForResolvedSettings:resolved];
        }
        error = SGPhotoCurrentError(request, error);
        if (!error && !request.didCapture) {
            request.didCapture = YES;
            BOOL deliversDidCapture = [delegate respondsToSelector:@selector(captureOutput:didCapturePhotoForResolvedSettings:)];
            error = SGPhotoCurrentError(request, error);
            if (!error && deliversDidCapture)
                [delegate captureOutput:output didCapturePhotoForResolvedSettings:resolved];
        }
        BOOL modern = [delegate respondsToSelector:@selector(captureOutput:didFinishProcessingPhoto:error:)];
        NSUInteger formats = (request.settings.format ? 1 : 0) + (request.settings.rawPhotoPixelFormatType ? 1 : 0);
        NSMutableDictionary<NSString *, NSNumber *> *remainingDelivered = [request.deliveredResults mutableCopy];
        for (NSUInteger i = 0; i < request.expectedCount; i++) {
            error = SGPhotoCurrentError(request, error);
            BOOL raw = request.settings.rawPhotoPixelFormatType && (!request.settings.format || i % formats != 0);
            NSUInteger bracketIndex = formats ? (i / formats) % MAX((NSUInteger)1, request.brackets.count) : 0;
            AVCaptureBracketedStillImageSettings *bracket = request.brackets.count ? request.brackets[bracketIndex] : nil;
            NSString *key = !modern && bracket ? [NSString stringWithFormat:@"%d:legacy:%p", raw, (__bridge void *)bracket] :
                [NSString stringWithFormat:@"%d:%lu", raw, (unsigned long)(bracket ? bracketIndex + 1 : 0)];
            NSString *unassociated = [NSString stringWithFormat:@"%d:0", raw];
            if (![remainingDelivered[key] unsignedIntegerValue] && [remainingDelivered[unassociated] unsignedIntegerValue]) key = unassociated;
            NSUInteger skip = [remainingDelivered[key] unsignedIntegerValue];
            if (skip) { remainingDelivered[key] = @(skip - 1); continue; }
            if (request.deliveredCount >= request.expectedCount) break;
            NSUInteger photoIndex = 1;
            while ([request.deliveredPhotoIndices containsIndex:photoIndex]) photoIndex++;
            [request.deliveredPhotoIndices addIndex:photoIndex];
            CMTime timestamp = kCMTimeInvalid;
            if (!error) {
                // Prefer the session timebase when the runtime exposes one. A
                // virtual session without a clock uses host time by convention.
                timestamp = SGCaptureCurrentTimestamp(request.state.owner);
            }
            if (modern) {
                AVCapturePhoto *photo = SGCreateBlackPhoto(error ? nil : jpeg, timestamp, resolved, photoIndex, raw, bracket, bracket ? bracketIndex + 1 : 0);
                [delegate captureOutput:output didFinishProcessingPhoto:photo error:error];
            } else {
                CMSampleBufferRef sample = NULL;
                if (!error) {
                    SGCaptureStillRequest *still = [SGCaptureStillRequest new];
                    still.settings = @{AVVideoCodecKey:AVVideoCodecTypeJPEG};
                    still.dimensions = dimensions; still.timestamp = timestamp;
                    sample = SGBlackStillSample(still);
                    if (!sample) error = SGStillError(1);
                }
                // Match the legacy callbacks selected by this application's
                // delegate; using the modern callback would change its contract.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                SEL callback = raw
                    ? @selector(captureOutput:didFinishProcessingRawPhotoSampleBuffer:previewPhotoSampleBuffer:resolvedSettings:bracketSettings:error:)
                    : @selector(captureOutput:didFinishProcessingPhotoSampleBuffer:previewPhotoSampleBuffer:resolvedSettings:bracketSettings:error:);
                BOOL deliversSample = [delegate respondsToSelector:callback];
                // The App can stop the session during the optional-method lookup.
                error = SGPhotoCurrentError(request, error);
                CMSampleBufferRef deliveredSample = error ? NULL : sample;
                if (deliversSample && raw)
                    [delegate captureOutput:output didFinishProcessingRawPhotoSampleBuffer:deliveredSample previewPhotoSampleBuffer:NULL resolvedSettings:resolved bracketSettings:bracket error:error];
                else if (deliversSample)
                    [delegate captureOutput:output didFinishProcessingPhotoSampleBuffer:deliveredSample previewPhotoSampleBuffer:NULL resolvedSettings:resolved bracketSettings:bracket error:error];
#pragma clang diagnostic pop
                if (sample) CFRelease(sample);
            }
            request.deliveredCount++;
        }
        // Unsupported movie requests report the caller's requested URL and an
        // error; no movie is opened, created or removed by this synthetic path.
        NSURL *movieURL = request.settings.livePhotoMovieFileURL;
        if (movieURL && !request.liveMovieFinished &&
            [delegate respondsToSelector:@selector(captureOutput:didFinishProcessingLivePhotoToMovieFileAtURL:duration:photoDisplayTime:resolvedSettings:error:)]) {
            error = SGPhotoCurrentError(request, error);
            [delegate captureOutput:output didFinishProcessingLivePhotoToMovieFileAtURL:movieURL duration:kCMTimeInvalid photoDisplayTime:kCMTimeInvalid resolvedSettings:resolved error:error ?: SGStillError(1)];
        }
        @try {
            BOOL deliversCompletion = [delegate respondsToSelector:@selector(captureOutput:didFinishCaptureForResolvedSettings:error:)];
            @synchronized (request) {
                error = SGPhotoCurrentError(request, error);
                request.completed = YES;
            }
            if (deliversCompletion)
                [delegate captureOutput:output didFinishCaptureForResolvedSettings:resolved error:error];
        } @finally { SGPhotoFinish(request); }
    });
}

static void SGPhotoCancel(SGCapturePhotoState *state) {
    NSArray *requests; @synchronized (state) { requests = state.requests.allObjects; }
    for (SGCapturePhotoRequest *request in requests) {
        BOOL replace;
        @synchronized (request) {
            replace = !request.completed && (request.virtualized || SGPhotoProtectionForRequest(request) != SGPhotoAllowed);
            if (replace) request.cancelError = SGStillError(2);
        }
        if (replace) SGPhotoSchedule(request, SGPhotoAllowed);
    }
}

static void SGPhotoSessionChanged(SGCaptureSessionState *state, BOOL stopped) {
    for (AVCaptureOutput *output in state.session.outputs) {
        SGCapturePhotoState *photo = SGPhoto(output);
        if (!photo) continue;
        if (stopped) SGPhotoCancel(photo);
        else {
            NSArray *requests; @synchronized (photo) { requests = photo.requests.allObjects; }
            for (SGCapturePhotoRequest *request in requests) {
                SGPhotoProtection protection = SGPhotoProtectionForRequest(request);
                if (protection != SGPhotoAllowed) SGPhotoSchedule(request, protection);
            }
        }
    }
}

static void SGPhotoCapture(AVCapturePhotoOutput *output, SEL selector, AVCapturePhotoSettings *settings, id<AVCapturePhotoCaptureDelegate> delegate) {
    SGPhotoSubmission original = SG_CAPTURE_PREDECESSOR(SGPhotoSubmission, SGPhotoCapture);
    if (!SGPhotoReady) {
        // The callbacks require actual photo/resolved-settings objects even on
        // error. Refuse before submission when we cannot provide those objects.
        SGMode camera, microphone;
        SGCaptureModes(&camera, &microphone);
        if (camera != SGModeNative)
            [NSException raise:NSInvalidArgumentException format:@"A photo cannot be taken while camera protection is on."];
        if (microphone != SGModeNative && SGPhotoMayHaveLiveMovie(settings))
            [NSException raise:NSInvalidArgumentException format:@"This Live Photo may include sound while microphone protection is on."];
        original(output, selector, settings, delegate);
        return;
    }
    BOOL modern = [delegate respondsToSelector:@selector(captureOutput:didFinishProcessingPhoto:error:)];
    if (!settings || !delegate || (!modern &&
        ((settings.format && ![delegate respondsToSelector:@selector(captureOutput:didFinishProcessingPhotoSampleBuffer:previewPhotoSampleBuffer:resolvedSettings:bracketSettings:error:)]) ||
         (settings.rawPhotoPixelFormatType && ![delegate respondsToSelector:@selector(captureOutput:didFinishProcessingRawPhotoSampleBuffer:previewPhotoSampleBuffer:resolvedSettings:bracketSettings:error:)]))))
        [NSException raise:NSInvalidArgumentException format:@"Photo settings and a delegate with the requested photo callbacks are required."];
    SGCapturePhotoState *state = SGPhoto(output);
    SGCapturePhotoRequest *request = [SGCapturePhotoRequest new];
    request.output = output; request.state = state; request.delegate = delegate;
    request.settings = [settings copy]; request.deliveries = dispatch_group_create();
    request.deliveredResults = [NSMutableDictionary new]; request.deliveredPhotoIndices = [NSMutableIndexSet indexSet];
    request.brackets = SGPhotoSettingObject(request.settings, @"bracketedSettings");
    NSUInteger formats = (request.settings.format ? 1 : 0) + (request.settings.rawPhotoPixelFormatType ? 1 : 0);
    NSUInteger devices = [SGPhotoSettingObject(request.settings, @"virtualDeviceConstituentPhotoDeliveryEnabledDevices") count];
    if (!devices && SGPhotoSettingFlag(request.settings, @"isDualCameraDualPhotoDeliveryEnabled")) devices = 2;
    request.expectedCount = MAX((NSUInteger)1, formats) * MAX((NSUInteger)1, request.brackets.count) * MAX((NSUInteger)1, devices);
    request.dimensions = (CMVideoDimensions){640, 480};
    for (AVCaptureInputPort *port in state.connection.inputPorts) {
        CMFormatDescriptionRef format = port.formatDescription;
        if (format && CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video) { request.dimensions = CMVideoFormatDescriptionGetDimensions(format); break; }
    }
    NSNumber *identifier = @(request.settings.uniqueID);
    SGCaptureSessionState *owner = state.owner;
    @synchronized (owner) {
        request.liveMovie = SGPhotoMayHaveLiveMovie(request.settings);
        AVCaptureSession *session = owner.session;
        if (request.liveMovie && session && state.owner == owner && !owner.configurationDepth) {
            SGRememberNativeAudio(owner, SG_CAPTURE_PREDECESSOR(SGCaptureSessionInputs, SGInputs)(session, @selector(inputs)));
            request.liveAudioSession = owner;
        }
        @synchronized (state) {
            if ([state.usedIdentifiers containsObject:identifier]) [NSException raise:NSInvalidArgumentException format:@"Photo settings cannot be used more than once."];
            [state.usedIdentifiers addObject:identifier]; [state.requests addObject:request];
        }
        SGPhotoProtection protection = SGPhotoProtectionForRequest(request);
        if (protection == SGPhotoAllowed) {
            @try { original(output, selector, settings, request); }
            @catch (NSException *exception) {
                (void)exception;
                @synchronized (state) { [state.usedIdentifiers removeObject:identifier]; }
                SGPhotoFinish(request); @throw;
            }
        } else {
            if (!owner.requested) request.cancelError = SGStillError(3);
            SGPhotoSchedule(request, protection);
        }
    }
}

static AudioStreamBasicDescription SGCaptureAudioFormat(AVCaptureConnection *connection) {
    AudioStreamBasicDescription format = {0};
    CMFormatDescriptionRef source = SGCopyPortFormat(connection, kCMMediaType_Audio);
    const AudioStreamBasicDescription *native = source ? CMAudioFormatDescriptionGetStreamBasicDescription(source) : NULL;
    if (native && native->mFormatID == kAudioFormatLinearPCM && (native->mFormatFlags & (kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsFloat))) {
        format = *native;
        if (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) {
            format.mFormatFlags &= ~kAudioFormatFlagIsNonInterleaved;
            format.mBytesPerFrame *= format.mChannelsPerFrame;
        }
        format.mFramesPerPacket = 1;
        format.mBytesPerPacket = format.mBytesPerFrame;
    } else {
        format.mSampleRate = 48000;
        format.mFormatID = kAudioFormatLinearPCM;
        format.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
        format.mBytesPerPacket = 2;
        format.mFramesPerPacket = 1;
        format.mBytesPerFrame = 2;
        format.mChannelsPerFrame = 1;
        format.mBitsPerChannel = 16;
    }
    if (source) CFRelease(source);
    return format;
}

static CMSampleBufferRef SGCaptureSilence(AudioStreamBasicDescription description, CMTime timestamp,
                                         CMItemCount frames) CF_RETURNS_RETAINED {
    size_t bytes = (size_t)frames * description.mBytesPerFrame;
    CMBlockBufferRef data = NULL;
    CMAudioFormatDescriptionRef format = NULL;
    CMSampleBufferRef buffer = NULL;
    if (CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &description, 0, NULL, 0, NULL, NULL, &format) != noErr) return NULL;
    if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, bytes, kCFAllocatorDefault, NULL, 0, bytes, 0, &data) == kCMBlockBufferNoErr) {
        if (CMBlockBufferFillDataBytes(0, data, 0, bytes) == kCMBlockBufferNoErr) {
            CMSampleTimingInfo timing = {CMTimeMakeWithSeconds(1.0 / description.mSampleRate, 1000000000), timestamp, kCMTimeInvalid};
            size_t frameSize = description.mBytesPerFrame;
            CMSampleBufferCreateReady(kCFAllocatorDefault, data, format, frames, 1, &timing, 1, &frameSize, &buffer);
        }
        CFRelease(data);
    }
    CFRelease(format);
    return buffer;
}

static BOOL SGCaptureVirtualDeliveryIsCurrent(SGCaptureStream *stream, id delegate,
                                             AVCaptureConnection *connection, NSUInteger generation) {
    // Graph edits can replace the connection before commit refreshes the timer.
    return stream.generation == generation && stream.delegate == delegate && stream.connection == connection &&
        stream.owner.requested && !stream.synchronizers.count && SGCurrentMode(stream.module) == SGModeSpoof;
}

static void SGRefreshStream(SGCaptureStream *stream) {
    SGCancelStream(stream);
    AVCaptureOutput *output = stream.output;
    if (!stream || !output || SGDepthOutput(output) || !stream.owner.requested || !stream.delegate || !stream.queue || SGCurrentMode(stream.module) != SGModeSpoof) return;
    // ARKit also leaves a direct video delegate on its synchronized outputs.
    // Feeding both would interleave generic BGRA samples with the calibrated group.
    SGCaptureSessionState *owner = stream.owner;
    if (owner.arCapture && SGVideoOutput(output)) {
        id sensor = stream.delegate;
        if (SGARVideoReceiverSession(owner, sensor) && object_getIvar(sensor, owner.arCapture->video) == output &&
            object_getIvar(sensor, owner.arCapture->synchronizer)) return;
    }
    __weak SGCaptureStream *weakStream = stream;
    @synchronized (stream) {
        if (stream.synchronizers.count || (SGMetadataOutput(output) && !stream.connection)) return;
        NSUInteger generation = stream.generation;
        double interval = SGAudioOutput(output) ? 1024.0 / SGCaptureAudioFormat(stream.connection).mSampleRate : 1.0 / 30.0;
        uint64_t nanoseconds = (uint64_t)llround(interval * NSEC_PER_SEC);
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, SGCaptureClockQueue);
        stream.timer = timer;
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0), nanoseconds, nanoseconds / 10);
        dispatch_source_set_event_handler(timer, ^{
            SGCaptureStream *current = weakStream;
            if (!current) return;
            dispatch_queue_t queue;
            CMTime timestamp = SGCaptureCurrentTimestamp(current.owner);
            @synchronized (current) {
                if (current.generation != generation || !current.owner.requested || current.synchronizers.count || SGCurrentMode(current.module) != SGModeSpoof) return;
                if (current.pending) return;
                queue = current.queue;
                if (!queue || !current.delegate) { SGCancelStream(current); return; }
                current.pending = YES;
            }
            dispatch_async(queue, ^{
                SGCaptureStream *active = weakStream;
                if (!active) return;
                id delegate;
                AVCaptureOutput *activeOutput;
                AVCaptureConnection *connection;
                @synchronized (active) {
                    if (active.generation != generation) return;
                    active.pending = NO;
                    if (!active.owner.requested || active.synchronizers.count || SGCurrentMode(active.module) != SGModeSpoof) return;
                    delegate = active.delegate;
                    activeOutput = active.output;
                    connection = active.connection;
                }
                BOOL metadata = SGMetadataOutput(activeOutput);
                SEL callback = metadata ? @selector(captureOutput:didOutputMetadataObjects:fromConnection:) : @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
                if (!activeOutput || ![delegate respondsToSelector:callback]) return;
                // The selector query can withdraw the delivery before we read the output's settings.
                @synchronized (active) {
                    if (!SGCaptureVirtualDeliveryIsCurrent(active, delegate, connection, generation)) return;
                }
                if (connection && !connection.enabled) return;
                if (metadata) {
                    @synchronized (active) {
                        if (!SGCaptureVirtualDeliveryIsCurrent(active, delegate, connection, generation)) return;
                        if (!connection) {
                            SGCancelStream(active);
                            return;
                        }
                    }
                    [(id<AVCaptureMetadataOutputObjectsDelegate>)delegate captureOutput:activeOutput didOutputMetadataObjects:@[] fromConnection:connection];
                    return;
                }
                CMSampleBufferRef buffer = SGVideoOutput(activeOutput) ?
                    SGBlackFrame((AVCaptureVideoDataOutput *)activeOutput, connection, timestamp, NULL) :
                    SGCaptureSilence(SGCaptureAudioFormat(connection), timestamp, 1024);
                if (!buffer) return;
                // Sample creation can call App-owned output methods before delivery.
                BOOL enabled = !connection || connection.enabled;
                @synchronized (active) {
                    if (!enabled || !SGCaptureVirtualDeliveryIsCurrent(active, delegate, connection, generation)) {
                        CFRelease(buffer);
                        return;
                    }
                }
                // With no input ports, AVFoundation cannot supply a public connection object.
                // Direct buffer consumers can still use this stream; graph consumers remain partial.
                [(id<AVCaptureVideoDataOutputSampleBufferDelegate>)delegate captureOutput:activeOutput didOutputSampleBuffer:buffer fromConnection:connection];
                CFRelease(buffer);
            });
        });
        dispatch_resume(timer);
    }
}

static id SGCaptureNativeDelegate(SGCaptureStream *stream, SEL callback, NSUInteger *generation) {
    id delegate;
    @synchronized (stream) {
        delegate = stream.synchronizers.count ? nil : stream.delegate;
        *generation = stream.generation;
    }
    if (!delegate || SGCurrentMode(stream.module) != SGModeNative || ![delegate respondsToSelector:callback])
        return nil;
    return delegate;
}

static BOOL SGCaptureNativeDeliveryIsCurrent(SGCaptureStream *stream, id delegate, NSUInteger generation) {
    if (!delegate) return NO;
    @synchronized (stream) {
        // The rule can change while waiting for the stream lock, before its observer updates the registration.
        return stream.generation == generation && !stream.synchronizers.count && stream.delegate == delegate &&
            SGCurrentMode(stream.module) == SGModeNative;
    }
}

@implementation SGCaptureStream
- (instancetype)init {
    self = [super init];
    if (self) _synchronizers = [NSMutableSet new];
    return self;
}
- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)buffer fromConnection:(AVCaptureConnection *)connection {
    NSUInteger generation;
    id delegate = SGCaptureNativeDelegate(self, _cmd, &generation);
    if (!SGCaptureNativeDeliveryIsCurrent(self, delegate, generation)) return;
    [(id<AVCaptureVideoDataOutputSampleBufferDelegate>)delegate captureOutput:output didOutputSampleBuffer:buffer fromConnection:connection];
}
- (void)captureOutput:(AVCaptureOutput *)output didDropSampleBuffer:(CMSampleBufferRef)buffer fromConnection:(AVCaptureConnection *)connection {
    NSUInteger generation;
    id delegate = SGCaptureNativeDelegate(self, _cmd, &generation);
    if (!SGCaptureNativeDeliveryIsCurrent(self, delegate, generation)) return;
    [(id<AVCaptureVideoDataOutputSampleBufferDelegate>)delegate captureOutput:output didDropSampleBuffer:buffer fromConnection:connection];
}
- (void)captureOutput:(AVCaptureOutput *)output didOutputMetadataObjects:(NSArray<__kindof AVMetadataObject *> *)objects fromConnection:(AVCaptureConnection *)connection {
    NSUInteger generation;
    id delegate = SGCaptureNativeDelegate(self, _cmd, &generation);
    if (!SGCaptureNativeDeliveryIsCurrent(self, delegate, generation)) return;
    [(id<AVCaptureMetadataOutputObjectsDelegate>)delegate captureOutput:output didOutputMetadataObjects:objects fromConnection:connection];
}
- (void)depthDataOutput:(AVCaptureDepthDataOutput *)output didOutputDepthData:(AVDepthData *)depthData timestamp:(CMTime)timestamp connection:(AVCaptureConnection *)connection {
    NSUInteger generation;
    id delegate = SGCaptureNativeDelegate(self, _cmd, &generation);
    if (!SGCaptureNativeDeliveryIsCurrent(self, delegate, generation)) return;
    SGRememberDepthData(depthData);
    if (!SGCaptureNativeDeliveryIsCurrent(self, delegate, generation)) return;
    [(id<AVCaptureDepthDataOutputDelegate>)delegate depthDataOutput:output didOutputDepthData:depthData timestamp:timestamp connection:connection];
}
- (void)depthDataOutput:(AVCaptureDepthDataOutput *)output didDropDepthData:(AVDepthData *)depthData timestamp:(CMTime)timestamp connection:(AVCaptureConnection *)connection reason:(AVCaptureOutputDataDroppedReason)reason {
    NSUInteger generation;
    id delegate = SGCaptureNativeDelegate(self, _cmd, &generation);
    if (!SGCaptureNativeDeliveryIsCurrent(self, delegate, generation)) return;
    [(id<AVCaptureDepthDataOutputDelegate>)delegate depthDataOutput:output didDropDepthData:depthData timestamp:timestamp connection:connection reason:reason];
}
- (void)dealloc {
    if (_timer) dispatch_source_cancel(_timer);
}
@end

static BOOL SGARVideoGroup(SGCaptureSessionState *state, id receiver, NSArray<AVCaptureOutput *> *outputs) {
    AVCaptureSession *session = SGARVideoReceiverSession(state, receiver);
    if (!session || !outputs.count) return NO;
    NSArray *expected = state.arCapture->receiverOutputs(receiver, sel_registerName("outputsForSynchronizer"));
    if (expected.count != outputs.count) return NO;
    NSArray *attached = session.outputs;
    for (AVCaptureOutput *output in outputs) {
        if (SGAudioOutput(output) || [expected indexOfObjectIdenticalTo:output] == NSNotFound ||
            [attached indexOfObjectIdenticalTo:output] == NSNotFound) return NO;
    }
    return YES;
}

typedef void (^SGARSendFrame)(dispatch_source_t, CMTime);

static SGARSendFrame SGARFrameDelivery(SGCaptureSessionState *state, id receiver, dispatch_group_t pending) {
    const SGARCaptureMethods *access = state.arCapture;
    if (!SGARVideoReceiverSession(state, receiver)) return nil;
    AVCaptureDataOutputSynchronizer *sync = object_getIvar(receiver, access->synchronizer);
    if (![sync isKindOfClass:AVCaptureDataOutputSynchronizer.class] || sync.delegate != receiver) return nil;
    dispatch_queue_t queue = sync.delegateCallbackQueue;
    NSArray *outputs = SGSynchronizerOutputsOriginal(sync, @selector(dataOutputs));
    if (!queue || outputs.count > 4 || !SGARVideoGroup(state, receiver, outputs)) return nil;
    AVCaptureVideoDataOutput *video = object_getIvar(receiver, access->video);
    AVCaptureOutput *calibration = object_getIvar(receiver, access->calibration);
    if (!SGVideoOutput(video) || [outputs indexOfObjectIdenticalTo:video] == NSNotFound ||
        (calibration && ([outputs indexOfObjectIdenticalTo:calibration] == NSNotFound ||
                         ![calibration isKindOfClass:SGCameraCalibrationOutput.outputClass]))) return nil;
    // Keep the original video edge, including the sensor's enable/disable choice.
    AVCaptureConnection *connection = SGStream(video).connection;
    if (connection.output != video || !state.isolatedConnections.count ||
        [state.isolatedConnections indexOfObjectIdenticalTo:connection] == NSNotFound) return nil;
    AVCaptureDevice *device = object_getIvar(receiver, access->device);
    CMFormatDescriptionRef format = device.activeFormat.formatDescription;
    if (!format || CMFormatDescriptionGetMediaType(format) != kCMMediaType_Video) return nil;
    CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(format);
    NSMutableDictionary *settings = [video.videoSettings mutableCopy] ?: [NSMutableDictionary dictionary];
    id pixelFormat = (__bridge id)kCVPixelBufferPixelFormatTypeKey;
    if (!settings[pixelFormat]) settings[pixelFormat] = @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
    __weak SGCaptureSessionState *weakState = state;
    __weak AVCaptureDataOutputSynchronizer *weakSync = sync;
    __weak id weakReceiver = receiver;
    return ^(dispatch_source_t timer, CMTime timestamp) {
        dispatch_group_async(pending, queue, ^{
            @autoreleasepool {
                if (dispatch_source_testcancel(timer) || !connection.enabled) return;
                id<AVCaptureDataOutputSynchronizerDelegate> delegate = weakReceiver;
                AVCaptureDataOutputSynchronizer *current = weakSync;
                if (!delegate || !current || current.delegate != delegate || current.delegateCallbackQueue != queue ||
                    object_getIvar(delegate, access->synchronizer) != current || !SGARVideoReceiverSession(weakState, delegate)) return;
                CMSampleTimingInfo timing = {CMTimeMake(1, 30), timestamp, kCMTimeInvalid};
                CMSampleBufferRef sample = SGBlackRawSample(settings, size, timing, NULL);
                if (!sample) return;
                AVCaptureSynchronizedSampleBufferData *data = SGCreateSynchronizedSample(sample);
                CFRelease(sample);
                AVCaptureSynchronizedData *dropped = calibration ? SGCreateDroppedCalibration(timestamp) : nil;
                if (!data || (calibration && !dropped)) return;
                AVCaptureSynchronizedDataCollection *group = SGCreateSynchronizedCollection(outputs,
                    calibration ? @[video, calibration] : @[video], calibration ? @[data, dropped] : @[data]);
                if (!group || dispatch_source_testcancel(timer) || current.delegate != delegate ||
                    current.delegateCallbackQueue != queue || !connection.enabled || SGCurrentMode(@"camera") == SGModeNative) return;
                [delegate dataOutputSynchronizer:current didOutputSynchronizedDataCollection:group];
            }
        });
    };
}

static void SGRefreshARFrames(SGCaptureSessionState *state) {
    if (state.arTimer) {
        dispatch_source_cancel(state.arTimer);
        state.arTimer = nil;
    }
    id owner = state.arOwner;
    if (!owner || state.arPreparing || !state.requested || SGCurrentMode(@"camera") == SGModeNative) return;
    AVCaptureSession *session = state.session;
    if (!session || object_getIvar(owner, state.arCapture->ownerSession) != session) return;
    for (AVCaptureInput *input in SG_CAPTURE_PREDECESSOR(SGCaptureSessionInputs, SGInputs)(session, @selector(inputs)))
        if (!SGARAudioOnlyInput(input)) return;

    // Give all sensors in this session the same timestamp and skip a tick if any queue is still busy.
    NSArray *sensors = [object_getIvar(owner, state.arCapture->sensors) copy];
    NSMutableArray<SGARSendFrame> *deliveries = [NSMutableArray new];
    dispatch_group_t pending = dispatch_group_create();
    for (id receiver in sensors) {
        SGARSendFrame send = SGARFrameDelivery(state, receiver, pending);
        if (send) [deliveries addObject:send];
    }
    if (!deliveries.count) return;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, SGCaptureClockQueue);
    __weak dispatch_source_t weakTimer = timer;
    state.arTimer = timer;
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 30, 2 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        dispatch_source_t current = weakTimer;
        if (!current || dispatch_group_wait(pending, DISPATCH_TIME_NOW)) return;
        CMTime now = CMClockGetTime(CMClockGetHostTimeClock());
        for (SGARSendFrame send in deliveries) send(current, now);
    });
    dispatch_resume(timer);
}

void SGConfigureARCapture(AVCaptureSession *session, id owner, const SGARCaptureMethods *methods,
                          SEL start, void (*original)(id, SEL)) {
    Class cls = object_getClass(session);
    if (cls != AVCaptureSession.class && cls != NSClassFromString(@"AVCaptureMultiCamSession")) {
        original(owner, start);
        return;
    }
    SGCaptureSessionState *state = SGSession(session);
    @synchronized (state) {
        state.arOwner = owner;
        state.arCapture = methods;
        state.arPreparing = YES;
    }
    @try { original(owner, start); }
    @finally {
        @synchronized (state) {
            state.arPreparing = NO;
            SGRefreshARFrames(state);
        }
    }
}

static void SGRefreshSession(SGCaptureSessionState *state) {
    if (state.arCapture) SGRefreshARFrames(state);
    for (AVCaptureOutput *output in state.session.outputs) SGRefreshStream(SGStream(output));
    NSArray *synchronizers;
    @synchronized (SGSynchronizers) { synchronizers = SGSynchronizers.allObjects; }
    for (SGCaptureSynchronizerState *synchronizer in synchronizers) {
        NSArray *streams; @synchronized (synchronizer) { streams = synchronizer.streams.allObjects; }
        for (SGCaptureStream *stream in streams) {
            if (stream.owner == state) { SGRefreshSynchronizer(synchronizer); break; }
        }
    }
}

static BOOL SGNotifyVirtualRunningKVO;

static void SGNotifyVirtual(SGCaptureSessionState *state, BOOL running) {
    if (state.virtualNotification == running) return;
    AVCaptureSession *session = state.session;
    // The verified WebCore observer consumes the new running value via KVO.
    if (SGNotifyVirtualRunningKVO) [session willChangeValueForKey:@"running"];
    state.virtualNotification = running;
    if (SGNotifyVirtualRunningKVO) [session didChangeValueForKey:@"running"];
    [NSNotificationCenter.defaultCenter postNotificationName:running ? AVCaptureSessionDidStartRunningNotification : AVCaptureSessionDidStopRunningNotification object:session];
}

static void SGRunAllowedInputs(SGCaptureSessionState *state) {
    AVCaptureSession *session = state.session;
    if (!state.requested) return;
    NSArray *actual = SG_CAPTURE_PREDECESSOR(SGCaptureSessionInputs, SGInputs)(session, @selector(inputs));
    BOOL canRun = actual.count || !SGCaptureProtectionApplies(state);
    if (state.arCapture && SGCurrentMode(@"camera") != SGModeNative) {
        canRun = actual.count == 1 && SGARAudioOnlyInput(actual.firstObject) && SGCurrentMode(@"microphone") == SGModeNative;
    }
    if (canRun) {
        // The native graph has been committed. Change output ownership before starting capture.
        if (SGInputlessSynchronizerReady && SGSessionConnections && !SG_CAPTURE_PREDECESSOR(SGCaptureSessionRunning, SGRunning)(session, @selector(isRunning)))
            SGRestoreSynchronizers(state);
        if (!state.requested || state.configurationDepth) return;
        SGCaptureOriginalDepth++;
        @try { SG_CAPTURE_PREDECESSOR(SGCaptureSessionAction, SGStart)(session, @selector(startRunning)); }
        @finally { SGCaptureOriginalDepth--; }
    }
    if (SG_CAPTURE_PREDECESSOR(SGCaptureSessionRunning, SGRunning)(session, @selector(isRunning))) state.virtualNotification = NO;
    else SGNotifyVirtual(state, SGVirtualOutputs(state));
    SGRefreshSession(state);
}

void SGCaptureSchedulePreviewRestore(AVCaptureSession *session) {
    if (!SGCaptureReady) return;
    __weak AVCaptureSession *pendingSession = session;
    dispatch_async(dispatch_get_main_queue(), ^{
        AVCaptureSession *value = pendingSession;
        if (!value) return;
        SGCaptureSessionState *state = SGSession(value);
        @synchronized (state) {
            if (!state.configurationDepth) SGPreviewCaptureRestorePending(value);
        }
    });
}

static void SGStart(AVCaptureSession *session, SEL selector) {
    SGCaptureSessionAction original = SG_CAPTURE_PREDECESSOR(SGCaptureSessionAction, SGStart);
    if (!SGCaptureReady || SGCaptureOriginalDepth) { original(session, selector); return; }
    SGCaptureSessionState *state = SGSession(session);
    @synchronized (state) {
        if (state.configurationDepth) { original(session, selector); return; }
        if (state.requested && (SG_CAPTURE_PREDECESSOR(SGCaptureSessionRunning, SGRunning)(session, @selector(isRunning)) || state.virtualNotification)) return;
        state.requested = YES;
        SGCaptureOriginalDepth++;
        @try {
            SG_CAPTURE_PREDECESSOR(SGCaptureSessionAction, SGBeginConfiguration)(session, @selector(beginConfiguration));
            SGApplyInputs(state, NO);
            SG_CAPTURE_PREDECESSOR(SGCaptureSessionAction, SGCommitConfiguration)(session, @selector(commitConfiguration));
        } @finally { SGCaptureOriginalDepth--; }
        SGPreviewCaptureRestorePending(session);
        SGRunAllowedInputs(state);
    }
}

static void SGStop(AVCaptureSession *session, SEL selector) {
    SGCaptureSessionAction original = SG_CAPTURE_PREDECESSOR(SGCaptureSessionAction, SGStop);
    if (!SGCaptureReady || SGCaptureOriginalDepth) { original(session, selector); return; }
    SGCaptureSessionState *state = SGSession(session);
    @synchronized (state) {
        state.requested = NO;
        SGStillSessionChanged(state, YES);
        SGPhotoSessionChanged(state, YES);
        SGRefreshSession(state);
        SGCaptureOriginalDepth++;
        @try { original(session, selector); }
        @finally { SGCaptureOriginalDepth--; }
        SGNotifyVirtual(state, NO);
        if (state.arOwner && !state.configurationDepth && state.withheldInputs.count &&
            !SG_CAPTURE_PREDECESSOR(SGCaptureSessionRunning, SGRunning)(session, @selector(isRunning))) {
            // Restore ARKit's original edges while stopped, including those needed on the next run.
            SGCaptureOriginalDepth++;
            @try {
                SG_CAPTURE_PREDECESSOR(SGCaptureSessionAction, SGBeginConfiguration)(session, @selector(beginConfiguration));
                SGApplyInputs(state, NO);
                SG_CAPTURE_PREDECESSOR(SGCaptureSessionAction, SGCommitConfiguration)(session, @selector(commitConfiguration));
            } @finally { SGCaptureOriginalDepth--; }
        }
        if (!state.configurationDepth) SGPreviewCaptureRestorePending(session);
    }
}

static BOOL SGRunning(AVCaptureSession *session, SEL selector) {
    SGCaptureSessionRunning original = SG_CAPTURE_PREDECESSOR(SGCaptureSessionRunning, SGRunning);
    if (!SGCaptureReady || SGCaptureOriginalDepth) return original(session, selector);
    SGCaptureSessionState *state = objc_getAssociatedObject(session, &SGSessionKey);
    return original(session, selector) || (state.requested && SGVirtualOutputs(state));
}

static NSArray *SGInputs(AVCaptureSession *session, SEL selector) {
    SGCaptureSessionInputs original = SG_CAPTURE_PREDECESSOR(SGCaptureSessionInputs, SGInputs);
    if (!SGCaptureReady || SGCaptureOriginalDepth) return original(session, selector);
    SGCaptureSessionState *state = objc_getAssociatedObject(session, &SGSessionKey);
    // Native dealloc repeatedly queries inputs until its own list is empty.
    // The requested graph must not keep that teardown loop alive.
    if (!state.session) return original(session, selector);
    @synchronized (state) { return [state.inputs copy]; }
}

static void SGBeginConfiguration(AVCaptureSession *session, SEL selector) {
    SGCaptureSessionAction original = SG_CAPTURE_PREDECESSOR(SGCaptureSessionAction, SGBeginConfiguration);
    if (!SGCaptureReady || SGCaptureOriginalDepth) { original(session, selector); return; }
    SGCaptureSessionState *state = SGSession(session);
    @synchronized (state) {
        original(session, selector);
        state.configurationDepth++;
    }
}

static void SGCommitConfiguration(AVCaptureSession *session, SEL selector) {
    SGCaptureSessionAction original = SG_CAPTURE_PREDECESSOR(SGCaptureSessionAction, SGCommitConfiguration);
    if (!SGCaptureReady || SGCaptureOriginalDepth) { original(session, selector); return; }
    SGMovieCapturePolicyChanged();
    SGCaptureSessionState *state = SGSession(session);
    @synchronized (state) {
        BOOL outermost = state.configurationDepth == 1;
        if (outermost) SGApplyInputs(state, NO);
        original(session, selector);
        if (state.configurationDepth) state.configurationDepth--;
        if (outermost) SGPreviewCaptureRestorePending(session);
        if (!state.configurationDepth && state.requested) SGRunAllowedInputs(state);
    }
}

static BOOL SGCanAddInput(AVCaptureSession *session, SEL selector, AVCaptureInput *input) {
    SGCaptureGraphCanAdd original = SG_CAPTURE_PREDECESSOR(SGCaptureGraphCanAdd, SGCanAddInput);
    if (!SGCaptureReady || SGCaptureOriginalDepth) return original(session, selector, input);
    SGCaptureSessionState *state = SGSession(session);
    @synchronized (state) {
        if ([state.inputs containsObject:input]) return NO;
        return original(session, selector, input);
    }
}

static void SGAddInput(AVCaptureSession *session, SEL selector, AVCaptureInput *input) {
    _Atomic(IMP) *slot = selector == @selector(addInput:) ? &SGAddInputPredecessor : &SGAddUnconnectedInputPredecessor;
    SGCaptureGraphMutation original = (SGCaptureGraphMutation)atomic_load_explicit(slot, memory_order_acquire);
    if (!SGCaptureReady || SGCaptureOriginalDepth) { original(session, selector, input); return; }
    SGCaptureSessionState *state = SGSession(session);
    @synchronized (state) {
        BOOL newInput = ![state.inputs containsObject:input];
        BOOL protected = SGProtectedInput(state, input);
        BOOL admitsAudio = NO;
        if (!protected && !state.admittedAudio) {
            admitsAudio = SGInputMaySupplyAudio(input);
            protected = SGProtectedInput(state, input);
        }
        if (!protected) {
            if (admitsAudio) state.admittedAudio = YES;
            original(session, selector, input);
            [state.withheldInputs removeObject:input];
        } else [state.withheldInputs addObject:input];
        if (![state.inputs containsObject:input]) [state.inputs addObject:input];
        if (newInput && selector == @selector(addInput:)) {
            // Only this normal add can implicitly connect the new input to existing outputs.
            for (AVCaptureOutput *output in session.outputs) {
                if (!SGMetadataOutput(output)) continue;
                NSHashTable<AVCaptureInputPort *> *ports = SGStream(output).metadataPorts;
                for (AVCaptureInputPort *port in input.ports) [ports addObject:port];
            }
        }
        if (selector == @selector(addInputWithNoConnections:)) [state.unconnectedInputs addObject:input];
        SGRememberConnections(state);
        if (state.requested && !state.configurationDepth) SGRefreshSession(state);
    }
}

static void SGRemoveInput(AVCaptureSession *session, SEL selector, AVCaptureInput *input) {
    SGCaptureGraphMutation original = SG_CAPTURE_PREDECESSOR(SGCaptureGraphMutation, SGRemoveInput);
    if (!SGCaptureReady || SGCaptureOriginalDepth) { original(session, selector, input); return; }
    SGCaptureSessionState *state = objc_getAssociatedObject(session, &SGSessionKey);
    if (state && !state.session) {
        // Native dealloc removes inputs after zeroing our weak session. Its
        // nested configuration calls must finish teardown without rebuilding
        // the requested graph or calling an original IMP with that nil owner.
        SGCaptureOriginalDepth++;
        @try { original(session, selector, input); }
        @finally { SGCaptureOriginalDepth--; }
        return;
    }
    state = SGSession(session);
    @synchronized (state) {
        if ([SG_CAPTURE_PREDECESSOR(SGCaptureSessionInputs, SGInputs)(session, @selector(inputs)) containsObject:input]) {
            if (!state.admittedAudio && SGInputMaySupplyAudio(input)) state.admittedAudio = YES;
            original(session, selector, input);
        }
        [state.inputs removeObject:input];
        [state.unconnectedInputs removeObject:input];
        [state.withheldInputs removeObject:input];
        SGPreviewCaptureDidRemoveInput(session, input);
        SGForgetConnections(state, input, nil);
        for (AVCaptureOutput *output in session.outputs) {
            SGCaptureStream *stream = SGStream(output);
            for (AVCaptureInputPort *port in stream.metadataPorts.allObjects) if (port.input == input) {
                [stream.metadataPorts removeObject:port];
                [stream.deferredMetadataPorts removeObject:port];
            }
            // Keep the metadata connection and its enabled state when its ports survive.
            if (!SGMetadataOutput(output) || SGConnectionUsesInput(stream.connection, input))
                stream.connection = nil;
            SGStill(output).connection = nil;
            SGPhoto(output).connection = nil;
        }
        SGRememberConnections(state);
        if (state.requested && !state.configurationDepth) SGRefreshSession(state);
    }
}

static void SGAddOutput(AVCaptureSession *session, SEL selector, AVCaptureOutput *output) {
    _Atomic(IMP) *slot = selector == @selector(addOutput:) ? &SGAddOutputPredecessor : &SGAddUnconnectedOutputPredecessor;
    SGCaptureGraphMutation original = (SGCaptureGraphMutation)atomic_load_explicit(slot, memory_order_acquire);
    if (!SGCaptureReady || SGCaptureOriginalDepth) { original(session, selector, output); return; }
    SGCaptureSessionState *state = SGSession(session);
    @synchronized (state) {
        original(session, selector, output);
        SGCaptureStream *stream = SGStream(output);
        if (stream && SGMetadataOutput(output)) {
            SGTrackRegisteredMetadataPorts(stream, output);
            stream.deferredMetadataPorts = nil;
            if (selector == @selector(addOutput:) && [session.outputs indexOfObjectIdenticalTo:output] != NSNotFound) {
                NSArray *nativeInputs = SG_CAPTURE_PREDECESSOR(SGCaptureSessionInputs, SGInputs)(session, @selector(inputs));
                for (AVCaptureInput *input in state.inputs) {
                    BOOL deferred = SGMetadataOutputCandidates && [state.unconnectedInputs containsObject:input] &&
                        [nativeInputs indexOfObjectIdenticalTo:input] == NSNotFound;
                    if (deferred && !stream.deferredMetadataPorts)
                        stream.deferredMetadataPorts = [NSHashTable hashTableWithOptions:NSPointerFunctionsWeakMemory |
                            NSPointerFunctionsObjectPointerPersonality];
                    for (AVCaptureInputPort *port in input.ports) {
                        [stream.metadataPorts addObject:port];
                        if (deferred) [stream.deferredMetadataPorts addObject:port];
                    }
                }
                for (AVCaptureConnection *connection in output.connections)
                    for (AVCaptureInputPort *port in connection.inputPorts) {
                        AVCaptureInput *input = port.input;
                        if (input && [state.unconnectedInputs containsObject:input]) {
                            SGTrackRestorableConnection(state, stream, connection);
                            break;
                        }
                    }
            }
        }
        stream.owner = state;
        SGStill(output).owner = state;
        SGPhoto(output).owner = state;
        SGRememberConnections(state);
        if (state.requested && !state.configurationDepth) SGRefreshStream(stream);
    }
}

static BOOL SGCanAddConnection(AVCaptureSession *session, SEL selector, AVCaptureConnection *connection) {
    return SGPreviewCaptureAllowsConnection(SGPreviewCaptureManagesConnection(connection)) &&
        SGMovieCaptureAllowsConnection(connection) &&
        SG_CAPTURE_PREDECESSOR(SGCaptureGraphCanAdd, SGCanAddConnection)(session, selector, connection);
}

static void SGAddConnection(AVCaptureSession *session, SEL selector, AVCaptureConnection *connection) {
    SGCaptureGraphMutation original = SG_CAPTURE_PREDECESSOR(SGCaptureGraphMutation, SGAddConnection);
    // The preview destination is fixed for the lifetime of the connection.
    BOOL preview = SGPreviewCaptureManagesConnection(connection);
    if (!SGPreviewCaptureAllowsConnection(preview)) return;
    if (preview) SGPreviewCapturePrepareConnection(connection);
    if (!SGCaptureReady || SGCaptureOriginalDepth) {
        if (SGMovieCaptureAllowsConnection(connection) && SGPreviewCaptureAllowsConnection(preview))
            original(session, selector, connection);
        return;
    }
    SGCaptureSessionState *state = SGSession(session);
    @synchronized (state) {
        // The policy may change while waiting to update the session graph.
        if (!SGMovieCaptureAllowsConnection(connection) || !SGPreviewCaptureAllowsConnection(preview)) return;
        original(session, selector, connection);
        AVCaptureOutput *output = connection.output;
        if (output && [session.outputs containsObject:output]) {
            SGCaptureStream *stream = SGStream(output);
            SGCaptureStillState *still = SGStill(output);
            SGCapturePhotoState *photo = SGPhoto(output);
            if ((stream.metadataPorts || state.arCapture) && [output.connections indexOfObjectIdenticalTo:connection] != NSNotFound)
                SGTrackRestorableConnection(state, stream, connection);
            if (stream) stream.connection = connection;
            if (still) still.connection = connection;
            if (photo) photo.connection = connection;
            SGRememberConnections(state);
            if (state.requested && !state.configurationDepth) SGRefreshSession(state);
        }
    }
}

static void SGRemoveConnection(AVCaptureSession *session, SEL selector, AVCaptureConnection *connection) {
    SGCaptureGraphMutation original = SG_CAPTURE_PREDECESSOR(SGCaptureGraphMutation, SGRemoveConnection);
    if (!SGCaptureReady || SGCaptureOriginalDepth) { original(session, selector, connection); return; }
    SGCaptureSessionState *state = SGSession(session);
    @synchronized (state) {
        AVCaptureOutput *output = connection.output;
        BOOL attached = output && [session.outputs containsObject:output];
        SGCaptureStream *stream = attached ? SGStream(output) : nil;
        SGCaptureStillState *still = attached ? SGStill(output) : nil;
        SGCapturePhotoState *photo = attached ? SGPhoto(output) : nil;
        BOOL metadata = stream.metadataPorts != nil;
        BOOL cached = stream.connection == connection;
        BOOL registered = metadata && [output.connections indexOfObjectIdenticalTo:connection] != NSNotFound;
        BOOL isolated = state.isolatedConnections.count &&
            [state.isolatedConnections indexOfObjectIdenticalTo:connection] != NSNotFound;
        BOOL knownMetadata = metadata && (cached || registered || isolated);
        NSArray<AVCaptureInputPort *> *ports = knownMetadata ? connection.inputPorts : nil;
        BOOL deferred = cached && !registered && ports.count && stream.deferredMetadataPorts.count;
        if (deferred) for (AVCaptureInputPort *port in ports)
            if (![stream.deferredMetadataPorts containsObject:port]) { deferred = NO; break; }
        if (cached && !metadata) stream.connection = nil;
        if (still.connection == connection) still.connection = nil;
        if (photo.connection == connection) photo.connection = nil;
        if (registered || (!isolated && !deferred)) {
            AVCaptureVideoPreviewLayer *layer = nil;
            AVCaptureInputPort *previewPort = nil;
            if (!output && SGPreviewCaptureManagesConnection(connection)) {
                layer = connection.videoPreviewLayer;
                if (layer.session == session && layer.connection == connection)
                    previewPort = connection.inputPorts.firstObject;
            }
            original(session, selector, connection);
            if (previewPort && layer.connection != connection)
                SGPreviewCaptureDidRemoveConnection(session, layer, previewPort);
        }
        SGForgetRemovedConnection(state, (knownMetadata || state.arCapture) ? stream : nil, output, connection, ports);
        SGRememberConnections(state);
        if (state.requested && !state.configurationDepth) SGRefreshSession(state);
    }
}

static void SGRemoveOutput(AVCaptureSession *session, SEL selector, AVCaptureOutput *output) {
    SGCaptureGraphMutation original = SG_CAPTURE_PREDECESSOR(SGCaptureGraphMutation, SGRemoveOutput);
    if (!SGCaptureReady || SGCaptureOriginalDepth) { original(session, selector, output); return; }
    SGCaptureSessionState *state = SGSession(session);
    @synchronized (state) {
        SGCaptureStillState *still = SGStill(output);
        SGStillCancel(still);
        SGCapturePhotoState *photo = SGPhoto(output);
        SGPhotoCancel(photo);
        original(session, selector, output);
        SGForgetConnections(state, nil, output);
        SGCaptureStream *stream = SGStream(output);
        SGCancelStream(stream);
        stream.owner = nil;
        stream.connection = nil;
        stream.metadataPorts = nil;
        stream.deferredMetadataPorts = nil;
        still.owner = nil; still.connection = nil;
        photo.owner = nil; photo.connection = nil;
        SGRememberConnections(state);
        NSArray *synchronizers;
        @synchronized (SGSynchronizers) { synchronizers = SGSynchronizers.allObjects; }
        for (SGCaptureSynchronizerState *synchronizer in synchronizers)
            if ([synchronizer.outputs indexOfObjectIdenticalTo:output] != NSNotFound) SGRefreshSynchronizer(synchronizer);
    }
}

static void SGSetDelegate(AVCaptureOutput *output, SEL selector, id delegate, dispatch_queue_t queue) {
    BOOL metadata = SGMetadataOutput(output), depth = SGDepthOutput(output);
    _Atomic(IMP) *slot = depth ? &SGDepthDelegatePredecessor : (metadata ? &SGMetadataDelegatePredecessor :
        (SGVideoOutput(output) ? &SGVideoDelegatePredecessor : &SGAudioDelegatePredecessor));
    SGCaptureDelegateSetter original = (SGCaptureDelegateSetter)atomic_load_explicit(slot, memory_order_acquire);
    if (!SGCaptureReady || (metadata && !SGMetadataReady) || (depth && !SGDepthReady) || SGCaptureOriginalDepth || SGCaptureSynchronizerDepth) { original(output, selector, delegate, queue); return; }
    SGCaptureStream *stream = SGStream(output);
    @synchronized (stream) {
        original(output, selector, delegate ? stream : nil, queue);
        stream.delegate = delegate;
        stream.queue = queue;
        SGRefreshStream(stream);
    }
}

static id SGGetDelegate(AVCaptureOutput *output, SEL selector) {
    BOOL metadata = SGMetadataOutput(output), depth = SGDepthOutput(output);
    _Atomic(IMP) *slot = depth ? &SGDepthGetDelegatePredecessor : (metadata ? &SGMetadataGetDelegatePredecessor :
        (SGVideoOutput(output) ? &SGVideoGetDelegatePredecessor : &SGAudioGetDelegatePredecessor));
    SGCaptureDelegateGetter original = (SGCaptureDelegateGetter)atomic_load_explicit(slot, memory_order_acquire);
    if (!SGCaptureReady || (metadata && !SGMetadataReady) || (depth && !SGDepthReady) || SGCaptureOriginalDepth || SGCaptureSynchronizerDepth) return original(output, selector);
    SGCaptureStream *stream = objc_getAssociatedObject(output, &SGStreamKey);
    return stream ? stream.delegate : original(output, selector);
}

static dispatch_queue_t SGGetMetadataQueue(AVCaptureOutput *output, SEL selector) {
    dispatch_queue_t (*original)(id, SEL) = (void *)atomic_load_explicit(&SGMetadataGetQueuePredecessor, memory_order_acquire);
    if (!SGMetadataReady || SGCaptureOriginalDepth || SGCaptureSynchronizerDepth) return original(output, selector);
    SGCaptureStream *stream = objc_getAssociatedObject(output, &SGStreamKey);
    return stream ? stream.queue : original(output, selector);
}

static dispatch_queue_t SGGetDepthQueue(AVCaptureOutput *output, SEL selector) {
    SGCaptureDelegateQueue original = SG_CAPTURE_PREDECESSOR(SGCaptureDelegateQueue, SGDepthGetQueue);
    if (!SGDepthReady || SGCaptureOriginalDepth || SGCaptureSynchronizerDepth) return original(output, selector);
    SGCaptureStream *stream = objc_getAssociatedObject(output, &SGStreamKey);
    return stream ? stream.queue : original(output, selector);
}

static void SGReleaseSynchronizerStreams(NSArray<SGCaptureStream *> *streams, NSObject *token) {
    for (SGCaptureStream *stream in streams) {
        @synchronized (stream) {
            if (![stream.synchronizers containsObject:token]) continue;
            [stream.synchronizers removeObject:token];
            if (stream.synchronizers.count) continue;
            AVCaptureOutput *output = stream.output;
            if (output) {
                BOOL metadata = SGMetadataOutput(output), depth = SGDepthOutput(output);
                SEL selector = depth ? @selector(setDelegate:callbackQueue:) :
                    (metadata ? @selector(setMetadataObjectsDelegate:queue:) : @selector(setSampleBufferDelegate:queue:));
                _Atomic(IMP) *slot = depth ? &SGDepthDelegatePredecessor : (metadata ? &SGMetadataDelegatePredecessor :
                    (SGVideoOutput(output) ? &SGVideoDelegatePredecessor : &SGAudioDelegatePredecessor));
                SGCaptureDelegateSetter original = (SGCaptureDelegateSetter)atomic_load_explicit(slot, memory_order_acquire);
                // Reinstall our proxy after AVFoundation releases its output delegates.
                SGCaptureSynchronizerDepth++;
                @try { original(output, selector, stream.delegate ? stream : nil, stream.queue); }
                @finally { SGCaptureSynchronizerDepth--; }
            }
            SGRefreshStream(stream);
        }
    }
}

static SGMode SGSynchronizedMode(NSString *module, SGMode camera, SGMode microphone) {
    if ([module isEqual:@"camera"]) return camera;
    if ([module isEqual:@"microphone"]) return microphone;
    return camera == SGModeNative && microphone == SGModeNative ? SGModeNative : SGModeUnavailable;
}

@interface SGSynchronizedSampleRead : NSObject {
@public
    CMSampleBufferRef replacement;
}
@property(nonatomic) BOOL video;
@end

@implementation SGSynchronizedSampleRead
- (void)dealloc { if (replacement) CFRelease(replacement); }
@end

static void SGSynchronizedMarkSample(id data, NSString *module) {
    if (!SGSynchronizedSampleClass || object_getClass(data) != SGSynchronizedSampleClass || !module) return;
    @synchronized (data) {
        if (objc_getAssociatedObject(data, &SGSynchronizedSampleKey)) return;
        SGSynchronizedSampleRead *state = [SGSynchronizedSampleRead new];
        state.video = [module isEqual:@"camera"];
        objc_setAssociatedObject(data, &SGSynchronizedSampleKey, state, OBJC_ASSOCIATION_RETAIN);
    }
}

static BOOL SGSynchronizedSampleProtected(SGSynchronizedSampleRead *state) {
    if (!state) return NO;
    SGMode camera, microphone;
    SGCaptureModes(&camera, &microphone);
    return (state.video ? camera : microphone) != SGModeNative;
}

static CFStringRef SGSynchronizedVideoDropAttachment(id data) {
    AVCaptureOutputDataDroppedReason (*original)(id, SEL) = (void *)
        atomic_load_explicit(&SGSynchronizedDroppedReasonPredecessor, memory_order_acquire);
    switch (original(data, @selector(droppedReason))) {
        case AVCaptureOutputDataDroppedReasonLateData: return kCMSampleBufferDroppedFrameReason_FrameWasLate;
        case AVCaptureOutputDataDroppedReasonOutOfBuffers: return kCMSampleBufferDroppedFrameReason_OutOfBuffers;
        case AVCaptureOutputDataDroppedReasonNone:
        case AVCaptureOutputDataDroppedReasonDiscontinuity: return kCMSampleBufferDroppedFrameReason_Discontinuity;
    }
    return NULL;
}

static void SGSynchronizedCreateReplacement(SGSynchronizedSampleRead *state, id data, CMSampleBufferRef source) {
    CMFormatDescriptionRef format = source ? CMSampleBufferGetFormatDescription(source) : NULL;
    BOOL videoFormat = state.video && format && CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video;
    if (source) {
        if (state.video) {
            CVImageBufferRef image = CMSampleBufferGetImageBuffer(source);
            CMSampleTimingInfo timing;
            if (image && videoFormat && !CMSampleBufferGetSampleTimingInfo(source, 0, &timing)) {
                OSType pixelFormat = CVPixelBufferGetPixelFormatType(image);
                CMVideoDimensions dimensions = CMVideoFormatDescriptionGetDimensions(format);
                state->replacement = SGBlackRawSample(@{(__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(pixelFormat)},
                    dimensions, timing, NULL);
            }
        } else {
            state->replacement = SGCreateSilentPCMSample(source);
        }
    }
    if (!state->replacement) {
        // A retained item cannot be removed from the App's hands. Supply
        // a zero-sample buffer with no payload or original attachments.
        CMVideoFormatDescriptionRef emptyFormat = NULL;
        if (videoFormat) {
            CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(format);
            CMVideoFormatDescriptionCreate(kCFAllocatorDefault, CMFormatDescriptionGetMediaSubType(format),
                size.width, size.height, NULL, &emptyFormat);
        }
        CMSampleTimingInfo timing = {kCMTimeInvalid, source ? CMSampleBufferGetPresentationTimeStamp(source) : kCMTimeInvalid,
            kCMTimeInvalid};
        CMSampleBufferCreate(kCFAllocatorDefault, NULL, true, NULL, NULL, emptyFormat,
            0, 1, &timing, 0, NULL, &state->replacement);
        if (emptyFormat) CFRelease(emptyFormat);
        if (state.video && state->replacement) {
            CFStringRef reason = SGSynchronizedVideoDropAttachment(data);
            if (reason) CMSetAttachment(state->replacement, kCMSampleBufferAttachmentKey_DroppedFrameReason,
                reason, kCMAttachmentMode_ShouldPropagate);
        }
    }
}

static CMSampleBufferRef SGSynchronizedEffectiveSample(SGSynchronizedSampleRead *state, id data,
                                                        CMSampleBufferRef source, BOOL *masked) {
    @synchronized (state) {
        BOOL protect = SGSynchronizedSampleProtected(state);
        if (protect && !state->replacement) {
            SGSynchronizedCreateReplacement(state, data, source);
            // Allocation can outlast the rule that requested a replacement.
            protect = SGSynchronizedSampleProtected(state);
        }
        if (masked) *masked = protect;
        return protect ? state->replacement : source;
    }
}

static CMSampleBufferRef SGSynchronizedSampleBuffer(id data, SEL selector) {
    SGSynchronizedSampleRead *state = objc_getAssociatedObject(data, &SGSynchronizedSampleKey);
    CMSampleBufferRef (*original)(id, SEL) = (void *)atomic_load_explicit(&SGSynchronizedSamplePredecessor, memory_order_acquire);
    CMSampleBufferRef sample = original(data, selector);
    return SGSynchronizedSampleProtected(state) ? SGSynchronizedEffectiveSample(state, data, sample, NULL) : sample;
}

static BOOL SGSynchronizedVideoHasNoPixels(SGSynchronizedSampleRead *state, id data) {
    if (!state.video || !SGSynchronizedSampleProtected(state)) return NO;
    BOOL masked;
    CMSampleBufferRef (*original)(id, SEL) = (void *)atomic_load_explicit(&SGSynchronizedSamplePredecessor, memory_order_acquire);
    CMSampleBufferRef source = original(data, @selector(sampleBuffer));
    CMSampleBufferRef sample = SGSynchronizedEffectiveSample(state, data, source, &masked);
    return masked && (!sample || !CMSampleBufferGetImageBuffer(sample));
}

static BOOL SGSynchronizedSampleWasDropped(id data, SEL selector) {
    SGSynchronizedSampleRead *state = objc_getAssociatedObject(data, &SGSynchronizedSampleKey);
    BOOL (*original)(id, SEL) = (void *)atomic_load_explicit(&SGSynchronizedSampleWasDroppedPredecessor, memory_order_acquire);
    return original(data, selector) || SGSynchronizedVideoHasNoPixels(state, data);
}

static AVCaptureOutputDataDroppedReason SGSynchronizedDroppedReason(id data, SEL selector) {
    SGSynchronizedSampleRead *state = objc_getAssociatedObject(data, &SGSynchronizedSampleKey);
    AVCaptureOutputDataDroppedReason (*original)(id, SEL) = (void *)
        atomic_load_explicit(&SGSynchronizedDroppedReasonPredecessor, memory_order_acquire);
    AVCaptureOutputDataDroppedReason reason = original(data, selector);
    if (reason == AVCaptureOutputDataDroppedReasonNone && SGSynchronizedVideoHasNoPixels(state, data))
        return AVCaptureOutputDataDroppedReasonDiscontinuity;
    return reason;
}

static id SGSynchronizedSampleValueForKey(id data, SEL selector, NSString *key) {
    SGSynchronizedSampleRead *state = objc_getAssociatedObject(data, &SGSynchronizedSampleKey);
    id (*original)(id, SEL, NSString *) = (void *)
        atomic_load_explicit(&SGSynchronizedSampleValueForKeyPredecessor, memory_order_acquire);
    if (!state || (![key isEqualToString:@"internal"] && ![key isEqualToString:@"_internal"]))
        return original(data, selector, key);
    if (SGSynchronizedSampleProtected(state)) return nil;
    id value = original(data, selector, key);
    return SGSynchronizedSampleProtected(state) ? nil : value;
}

static BOOL SGSynchronizerProtected(NSArray<AVCaptureOutput *> *outputs, SGMode camera, SGMode microphone) {
    for (AVCaptureOutput *output in outputs)
        if (SGSynchronizedMode(SGSynchronizedModule(output), camera, microphone) != SGModeNative) return YES;
    return NO;
}

static NSArray<AVCaptureOutput *> *SGSynchronizedCollectionOutputs(id collection) {
    id saved = objc_getAssociatedObject(collection, &SGSynchronizedCollectionKey);
    if (saved != NSNull.null) return saved;

    // The public enumeration yields the actual output keys in collection order.
    // Take a snapshot without retaining any additional native sample objects.
    NSMutableArray *outputs = [NSMutableArray new];
    NSFastEnumerationState state = {0};
    id __unsafe_unretained buffer[16];
    NSUInteger count;
    NSUInteger (*original)(id, SEL, NSFastEnumerationState *, id __unsafe_unretained *, NSUInteger) = (void *)
        atomic_load_explicit(&SGSynchronizedEnumerationPredecessor, memory_order_acquire);
    while ((count = original(collection, @selector(countByEnumeratingWithState:objects:count:),
        &state, buffer, sizeof(buffer) / sizeof(*buffer)))) {
        for (NSUInteger i = 0; i < count; i++) [outputs addObject:state.itemsPtr[i]];
    }
    NSArray *keys = [outputs copy];
    objc_setAssociatedObject(collection, &SGSynchronizedCollectionKey, keys, OBJC_ASSOCIATION_RETAIN);
    return keys;
}

static NSUInteger SGSynchronizedHiddenCount(id collection) {
    SGMode camera, microphone;
    SGCaptureModes(&camera, &microphone);
    if (camera == SGModeNative && microphone == SGModeNative) return 0;
    NSArray *outputs = SGSynchronizedCollectionOutputs(collection);
    SGCaptureModes(&camera, &microphone);
    NSUInteger hidden = 0;
    for (AVCaptureOutput *output in outputs)
        if (SGSynchronizedMode(SGSynchronizedModule(output), camera, microphone) != SGModeNative) hidden++;
    return hidden;
}

static id SGSynchronizedCollectionValueForKey(id collection, SEL selector, NSString *key) {
    id (*original)(id, SEL, NSString *) = (void *)
        atomic_load_explicit(&SGSynchronizedCollectionValueForKeyPredecessor, memory_order_acquire);
    if (!objc_getAssociatedObject(collection, &SGSynchronizedCollectionKey) ||
        (![key isEqualToString:@"internal"] && ![key isEqualToString:@"_internal"]))
        return original(collection, selector, key);
    if (SGSynchronizedHiddenCount(collection)) return nil;
    id value = original(collection, selector, key);
    return SGSynchronizedHiddenCount(collection) ? nil : value;
}

static id SGSynchronizedLookup(id collection, SEL selector, AVCaptureOutput *output) {
    _Atomic(IMP) *slot = selector == @selector(objectForKeyedSubscript:) ?
        &SGSynchronizedSubscriptPredecessor : &SGSynchronizedLookupPredecessor;
    id (*original)(id, SEL, AVCaptureOutput *) = (void *)atomic_load_explicit(slot, memory_order_acquire);
    if (!objc_getAssociatedObject(collection, &SGSynchronizedCollectionKey)) return original(collection, selector, output);
    NSString *module = SGSynchronizedModule(output);
    SGMode camera, microphone;
    SGCaptureModes(&camera, &microphone);
    if (SGSynchronizedMode(module, camera, microphone) != SGModeNative) return nil;
    id data = original(collection, selector, output);
    SGSynchronizedMarkSample(data, module);
    SGCaptureModes(&camera, &microphone);
    return SGSynchronizedMode(module, camera, microphone) == SGModeNative ? data : nil;
}

static NSUInteger SGSynchronizedCount(id collection, SEL selector) {
    NSUInteger (*original)(id, SEL) = (void *)atomic_load_explicit(&SGSynchronizedCountPredecessor, memory_order_acquire);
    NSUInteger count = original(collection, selector);
    return objc_getAssociatedObject(collection, &SGSynchronizedCollectionKey) ? count - SGSynchronizedHiddenCount(collection) : count;
}

static NSUInteger SGSynchronizedEnumerate(id collection, SEL selector, NSFastEnumerationState *state,
    id __unsafe_unretained buffer[], NSUInteger count) {
    if (!objc_getAssociatedObject(collection, &SGSynchronizedCollectionKey)) {
        NSUInteger (*original)(id, SEL, NSFastEnumerationState *, id __unsafe_unretained *, NSUInteger) = (void *)
            atomic_load_explicit(&SGSynchronizedEnumerationPredecessor, memory_order_acquire);
        return original(collection, selector, state, buffer, count);
    }
    NSArray<AVCaptureOutput *> *outputs = SGSynchronizedCollectionOutputs(collection);
    SGMode camera, microphone;
    SGCaptureModes(&camera, &microphone);
    // Use our cursor from the first batch so policy changes cannot mix native
    // and filtered enumeration state. The delivered native collection is immutable.
    state->itemsPtr = buffer;
    state->mutationsPtr = &state->extra[0];
    NSUInteger visible = 0;
    while (visible < count && state->state < outputs.count) {
        AVCaptureOutput *output = outputs[state->state++];
        if (SGSynchronizedMode(SGSynchronizedModule(output), camera, microphone) == SGModeNative) buffer[visible++] = output;
    }
    return visible;
}

static NSString *SGSynchronizedDescription(id collection, SEL selector) {
    _Atomic(IMP) *slot = selector == @selector(debugDescription) ?
        &SGSynchronizedDebugDescriptionPredecessor : &SGSynchronizedDescriptionPredecessor;
    NSString *(*original)(id, SEL) = (void *)atomic_load_explicit(slot, memory_order_acquire);
    if (!objc_getAssociatedObject(collection, &SGSynchronizedCollectionKey)) return original(collection, selector);
    NSUInteger hidden = SGSynchronizedHiddenCount(collection);
    if (!hidden) {
        NSString *description = original(collection, selector);
        hidden = SGSynchronizedHiddenCount(collection);
        if (!hidden) return description;
    }
    // Native debug output can include capture timestamps and dropped-data details.
    NSUInteger (*nativeCount)(id, SEL) = (void *)atomic_load_explicit(&SGSynchronizedCountPredecessor, memory_order_acquire);
    NSUInteger count = nativeCount(collection, @selector(count)) - hidden;
    return [NSString stringWithFormat:@"<%@: %lu>", NSStringFromClass(object_getClass(collection)), (unsigned long)count];
}

static BOOL SGSynchronizedVirtualDeliveryIsCurrent(SGCaptureSynchronizerState *state, id delegate, NSUInteger generation) {
    @synchronized (state) {
        return state.generation == generation && state.active && !state.replacingBacking && state.delegate == delegate;
    }
}

static void SGRefreshSynchronizer(SGCaptureSynchronizerState *state) {
    @synchronized (state) {
        state.generation++;
        state.pending = NO;
        if (state.timer) dispatch_source_cancel(state.timer);
        state.timer = nil;
        if (!SGSynchronizedObjectsReady || !state.active || state.replacingBacking || !state.delegate || !state.queue) return;
        SGMode cameraMode, microphoneMode;
        SGCaptureModes(&cameraMode, &microphoneMode);
        BOOL hasFixedOutput = NO;
        for (SGCaptureStream *stream in state.streams.allObjects) {
            if (!SGDepthOutput(stream.output) && stream.owner.requested &&
                SGSynchronizedMode(stream.module, cameraMode, microphoneMode) == SGModeSpoof) { hasFixedOutput = YES; break; }
        }
        if (!hasFixedOutput) return;
        NSUInteger generation = state.generation;
        __weak SGCaptureSynchronizerState *weakState = state;
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, SGCaptureClockQueue);
        state.timer = timer;
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0), NSEC_PER_SEC / 30, NSEC_PER_SEC / 300);
        dispatch_source_set_event_handler(timer, ^{
            SGCaptureSynchronizerState *current = weakState;
            if (!current) return;
            dispatch_queue_t queue;
            @synchronized (current) {
                if (current.generation != generation || !current.active || current.pending) return;
                if (!current.delegate) { SGRefreshSynchronizer(current); return; }
                current.pending = YES;
                queue = current.queue;
            }
            dispatch_async(queue, ^{
                SGCaptureSynchronizerState *active = weakState;
                NSArray<AVCaptureOutput *> *outputs;
                id delegate;
                AVCaptureDataOutputSynchronizer *synchronizer;
                @synchronized (active) {
                    if (!active || active.generation != generation) return;
                    active.pending = NO;
                    if (!active.active) return;
                    outputs = active.outputs;
                    delegate = active.delegate;
                    synchronizer = active.synchronizer;
                }
                SEL callback = @selector(dataOutputSynchronizer:didOutputSynchronizedDataCollection:);
                if (!synchronizer || ![delegate respondsToSelector:callback]) return;
                if (!SGSynchronizedVirtualDeliveryIsCurrent(active, delegate, generation)) return;
                SGMode cameraMode, microphoneMode;
                SGCaptureModes(&cameraMode, &microphoneMode);
                NSMutableArray *readyOutputs = [NSMutableArray new], *data = [NSMutableArray new];
                NSMutableArray *readyConnections = [NSMutableArray new];
                CMTime timestamp = kCMTimeInvalid;
                for (AVCaptureOutput *output in outputs) {
                    SGCaptureStream *stream = SGStream(output);
                    AVCaptureConnection *connection = stream.connection;
                    if (!stream || SGDepthOutput(output) || !stream.owner.requested ||
                        SGSynchronizedMode(stream.module, cameraMode, microphoneMode) != SGModeSpoof ||
                        (connection && !connection.enabled)) continue;
                    if (!CMTIME_IS_VALID(timestamp)) timestamp = SGCaptureCurrentTimestamp(stream.owner);
                    NSString *failure;
                    id item;
                    if (SGMetadataOutput(output)) item = SGCreateSynchronizedMetadata(timestamp);
                    else {
                        CMSampleBufferRef sample;
                        if (SGVideoOutput(output)) {
                            sample = SGBlackFrame((AVCaptureVideoDataOutput *)output, connection, timestamp, &failure);
                        } else {
                            AudioStreamBasicDescription description = SGCaptureAudioFormat(connection);
                            CMItemCount frames = (CMItemCount)llround(description.mSampleRate / 30.0);
                            sample = SGCaptureSilence(description, timestamp, frames);
                        }
                        if (sample) { item = SGCreateSynchronizedSample(sample); CFRelease(sample); }
                    }
                    if (item) {
                        [readyOutputs addObject:output];
                        [readyConnections addObject:connection ?: (id)NSNull.null];
                        [data addObject:item];
                    } else SGRegisterModule(@"captureSynchronizer", @"partial", @[
                        [NSString stringWithFormat:@"%@: %@", NSStringFromClass(object_getClass(output)),
                         failure ?: @"A fixed synchronized object could not be created"],
                        @"The affected output is omitted from fixed results"
                    ]);
                }
                if (!data.count) return;
                AVCaptureSynchronizedDataCollection *collection = SGCreateSynchronizedCollection(outputs, readyOutputs, data);
                if (!collection) return;
                // Later samples may have reentered the App and changed an earlier connection.
                for (NSUInteger i = 0; i < readyOutputs.count; i++) {
                    id savedConnection = readyConnections[i];
                    AVCaptureConnection *connection = savedConnection == NSNull.null ? nil : savedConnection;
                    SGCaptureStream *stream = SGStream(readyOutputs[i]);
                    if ((connection && !connection.enabled) || stream.connection != connection || !stream.owner.requested) return;
                }
                if (!SGSynchronizedVirtualDeliveryIsCurrent(active, delegate, generation)) return;
                if (!SGCaptureModesAreCurrent(cameraMode, microphoneMode)) return;
                [delegate dataOutputSynchronizer:synchronizer didOutputSynchronizedDataCollection:collection];
            });
        });
        dispatch_resume(timer);
    }
}

@implementation SGCaptureSynchronizerProxy
- (BOOL)respondsToSelector:(SEL)selector {
    if (selector == @selector(dataOutputSynchronizer:didOutputSynchronizedDataCollection:)) return YES;
    id delegate = self.delegate;
    return [super respondsToSelector:selector] || [delegate respondsToSelector:selector];
}
- (BOOL)conformsToProtocol:(Protocol *)protocol {
    id delegate = self.delegate;
    return [super conformsToProtocol:protocol] || [delegate conformsToProtocol:protocol];
}
- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector {
    NSMethodSignature *signature = [super methodSignatureForSelector:selector];
    if (signature) return signature;
    id delegate = self.delegate;
    signature = [delegate methodSignatureForSelector:selector];
    if (signature) return signature;
    struct objc_method_description description = protocol_getMethodDescription(
        @protocol(AVCaptureDataOutputSynchronizerDelegate), selector, NO, YES);
    return description.types ? [NSMethodSignature signatureWithObjCTypes:description.types] : nil;
}
- (void)forwardInvocation:(NSInvocation *)invocation {
    SGCaptureSynchronizerState *state = self.state;
    id delegate;
    NSArray *outputs;
    NSUInteger generation;
    @synchronized (state) {
        // Only the public collection callback may cross from a backing instance.
        if (!state.active || state.proxy != self || state.virtualized) return;
        delegate = self.delegate;
        outputs = state.outputs;
        generation = state.generation;
    }
    if (!delegate) return;
    SGMode cameraMode, microphoneMode;
    SGCaptureModes(&cameraMode, &microphoneMode);
    if (SGSynchronizerProtected(outputs, cameraMode, microphoneMode)) return;
    BOOL acceptsInvocation = [delegate respondsToSelector:invocation.selector];
    @synchronized (state) {
        // The App can replace or clear its delegate during the method query.
        if (state.generation != generation || !state.active || state.proxy != self || state.virtualized ||
            !SGCaptureModesAreCurrent(cameraMode, microphoneMode)) return;
    }
    if (acceptsInvocation) [invocation invokeWithTarget:delegate];
    else [super forwardInvocation:invocation];
}
- (void)dataOutputSynchronizer:(AVCaptureDataOutputSynchronizer *)synchronizer
    didOutputSynchronizedDataCollection:(AVCaptureSynchronizedDataCollection *)collection {
    SGCaptureSynchronizerState *state = self.state;
    AVCaptureDataOutputSynchronizer *publicSynchronizer;
    id delegate;
    NSArray *outputs, *nativeOutputs;
    NSUInteger generation;
    @synchronized (state) {
        if (!state.active || state.replacingBacking || state.proxy != self ||
            (state.nativeSynchronizer ?: state.synchronizer) != synchronizer) return;
        publicSynchronizer = state.synchronizer;
        delegate = self.delegate;
        if (state.virtualized && state.delegate != delegate) return;
        outputs = state.outputs;
        nativeOutputs = state.nativeOutputs;
        generation = state.generation;
    }
    if (!publicSynchronizer || ![delegate respondsToSelector:_cmd]) return;
    SGMode cameraMode, microphoneMode;
    SGCaptureModes(&cameraMode, &microphoneMode);
    // The gate and the filter use the same rules even if settings change while
    // this collection is being inspected.
    if (nativeOutputs || SGSynchronizerProtected(outputs, cameraMode, microphoneMode)) {
        if (!SGSynchronizedCollectionReady) return;
        NSMutableArray *allowedOutputs = [NSMutableArray new], *data = [NSMutableArray new];
        for (AVCaptureOutput *output in (nativeOutputs ?: outputs)) {
            NSString *module = SGSynchronizedModule(output);
            if (!module || SGSynchronizedMode(module, cameraMode, microphoneMode) != SGModeNative) continue;
            if (nativeOutputs && !SGStream(output).owner.requested) continue;
            // Do not read or retain the protected entries of a real collection.
            id item = [collection synchronizedDataForCaptureOutput:output];
            if (item) { [allowedOutputs addObject:output]; [data addObject:item]; }
        }
        if (!data.count) return;
        collection = SGCreateSynchronizedCollection(outputs, allowedOutputs, data);
        if (!collection) return;
    }
    @synchronized (state) {
        if (state.generation != generation || !state.active || state.replacingBacking || state.proxy != self ||
            (state.virtualized && state.delegate != delegate) ||
            !SGCaptureModesAreCurrent(cameraMode, microphoneMode)) return;
    }
    if (SGSynchronizedCollectionClass && object_getClass(collection) == SGSynchronizedCollectionClass &&
        !objc_getAssociatedObject(collection, &SGSynchronizedCollectionKey))
        objc_setAssociatedObject(collection, &SGSynchronizedCollectionKey, NSNull.null, OBJC_ASSOCIATION_RETAIN);
    [delegate dataOutputSynchronizer:publicSynchronizer didOutputSynchronizedDataCollection:collection];
}
@end

// These methods move to a runtime subclass without adding native backing or
// ivars. The optional backing synchronizer receives only the native outputs.
@implementation SGInputlessSynchronizerMethods
- (NSArray *)dataOutputs {
    SGCaptureSynchronizerState *state = objc_getAssociatedObject(self, &SGSynchronizerKey);
    return state.outputs;
}
- (void)setDelegate:(id)delegate queue:(dispatch_queue_t)queue {
    if (delegate && !queue) [NSException raise:NSInvalidArgumentException format:@"A synchronized capture delegate requires a callback queue."];
    SGCaptureSynchronizerState *state = objc_getAssociatedObject(self, &SGSynchronizerKey);
    @synchronized (state) {
        [self willChangeValueForKey:@"delegate"];
        @try { SGSetTrackedSynchronizerDelegate(state, state.nativeSynchronizer, delegate, delegate ? queue : nil); }
        @finally { [self didChangeValueForKey:@"delegate"]; }
    }
}
- (id)delegate {
    SGCaptureSynchronizerState *state = objc_getAssociatedObject(self, &SGSynchronizerKey);
    @synchronized (state) { return state.delegate; }
}
- (dispatch_queue_t)delegateCallbackQueue {
    SGCaptureSynchronizerState *state = objc_getAssociatedObject(self, &SGSynchronizerKey);
    @synchronized (state) { return state.queue; }
}
@end

@implementation SGCaptureSynchronizerState
- (instancetype)init {
    self = [super init];
    if (self) {
        _token = [NSObject new];
        _streams = [NSHashTable weakObjectsHashTable];
    }
    return self;
}
- (void)dealloc {
    if (_timer) dispatch_source_cancel(_timer);
    // Clear AVFoundation's output override before restoring the stream proxies.
    if (_nativeSynchronizer) {
        SGCaptureSynchronizerDepth++;
        @try {
            if (_active) SG_CAPTURE_PREDECESSOR(SGCaptureDelegateSetter, SGSynchronizerDelegate)(_nativeSynchronizer, @selector(setDelegate:queue:), nil, nil);
            _nativeSynchronizer = nil;
        } @finally { SGCaptureSynchronizerDepth--; }
    }
    if (!_active) return;
    NSObject *token = _token;
    NSArray *streams = _streams.allObjects;
    // Association teardown follows the synchronizer's dealloc. Do not call back into it.
    dispatch_async(SGCaptureClockQueue, ^{ SGReleaseSynchronizerStreams(streams, token); });
}
@end

static id SGInitSynchronizer(id __attribute__((ns_consumed)) synchronizer, SEL selector, NSArray *outputs) __attribute__((ns_returns_retained));
static id SGInitSynchronizer(id __attribute__((ns_consumed)) synchronizer, SEL selector, NSArray *outputs) {
    SGCaptureSynchronizerInitializer original = SG_CAPTURE_PREDECESSOR(SGCaptureSynchronizerInitializer, SGSynchronizerInit);
    if (SGSynchronizerReady && SGInputlessSynchronizerReady && !SGCaptureOriginalDepth && !SGCaptureSynchronizerDepth &&
        object_getClass(synchronizer) == NSClassFromString(@"AVCaptureDataOutputSynchronizer") &&
        [outputs isKindOfClass:NSArray.class] && outputs.count && outputs.count <= 4) {
        SGCaptureSessionState *owner = nil;
        BOOL eligible = YES, hasFixedOutput = NO, missingConnection = NO;
        NSMutableArray<AVCaptureOutput *> *nativeOutputs = [NSMutableArray new];
        NSMutableArray<AVCaptureOutput *> *seen = [NSMutableArray new];
        Protocol *override = NSProtocolFromString(@"AVCaptureDataOutputDelegateOverride");
        SGMode cameraMode, microphoneMode;
        SGCaptureModes(&cameraMode, &microphoneMode);
        for (AVCaptureOutput *output in outputs) {
            NSString *module = SGSynchronizedModule(output);
            SGMode mode = SGSynchronizedMode(module, cameraMode, microphoneMode);
            SGCaptureStream *stream = SGStream(output);
            SGCaptureSessionState *state = stream.owner;
            if (!module || !stream || !override || ![output conformsToProtocol:override] ||
                !state.session || [seen indexOfObjectIdenticalTo:output] != NSNotFound ||
                (owner && owner != state) || [state.session.outputs indexOfObjectIdenticalTo:output] == NSNotFound) {
                eligible = NO;
                break;
            }
            [seen addObject:output];
            owner = state;
            if (!SGDepthOutput(output) && mode == SGModeSpoof) hasFixedOutput = YES;
            if (!output.connections.count) {
                if (mode == SGModeNative) { eligible = NO; break; }
                missingConnection = YES;
            }
            if (mode == SGModeNative) [nativeOutputs addObject:output];
        }
        if (eligible && missingConnection && (hasFixedOutput || nativeOutputs.count) &&
            SGCaptureModesAreCurrent(cameraMode, microphoneMode)) {
            AVCaptureDataOutputSynchronizer *created = SGCreateInputlessSynchronizer(synchronizer);
            if (created) {
                SGCaptureSynchronizerState *state = [SGCaptureSynchronizerState new];
                state.synchronizer = created;
                state.owner = owner;
                state.outputs = outputs;
                state.virtualized = YES;
                state.nativeOutputs = nativeOutputs;
                if (nativeOutputs.count) {
                    SGCaptureSynchronizerDepth++;
                    @try { state.nativeSynchronizer = original(synchronizer, selector, state.nativeOutputs); }
                    @finally { SGCaptureSynchronizerDepth--; }
                    if (!state.nativeSynchronizer) return nil;
                }
                objc_setAssociatedObject(created, &SGSynchronizerKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                @synchronized (SGSynchronizers) { [SGSynchronizers addObject:state]; }
                return created;
            }
        }
    }
    // Initial construction can also update output delegates; these are not App assignments.
    SGCaptureSynchronizerDepth++;
    @try { return original(synchronizer, selector, outputs); }
    @finally { SGCaptureSynchronizerDepth--; }
}

static void SGSetSynchronizerDelegate(AVCaptureDataOutputSynchronizer *synchronizer, SEL selector, id delegate, dispatch_queue_t queue) {
    SGCaptureDelegateSetter original = SG_CAPTURE_PREDECESSOR(SGCaptureDelegateSetter, SGSynchronizerDelegate);
    // The original public setter calls App KVO observers synchronously. That
    // reentry still needs the proxy; native output overrides still use depth.
    if (!SGSynchronizerReady || SGCaptureSynchronizerDepth != SGCaptureSynchronizerDelegateDepth) {
        original(synchronizer, selector, delegate, queue);
        return;
    }
    SGCaptureSynchronizerState *state;
    @synchronized (synchronizer) {
        state = objc_getAssociatedObject(synchronizer, &SGSynchronizerKey);
        if (!state && !delegate) { original(synchronizer, selector, nil, queue); return; }
        if (!state) {
            // Filtering follows the native group's outputs, even when an App subclass exposes its own list.
            NSArray<AVCaptureOutput *> *outputs = SGSynchronizerOutputsOriginal(synchronizer, @selector(dataOutputs));
            SGCaptureSessionState *owner = SGStream(outputs.firstObject).owner;
            if (SGARVideoGroup(owner, delegate, outputs)) {
                original(synchronizer, selector, delegate, queue);
                return;
            }
            state = [SGCaptureSynchronizerState new];
            state.synchronizer = synchronizer;
            state.outputs = outputs;
            objc_setAssociatedObject(synchronizer, &SGSynchronizerKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            @synchronized (SGSynchronizers) { [SGSynchronizers addObject:state]; }
        }
    }
    @synchronized (state) {
        SGSetTrackedSynchronizerDelegate(state, synchronizer, delegate, queue);
    }
}

static void SGFinishSynchronizerDelegateChange(SGCaptureSynchronizerState *state) {
    if (state.delegateSetDepth) return;
    if (!state.active) {
        NSArray *released = state.streams.allObjects;
        [state.streams removeAllObjects];
        SGReleaseSynchronizerStreams(released, state.token);
    }
    SGRefreshSynchronizer(state);
}

static void SGSetTrackedSynchronizerDelegate(SGCaptureSynchronizerState *state, AVCaptureDataOutputSynchronizer *nativeSynchronizer,
                                            id delegate, dispatch_queue_t queue) {
    if (state.replacingBacking || state.retiringBacking) {
        // This is an explicit App assignment. Publish the choice now and let
        // the transaction apply it to whichever backend owns the graph.
        state.delegate = delegate;
        state.queue = queue;
        state.deferredDelegateChange = YES;
        return;
    }
    state.deferredDelegateChange = NO;
    if (delegate) {
        for (AVCaptureOutput *output in state.outputs) {
            SGCaptureStream *stream = SGStream(output);
            if (!stream || [state.streams containsObject:stream]) continue;
            [state.streams addObject:stream];
            @synchronized (stream) {
                [stream.synchronizers addObject:state.token];
                SGCancelStream(stream);
            }
        }
    }
    if (!nativeSynchronizer) {
        state.delegate = delegate;
        state.active = delegate != nil;
        state.queue = queue;
        SGFinishSynchronizerDelegateChange(state);
        return;
    }

    // AVFoundation can store the proxy weakly. Keep this assignment alive
    // through the native getter even if an observer reenters the setter.
    __attribute__((objc_precise_lifetime)) SGCaptureSynchronizerProxy *proxy = nil;
    if (delegate) {
        proxy = [SGCaptureSynchronizerProxy new];
        proxy.state = state;
        proxy.delegate = delegate;
        proxy.queue = queue;
    }
    BOOL publicSetter = state.synchronizer == nativeSynchronizer;
    state.delegateSetDepth++;
    SGCaptureSynchronizerDepth++;
    if (publicSetter) SGCaptureSynchronizerDelegateDepth++;
    @try {
        SG_CAPTURE_PREDECESSOR(SGCaptureDelegateSetter, SGSynchronizerDelegate)(nativeSynchronizer, @selector(setDelegate:queue:), proxy, queue);
    } @finally {
        if (publicSetter) SGCaptureSynchronizerDelegateDepth--;
        SGCaptureSynchronizerDepth--;
        state.delegateSetDepth--;
        // A prior observer can assign before the outer native write, while a
        // post-change observer can replace it. Retain whichever proxy won.
        SGCaptureSynchronizerProxy *installed = SG_CAPTURE_PREDECESSOR(SGCaptureDelegateGetter, SGSynchronizerDelegateGetter)(nativeSynchronizer, @selector(delegate));
        if (object_getClass(installed) != SGCaptureSynchronizerProxy.class || installed.state != state) installed = nil;
        state.delegate = installed.delegate;
        state.proxy = installed;
        state.active = installed != nil;
        state.queue = installed.queue;
        SGFinishSynchronizerDelegateChange(state);
    }
}

static NSArray<AVCaptureConnection *> *SGSynchronizerNativeConnections(SGCaptureSynchronizerState *state,
                                                                      SGCaptureSessionState *owner,
                                                                      NSArray<AVCaptureOutput *> *allowedOutputs,
                                                                      NSArray<AVCaptureOutput *> *previousOutputs,
                                                                      NSArray<AVCaptureOutput *> **connectedOutputs) {
    AVCaptureSession *session = owner.session;
    if (!session || !owner.requested || owner.configurationDepth || SG_CAPTURE_PREDECESSOR(SGCaptureSessionRunning, SGRunning)(session, @selector(isRunning))) return nil;
    NSArray *actualInputs = SG_CAPTURE_PREDECESSOR(SGCaptureSessionInputs, SGInputs)(session, @selector(inputs));
    NSArray *actualOutputs = session.outputs;
    NSArray *actualConnections = SGSessionConnections(session, @selector(connections));
    if (!actualConnections.count) return nil;
    NSMutableArray *outputs = [NSMutableArray new];
    NSMutableArray *result = [NSMutableArray new];
    for (AVCaptureOutput *output in allowedOutputs) {
        SGCaptureStream *stream = SGStream(output);
        if (stream.owner != owner || [actualOutputs indexOfObjectIdenticalTo:output] == NSNotFound) return nil;
        @synchronized (stream) {
            // A synchronizer without a delegate has not claimed the stream.
            if (stream.synchronizers.count && (stream.synchronizers.count != 1 ||
                ![stream.synchronizers containsObject:state.token])) return nil;
        }
        // The stream's remembered connection can refer to an input that is still withheld.
        NSArray<AVCaptureConnection *> *connections = output.connections;
        if (!connections.count) {
            // An output that never joined the backend can remain absent. A
            // missing previous output or a disagreement with the session aborts the handoff.
            if (!connections || [previousOutputs indexOfObjectIdenticalTo:output] != NSNotFound) return nil;
            for (AVCaptureConnection *connection in actualConnections)
                if (connection.output == output) return nil;
            continue;
        }
        for (AVCaptureConnection *connection in connections) {
            if (connection.output != output || [actualConnections indexOfObjectIdenticalTo:connection] == NSNotFound) return nil;
            NSArray<AVCaptureInputPort *> *ports = connection.inputPorts;
            if (!ports.count) return nil;
            for (AVCaptureInputPort *port in ports) {
                AVCaptureInput *input = port.input;
                if (!input || [actualInputs indexOfObjectIdenticalTo:input] == NSNotFound) return nil;
            }
            [result addObject:connection];
        }
        [outputs addObject:output];
    }
    *connectedOutputs = outputs;
    return result;
}

static BOOL SGSynchronizerSameObjects(NSArray *expected, NSArray *actual) {
    if (expected.count != actual.count) return NO;
    for (NSUInteger i = 0; i < expected.count; i++)
        if (expected[i] != actual[i]) return NO;
    return YES;
}

static BOOL SGSynchronizerBackingDelegateMatches(AVCaptureDataOutputSynchronizer *backing, id proxy, dispatch_queue_t queue) {
    return SG_CAPTURE_PREDECESSOR(SGCaptureDelegateGetter, SGSynchronizerDelegateGetter)(backing, @selector(delegate)) == proxy && backing.delegateCallbackQueue == queue;
}

static BOOL SGSetSynchronizerBackingDelegate(AVCaptureDataOutputSynchronizer *backing, id proxy, dispatch_queue_t queue) {
    SGCaptureSynchronizerDepth++;
    @try {
        SG_CAPTURE_PREDECESSOR(SGCaptureDelegateSetter, SGSynchronizerDelegate)(backing, @selector(setDelegate:queue:), proxy, queue);
    } @catch (NSException *exception) {
        if (![exception.name isEqualToString:NSInvalidArgumentException]) @throw;
        return NO;
    } @finally { SGCaptureSynchronizerDepth--; }
    return SGSynchronizerBackingDelegateMatches(backing, proxy, queue);
}

static AVCaptureDataOutputSynchronizer *SGCreateSynchronizerBacking(NSArray<AVCaptureOutput *> *outputs) {
    SGCaptureSynchronizerDepth++;
    @try {
        return SG_CAPTURE_PREDECESSOR(SGCaptureSynchronizerInitializer, SGSynchronizerInit)([AVCaptureDataOutputSynchronizer alloc], @selector(initWithDataOutputs:), outputs);
    } @catch (NSException *exception) {
        if (![exception.name isEqualToString:NSInvalidArgumentException]) @throw;
        return nil;
    } @finally { SGCaptureSynchronizerDepth--; }
}

static void SGReplaySynchronizerDelegateChange(SGCaptureSynchronizerState *state) {
    id delegate = state.delegate;
    SGSetTrackedSynchronizerDelegate(state, state.nativeSynchronizer, delegate, delegate ? state.queue : nil);
}

static void SGRestoreSynchronizer(SGCaptureSynchronizerState *state, SGCaptureSessionState *owner) {
    SGMode camera, microphone;
    SGCaptureModes(&camera, &microphone);
    NSMutableArray<AVCaptureOutput *> *allowedOutputs = [NSMutableArray new];
    for (AVCaptureOutput *output in state.outputs)
        if (SGSynchronizedMode(SGStream(output).module, camera, microphone) == SGModeNative) [allowedOutputs addObject:output];

    __attribute__((objc_precise_lifetime)) AVCaptureDataOutputSynchronizer *previous;
    __attribute__((objc_precise_lifetime)) AVCaptureDataOutputSynchronizer *publicSynchronizer;
    NSArray<AVCaptureOutput *> *previousOutputs;
    SGCaptureSynchronizerProxy *previousProxy;
    dispatch_queue_t queue;
    id delegate;
    NSUInteger generation, previousAllowedCount = 0;
    @synchronized (state) {
        if (state.replacingBacking || state.retiringBacking || state.delegateSetDepth) return;
        if (state.deferredDelegateChange) SGReplaySynchronizerDelegateChange(state);
        previousOutputs = state.nativeOutputs;
        for (AVCaptureOutput *output in allowedOutputs)
            if ([previousOutputs indexOfObjectIdenticalTo:output] != NSNotFound) previousAllowedCount++;
        if (previousAllowedCount == allowedOutputs.count) return;
        publicSynchronizer = state.synchronizer;
        delegate = state.delegate;
        queue = state.active ? state.queue : nil;
        if (!publicSynchronizer || (state.active && !queue)) return;
        previous = state.nativeSynchronizer;
        previousProxy = state.proxy;
        // App-owned output getters may change the delegate while we read the graph.
        state.replacingBacking = YES;
        SGRefreshSynchronizer(state);
        generation = state.generation;
    }

    SGCaptureSynchronizerProxy *proxy = nil;
    if (queue) {
        proxy = [SGCaptureSynchronizerProxy new];
        proxy.state = state;
        proxy.delegate = delegate;
        proxy.queue = queue;
    }
    AVCaptureDataOutputSynchronizer *candidate = nil;
    __weak AVCaptureDataOutputSynchronizer *retiringBacking = nil;
    SGCaptureSynchronizerProxy *restoredProxy = nil;
    BOOL committed = NO, detached = NO;
    // Native output overrides call back into output setters. Keep them out of
    // the App's setter path and off the synchronizer lock during the handoff.
    @try {
        NSArray<AVCaptureOutput *> *outputs = nil;
        NSArray *connections = SGSynchronizerNativeConnections(state, owner, allowedOutputs, previousOutputs, &outputs);
        if (!connections.count || outputs.count <= previousAllowedCount || !SGCaptureModesAreCurrent(camera, microphone)) return;
        @synchronized (state) {
            if (state.generation != generation) return;
        }
        detached = !previous || SGSetSynchronizerBackingDelegate(previous, nil, nil);
        NSArray<AVCaptureOutput *> *currentOutputs = nil;
        NSArray *current = detached ? SGSynchronizerNativeConnections(state, owner, allowedOutputs, previousOutputs, &currentOutputs) : nil;
        BOOL unchanged;
        @synchronized (state) {
            unchanged = state.generation == generation;
        }
        if (unchanged && SGCaptureModesAreCurrent(camera, microphone) &&
            SGSynchronizerSameObjects(outputs, currentOutputs) && SGSynchronizerSameObjects(connections, current)) {
            candidate = SGCreateSynchronizerBacking(outputs);
            if (candidate && SGSynchronizerSameObjects(outputs, SGSynchronizerOutputsOriginal(candidate, @selector(dataOutputs))) &&
                (proxy ? SGSetSynchronizerBackingDelegate(candidate, proxy, queue) : SGSynchronizerBackingDelegateMatches(candidate, nil, nil))) {
                current = SGSynchronizerNativeConnections(state, owner, allowedOutputs, previousOutputs, &currentOutputs);
                @synchronized (state) {
                    // A delegate change does not invalidate these connections.
                    // Delivery stays suspended until the latest assignment is applied below.
                    if (state.generation == generation && SGCaptureModesAreCurrent(camera, microphone) &&
                        SGSynchronizerSameObjects(outputs, currentOutputs) && SGSynchronizerSameObjects(connections, current)) {
                        state.nativeSynchronizer = candidate;
                        state.nativeOutputs = outputs;
                        state.proxy = proxy;
                        committed = YES;
                    }
                }
            }
        }
    } @finally {
        @try {
            if (!committed) {
                if (candidate && !SGSetSynchronizerBackingDelegate(candidate, nil, nil)) retiringBacking = candidate;
                SGCaptureSynchronizerDepth++;
                @try { candidate = nil; }
                @finally { SGCaptureSynchronizerDepth--; }
                // Use a fresh proxy so callbacks queued by the previous
                // registration cannot cross into a new one. An unsuccessful
                // clear may have left the original registration intact.
                if (previousProxy && !retiringBacking) {
                    if ((detached || !SGSynchronizerBackingDelegateMatches(previous, previousProxy, queue)) &&
                        SGSetSynchronizerBackingDelegate(previous, proxy, queue)) restoredProxy = proxy;
                    else if (SGSynchronizerBackingDelegateMatches(previous, previousProxy, queue)) restoredProxy = previousProxy;
                }
            }
            SGCaptureSynchronizerDepth++;
            @try { previous = nil; }
            @finally { SGCaptureSynchronizerDepth--; }
        } @finally {
            @synchronized (state) {
                state.replacingBacking = NO;
                state.retiringBacking = retiringBacking;
                if (!committed) state.proxy = restoredProxy;
                if (state.deferredDelegateChange && !state.retiringBacking) SGReplaySynchronizerDelegateChange(state);
                else SGRefreshSynchronizer(state);
            }
        }
    }
    if (retiringBacking)
        SGRegisterModule(@"captureSynchronizer", @"partial", @[@"The rejected native synchronized backend did not detach"]);
    else if (!committed && previousProxy && !restoredProxy)
        SGRegisterModule(@"captureSynchronizer", @"partial", @[@"The previous native synchronized delegate could not be restored"]);
}

static void SGRestoreSynchronizers(SGCaptureSessionState *owner) {
    NSArray *synchronizers;
    @synchronized (SGSynchronizers) { synchronizers = SGSynchronizers.allObjects; }
    for (SGCaptureSynchronizerState *state in synchronizers)
        if (state.owner == owner) SGRestoreSynchronizer(state, owner);
}

static id SGGetSynchronizerDelegate(AVCaptureDataOutputSynchronizer *synchronizer, SEL selector) {
    id delegate = SG_CAPTURE_PREDECESSOR(SGCaptureDelegateGetter, SGSynchronizerDelegateGetter)(synchronizer, selector);
    if (!SGSynchronizerReady) return delegate;
    SGCaptureSynchronizerState *state = objc_getAssociatedObject(synchronizer, &SGSynchronizerKey);
    // KVO reads the old and new native values inside the original setter. Each
    // assignment has its own proxy so those values keep their App identities.
    if ([delegate isKindOfClass:SGCaptureSynchronizerProxy.class] && ((SGCaptureSynchronizerProxy *)delegate).state == state)
        return ((SGCaptureSynchronizerProxy *)delegate).delegate;
    return delegate;
}

static AVCaptureConnection *SGConnection(AVCaptureOutput *output, SEL selector, NSString *mediaType) {
    AVCaptureConnection *connection = SG_CAPTURE_PREDECESSOR(SGCaptureConnectionGetter, SGConnection)(output, selector, mediaType);
    if (!SGCaptureReady || SGCaptureOriginalDepth || connection) return connection;
    SGCaptureStillState *still = SGStill(output);
    if (still.owner && SGCurrentMode(@"camera") == SGModeSpoof && [mediaType isEqual:AVMediaTypeVideo])
        return still.owner && SGCurrentMode(@"camera") == SGModeSpoof ? still.connection : nil;
    SGCapturePhotoState *photo = SGPhoto(output);
    if (photo.owner && SGCurrentMode(@"camera") == SGModeSpoof && [mediaType isEqual:AVMediaTypeVideo])
        return photo.owner && SGCurrentMode(@"camera") == SGModeSpoof ? photo.connection : nil;
    SGCaptureStream *stream = objc_getAssociatedObject(output, &SGStreamKey);
    if (!stream || SGCurrentMode(stream.module) != SGModeSpoof || !stream.owner ||
        ![mediaType isEqual:SGCaptureConnectionMediaType(output)]) return nil;
    // Media type lookup can reenter the App while a rule or graph changes.
    return stream.owner && SGCurrentMode(stream.module) == SGModeSpoof ? stream.connection : nil;
}

static BOOL SGStillMethod(Class cls, SEL selector, const char *result, NSUInteger count, const char **arguments) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method_getNumberOfArguments(method) != count + 2) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (strcmp(signature.methodReturnType, result)) return NO;
    for (NSUInteger i = 0; i < count; i++) {
        const char *actual = [signature getArgumentTypeAtIndex:i + 2];
        if (!strcmp(arguments[i], @encode(id)) && actual[0] == '@' && actual[1] != '?') continue;
        if (strcmp(actual, arguments[i])) return NO;
    }
    return YES;
}

static CMTime SGCaptureCurrentTimestamp(SGCaptureSessionState *state) {
    AVCaptureSession *session = state.session;
    if (session) for (NSString *name in @[@"synchronizationClock", @"masterClock"]) {
        SEL selector = NSSelectorFromString(name);
        Class meta = object_getClass(session);
        if (!SGStillMethod(meta, selector, @encode(CMClockRef), 0, NULL)) continue;
        CMClockRef clock = ((CMClockRef (*)(id, SEL))class_getMethodImplementation(meta, selector))(session, selector);
        if (clock) return CMClockGetTime(clock);
    }
    return CMClockGetTime(CMClockGetHostTimeClock());
}

static NSArray *SGSynchronizedMetadataObjects(id data, SEL selector) {
    if (SGCurrentMode(@"camera") != SGModeNative) return @[];
    NSArray *(*original)(id, SEL) = (void *)atomic_load_explicit(&SGSynchronizedMetadataPredecessor, memory_order_acquire);
    NSArray *objects = original(data, selector);
    // A native getter that overlaps a rule change must not hand out detections.
    return SGCurrentMode(@"camera") == SGModeNative ? objects : @[];
}

static float SGCaptureAudioChannelPower(id channel, SEL selector) {
    const float silence = -160.0f;
    if (SGCurrentMode(@"microphone") != SGModeNative) return silence;
    _Atomic(IMP) *slot = selector == @selector(peakHoldLevel) ?
        &SGAudioChannelPeakPredecessor : &SGAudioChannelAveragePredecessor;
    float (*original)(id, SEL) = (float (*)(id, SEL))atomic_load_explicit(slot, memory_order_acquire);
    float level = original(channel, selector);
    return SGCurrentMode(@"microphone") == SGModeNative ? level : silence;
}

static float SGCaptureExposureValue(id device, SEL selector) {
    if (SGCurrentMode(@"camera") != SGModeNative) return 0.0f;
    _Atomic(IMP) *slot = selector == @selector(ISO) ? &SGExposureISOPredecessor : &SGExposureTargetOffsetPredecessor;
    float (*original)(id, SEL) = (float (*)(id, SEL))atomic_load_explicit(slot, memory_order_acquire);
    float value = original(device, selector);
    return SGCurrentMode(@"camera") == SGModeNative ? value : 0.0f;
}

static CMTime SGCaptureExposureDuration(id device, SEL selector) {
    if (SGCurrentMode(@"camera") != SGModeNative) return kCMTimeZero;
    CMTime (*original)(id, SEL) = (CMTime (*)(id, SEL))
        atomic_load_explicit(&SGExposureDurationPredecessor, memory_order_acquire);
    CMTime value = original(device, selector);
    return SGCurrentMode(@"camera") == SGModeNative ? value : kCMTimeZero;
}

static BOOL SGCaptureAdjusting(id device, SEL selector) {
    if (SGCurrentMode(@"camera") != SGModeNative) return NO;
    _Atomic(IMP) *slot = &SGAdjustingExposurePredecessor;
    if (selector == @selector(isAdjustingFocus)) slot = &SGAdjustingFocusPredecessor;
    if (selector == @selector(isAdjustingWhiteBalance)) slot = &SGAdjustingWhiteBalancePredecessor;
    BOOL (*original)(id, SEL) = (BOOL (*)(id, SEL))atomic_load_explicit(slot, memory_order_acquire);
    BOOL adjusting = original(device, selector);
    return SGCurrentMode(@"camera") == SGModeNative && adjusting;
}

static float SGCaptureLensPosition(id device, SEL selector) {
    if (SGCurrentMode(@"camera") != SGModeNative) return 0.0f;
    float (*original)(id, SEL) = (float (*)(id, SEL))
        atomic_load_explicit(&SGLensPositionPredecessor, memory_order_acquire);
    float position = original(device, selector);
    return SGCurrentMode(@"camera") == SGModeNative ? position : 0.0f;
}

static AVCaptureWhiteBalanceGains SGCaptureWhiteBalanceGains(id device, SEL selector) {
    // Unit gains can be used in the public conversion and locking methods.
    const AVCaptureWhiteBalanceGains neutral = {1.0f, 1.0f, 1.0f};
    if (SGCurrentMode(@"camera") != SGModeNative) return neutral;
    _Atomic(IMP) *slot = selector == @selector(deviceWhiteBalanceGains) ?
        &SGDeviceWhiteBalancePredecessor : &SGGrayWorldWhiteBalancePredecessor;
    AVCaptureWhiteBalanceGains (*original)(id, SEL) = (AVCaptureWhiteBalanceGains (*)(id, SEL))
        atomic_load_explicit(slot, memory_order_acquire);
    AVCaptureWhiteBalanceGains gains = original(device, selector);
    return SGCurrentMode(@"camera") == SGModeNative ? gains : neutral;
}

static const char *SGCaptureMethodImagePath(Method method) {
    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    return dladdr(address, &image) ? image.dli_fname : NULL;
}

BOOL SGCaptureSessionHasNativeStop(AVCaptureSession *session) {
    Class base = AVCaptureSession.class;
    SEL stop = @selector(stopRunning);
    Method method = class_getInstanceMethod(base, stop);
    if (!session || !method || method == class_getInstanceMethod(class_getSuperclass(base), stop) ||
        method != class_getInstanceMethod(object_getClass(session), stop) ||
        strcmp(method_getTypeEncoding(method), "v16@0:8")) return NO;

    // Our graph installer confirms the system implementation before installing SGStop.
    if (method_getImplementation(method) == (IMP)SGStop) return SG_CAPTURE_PREDECESSOR(SGCaptureSessionAction, SGStop) != NULL;
    const char *path = SGCaptureMethodImagePath(method);
    return path && (!strcmp(path, "/System/Library/PrivateFrameworks/AVFCapture.framework/AVFCapture") ||
        !strcmp(path, "/System/Library/Frameworks/AVFoundation.framework/AVFoundation"));
}

static Method SGCaptureOwnDeviceMethod(Class device, SEL selector, const char *encoding) {
    const char *path = "/System/Library/PrivateFrameworks/AVFCapture.framework/AVFCapture";
    const char *classPath = device ? class_getImageName(device) : NULL;
    if (!classPath || strcmp(classPath, path)) return NULL;
    Method method = class_getInstanceMethod(device, selector);
    if (!method || method == class_getInstanceMethod(class_getSuperclass(device), selector) ||
        strcmp(method_getTypeEncoding(method), encoding)) return NULL;
    const char *methodPath = SGCaptureMethodImagePath(method);
    return methodPath && !strcmp(methodPath, path) ? method : NULL;
}

static SGCameraAuxiliaryOutput SGCameraAuxiliaryOutputForClass(Class cls) {
    if (class_getSuperclass(cls) == AVCaptureOutput.class) {
        Method method = SGCaptureOwnDeviceMethod(cls, sel_registerName("connectionMediaTypes"), "@16@0:8");
        if (method) return (SGCameraAuxiliaryOutput){cls, (SGCaptureMediaTypes)method_getImplementation(method)};
    }
    return (SGCameraAuxiliaryOutput){0};
}

typedef id (*SGCapturePressureInitializer)(id __attribute__((ns_consumed)), SEL, int, NSUInteger, id)
    __attribute__((ns_returns_retained));
static const void *SGCapturePressureImage;
static Class SGCapturePressureClass;
static SGCapturePressureInitializer SGCapturePressureInit;
static int (*SGCapturePressureFigLevel)(id, SEL);
static AVFrameRateRange *(*SGCapturePressureFrameRate)(id, SEL);
static NSArray<AVCaptureSystemPressureState *> *SGCaptureFixedPressureStates;
static atomic_bool SGCapturePressureReady;
static _Atomic(IMP) SGCaptureDevicePressurePredecessor, SGCaptureFigPressurePredecessor;
static _Atomic(IMP) SGCapturePressureHashPredecessor;

static BOOL SGInstallCaptureMethodHook(Class cls, SEL selector, Method method, IMP replacement, _Atomic(IMP) *slot);

static const void *SGCaptureImageBase(const void *address) {
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    return dladdr(address, &image) ? image.dli_fbase : NULL;
}

static void SGInstallInputConnectionCandidates(Class session) {
    SEL selector = sel_registerName("_connectionsForNewInputPort:");
    Method candidates = SGCaptureOwnDeviceMethod(session, selector, "@24@0:8@16");
    Method addInput = SGCaptureOwnDeviceMethod(session, @selector(addInput:), "v24@0:8@16");
    if (!candidates || !addInput) return;
    const void *start = (const void *)method_getImplementation(addInput);
    const void *image = SGCaptureImageBase(start);
    if (!image || SGCaptureImageBase((const void *)method_getImplementation(candidates)) != image) return;
#if __has_feature(ptrauth_calls)
    start = ptrauth_strip(start, ptrauth_key_function_pointer);
#endif
    if (SGResolveFunctionRanges(image, &start, &SGAddInputCallerRange, 1)) {
        BOOL installed = SGInstallCaptureMethodHook(session, selector, candidates,
            (IMP)SGInputConnectionCandidates, &SGInputConnectionCandidatesPredecessor);
        atomic_store_explicit(&SGInputConnectionCandidatesReady, installed, memory_order_release);
    }
}

static void SGPrepareOutputConnectionCandidates(Class session) {
    SEL candidates = sel_registerName("_connectionsForNewOutput:");
    SEL mayAdd = sel_registerName("_shouldAutomaticallyAddConnection:");
    Method addOutput = SGCaptureOwnDeviceMethod(session, @selector(addOutput:), "v24@0:8@16");
    Method candidateMethod = SGCaptureOwnDeviceMethod(session, candidates, "@24@0:8@16");
    Method eligibilityMethod = SGCaptureOwnDeviceMethod(session, mayAdd, "B24@0:8@16");
    if (!addOutput || !candidateMethod || !eligibilityMethod) return;
    IMP candidateIMP = method_getImplementation(candidateMethod);
    IMP eligibilityIMP = method_getImplementation(eligibilityMethod);
    const void *image = SGCaptureImageBase((const void *)method_getImplementation(addOutput));
    if (!image || SGCaptureImageBase((const void *)candidateIMP) != image ||
        SGCaptureImageBase((const void *)eligibilityIMP) != image) return;
    SGMetadataOutputCandidatesSelector = candidates;
    SGMayAddMetadataOutputCandidateSelector = mayAdd;
    SGMetadataOutputCandidates = (void *)candidateIMP;
    SGMayAddMetadataOutputCandidate = (void *)eligibilityIMP;
}

static AVCaptureFocusMode SGCaptureFocusMode(id device, SEL selector) {
    AVCaptureFocusMode (*original)(id, SEL) = (AVCaptureFocusMode (*)(id, SEL))
        atomic_load_explicit(&SGFocusModePredecessor, memory_order_acquire);
    // Native capture configuration must still be able to read its own mode.
    if (SGCaptureImageBase(__builtin_return_address(0)) == SGFocusModeImage)
        return original(device, selector);
    // The verified base getters use -1 for an unavailable focus mode.
    const AVCaptureFocusMode unavailable = (AVCaptureFocusMode)-1;
    if (SGCurrentMode(@"camera") != SGModeNative) return unavailable;
    AVCaptureFocusMode mode = original(device, selector);
    return SGCurrentMode(@"camera") == SGModeNative ? mode : unavailable;
}

static BOOL SGInstallCaptureFocusModeRead(Class device) {
    SEL selector = @selector(focusMode);
    Method getter = SGCaptureOwnDeviceMethod(device, selector, "q16@0:8");
    if (!getter) return NO;
    const void *image = SGCaptureImageBase((const void *)method_getImplementation(getter));
    if (!image) return NO;
    SGFocusModeImage = image;
    return SGInstallCaptureMethodHook(device, selector, getter, (IMP)SGCaptureFocusMode, &SGFocusModePredecessor);
}

static BOOL SGCapturePressureFromFramework(const void *caller) {
    return SGCapturePressureImage && SGCaptureImageBase(caller) == SGCapturePressureImage;
}

static AVCaptureSystemPressureState *SGCaptureFixedPressure(void) {
    if (!SGCaptureFixedPressureStates) return nil;
    NSDictionary *rule = SGRule(@"thermal");
    return SGModeForRule(rule) == SGModeSpoof ?
        SGCaptureFixedPressureStates[[rule[@"state"] integerValue]] : nil;
}

static AVCaptureSystemPressureState *SGCaptureCopyPressure(AVCaptureSystemPressureState *state) {
    // The initializer gives each delivery independent backing and retains the
    // immutable AVFrameRateRange, if present.
    int level = SGCapturePressureFigLevel(state, sel_registerName("figLevel"));
    AVFrameRateRange *frameRate = SGCapturePressureFrameRate(state, sel_registerName("recommendedFrameRateRangeForPortrait"));
    return SGCapturePressureInit([SGCapturePressureClass alloc],
        sel_registerName("initWithFigLevel:factors:recommendedFrameRateRangeForPortrait:"), level, state.factors, frameRate);
}

static id SGCapturePressureSnapshotForDelivery(id state) {
    AVCaptureSystemPressureState *fixed = SGCaptureFixedPressure();
    if (fixed) return SGCaptureCopyPressure(fixed);
    id snapshot = object_getClass(state) == SGCapturePressureClass ? SGCaptureCopyPressure(state) : state;
    fixed = SGCaptureFixedPressure();
    return fixed ? SGCaptureCopyPressure(fixed) : (snapshot ?: state);
}

static id SGCaptureReadPressure(id device, SEL selector, id (*original)(id, SEL), const void *caller) {
    // AVFCapture itself must be able to find an actual Shutdown state when
    // the capture session is interrupted.
    if (!atomic_load_explicit(&SGCapturePressureReady, memory_order_acquire) || SGCapturePressureFromFramework(caller))
        return original(device, selector);
    AVCaptureSystemPressureState *fixed = SGCaptureFixedPressure();
    if (fixed) return SGCaptureCopyPressure(fixed);
    return SGCapturePressureSnapshotForDelivery(original(device, selector));
}

NSDictionary *SGCapturePressureInterruptionInfo(NSString *name, id object, NSDictionary *info, const void *caller) {
    if (!atomic_load_explicit(&SGCapturePressureReady, memory_order_acquire) ||
        !info || ![name isEqualToString:AVCaptureSessionWasInterruptedNotification] ||
        !SGCapturePressureFromFramework(caller) || ![object isKindOfClass:AVCaptureSession.class]) return info;
    NSString *key = AVCaptureSessionInterruptionSystemPressureStateKey;
    id state = info[key];
    if (object_getClass(state) != SGCapturePressureClass) return info;

    id snapshot = SGCapturePressureSnapshotForDelivery(state);
    if (snapshot == state) return info;
    NSMutableDictionary *delivery = [info mutableCopy];
    delivery[key] = snapshot;
    return [delivery copy];
}

static id SGCaptureDevicePressure(id device, SEL selector) {
    id (*original)(id, SEL) = (void *)atomic_load_explicit(&SGCaptureDevicePressurePredecessor, memory_order_acquire);
    return SGCaptureReadPressure(device, selector, original, __builtin_return_address(0));
}

static id SGCaptureFigPressure(id device, SEL selector) {
    id (*original)(id, SEL) = (void *)atomic_load_explicit(&SGCaptureFigPressurePredecessor, memory_order_acquire);
    return SGCaptureReadPressure(device, selector, original, __builtin_return_address(0));
}

static NSUInteger SGCapturePressureHash(AVCaptureSystemPressureState *state, SEL selector) {
    NSUInteger (*original)(id, SEL) = (void *)atomic_load_explicit(&SGCapturePressureHashPredecessor, memory_order_acquire);
    if (object_getClass(state) != SGCapturePressureClass) return original(state, selector);
    // Native equality also compares the optional frame-rate range.
    return (state.level.hash * 31u) ^ state.factors;
}

static const char SGCapturePressureInitializerTypes[] = "@36@0:8i16Q20@28";

static BOOL SGCapturePressureMethodInImage(Class cls, SEL selector, const char *encoding, const void *image) {
    Method method = SGCaptureOwnDeviceMethod(cls, selector, encoding);
    return method && SGCaptureImageBase((const void *)method_getImplementation(method)) == image;
}

static Ivar SGCaptureTypedPressureBacking(Class state, Class backing, SEL initializer, const void *image) {
    Dl_info stateImage = {0}, backingImage = {0};
    if (!image || !backing ||
        !dladdr((__bridge const void *)state, &stateImage) || stateImage.dli_fbase != image ||
        !dladdr((__bridge const void *)backing, &backingImage) || backingImage.dli_fbase != image) return NULL;

    // The native initializer builds its own retained backing. Match the paired
    // declarations before calling it, then let the original methods manage storage.
    Ivar internal = class_getInstanceVariable(state, "_internal");
    if (!internal || internal == class_getInstanceVariable(class_getSuperclass(state), "_internal") ||
        strcmp(ivar_getTypeEncoding(internal), "@\"AVCaptureSystemPressureStateInternal\"") ||
        !SGCapturePressureMethodInImage(backing, initializer, SGCapturePressureInitializerTypes, image) ||
        !SGCapturePressureMethodInImage(state, sel_registerName("dealloc"), "v16@0:8", image) ||
        !SGCapturePressureMethodInImage(backing, sel_registerName("dealloc"), "v16@0:8", image)) return NULL;

    const struct { const char *ivar, *type, *getter, *encoding; } fields[] = {
        {"_figLevel", @encode(int), "figLevel", "i16@0:8"},
        {"_factors", @encode(NSUInteger), "factors", "Q16@0:8"},
        {"_recommendedFrameRateRangeForPortrait", "@\"AVFrameRateRange\"",
            "recommendedFrameRateRangeForPortrait", "@16@0:8"},
    };
    Class parent = class_getSuperclass(backing);
    for (NSUInteger i = 0; i < sizeof(fields) / sizeof(*fields); i++) {
        Ivar ivar = class_getInstanceVariable(backing, fields[i].ivar);
        if (!ivar || ivar == class_getInstanceVariable(parent, fields[i].ivar) ||
            strcmp(ivar_getTypeEncoding(ivar), fields[i].type) ||
            !SGCapturePressureMethodInImage(backing, sel_registerName(fields[i].getter), fields[i].encoding, image)) return NULL;
    }
    return internal;
}

static BOOL SGInstallCapturePressureReads(Class device) {
    Class base = NSClassFromString(@"AVCaptureDevice");
    Class state = NSClassFromString(@"AVCaptureSystemPressureState");
    SEL getter = @selector(systemPressureState);
    SEL initializer = sel_registerName("initWithFigLevel:factors:recommendedFrameRateRangeForPortrait:");
    Method ctor = SGCaptureOwnDeviceMethod(state, initializer, SGCapturePressureInitializerTypes);
    if (!ctor) return NO;
    IMP implementation = method_getImplementation(ctor);
    const void *image = SGCaptureImageBase((const void *)implementation);
    Class backing = objc_lookUpClass("AVCaptureSystemPressureStateInternal");
    Ivar typedBacking = SGCaptureTypedPressureBacking(state, backing, initializer, image);
    if (!typedBacking) return NO;
    SEL figLevel = sel_registerName("figLevel");
    SEL frameRate = sel_registerName("recommendedFrameRateRangeForPortrait");
    const struct { Class cls; SEL selector; const char *encoding; } methods[] = {
        {state, @selector(level), "@16@0:8"},
        {state, @selector(factors), "Q16@0:8"},
        {state, figLevel, "i16@0:8"},
        {state, frameRate, "@16@0:8"},
        {base, getter, "@16@0:8"},
        {device, getter, "@16@0:8"},
    };
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(*methods); i++)
        if (!SGCapturePressureMethodInImage(methods[i].cls, methods[i].selector, methods[i].encoding, image)) return NO;

    NSArray *levels = @[AVCaptureSystemPressureLevelNominal, AVCaptureSystemPressureLevelFair,
        AVCaptureSystemPressureLevelSerious, AVCaptureSystemPressureLevelCritical];
    NSMutableArray<AVCaptureSystemPressureState *> *templates = [NSMutableArray arrayWithCapacity:levels.count];
    SGCapturePressureInitializer makeState = (SGCapturePressureInitializer)implementation;
    for (NSUInteger i = 0; i < levels.count; i++) {
        NSUInteger factors = i ? AVCaptureSystemPressureFactorSystemTemperature : AVCaptureSystemPressureFactorNone;
        AVCaptureSystemPressureState *sample = makeState([state alloc], initializer, (int)i, factors, nil);
        if (object_getClass(sample) != state || object_getClass(object_getIvar(sample, typedBacking)) != backing) return NO;
        if (![sample.level isEqual:levels[i]] || sample.factors != factors) return NO;
        [templates addObject:sample];
    }

    SGCapturePressureImage = image;
    SGCapturePressureClass = state;
    SGCapturePressureInit = makeState;
    SGCapturePressureFigLevel = (void *)method_getImplementation(class_getInstanceMethod(state, figLevel));
    SGCapturePressureFrameRate = (void *)method_getImplementation(class_getInstanceMethod(state, frameRate));
    if (!SGInstallCaptureMethodHook(base, getter, class_getInstanceMethod(base, getter),
            (IMP)SGCaptureDevicePressure, &SGCaptureDevicePressurePredecessor) ||
        !SGInstallCaptureMethodHook(device, getter, class_getInstanceMethod(device, getter),
            (IMP)SGCaptureFigPressure, &SGCaptureFigPressurePredecessor)) return NO;

    SEL hash = @selector(hash);
    Method hashMethod = class_getInstanceMethod(state, hash);
    if (hashMethod && hashMethod == class_getInstanceMethod(NSObject.class, hash) &&
        !strcmp(method_getTypeEncoding(hashMethod), "Q16@0:8") &&
        SGCapturePressureMethodInImage(state, @selector(isEqual:), "B24@0:8@16", image)) {
        // An equal native instance and a snapshot must hash to the same value.
        atomic_store_explicit(&SGCapturePressureHashPredecessor, method_getImplementation(hashMethod), memory_order_release);
        class_addMethod(state, hash, (IMP)SGCapturePressureHash, method_getTypeEncoding(hashMethod));
    }

    SGCaptureFixedPressureStates = [templates copy];
    atomic_store_explicit(&SGCapturePressureReady, true, memory_order_release);
    return YES;
}

static BOOL SGCaptureUsesDirectInternalKVC(Class cls) {
    SEL reader = @selector(valueForKey:), direct = @selector(accessInstanceVariablesDirectly);
    Method readMethod = class_getInstanceMethod(cls, reader);
    Method directMethod = class_getClassMethod(cls, direct);
    if (!readMethod || readMethod != class_getInstanceMethod(NSObject.class, reader) ||
        strcmp(method_getTypeEncoding(readMethod), "@24@0:8@16") ||
        !directMethod || directMethod != class_getClassMethod(NSObject.class, direct) ||
        strcmp(method_getTypeEncoding(directMethod), "B16@0:8")) return NO;
    const char *readPath = SGCaptureMethodImagePath(readMethod), *directPath = SGCaptureMethodImagePath(directMethod);
    if (!readPath || !directPath || strcmp(readPath, directPath) ||
        strcmp(readPath, "/System/Library/Frameworks/Foundation.framework/Foundation") ||
        ![cls accessInstanceVariablesDirectly]) return NO;

    // Either spelling must reach _internal before any other accessor or ivar.
    const char *accessors[] = {"getInternal", "internal", "isInternal", "_getInternal", "_internal", "countOfInternal",
        "get_internal", "is_internal", "_get_internal", "__internal", "countOf_internal"};
    for (NSUInteger i = 0; i < sizeof(accessors) / sizeof(*accessors); i++)
        if (class_getInstanceMethod(cls, sel_registerName(accessors[i]))) return NO;
    return !class_getInstanceVariable(cls, "__internal") && !class_getInstanceVariable(cls, "_is_internal");
}

static BOOL SGInstallCaptureMethodHook(Class cls, SEL selector, Method method, IMP replacement,
                                      _Atomic(IMP) *slot) {
    IMP current = method_getImplementation(method);
    if (current == replacement) return NO;
    // The replacement can be called before the backend writes its predecessor.
    atomic_store_explicit(slot, current, memory_order_release);
    IMP predecessor = NULL;
    if (!SGInstallInstanceHook(cls, selector, replacement, &predecessor)) return NO;
    atomic_store_explicit(slot, predecessor, memory_order_release);
    return YES;
}

static Method SGCaptureAdjustmentObserverSetter(Class cls, SEL setter) {
    if (class_getSuperclass(cls) != SGCaptureAdjustmentDeviceClass ||
        strncmp(class_getName(cls), "NSKVONotifying_", sizeof("NSKVONotifying_") - 1)) return NULL;
    Method method = class_getInstanceMethod(cls, setter);
    if (!method || strcmp(method_getTypeEncoding(method), "v20@0:8B16")) return NULL;
    const char *path = SGCaptureMethodImagePath(method);
    return path && !strcmp(path, "/System/Library/Frameworks/Foundation.framework/Foundation") ? method : NULL;
}

static SGCaptureTerminalAdjustment *SGCaptureTerminalAdjustmentForEvent(CFStringRef event) {
    if (!event) return NULL;
    for (NSUInteger i = 0; i < sizeof(SGCaptureTerminalAdjustments) / sizeof(*SGCaptureTerminalAdjustments); i++) {
        SGCaptureTerminalAdjustment *terminal = &SGCaptureTerminalAdjustments[i];
        if (terminal->adjustment.event && CFEqual(event, terminal->adjustment.event)) return terminal;
    }
    return NULL;
}

static BOOL SGCaptureFromNotificationSource(const void *caller, SGFunctionRange source) {
#if __has_feature(ptrauth_calls)
    caller = ptrauth_strip(caller, ptrauth_key_return_address);
#endif
    uintptr_t address = (uintptr_t)caller;
    // The return address follows the native send.
    return address > source.begin && address <= source.end;
}

// A tail call from the native handler returns directly to this single call site.
__attribute__((noinline, disable_tail_calls))
static void SGCaptureCallTerminalEvent(SGCaptureFigNotificationHandler original,
                                       __unsafe_unretained id device, SEL selector, CFStringRef event,
                                       __unsafe_unretained id payload) {
    original(device, selector, event, payload);
}

static void SGCaptureTerminalObservedSetter(id device, SEL selector, BOOL value) {
    const void *caller = __builtin_return_address(0);
    for (NSUInteger i = 0; i < sizeof(SGCaptureTerminalAdjustments) / sizeof(*SGCaptureTerminalAdjustments); i++) {
        const SGCaptureTerminalAdjustment *terminal = &SGCaptureTerminalAdjustments[i];
        if (selector != terminal->adjustment.selector) continue;
        const SGCaptureTerminalEvent *event = SGCaptureProtectedTerminalEvent;
        // A payload callback can reenter before the terminal setter. On a
        // proven tail path only the bridge, never an earlier send, owns it.
        SGFunctionRange source = terminal->propertyKey ? SGCaptureTerminalEventCallRange : SGCaptureFigHandlerRange;
        BOOL bypassObservation = event && event->device == (__bridge const void *)device &&
            event->adjustment == terminal && SGCaptureFromNotificationSource(caller, source);
        SGCaptureAdjustmentSetter setter = bypassObservation ? terminal->adjustment.setter :
            (SGCaptureAdjustmentSetter)atomic_load_explicit(&terminal->observedPredecessor, memory_order_acquire);
        setter(device, selector, value);
        return;
    }
}

static BOOL SGCapturePrepareTerminalObserver(id device, SGCaptureTerminalAdjustment *terminal) {
    if (!SGCaptureFigHandlerRange.begin ||
        (terminal->propertyKey && !SGCaptureTerminalEventCallRange.begin)) return NO;
    Class cls = object_getClass(device);
    @synchronized (SGCaptureAdjustmentDeviceClass) {
        SEL selector = terminal->adjustment.selector;
        if (terminal->observedClass)
            return cls == terminal->observedClass &&
                class_getMethodImplementation(cls, selector) == (IMP)SGCaptureTerminalObservedSetter;
        Method method = SGCaptureAdjustmentObserverSetter(cls, selector);
        if (!method || !SGInstallCaptureMethodHook(cls, selector, method, (IMP)SGCaptureTerminalObservedSetter,
                                                        &terminal->observedPredecessor)) return NO;
        terminal->observedClass = cls;
        return YES;
    }
}

static void SGCaptureFocusObservedSetter(id device, SEL selector, BOOL value) {
    BOOL bypassObservation = SGCaptureProtectedFocusDevice == (__bridge const void *)device &&
        SGCaptureFromNotificationSource(__builtin_return_address(0), SGCaptureFigHandlerRange);
    SGCaptureAdjustmentSetter setter = bypassObservation ? SGCaptureFocusAdjustment.setter :
        (SGCaptureAdjustmentSetter)atomic_load_explicit(&SGCaptureFocusObservedSetterPredecessor, memory_order_acquire);
    setter(device, selector, value);
}

static BOOL SGCapturePrepareFocusObserver(id device) {
    Class cls = object_getClass(device);
    @synchronized (SGCaptureAdjustmentDeviceClass) {
        if (SGCaptureFocusObservedClass) return cls == SGCaptureFocusObservedClass;
        SEL setter = SGCaptureFocusAdjustment.selector;
        Method method = SGCaptureAdjustmentObserverSetter(cls, setter);
        if (!method || !SGInstallCaptureMethodHook(cls, setter, method,
            (IMP)SGCaptureFocusObservedSetter, &SGCaptureFocusObservedSetterPredecessor)) return NO;
        SGCaptureFocusObservedClass = cls;
        return YES;
    }
}

static void SGCaptureFigNotification(id device, SEL selector, CFStringRef name, id payload) {
    SGCaptureFigNotificationHandler original =
        (SGCaptureFigNotificationHandler)atomic_load_explicit(&SGCaptureFigNotificationPredecessor, memory_order_acquire);
    if (name && SGCaptureSubjectAreaChanged && CFEqual(name, SGCaptureSubjectAreaChanged) &&
        SGCurrentMode(@"camera") != SGModeNative) return;
    SGCaptureTerminalAdjustment *terminal = SGCaptureTerminalAdjustmentForEvent(name);
    BOOL observeTerminal = NO;
    if (terminal && SGCurrentMode(@"camera") != SGModeNative) {
        observeTerminal = SGCapturePrepareTerminalObserver(device, terminal);
        if (!observeTerminal && terminal->propertyKey) {
            Class cls = object_getClass(device);
            SGCaptureAdjustment *adjustment = &terminal->adjustment;
            if (cls == SGCaptureAdjustmentDeviceClass || SGCaptureAdjustmentObserverSetter(cls, adjustment->selector)) {
                // This event only decodes the flag and calls the setter.
                BOOL adjusting = [payload[(__bridge NSString *)terminal->propertyKey] boolValue];
                adjustment->setter(device, adjustment->selector, adjusting);
                return;
            }
        }
    }
    BOOL pressure = name && SGCapturePressureEvent.event && CFEqual(name, SGCapturePressureEvent.event);
    const SGCaptureMeasurementEvent *measurement = NULL;
    if (name && SGCaptureMeasurementPairReady) {
        if (pressure) measurement = &SGCapturePressureEvent;
        else {
            for (NSUInteger i = 0; i < sizeof(SGCaptureMeasurementEvents) / sizeof(*SGCaptureMeasurementEvents); i++) {
                SGCaptureMeasurementEvent *candidate = &SGCaptureMeasurementEvents[i];
                if (candidate->event && CFEqual(name, candidate->event)) {
                    measurement = candidate;
                    break;
                }
            }
        }
    }
    BOOL adjustingFocus = name && SGCaptureFocusAdjustment.event && CFEqual(name, SGCaptureFocusAdjustment.event);
    BOOL protectCamera = (adjustingFocus || (measurement && !pressure)) && SGCurrentMode(@"camera") != SGModeNative;
    // Bypass the generated setter so the full native focus branch runs.
    BOOL focus = adjustingFocus && protectCamera && SGCapturePrepareFocusObserver(device);
    BOOL pairNotification = measurement && (pressure ? SGCaptureFixedPressure() != nil : protectCamera);
    // One decision covers both ends of the pair, including the duration event's
    // nested frame-duration notification. The native cache writes still run.
    SGCaptureMeasurementPair notification = {.device = (__bridge const void *)device, .source = SGCaptureFigHandlerRange};
    if (pairNotification) {
        notification.keys[0].key = measurement->key;
        notification.keys[1].key = measurement->nestedKey;
    }
    SGCaptureMeasurementPair *previousPair = SGCaptureProtectedMeasurementPair;
    const void *previousFocus = SGCaptureProtectedFocusDevice;
    const SGCaptureTerminalEvent *previousTerminal = SGCaptureProtectedTerminalEvent;
    const SGCaptureTerminalEvent terminalEvent = {(__bridge const void *)device, terminal};
    SGCaptureProtectedMeasurementPair = pairNotification ? &notification : NULL;
    SGCaptureProtectedFocusDevice = focus ? (__bridge const void *)device : NULL;
    SGCaptureProtectedTerminalEvent = observeTerminal ? &terminalEvent : NULL;
    @try {
        if (observeTerminal && terminal->propertyKey)
            SGCaptureCallTerminalEvent(original, device, selector, name, payload);
        else original(device, selector, name, payload);
    }
    @finally {
        SGCaptureProtectedMeasurementPair = previousPair;
        SGCaptureProtectedFocusDevice = previousFocus;
        SGCaptureProtectedTerminalEvent = previousTerminal;
    }
}

static void SGCaptureObservePressureChange(id device, SGFunctionRange source, void (^operation)(void)) {
    BOOL fixed = SGCaptureFixedPressure() != nil;
    SGCaptureMeasurementPair pair = {.device = (__bridge const void *)device, .source = source,
        .keys = {{.key = SGCapturePressureEvent.key}}};
    SGCaptureMeasurementPair *previousPair = SGCaptureProtectedMeasurementPair;
    SGCaptureProtectedMeasurementPair = fixed ? &pair : NULL;
    @try { operation(); }
    @finally {
        SGCaptureProtectedMeasurementPair = previousPair;
    }
}

static SGFunctionRange SGCapturePressureFormatRange, SGCapturePressureDepthRange;
static _Atomic(IMP) SGCapturePressureFormatPredecessor, SGCapturePressureDepthPredecessor;
static void SGCapturePressureFormat(id device, SEL selector, id format, BOOL reset, id preset) {
    void (*original)(id, SEL, id, BOOL, id) =
        (void *)atomic_load_explicit(&SGCapturePressureFormatPredecessor, memory_order_acquire);
    SGCaptureObservePressureChange(device, SGCapturePressureFormatRange, ^{
        original(device, selector, format, reset, preset);
    });
}

static void SGCapturePressureDepth(id device, SEL selector, BOOL enabled) {
    void (*original)(id, SEL, BOOL) =
        (void *)atomic_load_explicit(&SGCapturePressureDepthPredecessor, memory_order_acquire);
    SGCaptureObservePressureChange(device, SGCapturePressureDepthRange, ^{
        original(device, selector, enabled);
    });
}

static void SGCaptureMeasurementChangeNotification(id device, SEL selector, NSString *key) {
    BOOL will = selector == @selector(willChangeValueForKey:);
    _Atomic(IMP) *slot = will ? &SGCaptureWillChangePredecessor : &SGCaptureDidChangePredecessor;
    void (*original)(id, SEL, NSString *) = (void *)atomic_load_explicit(slot, memory_order_acquire);
    SGCaptureMeasurementPair *measurement = SGCaptureProtectedMeasurementPair;
    SGCaptureMeasurementKeyPair *pair = NULL;
    if (measurement && measurement->device == (__bridge const void *)device) {
        for (NSUInteger i = 0; i < sizeof(measurement->keys) / sizeof(*measurement->keys); i++) {
            SGCaptureMeasurementKeyPair *candidate = &measurement->keys[i];
            if (candidate->key && [key isEqualToString:candidate->key]) {
                pair = candidate;
                break;
            }
        }
    }
    if (pair) {
        if (will) {
            pair->depth++;
            Class cls = object_getClass(device);
            IMP hook = (IMP)SGCaptureMeasurementChangeNotification;
            if (!pair->suppressedDepth && SGCaptureFromNotificationSource(__builtin_return_address(0), measurement->source) &&
                class_getMethodImplementation(cls, @selector(willChangeValueForKey:)) == hook &&
                class_getMethodImplementation(cls, @selector(didChangeValueForKey:)) == hook) {
                pair->suppressedDepth = pair->depth;
                return;
            }
        } else if (pair->depth) {
            BOOL suppressed = pair->depth == pair->suppressedDepth;
            pair->depth--;
            if (suppressed) {
                // Close the matching will even if the rule changed. App pairs
                // opened inside it still reach Foundation in their original order.
                pair->suppressedDepth = 0;
                return;
            }
        }
    }
    original(device, selector, key);
}

static CFStringRef SGCaptureSourceConstant(const char *name) {
    CFStringRef const *symbol = dlsym(RTLD_DEFAULT, name);
    const char *path = "/System/Library/PrivateFrameworks/CMCapture.framework/CMCapture";
    Dl_info image = {0};
    if (!symbol || !dladdr(symbol, &image) || !image.dli_fname || strcmp(image.dli_fname, path) ||
        !*symbol || CFGetTypeID(*symbol) != CFStringGetTypeID()) return NULL;
    return *symbol;
}

static BOOL SGPrepareCaptureMeasurementEvents(void) {
    if (SGCaptureFixedPressureStates)
        SGCapturePressureEvent.event = SGCaptureSourceConstant(SGCapturePressureEvent.symbol);
    BOOL hasEvent = SGCapturePressureEvent.event != NULL;
    for (NSUInteger i = 0; i < sizeof(SGCaptureMeasurementEvents) / sizeof(*SGCaptureMeasurementEvents); i++) {
        SGCaptureMeasurementEvent *event = &SGCaptureMeasurementEvents[i];
        event->event = SGCaptureSourceConstant(event->symbol);
        hasEvent |= event->event != NULL;
    }
    return hasEvent;
}

static BOOL SGInstallCaptureMeasurementObservation(Class device) {
    static BOOL attempted, installed;
    if (attempted) return installed;
    attempted = YES;
    SEL will = @selector(willChangeValueForKey:), did = @selector(didChangeValueForKey:);
    Method methods[] = {class_getInstanceMethod(device, will), class_getInstanceMethod(device, did)};
    const char *foundation = "/System/Library/Frameworks/Foundation.framework/Foundation";
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(*methods); i++) {
        Method method = methods[i];
        if (!method || strcmp(method_getTypeEncoding(method), "v24@0:8@16")) return NO;
        const char *methodPath = SGCaptureMethodImagePath(method);
        if (!methodPath || strcmp(methodPath, foundation)) return NO;
    }
    IMP replacement = (IMP)SGCaptureMeasurementChangeNotification;
    installed = SGInstallCaptureMethodHook(device, will, methods[0], replacement, &SGCaptureWillChangePredecessor) &&
        SGInstallCaptureMethodHook(device, did, methods[1], replacement, &SGCaptureDidChangePredecessor);
    return installed;
}

static void SGInstallCapturePressureObservations(Class device, NSMutableArray<NSString *> *entries) {
    if (SGCaptureFigNotificationInstalled && SGCapturePressureEvent.event && SGCaptureMeasurementPairReady)
        [entries addObject:@"AVCaptureDevice systemPressureState: camera pressure changes withheld while using a fixed heat level"];
    const struct {
        const char *selector, *encoding;
        IMP replacement;
        _Atomic(IMP) *predecessor;
        SGFunctionRange *range;
        NSString *__unsafe_unretained entry;
    } modes[] = {
        {"_setActiveFormat:resetVideoZoomFactorAndMinMaxFrameDurations:sessionPreset:", "v36@0:8@16B24@28",
            (IMP)SGCapturePressureFormat, &SGCapturePressureFormatPredecessor, &SGCapturePressureFormatRange,
            @"System pressure observation also filtered during camera format changes"},
        {"_setDepthDataDeliveryEnabled:", "v20@0:8B16", (IMP)SGCapturePressureDepth,
            &SGCapturePressureDepthPredecessor, &SGCapturePressureDepthRange,
            @"System pressure observation also filtered during depth delivery changes"},
    };
    for (NSUInteger i = 0; i < sizeof(modes) / sizeof(*modes); i++) {
        SEL selector = sel_registerName(modes[i].selector);
        Method method = SGCaptureOwnDeviceMethod(device, selector, modes[i].encoding);
        if (!method) continue;
        // These native operations emit pressure changes independently of Fig events.
        const void *start = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
        start = ptrauth_strip(start, ptrauth_key_function_pointer);
#endif
        SGFunctionRange range;
        if (SGCaptureImageBase(start) != SGCapturePressureImage ||
            !SGResolveFunctionRanges(SGCapturePressureImage, &start, &range, 1)) continue;
        if (!SGInstallCaptureMeasurementObservation(device)) return;
        *modes[i].range = range;
        if (SGInstallCaptureMethodHook(device, selector, method, modes[i].replacement, modes[i].predecessor))
            [entries addObject:modes[i].entry];
    }
}

static BOOL SGResolveCaptureAdjustment(Class device, const void *handlerImage, SGCaptureAdjustment *adjustment) {
    SEL selector = sel_registerName(adjustment->setterName);
    Method setter = SGCaptureOwnDeviceMethod(device, selector, "v20@0:8B16");
    if (!setter) return NO;
    IMP implementation = method_getImplementation(setter);
    if (SGCaptureImageBase((const void *)implementation) != handlerImage) return NO;
    CFStringRef event = SGCaptureSourceConstant(adjustment->eventSymbol);
    if (!event) return NO;
    adjustment->event = event;
    adjustment->selector = selector;
    adjustment->setter = (SGCaptureAdjustmentSetter)implementation;
    return YES;
}

static void SGInstallCaptureDeviceEvents(Class device, NSMutableArray<NSString *> *entries) {
    SEL selector = sel_registerName("_handleNotification:payload:");
    Method method = SGCaptureOwnDeviceMethod(device, selector, "v32@0:8^{__CFString=}16@24");
    if (!method) return;
    IMP implementation = method_getImplementation(method);
    const void *handlerImage = SGCaptureImageBase((const void *)implementation);
    if (!handlerImage) return;
    const void *start = (const void *)implementation;
#if __has_feature(ptrauth_calls)
    start = ptrauth_strip(start, ptrauth_key_function_pointer);
#endif
    SGCaptureAdjustmentDeviceClass = device;
    BOOL handlerRange = SGResolveFunctionRanges(handlerImage, &start, &SGCaptureFigHandlerRange, 1);
    BOOL hasAdjustment = handlerRange && SGResolveCaptureAdjustment(device, handlerImage, &SGCaptureFocusAdjustment);
    BOOL observations = handlerRange && SGPrepareCaptureMeasurementEvents() &&
        SGInstallCaptureMeasurementObservation(device);
    SGCaptureMeasurementPairReady = observations;
    BOOL hasTailCall = NO;
    if (handlerRange) {
        CFStringRef subject = SGCaptureSourceConstant("kFigCaptureSourceNotification_SubjectAreaChanged");
        if (SGCaptureFigTerminal(handlerImage, SGCaptureFigHandlerRange, subject, NULL, NULL))
            SGCaptureSubjectAreaChanged = subject;
        CFStringRef key = SGCaptureSourceConstant("kFigCaptureSourceNotificationKey_NewPropertyValue");
        for (NSUInteger i = 0; i < sizeof(SGCaptureTerminalAdjustments) / sizeof(*SGCaptureTerminalAdjustments); i++) {
            SGCaptureTerminalAdjustment *terminal = &SGCaptureTerminalAdjustments[i];
            SGCaptureAdjustment *adjustment = &terminal->adjustment;
            if (!SGResolveCaptureAdjustment(device, handlerImage, adjustment)) continue;
            hasAdjustment = YES;
            if (SGCaptureFigTerminal(handlerImage, SGCaptureFigHandlerRange, adjustment->event, key, adjustment->selector)) {
                terminal->propertyKey = key;
                hasTailCall = YES;
            }
        }
    }
    // Only the event whose last action is the matching setter can inherit
    // this bridge's return address as evidence of its source.
    if (hasTailCall) {
        const void *call = (const void *)SGCaptureCallTerminalEvent;
#if __has_feature(ptrauth_calls)
        call = ptrauth_strip(call, ptrauth_key_function_pointer);
#endif
        const void *callImage = SGCaptureImageBase(call);
        if (callImage) SGResolveFunctionRanges(callImage, &call, &SGCaptureTerminalEventCallRange, 1);
    }
    if (!SGCaptureSubjectAreaChanged && !observations && !hasAdjustment) return;
    SGCaptureFigNotificationInstalled = SGInstallCaptureMethodHook(device, selector, method,
        (IMP)SGCaptureFigNotification, &SGCaptureFigNotificationPredecessor);
    if (!SGCaptureFigNotificationInstalled) return;

    if (SGCaptureSubjectAreaChanged)
        [entries addObject:@"AVCaptureDevice scene change notifications: withheld while camera protection is active"];
    for (NSUInteger i = 0; i < sizeof(SGCaptureTerminalAdjustments) / sizeof(*SGCaptureTerminalAdjustments); i++)
        if (SGCaptureTerminalAdjustments[i].adjustment.event)
            [entries addObject:[NSString stringWithFormat:@"AVCaptureDevice %@: camera-generated KVO filtering requires a matching observation setter and event source",
                SGCaptureTerminalAdjustments[i].adjustment.key]];
    if (SGCaptureFocusAdjustment.event)
        [entries addObject:@"AVCaptureDevice adjustingFocus: camera-generated KVO filtering requires a matching observation setter and event source"];
    if (observations) {
        for (NSUInteger i = 0; i < sizeof(SGCaptureMeasurementEvents) / sizeof(*SGCaptureMeasurementEvents); i++)
            if (SGCaptureMeasurementEvents[i].event)
                [entries addObject:[NSString stringWithFormat:@"AVCaptureDevice %@: camera-generated KVO withheld while protection is active",
                    SGCaptureMeasurementEvents[i].key]];
    }
}

static NSArray<NSString *> *SGInstallCaptureDeviceReads(void) {
    Class device = NSClassFromString(@"AVCaptureFigVideoDevice");
    BOOL pressureReady = SGInstallCapturePressureReads(device);

    // Exposure and lens fallbacks use the native base device's zero values.
    NSMutableArray<NSString *> *entries = [NSMutableArray array];
    const struct {
        SEL selector;
        const char *encoding;
        IMP replacement;
        _Atomic(IMP) *predecessor;
        NSString *__unsafe_unretained entry;
    } getters[] = {
        {@selector(exposureTargetOffset), "f16@0:8", (IMP)SGCaptureExposureValue, &SGExposureTargetOffsetPredecessor,
            @"AVCaptureDevice scene exposure offset: fixed 0 EV while camera protection is active"},
        {@selector(ISO), "f16@0:8", (IMP)SGCaptureExposureValue, &SGExposureISOPredecessor,
            @"AVCaptureDevice ISO: fixed 0 while camera protection is active"},
        {@selector(exposureDuration), "{?=qiIq}16@0:8", (IMP)SGCaptureExposureDuration, &SGExposureDurationPredecessor,
            @"AVCaptureDevice exposure duration: fixed zero time while camera protection is active"},
        {@selector(isAdjustingExposure), "B16@0:8", (IMP)SGCaptureAdjusting, &SGAdjustingExposurePredecessor,
            @"AVCaptureDevice exposure adjustment: reports no adjustment while camera protection is active"},
        {@selector(isAdjustingFocus), "B16@0:8", (IMP)SGCaptureAdjusting, &SGAdjustingFocusPredecessor,
            @"AVCaptureDevice focus adjustment: reports no adjustment while camera protection is active"},
        {@selector(isAdjustingWhiteBalance), "B16@0:8", (IMP)SGCaptureAdjusting, &SGAdjustingWhiteBalancePredecessor,
            @"AVCaptureDevice white-balance adjustment: reports no adjustment while camera protection is active"},
        {@selector(lensPosition), "f16@0:8", (IMP)SGCaptureLensPosition, &SGLensPositionPredecessor,
            @"AVCaptureDevice lens position: fixed 0 while camera protection is active"},
        {@selector(deviceWhiteBalanceGains), "{?=fff}16@0:8", (IMP)SGCaptureWhiteBalanceGains, &SGDeviceWhiteBalancePredecessor,
            @"AVCaptureDevice white-balance gains: fixed unit gains while camera protection is active"},
        {@selector(grayWorldDeviceWhiteBalanceGains), "{?=fff}16@0:8", (IMP)SGCaptureWhiteBalanceGains, &SGGrayWorldWhiteBalancePredecessor,
            @"AVCaptureDevice scene white-balance gains: fixed unit gains while camera protection is active"},
    };
    for (NSUInteger i = 0; i < sizeof(getters) / sizeof(*getters); i++) {
        SEL selector = getters[i].selector;
        Method method = SGCaptureOwnDeviceMethod(device, selector, getters[i].encoding);
        if (method && SGInstallCaptureMethodHook(device, selector, method, getters[i].replacement, getters[i].predecessor))
            [entries addObject:getters[i].entry];
    }
    if (SGInstallCaptureFocusModeRead(device))
        [entries addObject:@"AVCaptureDevice focus mode: reports unavailable while camera protection is active"];
    SGInstallCaptureDeviceEvents(device, entries);
    NSMutableArray<NSString *> *pressureEntries = [NSMutableArray array];
    if (pressureReady) {
        [pressureEntries addObject:@"Camera pressure snapshots keep the reading selected at delivery"];
        SGInstallCapturePressureObservations(device, pressureEntries);
    }
    SGRegisterModule(@"capturePressure", pressureReady ? @"partial" : @"unsupported", pressureEntries);
    return entries;
}

static NSArray<NSString *> *SGInstallCaptureAudioMeters(void) {
    Class channel = NSClassFromString(@"AVCaptureAudioChannel");
    SEL average = @selector(averagePowerLevel), peak = @selector(peakHoldLevel);
    NSMutableArray<NSString *> *entries = [NSMutableArray new];
    if (SGStillMethod(channel, average, @encode(float), 0, NULL) &&
        SGInstallCaptureMethodHook(channel, average, class_getInstanceMethod(channel, average),
            (IMP)SGCaptureAudioChannelPower, &SGAudioChannelAveragePredecessor))
        [entries addObject:@"AVCaptureAudioChannel average power: fixed silence while microphone protection is active"];
    if (SGStillMethod(channel, peak, @encode(float), 0, NULL) &&
        SGInstallCaptureMethodHook(channel, peak, class_getInstanceMethod(channel, peak),
            (IMP)SGCaptureAudioChannelPower, &SGAudioChannelPeakPredecessor))
        [entries addObject:@"AVCaptureAudioChannel peak hold: fixed silence while microphone protection is active"];
    return entries;
}

static void SGInstallSynchronizedCollectionBackingRead(Class collection, const char *path) {
    Class backingClass = objc_lookUpClass("AVCaptureSynchronizedDataCollectionInternal");
    const char *backingPath = backingClass ? class_getImageName(backingClass) : NULL;
    Ivar backing = class_getInstanceVariable(collection, "_internal");
    if (!backingPath || strcmp(backingPath, path) || !backing ||
        backing == class_getInstanceVariable(class_getSuperclass(collection), "_internal") ||
        strcmp(ivar_getTypeEncoding(backing), "@\"AVCaptureSynchronizedDataCollectionInternal\"") ||
        !SGCaptureUsesDirectInternalKVC(collection)) return;
    SEL reader = @selector(valueForKey:);
    SGInstallCaptureMethodHook(collection, reader, class_getInstanceMethod(collection, reader),
        (IMP)SGSynchronizedCollectionValueForKey, &SGSynchronizedCollectionValueForKeyPredecessor);
}

static BOOL SGInstallSynchronizedCollectionReads(void) {
    Class collection = NSClassFromString(@"AVCaptureSynchronizedDataCollection");
    if (!collection) return NO;
    const char *path = class_getImageName(collection);
    if (!path || (strcmp(path, "/System/Library/PrivateFrameworks/AVFCapture.framework/AVFCapture") &&
        strcmp(path, "/System/Library/Frameworks/AVFoundation.framework/AVFoundation"))) return NO;
    const char *keyArguments[] = {@encode(id)};
    const char *enumArguments[] = {@encode(NSFastEnumerationState *), @encode(id __unsafe_unretained *), @encode(NSUInteger)};
    const struct {
        SEL selector;
        const char *result;
        NSUInteger argumentCount;
        const char **arguments;
        IMP replacement;
        _Atomic(IMP) *slot;
    } reads[] = {
        {@selector(synchronizedDataForCaptureOutput:), @encode(id), 1, keyArguments,
            (IMP)SGSynchronizedLookup, &SGSynchronizedLookupPredecessor},
        {@selector(objectForKeyedSubscript:), @encode(id), 1, keyArguments,
            (IMP)SGSynchronizedLookup, &SGSynchronizedSubscriptPredecessor},
        {@selector(count), @encode(NSUInteger), 0, NULL, (IMP)SGSynchronizedCount, &SGSynchronizedCountPredecessor},
        {@selector(countByEnumeratingWithState:objects:count:), @encode(NSUInteger), 3, enumArguments,
            (IMP)SGSynchronizedEnumerate, &SGSynchronizedEnumerationPredecessor},
        {@selector(description), @encode(id), 0, NULL, (IMP)SGSynchronizedDescription, &SGSynchronizedDescriptionPredecessor},
        {@selector(debugDescription), @encode(id), 0, NULL, (IMP)SGSynchronizedDescription, &SGSynchronizedDebugDescriptionPredecessor},
    };
    Method methods[sizeof(reads) / sizeof(*reads)];
    for (NSUInteger i = 0; i < sizeof(reads) / sizeof(*reads); i++) {
        SEL selector = reads[i].selector;
        Method method = class_getInstanceMethod(collection, selector);
        const char *methodPath = method ? SGCaptureMethodImagePath(method) : NULL;
        if (!methodPath || strcmp(methodPath, path) || method == class_getInstanceMethod(class_getSuperclass(collection), selector) ||
            !SGStillMethod(collection, selector, reads[i].result, reads[i].argumentCount, reads[i].arguments)) return NO;
        methods[i] = method;
    }
    for (NSUInteger i = 0; i < sizeof(reads) / sizeof(*reads); i++)
        if (!SGInstallCaptureMethodHook(collection, reads[i].selector, methods[i], reads[i].replacement, reads[i].slot)) return NO;
    SGSynchronizedCollectionClass = collection;
    SGInstallSynchronizedCollectionBackingRead(collection, path);
    return YES;
}

static void SGInstallSynchronizedSampleReads(NSMutableArray<NSString *> *entries) {
    Class sample = NSClassFromString(@"AVCaptureSynchronizedSampleBufferData");
    const char *path = sample ? class_getImageName(sample) : NULL;
    if (!path || (strcmp(path, "/System/Library/PrivateFrameworks/AVFCapture.framework/AVFCapture") &&
        strcmp(path, "/System/Library/Frameworks/AVFoundation.framework/AVFoundation"))) return;
    const struct { SEL selector; const char *result; IMP replacement; _Atomic(IMP) *slot; } getters[] = {
        {@selector(sampleBuffer), @encode(CMSampleBufferRef), (IMP)SGSynchronizedSampleBuffer, &SGSynchronizedSamplePredecessor},
        {@selector(sampleBufferWasDropped), @encode(BOOL), (IMP)SGSynchronizedSampleWasDropped, &SGSynchronizedSampleWasDroppedPredecessor},
        {@selector(droppedReason), @encode(AVCaptureOutputDataDroppedReason), (IMP)SGSynchronizedDroppedReason, &SGSynchronizedDroppedReasonPredecessor},
    };
    Method methods[sizeof(getters) / sizeof(*getters)];
    for (NSUInteger i = 0; i < sizeof(getters) / sizeof(*getters); i++) {
        SEL selector = getters[i].selector;
        Method method = class_getInstanceMethod(sample, selector);
        const char *methodPath = method ? SGCaptureMethodImagePath(method) : NULL;
        if (!methodPath || strcmp(methodPath, path) || method == class_getInstanceMethod(class_getSuperclass(sample), selector) ||
            !SGStillMethod(sample, selector, getters[i].result, 0, NULL)) return;
        methods[i] = method;
    }
    for (NSUInteger i = 0; i < sizeof(getters) / sizeof(*getters); i++)
        if (!SGInstallCaptureMethodHook(sample, getters[i].selector, methods[i], getters[i].replacement, getters[i].slot)) return;
    SGSynchronizedSampleClass = sample;
    [entries addObject:@"Previously saved synchronized video and audio follow the current camera and microphone settings"];

    Ivar backing = class_getInstanceVariable(sample, "_internal");
    const char *type = backing ? ivar_getTypeEncoding(backing) : NULL;
    SEL reader = @selector(valueForKey:);
    if (type && type[0] == '@' && type[1] != '?' &&
        backing != class_getInstanceVariable(class_getSuperclass(sample), "_internal") &&
        SGCaptureUsesDirectInternalKVC(sample) &&
        SGInstallCaptureMethodHook(sample, reader, class_getInstanceMethod(sample, reader),
            (IMP)SGSynchronizedSampleValueForKey, &SGSynchronizedSampleValueForKeyPredecessor))
        [entries addObject:@"Key-value reads of saved synchronized samples hide their internal data while protected"];
}

static void SGInstallStillBracketCaptureHook(void) {
    Class still = NSClassFromString(@"AVCaptureStillImageOutput");
    SEL capture = sel_registerName("captureStillImageBracketAsynchronouslyFromConnection:withSettingsArray:completionHandler:");
    Method method = class_getInstanceMethod(still, capture);
    const char *path = method ? SGCaptureMethodImagePath(method) : NULL;
    const char *arguments[] = {@encode(id), @encode(id), "@?"};
    BOOL ready = path &&
        (!strcmp(path, "/System/Library/PrivateFrameworks/AVFCapture.framework/AVFCapture") ||
         !strcmp(path, "/System/Library/Frameworks/AVFoundation.framework/AVFoundation")) &&
        method != class_getInstanceMethod(class_getSuperclass(still), capture) &&
        SGStillMethod(still, capture, @encode(void), 3, arguments) &&
        SGInstallCaptureMethodHook(still, capture, method, (IMP)SGStillBracketCapture, &SGStillBracketCapturePredecessor);
    SGRegisterModule(@"captureStillBracket", ready ? @"partial" : @"unsupported", ready ? @[
        @"While camera protection is active, new exposure brackets complete with an error for each setting.",
        @"Pending exposure brackets withhold real images at each callback."
    ] : @[]);
}

static BOOL SGInstallPhotoCaptureHooks(BOOL graphReady) {
    SGPhotoOutputClass = NSClassFromString(@"AVCapturePhotoOutput");
    SEL capture = @selector(capturePhotoWithSettings:delegate:);
    const char *arguments[] = {@encode(id), @encode(id)};
    if (!SGStillMethod(SGPhotoOutputClass, capture, @encode(void), 2, arguments)) {
        SGRegisterModule(@"capturePhoto", @"unsupported", @[@"The modern photo request method is missing or its ABI differs"]);
        return NO;
    }
    Class photoSettings = NSClassFromString(@"AVCapturePhotoSettings");
    BOOL photoABI = graphReady;
    NSString *photoFailure = graphReady ? nil : @"Capture graph hooks are not ready";
#define SG_PHOTO_REQUIRE(cls, name, sel, result, count, arguments) \
    if (photoABI && !SGStillMethod(cls, @selector(sel), result, count, arguments)) { \
        Method method = class_getInstanceMethod(cls, @selector(sel)); \
        photoFailure = method ? [NSString stringWithFormat:@"%@ -%@ ABI mismatch: %s", name, NSStringFromSelector(@selector(sel)), method_getTypeEncoding(method)] : \
            [NSString stringWithFormat:@"%@ required selector -%@ is missing", name, NSStringFromSelector(@selector(sel))]; \
        photoABI = NO; \
    }
    SG_PHOTO_REQUIRE(photoSettings, @"AVCapturePhotoSettings", uniqueID, @encode(int64_t), 0, NULL);
    SG_PHOTO_REQUIRE(photoSettings, @"AVCapturePhotoSettings", format, @encode(id), 0, NULL);
    SG_PHOTO_REQUIRE(photoSettings, @"AVCapturePhotoSettings", processedFileType, @encode(id), 0, NULL);
    SG_PHOTO_REQUIRE(photoSettings, @"AVCapturePhotoSettings", rawPhotoPixelFormatType, @encode(OSType), 0, NULL);
    SG_PHOTO_REQUIRE(photoSettings, @"AVCapturePhotoSettings", previewPhotoFormat, @encode(id), 0, NULL);
    SG_PHOTO_REQUIRE(photoSettings, @"AVCapturePhotoSettings", embeddedThumbnailPhotoFormat, @encode(id), 0, NULL);
    SG_PHOTO_REQUIRE(photoSettings, @"AVCapturePhotoSettings", livePhotoMovieFileURL, @encode(id), 0, NULL);
    SG_PHOTO_REQUIRE(photoSettings, @"AVCapturePhotoSettings", isHighResolutionPhotoEnabled, @encode(BOOL), 0, NULL);
#undef SG_PHOTO_REQUIRE
    BOOL photoObjects = photoABI && SGPreparePhotoObjects(&photoFailure);
    if (!SGInstallCaptureMethodHook(SGPhotoOutputClass, capture, class_getInstanceMethod(SGPhotoOutputClass, capture),
                                    (IMP)SGPhotoCapture, &SGPhotoCapturePredecessor)) {
        SGRegisterModule(@"capturePhoto", @"unsupported", @[@"The modern photo request method could not be hooked"]);
        return NO;
    }
    if (photoObjects) {
        SGPhotoQueue = dispatch_queue_create("dev.torrekie.reverie.photo", DISPATCH_QUEUE_SERIAL);
        SGPhotoReady = YES;
        SGRegisterModule(@"capturePhoto", @"partial", @[
            @"AVCapturePhotoOutput single JPEG black photo; native callback filtering and request cancellation",
            @"RAW/bracket/preview/thumbnail/high-resolution/depth/matte/calibration/constituent/Live Photo requests complete with a Reverie error",
            @"Microphone protection also gates Live Photo requests when sound is possible",
            @"Prepared settings, readiness and preexisting movie files are not reproduced"
        ]);
    } else {
        SGRegisterModule(@"capturePhoto", @"partial", @[
            @"New protected photo and potentially audible Live Photo requests are refused before native submission",
            photoFailure ?: @"The runtime cannot construct a replacement photo"
        ]);
    }
    return YES;
}

void SGInstallCaptureHooks(BOOL notifyVirtualRunningKVO) {
    SGNotifyVirtualRunningKVO = notifyVirtualRunningKVO;
    SGCameraCalibrationOutput = SGCameraAuxiliaryOutputForClass(NSClassFromString(@"AVCaptureCameraCalibrationDataOutput"));
    SGCameraVisionOutput = SGCameraAuxiliaryOutputForClass(NSClassFromString(@"AVCaptureVisionDataOutput"));
    SGInstallDepthReadHooks();
    SGInstallPhotoReadHooks();
    SGInstallStillBracketCaptureHook();
    NSArray<NSString *> *deviceEntries = SGInstallCaptureDeviceReads();
    NSArray<NSString *> *meterEntries = SGInstallCaptureAudioMeters();
    Class metadata = NSClassFromString(@"AVCaptureSynchronizedMetadataObjectData");
    SEL metadataObjects = @selector(metadataObjects);
    BOOL synchronizedMetadataReady = SGStillMethod(metadata, metadataObjects, @encode(id), 0, NULL) &&
        SGInstallCaptureMethodHook(metadata, metadataObjects, class_getInstanceMethod(metadata, metadataObjects),
            (IMP)SGSynchronizedMetadataObjects, &SGSynchronizedMetadataPredecessor);
    SGRegisterModule(@"captureMetadata", synchronizedMetadataReady ? @"partial" : @"unsupported", synchronizedMetadataReady ? @[
        @"AVCaptureSynchronizedMetadataObjectData metadataObjects: empty array while camera protection is active",
        @"Direct metadata delegate and other synchronized capture data remain uncovered"
    ] : @[]);

    Class session = NSClassFromString(@"AVCaptureSession");
    Class output = NSClassFromString(@"AVCaptureOutput");
    Class video = NSClassFromString(@"AVCaptureVideoDataOutput");
    Class audio = NSClassFromString(@"AVCaptureAudioDataOutput");
    NSString *blockedEntry;
    SGCapability graph = SGCaptureGraphCapability(class_getInstanceMethod, &blockedEntry);
    BOOL ready = graph == SGCapabilityPresent;
    if (!ready) {
        NSString *reason = graph == SGCapabilityAbsent ? @"is missing" :
            (graph == SGCapabilityIncompatible ? @"has an unrecognized signature" : @"has an unconfirmed implementation");
        NSString *failure = [NSString stringWithFormat:@"Capture graph entry %@ %@", blockedEntry, reason];
        SGInstallMovieCaptureHooks(NO, SGStillMethod);
        SGInstallPreviewCaptureHooks(NO, SGStillMethod);
        SGRegisterModule(@"camera", deviceEntries.count ? @"partial" : @"unavailable", [deviceEntries arrayByAddingObject:failure]);
        SGRegisterModule(@"captureAudio", meterEntries.count ? @"partial" : @"unavailable", [meterEntries arrayByAddingObject:failure]);
        SGRegisterModule(@"captureDepth", @"unsupported", @[@"Capture graph prerequisites are not ready; depth delegate entry unchanged"]);
        SGInstallPhotoCaptureHooks(NO);
        SGRegisterModule(@"captureSynchronizer", @"unsupported", @[@"Capture graph prerequisites are not ready"]);
        return;
    }
    SGSessions = [NSHashTable weakObjectsHashTable];
    SGSynchronizers = [NSHashTable weakObjectsHashTable];
    SGCaptureClockQueue = dispatch_queue_create("dev.torrekie.reverie.capture-clock", DISPATCH_QUEUE_SERIAL);
    NSString *synchronizedFailure;
    SGSynchronizedCollectionReady = SGPrepareSynchronizedCollection(&synchronizedFailure);
    SGSynchronizedObjectsReady = SGSynchronizedCollectionReady && SGPrepareSynchronizedObjects(&synchronizedFailure);
    NSString *inputlessFailure;
    SGInputlessSynchronizerReady = SGSynchronizedObjectsReady &&
        SGPrepareInputlessSynchronizer(SGInputlessSynchronizerMethods.class, &SGSessionConnections, &inputlessFailure);
    SGInstallInputConnectionCandidates(session);
    SGPrepareOutputConnectionCandidates(session);
#define SG_CAPTURE_HOOK(cls, sel, fn, slot) \
    ready &= SGInstallCaptureMethodHook(cls, @selector(sel), class_getInstanceMethod(cls, @selector(sel)), (IMP)fn, &(slot))
    SG_CAPTURE_HOOK(session, startRunning, SGStart, SGStartPredecessor);
    SG_CAPTURE_HOOK(session, stopRunning, SGStop, SGStopPredecessor);
    SG_CAPTURE_HOOK(session, isRunning, SGRunning, SGRunningPredecessor);
    SG_CAPTURE_HOOK(session, inputs, SGInputs, SGInputsPredecessor);
    SG_CAPTURE_HOOK(session, beginConfiguration, SGBeginConfiguration, SGBeginConfigurationPredecessor);
    SG_CAPTURE_HOOK(session, commitConfiguration, SGCommitConfiguration, SGCommitConfigurationPredecessor);
    SG_CAPTURE_HOOK(session, canAddInput:, SGCanAddInput, SGCanAddInputPredecessor);
    SG_CAPTURE_HOOK(session, addInput:, SGAddInput, SGAddInputPredecessor);
    SG_CAPTURE_HOOK(session, addInputWithNoConnections:, SGAddInput, SGAddUnconnectedInputPredecessor);
    SG_CAPTURE_HOOK(session, removeInput:, SGRemoveInput, SGRemoveInputPredecessor);
    SG_CAPTURE_HOOK(session, addOutput:, SGAddOutput, SGAddOutputPredecessor);
    SG_CAPTURE_HOOK(session, addOutputWithNoConnections:, SGAddOutput, SGAddUnconnectedOutputPredecessor);
    SG_CAPTURE_HOOK(session, removeOutput:, SGRemoveOutput, SGRemoveOutputPredecessor);
    SG_CAPTURE_HOOK(session, addConnection:, SGAddConnection, SGAddConnectionPredecessor);
    SG_CAPTURE_HOOK(session, removeConnection:, SGRemoveConnection, SGRemoveConnectionPredecessor);
    SG_CAPTURE_HOOK(video, setSampleBufferDelegate:queue:, SGSetDelegate, SGVideoDelegatePredecessor);
    SG_CAPTURE_HOOK(audio, setSampleBufferDelegate:queue:, SGSetDelegate, SGAudioDelegatePredecessor);
    SG_CAPTURE_HOOK(video, sampleBufferDelegate, SGGetDelegate, SGVideoGetDelegatePredecessor);
    SG_CAPTURE_HOOK(audio, sampleBufferDelegate, SGGetDelegate, SGAudioGetDelegatePredecessor);
    SG_CAPTURE_HOOK(output, connectionWithMediaType:, SGConnection, SGConnectionPredecessor);
#undef SG_CAPTURE_HOOK
    atomic_store_explicit(&SGCaptureReady, ready, memory_order_release);
    SEL canAddConnection = @selector(canAddConnection:);
    Method connectionQuery = class_getInstanceMethod(session, canAddConnection);
    BOOL connectionQueryReady = ready && connectionQuery && SGInstallCaptureMethodHook(session, canAddConnection,
        connectionQuery, (IMP)SGCanAddConnection, &SGCanAddConnectionPredecessor);
    atomic_store_explicit(&SGCanAddConnectionReady, connectionQueryReady, memory_order_release);
    SGInstallMovieCaptureHooks(ready, SGStillMethod);
    SGInstallPreviewCaptureHooks(ready && connectionQueryReady, SGStillMethod);
    Class synchronizer = NSClassFromString(@"AVCaptureDataOutputSynchronizer");
    const char *delegateArguments[] = {@encode(id), @encode(dispatch_queue_t)};
    const char *synchronizerArguments[] = {@encode(id)};
    NSString *synchronizerFailure;
    if (!ready) synchronizerFailure = @"Capture graph hooks could not all be installed";
    else if (!synchronizer) synchronizerFailure = @"AVCaptureDataOutputSynchronizer is missing";
    else if (!SGStillMethod(synchronizer, @selector(initWithDataOutputs:), @encode(id), 1, synchronizerArguments))
        synchronizerFailure = @"AVCaptureDataOutputSynchronizer -initWithDataOutputs: is missing or has an unrecognized ABI";
    else if (!SGStillMethod(synchronizer, @selector(dataOutputs), @encode(id), 0, NULL))
        synchronizerFailure = @"AVCaptureDataOutputSynchronizer -dataOutputs is missing or has an unrecognized ABI";
    else if (!SGStillMethod(synchronizer, @selector(setDelegate:queue:), @encode(void), 2, delegateArguments))
        synchronizerFailure = @"AVCaptureDataOutputSynchronizer -setDelegate:queue: is missing or has an unrecognized ABI";
    else if (!SGStillMethod(synchronizer, @selector(delegate), @encode(id), 0, NULL))
        synchronizerFailure = @"AVCaptureDataOutputSynchronizer -delegate is missing or has an unrecognized ABI";
    if (!synchronizerFailure) {
        SGSynchronizerOutputsOriginal = (NSArray<AVCaptureOutput *> *(*)(id, SEL))
            method_getImplementation(class_getInstanceMethod(synchronizer, @selector(dataOutputs)));
        SEL init = @selector(initWithDataOutputs:), set = @selector(setDelegate:queue:), get = @selector(delegate);
        BOOL initializer = SGInstallCaptureMethodHook(synchronizer, init, class_getInstanceMethod(synchronizer, init),
            (IMP)SGInitSynchronizer, &SGSynchronizerInitPredecessor);
        BOOL delegate = SGInstallCaptureMethodHook(synchronizer, set, class_getInstanceMethod(synchronizer, set),
            (IMP)SGSetSynchronizerDelegate, &SGSynchronizerDelegatePredecessor);
        BOOL getter = SGInstallCaptureMethodHook(synchronizer, get, class_getInstanceMethod(synchronizer, get),
            (IMP)SGGetSynchronizerDelegate, &SGSynchronizerDelegateGetterPredecessor);
        atomic_store_explicit(&SGSynchronizerReady, initializer && delegate && getter, memory_order_release);
        if (!initializer) synchronizerFailure = @"AVCaptureDataOutputSynchronizer -initWithDataOutputs: hook could not be installed";
        else if (!delegate) synchronizerFailure = @"AVCaptureDataOutputSynchronizer -setDelegate:queue: hook could not be installed";
        else if (!getter) synchronizerFailure = @"AVCaptureDataOutputSynchronizer -delegate hook could not be installed";
    }
    NSMutableArray *synchronizerEntries = [NSMutableArray new];
    if (SGSynchronizerReady) {
        [synchronizerEntries addObject:@"Native synchronized delivery is gated by the actual video/audio/metadata/depth output rules; unknown outputs are omitted while either capture rule is protected"];
        [synchronizerEntries addObject:@"The App delegate identity and native callback queue are preserved; independent output callbacks remain suspended"];
        if (SGInstallSynchronizedCollectionReads()) {
            [synchronizerEntries addObject:@"Retained native collections hide protected entries on lookup, counting, enumeration and description"];
            SGInstallSynchronizedSampleReads(synchronizerEntries);
        } else [synchronizerEntries addObject:@"This runtime could not protect reads from retained synchronized collections"];
        if (SGSynchronizedObjectsReady) {
            [synchronizerEntries addObject:@"Inspected native collection objects deliver fixed black video, LPCM silence and empty metadata at 30 Hz; protected depth and unavailable formats are omitted"];
            [synchronizerEntries addObject:@"Permitted native entries retain their original delivery; synthetic events use a separate cadence and are not hardware synchronization"];
            if (SGInputlessSynchronizerReady) {
                [synchronizerEntries addObject:@"A virtual synchronizer delivers fixed results without a native connection."];
                if (SGSessionConnections) [synchronizerEntries addObject:@"A committed graph can restore native delivery on the same synchronizer before the session restarts."];
            } else [synchronizerEntries addObject:inputlessFailure ?: @"Input-less synchronized capture is unavailable"];
        } else if (SGSynchronizedCollectionReady) {
            [synchronizerEntries addObject:@"Permitted entries from native collections are delivered without protected entries"];
            [synchronizerEntries addObject:synchronizedFailure ?: @"Fixed synchronized output is unavailable"];
        } else [synchronizerEntries addObject:synchronizedFailure ?: @"Synchronized object construction is unavailable; protected native collections are suppressed"];
    } else [synchronizerEntries addObject:synchronizerFailure];
    SGRegisterModule(@"captureSynchronizer", SGSynchronizerReady ? @"partial" : @"unsupported", synchronizerEntries);
    SGMetadataClass = NSClassFromString(@"AVCaptureMetadataOutput");
    Method connectionTypes = SGCaptureOwnDeviceMethod(SGMetadataClass, sel_registerName("connectionMediaTypes"), "@16@0:8");
    if (connectionTypes) SGMetadataConnectionTypes = (NSArray *(*)(AVCaptureOutput *, SEL))method_getImplementation(connectionTypes);
    SEL setMetadataDelegate = @selector(setMetadataObjectsDelegate:queue:);
    SEL getMetadataDelegate = @selector(metadataObjectsDelegate), getMetadataQueue = @selector(metadataObjectsCallbackQueue);
    BOOL directMetadataABI = ready && (!synchronizer || SGSynchronizerReady) &&
        SGStillMethod(SGMetadataClass, setMetadataDelegate, @encode(void), 2, delegateArguments) &&
        SGStillMethod(SGMetadataClass, getMetadataDelegate, @encode(id), 0, NULL) &&
        SGStillMethod(SGMetadataClass, getMetadataQueue, @encode(dispatch_queue_t), 0, NULL);
    if (directMetadataABI) {
        BOOL delegate = SGInstallCaptureMethodHook(SGMetadataClass, setMetadataDelegate,
            class_getInstanceMethod(SGMetadataClass, setMetadataDelegate), (IMP)SGSetDelegate, &SGMetadataDelegatePredecessor);
        BOOL getter = SGInstallCaptureMethodHook(SGMetadataClass, getMetadataDelegate,
            class_getInstanceMethod(SGMetadataClass, getMetadataDelegate), (IMP)SGGetDelegate, &SGMetadataGetDelegatePredecessor);
        BOOL queue = SGInstallCaptureMethodHook(SGMetadataClass, getMetadataQueue,
            class_getInstanceMethod(SGMetadataClass, getMetadataQueue), (IMP)SGGetMetadataQueue, &SGMetadataGetQueuePredecessor);
        atomic_store_explicit(&SGMetadataReady, delegate && getter && queue, memory_order_release);
    }
    Class depth = NSClassFromString(@"AVCaptureDepthDataOutput");
    BOOL depthCallbacksABI = YES;
    for (NSString *name in @[@"depthDataOutput:didOutputDepthData:timestamp:connection:",
                             @"depthDataOutput:didDropDepthData:timestamp:connection:reason:"]) {
        SEL selector = NSSelectorFromString(name);
        struct objc_method_description description = protocol_getMethodDescription(@protocol(AVCaptureDepthDataOutputDelegate), selector, NO, YES);
        Method method = class_getInstanceMethod(SGCaptureStream.class, selector);
        NSMethodSignature *expected = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
        NSMethodSignature *actual = description.types ? [NSMethodSignature signatureWithObjCTypes:description.types] : nil;
        if (!actual || actual.numberOfArguments != expected.numberOfArguments || strcmp(actual.methodReturnType, expected.methodReturnType)) {
            depthCallbacksABI = NO;
            break;
        }
        for (NSUInteger i = 0; i < expected.numberOfArguments; i++) {
            if (strcmp([actual getArgumentTypeAtIndex:i], [expected getArgumentTypeAtIndex:i])) { depthCallbacksABI = NO; break; }
        }
        if (!depthCallbacksABI) break;
    }
    BOOL directDepthABI = ready && (!synchronizer || SGSynchronizerReady) && depthCallbacksABI &&
        SGStillMethod(depth, @selector(setDelegate:callbackQueue:), @encode(void), 2, delegateArguments) &&
        SGStillMethod(depth, @selector(delegate), @encode(id), 0, NULL) &&
        SGStillMethod(depth, @selector(delegateCallbackQueue), @encode(dispatch_queue_t), 0, NULL);
    if (directDepthABI) {
        SEL set = @selector(setDelegate:callbackQueue:), get = @selector(delegate), queueSelector = @selector(delegateCallbackQueue);
        BOOL delegate = SGInstallCaptureMethodHook(depth, set, class_getInstanceMethod(depth, set),
            (IMP)SGSetDelegate, &SGDepthDelegatePredecessor);
        BOOL getter = SGInstallCaptureMethodHook(depth, get, class_getInstanceMethod(depth, get),
            (IMP)SGGetDelegate, &SGDepthGetDelegatePredecessor);
        BOOL queue = SGInstallCaptureMethodHook(depth, queueSelector, class_getInstanceMethod(depth, queueSelector),
            (IMP)SGGetDepthQueue, &SGDepthGetQueuePredecessor);
        atomic_store_explicit(&SGDepthReady, delegate && getter && queue, memory_order_release);
    }
    SGRegisterModule(@"captureDepth", SGDepthReady ? @"partial" : @"unsupported", SGDepthReady ? @[
        @"AVCaptureDepthDataOutput filters depth and dropped-depth callbacks while camera protection is active",
        @"App delegate and callback queue identities are preserved; synchronizer ownership pauses independent callbacks",
        @"New protected deliveries omit depth; saved depth objects use the separate depth reading hooks"
    ] : @[@"Depth delegate callbacks remain unchanged because their capture, synchronizer or ABI prerequisites are not ready"]);
    NSMutableArray<NSString *> *metadataEntries = [NSMutableArray new];
    if (synchronizedMetadataReady) [metadataEntries addObject:@"AVCaptureSynchronizedMetadataObjectData metadataObjects: empty array while camera protection is active"];
    if (SGMetadataReady) {
        [metadataEntries addObject:@"AVCaptureMetadataOutput native callback filtering; fixed camera mode sends empty arrays at 30 Hz on the App queue"];
        [metadataEntries addObject:@"Metadata delivery requires a public AVCaptureConnection; input-less outputs without one do not receive synthetic callbacks"];
        [metadataEntries addObject:@"Empty-port metadata callbacks require a verified connection constructor and storage path; native metadata capabilities remain unchanged"];
    } else [metadataEntries addObject:@"Direct metadata callbacks are unchanged because their capture or synchronizer ABI prerequisites are not ready"];
    if (SGSynchronizerReady) [metadataEntries addObject:@"Synchronizer ownership pauses independent video/audio/metadata delivery until the delegate is cleared or the synchronizer is destroyed"];
    [metadataEntries addObject:SGSynchronizedObjectsReady ? @"Inspected runtime supports synthetic synchronized empty metadata alongside fixed video/audio; depth remains absent" : @"Fixed synchronized output is unavailable"];
    SGRegisterModule(@"captureMetadata", synchronizedMetadataReady || SGMetadataReady ? @"partial" : @"unsupported", metadataEntries);
    SGStillClass = NSClassFromString(@"AVCaptureStillImageOutput");
    const char *stillArguments[] = {@encode(id), "@?"};
    BOOL stillABI = ready && SGStillMethod(SGStillClass, @selector(captureStillImageAsynchronouslyFromConnection:completionHandler:), @encode(void), 2, stillArguments) &&
        SGStillMethod(SGStillClass, @selector(isCapturingStillImage), @encode(BOOL), 0, NULL) &&
        SGStillMethod(SGStillClass, @selector(outputSettings), @encode(id), 0, NULL);
    BOOL stillReady = NO;
    if (stillABI) {
        SGStillQueue = dispatch_queue_create("dev.torrekie.reverie.still-photo", DISPATCH_QUEUE_SERIAL);
        SEL submit = @selector(captureStillImageAsynchronouslyFromConnection:completionHandler:);
        SEL active = @selector(isCapturingStillImage);
        BOOL capture = SGInstallCaptureMethodHook(SGStillClass, submit, class_getInstanceMethod(SGStillClass, submit),
                                                   (IMP)SGStillCapture, &SGStillCapturePredecessor);
        BOOL capturing = SGInstallCaptureMethodHook(SGStillClass, active, class_getInstanceMethod(SGStillClass, active),
                                                     (IMP)SGStillCapturing, &SGStillCapturingPredecessor);
        stillReady = capture && capturing;
    }
    SGCaptureEntries = @[@"AVCaptureSession input isolation", @"AVCaptureVideoDataOutput BGRA/ARGB/8-bit YUV black frames", @"depth not synthesized; preview and AR tracked separately; fixed photo objects require inspected implementations", @"input-less video output has no connection", @"synchronized capture graphs not complete"];
    if (SGDepthReady) SGCaptureEntries = [SGCaptureEntries arrayByAddingObject:@"AVCaptureDepthDataOutput suppresses protected depth and dropped-depth callbacks without synthetic depth delivery"];
    if (SGMetadataReady) SGCaptureEntries = [SGCaptureEntries arrayByAddingObject:@"AVCaptureMetadataOutput empty arrays at 30 Hz when a public connection is available; synchronized collections remain incomplete"];
    if (stillReady) SGCaptureEntries = [SGCaptureEntries arrayByAddingObject:@"AVCaptureStillImageOutput single JPEG/raw black photo; virtual capture KVO; high-resolution/bracket/metadata not reproduced"];
    SGStillReady = stillReady;
    BOOL photoInstalled = SGInstallPhotoCaptureHooks(ready);
    if (SGPhotoReady) SGCaptureEntries = [SGCaptureEntries arrayByAddingObject:@"AVCapturePhotoOutput single JPEG on inspected runtime; other formats report a Reverie error"];
    else if (photoInstalled) SGCaptureEntries = [SGCaptureEntries arrayByAddingObject:@"New protected photo requests are refused on this runtime"];
    SGCaptureEntries = [SGCaptureEntries arrayByAddingObjectsFromArray:deviceEntries];
    SGRegisterModule(@"camera", ready || deviceEntries.count ? @"partial" : @"unavailable",
        ready ? SGCaptureEntries : deviceEntries);
    NSArray<NSString *> *audioEntries = ready ? @[@"AVCaptureAudioDataOutput LPCM silence", @"capture input isolation", @"audio playback unchanged"] : @[];
    SGRegisterModule(@"captureAudio", ready || meterEntries.count ? @"partial" : @"unavailable", [audioEntries arrayByAddingObjectsFromArray:meterEntries]);
    if (ready) [NSNotificationCenter.defaultCenter addObserverForName:@"SGConfigurationDidChange" object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
        SGMovieCapturePolicyChanged();
        SGPreviewCapturePolicyChanged();
        NSArray *states;
        @synchronized (SGSessions) { states = SGSessions.allObjects; }
        for (SGCaptureSessionState *state in states) {
            @synchronized (state) {
                AVCaptureSession *value = state.session;
                if (!value) continue;
                NSDictionary *camera = SGRule(@"camera"), *microphone = SGRule(@"microphone");
                BOOL microphoneChanged = ![microphone isEqual:state.appliedMicrophone];
                BOOL rulesChanged = microphoneChanged || ![camera isEqual:state.appliedCamera];
                if (rulesChanged) SGPhotoSessionChanged(state, NO);
                if (state.configurationDepth) continue;
                BOOL mustIsolate = NO;
                if (rulesChanged) {
                    BOOL arCameraUnchanged = state.arOwner && !microphoneChanged &&
                        (SGModeForRule(camera) == SGModeNative) == (SGModeForRule(state.appliedCamera) == SGModeNative);
                    state.appliedCamera = camera;
                    state.appliedMicrophone = microphone;
                    SGStillSessionChanged(state, NO);
                    if (arCameraUnchanged) {
                        SGPreviewCaptureRestorePending(value);
                        continue;
                    }
                    SGRefreshSession(state);
                } else {
                    // App graph operations can execute between rule publication and notification.
                    NSArray *actual = SG_CAPTURE_PREDECESSOR(SGCaptureSessionInputs, SGInputs)(value, @selector(inputs));
                    for (AVCaptureInput *input in actual)
                        if (SGProtectedInput(state, input)) { mustIsolate = YES; break; }
                    if (!mustIsolate) {
                        BOOL canRestore = NO;
                        for (AVCaptureInput *input in state.inputs)
                            if ([state.withheldInputs containsObject:input] &&
                                [actual indexOfObjectIdenticalTo:input] == NSNotFound && !SGProtectedInput(state, input)) {
                                canRestore = YES;
                                break;
                            }
                        if (!canRestore) {
                            SGPreviewCaptureRestorePending(value);
                            continue;
                        }
                    }
                }
                BOOL restart = rulesChanged || mustIsolate;
                NSArray<AVCaptureInput *> *restored;
                SGCaptureOriginalDepth++;
                @try {
                    if (restart && SG_CAPTURE_PREDECESSOR(SGCaptureSessionRunning, SGRunning)(value, @selector(isRunning)))
                        SG_CAPTURE_PREDECESSOR(SGCaptureSessionAction, SGStop)(value, @selector(stopRunning));
                    SG_CAPTURE_PREDECESSOR(SGCaptureSessionAction, SGBeginConfiguration)(value, @selector(beginConfiguration));
                    restored = SGApplyInputs(state, !rulesChanged);
                    SG_CAPTURE_PREDECESSOR(SGCaptureSessionAction, SGCommitConfiguration)(value, @selector(commitConfiguration));
                } @finally { SGCaptureOriginalDepth--; }
                SGPreviewCaptureRestorePending(value);
                if (!state.requested) continue;
                if (!restart && restored.count && !SG_CAPTURE_PREDECESSOR(SGCaptureSessionRunning, SGRunning)(value, @selector(isRunning))) {
                    NSArray *actual = SG_CAPTURE_PREDECESSOR(SGCaptureSessionInputs, SGInputs)(value, @selector(inputs));
                    for (AVCaptureInput *input in restored)
                        if ([actual indexOfObjectIdenticalTo:input] != NSNotFound) { restart = YES; break; }
                }
                if (restart) SGRunAllowedInputs(state);
                else if (restored.count) SGRefreshSession(state);
            }
        }
    }];
}
