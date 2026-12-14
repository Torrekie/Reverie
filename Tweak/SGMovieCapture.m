#import "SGRuntime.h"
#import "SGMovieCapture.h"
#import <objc/runtime.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>

typedef NS_OPTIONS(NSUInteger, SGMovieSources) {
    SGMovieVideo = 1 << 0,
    SGMovieAudio = 1 << 1,
    SGMovieUnknown = 1 << 2,
};

@interface SGMovieState : NSObject {
@public
    __weak AVCaptureMovieFileOutput *output;
    SGMovieSources sources;
    uint64_t startSequence;
    NSUInteger starting;
    NSUInteger stopping;
    BOOL requested;
    BOOL stopNeeded;
    BOOL policyStopping;
}
@end
@implementation SGMovieState
@end

typedef void (*SGMovieStartRecording)(AVCaptureMovieFileOutput *, SEL, NSURL *, id<AVCaptureFileOutputRecordingDelegate>);
typedef void (*SGMovieStopRecording)(AVCaptureMovieFileOutput *, SEL);

static Class SGMovieClass;
static atomic_bool SGMovieReady;
static BOOL SGMovieIsolatedGraph;
static char SGMovieStateKey;
static NSHashTable<SGMovieState *> *SGMovieStates;
static _Atomic(IMP) SGMovieStartOriginal, SGMovieStopOriginal;

static SGMovieSources SGMovieProtectedSources(void) {
    SGMode camera, microphone;
    SGReadCaptureModes(&camera, &microphone);
    SGMovieSources result = 0;
    if (camera != SGModeNative) result |= SGMovieVideo;
    if (microphone != SGModeNative) result |= SGMovieAudio;
    return result;
}

static SGMovieSources SGMovieConnectionSources(AVCaptureConnection *connection) {
    SGMovieSources result = 0;
    for (AVCaptureInputPort *port in connection.inputPorts) {
        NSString *type = port.mediaType;
        if ([type isEqual:AVMediaTypeVideo] || [type isEqual:AVMediaTypeDepthData]) result |= SGMovieVideo;
        else if ([type isEqual:AVMediaTypeAudio]) result |= SGMovieAudio;
        else result |= SGMovieUnknown;
    }
    return result ?: SGMovieUnknown;
}

static SGMovieSources SGMovieOutputSources(AVCaptureMovieFileOutput *output) {
    SGMovieSources result = 0;
    for (AVCaptureConnection *connection in output.connections)
        result |= SGMovieConnectionSources(connection);
    return result;
}

static BOOL SGMovieWithholds(SGMovieSources sources, SGMovieSources protected) {
    return protected && (!SGMovieIsolatedGraph || !sources || (sources & (protected | SGMovieUnknown)));
}

BOOL SGMovieCaptureAllowsConnection(AVCaptureConnection *connection) {
    if (!atomic_load_explicit(&SGMovieReady, memory_order_acquire) ||
        ![connection.output isKindOfClass:SGMovieClass]) return YES;
    if (!SGMovieProtectedSources()) return YES;
    if (!SGMovieIsolatedGraph) return NO;
    SGMovieSources sources = SGMovieConnectionSources(connection);
    return !SGMovieWithholds(sources, SGMovieProtectedSources());
}

static SGMovieState *SGMovieStateForOutput(AVCaptureMovieFileOutput *output) {
    // Keep the native delegate identity and retention rules. This registry
    // holds the output weakly and does not assume a delegate callback occurs.
    @synchronized (SGMovieStates) {
        SGMovieState *state = objc_getAssociatedObject(output, &SGMovieStateKey);
        if (!state) {
            state = [SGMovieState new];
            state->output = output;
            objc_setAssociatedObject(output, &SGMovieStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [SGMovieStates addObject:state];
        }
        return state;
    }
}

static NSMethodSignature *SGMovieDeclaredFinishSignature(void) {
    Protocol *protocol = objc_getProtocol("AVCaptureFileOutputRecordingDelegate");
    if (!protocol) return nil;
    SEL finish = @selector(captureOutput:didFinishRecordingToOutputFileAtURL:fromConnections:error:);
    struct objc_method_description desc = protocol_getMethodDescription(protocol, finish, YES, YES);
    return desc.types ? [NSMethodSignature signatureWithObjCTypes:desc.types] : nil;
}

static BOOL SGMovieMatchesFinishSignature(NSMethodSignature *signature) {
    if (!signature || strcmp(signature.methodReturnType, @encode(void)) || signature.numberOfArguments != 6 ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    for (NSUInteger i = 2; i < 6; i++) {
        const char *type = [signature getArgumentTypeAtIndex:i];
        if (type[0] != '@' || type[1] == '?') return NO;
    }
    return YES;
}

static BOOL SGMovieCanComplete(id<AVCaptureFileOutputRecordingDelegate> delegate) {
    SEL finish = @selector(captureOutput:didFinishRecordingToOutputFileAtURL:fromConnections:error:);
    if (![delegate respondsToSelector:finish]) return NO;
    Method method = class_getInstanceMethod(object_getClass(delegate), finish);
    NSMethodSignature *signature = method ? [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)] :
        [(NSObject *)delegate methodSignatureForSelector:finish];
    // Preserve forwarding delegates on systems that supply the public declaration.
    return SGMovieMatchesFinishSignature(signature ?: SGMovieDeclaredFinishSignature());
}

static void SGMovieRefuse(AVCaptureMovieFileOutput *output, NSURL *url,
    id<AVCaptureFileOutputRecordingDelegate> delegate, BOOL busy) {
    if (![url isKindOfClass:NSURL.class] || !url.fileURL || !SGMovieCanComplete(delegate)) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Movie recording requires a file URL and a recording completion delegate."];
    }
    NSError *error = [NSError errorWithDomain:@"dev.torrekie.reverie.movie" code:busy ? 2 : 1
        userInfo:@{NSLocalizedDescriptionKey: busy ? @"The current recording is still stopping." :
            @"Recording is unavailable with the current privacy settings."}];
    dispatch_async(dispatch_get_main_queue(), ^{
        [delegate captureOutput:output didFinishRecordingToOutputFileAtURL:url fromConnections:@[] error:error];
    });
}

static void SGMovieApplyStop(SGMovieState *state, AVCaptureMovieFileOutput *output) {
    @synchronized (state) {
        if (!state->requested || !state->stopNeeded || state->starting || state->stopping || state->policyStopping) return;
        state->policyStopping = YES;
        state->stopNeeded = NO;
    }
    // An accepted start reaches the Fig output queue before it returns, even
    // before isRecording reflects the first write.
    SGMovieStopRecording original = (SGMovieStopRecording)atomic_load_explicit(&SGMovieStopOriginal, memory_order_acquire);
    BOOL stopped = NO;
    @try {
        original(output, @selector(stopRecording));
        stopped = YES;
    } @finally {
        @synchronized (state) {
            if (stopped) {
                state->requested = NO;
                state->stopNeeded = NO;
            }
            state->policyStopping = NO;
        }
    }
}

static void SGMovieStart(AVCaptureMovieFileOutput *output, SEL selector, NSURL *url,
    id<AVCaptureFileOutputRecordingDelegate> delegate) {
    BOOL ready = atomic_load_explicit(&SGMovieReady, memory_order_acquire);
    SGMovieStartRecording original = (SGMovieStartRecording)atomic_load_explicit(&SGMovieStartOriginal, memory_order_acquire);
    if (!ready) { original(output, selector, url, delegate); return; }
    SGMovieSources sources = SGMovieOutputSources(output);
    SGMovieState *state = SGMovieStateForOutput(output);
    BOOL denied, busy;
    @synchronized (state) {
        denied = SGMovieWithholds(sources, SGMovieProtectedSources());
        busy = state->policyStopping || state->stopNeeded;
        if (!denied && !busy) {
            // A previous request can still be preparing even when recording
            // state is not visible. Keep its source mask until a known stop.
            state->sources = state->requested || state->starting ? state->sources | sources : sources;
            state->startSequence++;
            state->starting++;
        }
    }
    if (denied || busy) { SGMovieRefuse(output, url, delegate, busy && !denied); return; }

    BOOL accepted = NO;
    @try {
        original(output, selector, url, delegate);
        accepted = YES;
    } @finally {
        @synchronized (state) {
            state->starting--;
            if (accepted) {
                state->requested = YES;
                if (SGMovieWithholds(state->sources, SGMovieProtectedSources())) state->stopNeeded = YES;
            }
            if (!state->requested && !state->starting) state->stopNeeded = NO;
        }
        SGMovieApplyStop(state, output);
    }
}

static void SGMovieStop(AVCaptureMovieFileOutput *output, SEL selector) {
    BOOL ready = atomic_load_explicit(&SGMovieReady, memory_order_acquire);
    SGMovieStopRecording original = (SGMovieStopRecording)atomic_load_explicit(&SGMovieStopOriginal, memory_order_acquire);
    SGMovieState *state = ready ? objc_getAssociatedObject(output, &SGMovieStateKey) : nil;
    if (!state) { original(output, selector); return; }
    uint64_t startSequence;
    BOOL startInFlight;
    @synchronized (state) {
        if (state->policyStopping) return;
        startSequence = state->startSequence;
        startInFlight = state->starting != 0;
        state->stopping++;
    }
    BOOL stopped = NO;
    @try {
        original(output, selector);
        stopped = YES;
    } @finally {
        @synchronized (state) {
            state->stopping--;
            if (stopped && !startInFlight && state->startSequence == startSequence) {
                state->requested = NO;
                state->stopNeeded = NO;
            }
        }
        SGMovieApplyStop(state, output);
    }
}

void SGMovieCapturePolicyChanged(void) {
    if (!atomic_load_explicit(&SGMovieReady, memory_order_acquire)) return;
    SGMovieSources protected = SGMovieProtectedSources();
    if (!protected) return;
    NSArray<SGMovieState *> *states;
    @synchronized (SGMovieStates) { states = SGMovieStates.allObjects; }
    for (SGMovieState *state in states) {
        AVCaptureMovieFileOutput *output = state->output;
        if (!output) continue;
        SGMovieSources current = SGMovieOutputSources(output);
        @synchronized (state) {
            if ((state->requested || state->starting) &&
                SGMovieWithholds(state->sources | current, protected)) state->stopNeeded = YES;
        }
        SGMovieApplyStop(state, output);
    }
}

static BOOL SGMovieInstallHook(SEL selector, IMP replacement, _Atomic(IMP) *slot) {
    Method method = class_getInstanceMethod(SGMovieClass, selector);
    if (!method) return NO;
    IMP current = method_getImplementation(method);
    if (!current || current == replacement) return NO;
    // The backend can publish the replacement before returning its predecessor.
    atomic_store_explicit(slot, current, memory_order_release);
    IMP predecessor = NULL;
    if (!SGInstallInstanceHook(SGMovieClass, selector, replacement, &predecessor)) return NO;
    atomic_store_explicit(slot, predecessor, memory_order_release);
    return YES;
}

void SGInstallMovieCaptureHooks(BOOL isolatedGraph,
    BOOL (*matchesMethod)(Class, SEL, const char *, NSUInteger, const char **)) {
    SGMovieClass = NSClassFromString(@"AVCaptureMovieFileOutput");
    Class connection = NSClassFromString(@"AVCaptureConnection");
    const char *startArguments[] = {@encode(id), @encode(id)};
    // Some runtimes omit the public protocol's method description. Validate
    // the actual delegate before issuing an app-side completion in that case.
    NSMethodSignature *finishSignature = SGMovieDeclaredFinishSignature();
    BOOL ready = SGReadCaptureModes && (!finishSignature || SGMovieMatchesFinishSignature(finishSignature)) &&
        matchesMethod(SGMovieClass, @selector(startRecordingToOutputFileURL:recordingDelegate:), @encode(void), 2, startArguments) &&
        matchesMethod(SGMovieClass, @selector(stopRecording), @encode(void), 0, NULL) &&
        matchesMethod(SGMovieClass, @selector(connections), @encode(id), 0, NULL) &&
        matchesMethod(connection, @selector(inputPorts), @encode(id), 0, NULL) &&
        matchesMethod(connection, @selector(output), @encode(id), 0, NULL) &&
        matchesMethod(NSClassFromString(@"AVCaptureInputPort"), @selector(mediaType), @encode(id), 0, NULL);
    BOOL installed = NO;
    if (ready) {
        SGMovieStates = [NSHashTable weakObjectsHashTable];
        SGMovieIsolatedGraph = isolatedGraph;
        installed = SGMovieInstallHook(@selector(stopRecording), (IMP)SGMovieStop, &SGMovieStopOriginal) &&
            SGMovieInstallHook(@selector(startRecordingToOutputFileURL:recordingDelegate:), (IMP)SGMovieStart, &SGMovieStartOriginal);
        atomic_store_explicit(&SGMovieReady, installed, memory_order_release);
        if (installed && !isolatedGraph)
            [NSNotificationCenter.defaultCenter addObserverForName:@"SGConfigurationDidChange" object:nil
                queue:nil usingBlock:^(NSNotification *notification) { (void)notification; SGMovieCapturePolicyChanged(); }];
    }
    SGRegisterModule(@"captureMovie", installed ? @"partial" : @"unsupported", installed ? @[
        @"Movie recording with protected or unconfirmed sources is refused before opening a file",
        @"A policy change stops affected recordings and leaves native file completion to the original delegate"
    ] : @[@"Movie recording policy, entry, or delegate ABI is not available"]);
}
