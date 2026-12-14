#import "SGRuntime.h"
#import "SGPreviewCapture.h"
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#include <string.h>

typedef id (*SGPreviewInitializer)(id __attribute__((ns_consumed)), SEL,
    AVCaptureSession *) __attribute__((ns_returns_retained));
typedef id (*SGPreviewConnectionInitializer)(id __attribute__((ns_consumed)), SEL,
    AVCaptureInputPort *, AVCaptureVideoPreviewLayer *) __attribute__((ns_returns_retained));

@interface SGPreviewAttachment : NSObject {
@public
    __weak AVCaptureSession *session;
    __weak AVCaptureInput *input;
    __weak AVCaptureInputPort *port;
    BOOL associated;
    BOOL registering;
}
@end

@implementation SGPreviewAttachment
@end

@interface SGPreviewState : NSObject {
@public
    __weak AVCaptureSession *disabledSession;
    __weak AVCaptureInput *disabledInput;
    __weak AVCaptureInputPort *disabledPort;
    SGPreviewAttachment *pendingAttachment;
    NSUInteger attachmentRevision;
}
@property (nonatomic, weak) AVCaptureVideoPreviewLayer *layer;
@property (atomic, strong) CALayer *blackLayer;
@end

@implementation SGPreviewState
@end

@interface SGPreviewConnectionState : NSObject {
@public
    BOOL requestedEnabled;
    NSUInteger revision;
}
@end

@implementation SGPreviewConnectionState
@end

typedef struct {
    const void *layer;
    const void *session;
    BOOL forwarded;
} SGPreviewInitialization;

static __thread SGPreviewInitialization *SGPreviewInitializing;
static atomic_bool SGPreviewReady;
static BOOL SGPreviewRecoveryReady;
static SEL SGPreviewSessionConnections;
static char SGPreviewStateKey, SGPreviewEnabledKey;
static NSHashTable<SGPreviewState *> *SGPreviewLayers;
static _Atomic(IMP) SGPreviewInitPredecessor, SGPreviewInitUnconnectedPredecessor;
static _Atomic(IMP) SGPreviewConnectionInitPredecessor;
static _Atomic(IMP) SGPreviewSetSessionPredecessor, SGPreviewSetUnconnectedPredecessor;
static _Atomic(IMP) SGPreviewSetBoundsPredecessor, SGPreviewSetFramePredecessor;
static _Atomic(IMP) SGPreviewSetEnabledPredecessor;

static BOOL SGPreviewProtected(void) { return SGCurrentMode(@"camera") != SGModeNative; }
static BOOL SGPreviewIsReady(void) { return atomic_load_explicit(&SGPreviewReady, memory_order_acquire); }

static BOOL SGPreviewUsesBaseAttachmentMethods(AVCaptureVideoPreviewLayer *layer) {
    Class base = AVCaptureVideoPreviewLayer.class;
    Class leaf = object_getClass(layer);
    if (leaf == base) return YES;
    Class cls = leaf;
    // KVO can change isa without replacing any of these native methods.
    for (; cls && cls != base; cls = class_getSuperclass(cls))
        if (class_getImageName(cls)) return NO;
    if (cls != base) return NO;
    const SEL selectors[] = {@selector(session), @selector(connection),
        @selector(setSession:), @selector(setSessionWithNoConnection:),
        @selector(initWithSession:), @selector(initWithSessionWithNoConnection:)};
    for (NSUInteger i = 0; i < sizeof(selectors) / sizeof(*selectors); i++)
        if (class_getInstanceMethod(leaf, selectors[i]) != class_getInstanceMethod(base, selectors[i])) return NO;
    return YES;
}

static void SGPreviewClearDisabledConnection(SGPreviewState *state) {
    state->disabledSession = nil;
    state->disabledInput = nil;
    state->disabledPort = nil;
}

BOOL SGPreviewCaptureManagesConnection(AVCaptureConnection *connection) {
    return SGPreviewIsReady() && connection.videoPreviewLayer != nil;
}

BOOL SGPreviewCaptureAllowsConnection(BOOL managed) {
    return !managed || !SGPreviewProtected();
}

static void SGPreviewWriteEnabled(AVCaptureConnection *connection, BOOL enabled) {
    void (*original)(AVCaptureConnection *, SEL, BOOL) =
        (void *)atomic_load_explicit(&SGPreviewSetEnabledPredecessor, memory_order_acquire);
    SGCaptureOriginalDepth++;
    @try { original(connection, @selector(setEnabled:), enabled); }
    @finally { SGCaptureOriginalDepth--; }
}

static SGPreviewConnectionState *SGPreviewConnectionStateFor(AVCaptureConnection *connection) {
    SGPreviewConnectionState *state = objc_getAssociatedObject(connection, &SGPreviewEnabledKey);
    if (state) return state;
    BOOL enabled = connection.enabled;
    @synchronized (connection) {
        state = objc_getAssociatedObject(connection, &SGPreviewEnabledKey);
        if (!state) {
            state = [SGPreviewConnectionState new];
            state->requestedEnabled = enabled;
            objc_setAssociatedObject(connection, &SGPreviewEnabledKey, state, OBJC_ASSOCIATION_RETAIN);
        }
    }
    return state;
}

static void SGPreviewRefreshConnection(AVCaptureConnection *connection) {
    if (!connection) return;
    SGPreviewConnectionState *state = objc_getAssociatedObject(connection, &SGPreviewEnabledKey);
    if (!state && SGPreviewProtected()) state = SGPreviewConnectionStateFor(connection);
    if (!state) return;
    for (;;) {
        BOOL protected = SGPreviewProtected();
        BOOL enabled;
        NSUInteger revision;
        @synchronized (state) {
            enabled = !protected && state->requestedEnabled;
            revision = state->revision;
        }
        if (connection.enabled != enabled) SGPreviewWriteEnabled(connection, enabled);
        // AVFoundation can rebuild its graph in the setter. Reconcile an
        // overlapping application write or policy change without holding a lock
        // while calling into the framework.
        @synchronized (state) {
            if (revision == state->revision && protected == SGPreviewProtected()) return;
        }
    }
}

void SGPreviewCapturePrepareConnection(AVCaptureConnection *connection) {
    SGPreviewRefreshConnection(connection);
}

void SGPreviewCaptureWillIsolateInput(AVCaptureSession *session, AVCaptureInput *input) {
    if (!SGPreviewIsReady() || !SGPreviewSessionConnections) return;
    NSArray *connections = ((NSArray *(*)(id, SEL))objc_msgSend)(session, SGPreviewSessionConnections);
    NSArray *ports = input.ports;
    for (AVCaptureConnection *connection in connections) {
        AVCaptureVideoPreviewLayer *layer = connection.videoPreviewLayer;
        if (!layer) continue;
        AVCaptureInputPort *port = connection.inputPorts.firstObject;
        if (![ports containsObject:port]) continue;
        SGPreviewState *layerState = objc_getAssociatedObject(layer, &SGPreviewStateKey);
        if (!layerState) continue;
        SGPreviewConnectionState *state = SGPreviewConnectionStateFor(connection);
        BOOL disabled;
        @synchronized (state) { disabled = !state->requestedEnabled; }
        @synchronized (layerState) {
            layerState->disabledSession = disabled ? session : nil;
            layerState->disabledInput = disabled ? input : nil;
            layerState->disabledPort = disabled ? port : nil;
        }
    }
}

void SGPreviewCaptureDidRemoveInput(AVCaptureSession *session, AVCaptureInput *input) {
    if (!SGPreviewIsReady()) return;
    NSArray<SGPreviewState *> *states;
    @synchronized (SGPreviewLayers) { states = SGPreviewLayers.allObjects; }
    for (SGPreviewState *state in states) {
        @synchronized (state) {
            if (state->disabledSession == session && state->disabledInput == input)
                SGPreviewClearDisabledConnection(state);
            if (state->pendingAttachment && state->pendingAttachment->session == session &&
                state->pendingAttachment->input == input) state->pendingAttachment = nil;
        }
    }
}

void SGPreviewCaptureDidRemoveConnection(AVCaptureSession *session,
    AVCaptureVideoPreviewLayer *layer, AVCaptureInputPort *port) {
    SGPreviewState *state = objc_getAssociatedObject(layer, &SGPreviewStateKey);
    if (!state) return;
    @synchronized (state) {
        if (state->disabledSession == session && state->disabledPort == port)
            SGPreviewClearDisabledConnection(state);
        if (state->pendingAttachment && state->pendingAttachment->session == session &&
            state->pendingAttachment->port == port) state->pendingAttachment = nil;
    }
}

static void SGPreviewSetEnabled(AVCaptureConnection *connection, SEL selector, BOOL enabled) {
    AVCaptureVideoPreviewLayer *layer = SGPreviewIsReady() ? connection.videoPreviewLayer : nil;
    if (layer) {
        SGPreviewConnectionState *state = SGPreviewConnectionStateFor(connection);
        @synchronized (state) {
            state->requestedEnabled = enabled;
            state->revision++;
        }
        SGPreviewState *layerState = objc_getAssociatedObject(layer, &SGPreviewStateKey);
        if (layerState && layer.connection == connection) {
            @synchronized (layerState) { SGPreviewClearDisabledConnection(layerState); }
        }
        SGPreviewRefreshConnection(connection);
        return;
    }
    void (*original)(AVCaptureConnection *, SEL, BOOL) =
        (void *)atomic_load_explicit(&SGPreviewSetEnabledPredecessor, memory_order_acquire);
    original(connection, selector, enabled);
}

static id SGPreviewInitConnection(id __attribute__((ns_consumed)) self, SEL selector,
    AVCaptureInputPort *port, AVCaptureVideoPreviewLayer *layer) __attribute__((ns_returns_retained));
static id SGPreviewInitConnection(id __attribute__((ns_consumed)) self, SEL selector,
    AVCaptureInputPort *port, AVCaptureVideoPreviewLayer *layer) {
    SGPreviewConnectionInitializer original =
        (SGPreviewConnectionInitializer)atomic_load_explicit(&SGPreviewConnectionInitPredecessor, memory_order_acquire);
    AVCaptureConnection *connection = original(self, selector, port, layer);
    // The inspected auto-connection paths use this public initializer before
    // registering the connection with their session.
    if (SGPreviewIsReady() && layer && connection) {
        SGPreviewState *state = objc_getAssociatedObject(layer, &SGPreviewStateKey);
        if (state) {
            AVCaptureSession *session = layer.session;
            BOOL disabled;
            @synchronized (state) { disabled = state->disabledSession == session && state->disabledPort == port; }
            if (disabled) {
                SGPreviewConnectionState *connectionState = SGPreviewConnectionStateFor(connection);
                @synchronized (connectionState) {
                    connectionState->requestedEnabled = NO;
                    connectionState->revision++;
                }
            }
        }
        SGPreviewRefreshConnection(connection);
    }
    return connection;
}

static void SGPreviewRender(SGPreviewState *state) {
    AVCaptureVideoPreviewLayer *layer = state.layer;
    if (!layer) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (layer.session && SGPreviewProtected()) {
        CALayer *black = state.blackLayer;
        if (!black) {
            black = [CALayer layer];
            black.backgroundColor = UIColor.blackColor.CGColor;
            black.opaque = YES;
            // The framework can keep a last frame in its render sublayer.
            black.zPosition = 1;
            state.blackLayer = black;
        }
        black.frame = layer.bounds;
        if (black.superlayer != layer) [layer addSublayer:black];
    } else if (state.blackLayer) {
        [state.blackLayer removeFromSuperlayer];
        state.blackLayer = nil;
    }
    [CATransaction commit];
}

static void SGPreviewUpdateAppearance(SGPreviewState *state) {
    if (!state || (!state.blackLayer && !SGPreviewProtected())) return;
    if (NSThread.isMainThread && !SGCaptureOriginalDepth) SGPreviewRender(state);
    else dispatch_async(dispatch_get_main_queue(), ^{ SGPreviewRender(state); });
}

static void SGPreviewSetGeometry(AVCaptureVideoPreviewLayer *layer, SEL selector, CGRect rectangle) {
    _Atomic(IMP) *slot = selector == @selector(setBounds:) ? &SGPreviewSetBoundsPredecessor : &SGPreviewSetFramePredecessor;
    void (*original)(AVCaptureVideoPreviewLayer *, SEL, CGRect) =
        (void *)atomic_load_explicit(slot, memory_order_acquire);
    original(layer, selector, rectangle);
    if (SGPreviewIsReady())
        SGPreviewUpdateAppearance(objc_getAssociatedObject(layer, &SGPreviewStateKey));
}

static SGPreviewState *SGPreviewStateForLayer(AVCaptureVideoPreviewLayer *layer, BOOL create) {
    SGPreviewState *state = objc_getAssociatedObject(layer, &SGPreviewStateKey);
    if (!state && create) {
        @synchronized (SGPreviewLayers) {
            state = objc_getAssociatedObject(layer, &SGPreviewStateKey);
            if (!state) {
                state = [SGPreviewState new];
                state.layer = layer;
                objc_setAssociatedObject(layer, &SGPreviewStateKey, state, OBJC_ASSOCIATION_RETAIN);
                [SGPreviewLayers addObject:state];
            }
        }
    }
    return state;
}

static void SGPreviewTrack(AVCaptureVideoPreviewLayer *layer) {
    if (!layer) return;
    AVCaptureSession *session = layer.session;
    SGPreviewState *state = SGPreviewStateForLayer(layer, session != nil);
    if (state) {
        @synchronized (state) {
            if (state->disabledSession != session) SGPreviewClearDisabledConnection(state);
        }
    }
    SGPreviewRefreshConnection(layer.connection);
    SGPreviewUpdateAppearance(state);
}

// Check the actual graph while reading the native inputs. The public graph
// exposed to the app can include camera inputs held back by the capture hook.
static BOOL SGPreviewNeedsUnconnectedAttach(AVCaptureSession *session, BOOL trackRecovery,
                                             SGPreviewAttachment **attachment) {
    if (!session || !SGPreviewProtected()) return NO;
    BOOL canRecover = trackRecovery && object_getClass(session) == AVCaptureSession.class;
    AVCaptureInput *chosenInput = nil;
    AVCaptureInputPort *chosenPort = nil;
    for (AVCaptureInput *input in session.inputs) {
        for (AVCaptureInputPort *port in input.ports) {
            if (![port.mediaType isEqual:AVMediaTypeVideo]) continue;
            if (!canRecover || chosenPort) return SGPreviewProtected();
            chosenInput = input;
            chosenPort = port;
        }
    }
    BOOL eligible = chosenPort.enabled && chosenPort.input == chosenInput;
    if (!chosenPort || !SGPreviewProtected()) return NO;
    if (eligible) {
        SGPreviewAttachment *request = [SGPreviewAttachment new];
        request->session = session;
        request->input = chosenInput;
        request->port = chosenPort;
        *attachment = request;
    }
    return YES;
}

static void SGPreviewStageAttachment(SGPreviewState *state, NSUInteger revision, SGPreviewAttachment *request) {
    @synchronized (state) {
        if (state->attachmentRevision == revision) state->pendingAttachment = request;
    }
}

static void SGPreviewFinishAttachment(AVCaptureVideoPreviewLayer *layer, SGPreviewState *state,
                                       SGPreviewAttachment *request) {
    AVCaptureSession *session = request->session;
    BOOL associated = session && state.layer == layer && SGPreviewUsesBaseAttachmentMethods(layer) &&
        layer.session == session && !layer.connection;
    @synchronized (state) {
        if (state->pendingAttachment != request) return;
        if (!associated) {
            state->pendingAttachment = nil;
            return;
        }
        request->associated = YES;
    }
    // The rule notification may already have run while the App was attaching.
    if (!SGPreviewProtected()) SGCaptureSchedulePreviewRestore(session);
}

static BOOL SGPreviewIsInitializerForwarding(AVCaptureVideoPreviewLayer *layer, AVCaptureSession *session,
                                              const void *caller) {
    SGPreviewInitialization *initializing = SGPreviewInitializing;
    if (!initializing || initializing->forwarded || initializing->layer != (__bridge const void *)layer ||
        initializing->session != (__bridge const void *)session) return NO;
    Dl_info info = {0};
    const char *image = class_getImageName(AVCaptureVideoPreviewLayer.class);
    if (!image || !dladdr(caller, &info) || !info.dli_fname || strcmp(info.dli_fname, image) || layer.session)
        return NO;
    initializing->forwarded = YES;
    return YES;
}

static void SGPreviewSetSession(AVCaptureVideoPreviewLayer *layer, SEL selector, AVCaptureSession *session) {
    BOOL manual = selector == @selector(setSessionWithNoConnection:);
    // The native unconnected initializer forwards its own association once.
    BOOL forwarding = manual && SGPreviewIsInitializerForwarding(layer, session, __builtin_return_address(0));
    BOOL ready = SGPreviewIsReady();
    BOOL recoveryReady = ready && SGPreviewRecoveryReady;
    BOOL trackRecovery = recoveryReady && !manual && session && SGPreviewUsesBaseAttachmentMethods(layer);
    SGPreviewState *state = recoveryReady ? SGPreviewStateForLayer(layer, NO) : nil;
    BOOL changed = !forwarding && (state || trackRecovery) && (manual || layer.session != session);
    if (!state && changed) state = SGPreviewStateForLayer(layer, YES);
    NSUInteger revision = 0;
    if (changed) {
        @synchronized (state) {
            revision = ++state->attachmentRevision;
            state->pendingAttachment = nil;
        }
    }
    SGPreviewAttachment *request = nil;
    BOOL completed = NO;
    SGCaptureOriginalDepth++;
    @try {
        if (manual || (ready && SGPreviewNeedsUnconnectedAttach(session, trackRecovery && changed, &request))) {
            if (request) SGPreviewStageAttachment(state, revision, request);
            void (*original)(AVCaptureVideoPreviewLayer *, SEL, AVCaptureSession *) =
                (void *)atomic_load_explicit(&SGPreviewSetUnconnectedPredecessor, memory_order_acquire);
            original(layer, @selector(setSessionWithNoConnection:), session);
        } else {
            void (*original)(AVCaptureVideoPreviewLayer *, SEL, AVCaptureSession *) =
                (void *)atomic_load_explicit(&SGPreviewSetSessionPredecessor, memory_order_acquire);
            original(layer, selector, session);
        }
        completed = YES;
    } @finally {
        SGCaptureOriginalDepth--;
        if (!completed && request) SGPreviewFinishAttachment(nil, state, request);
    }
    if (ready) SGPreviewTrack(layer);
    if (request) SGPreviewFinishAttachment(layer, state, request);
}

static id SGPreviewInitWithSession(id __attribute__((ns_consumed)) self, SEL selector,
    AVCaptureSession *session) __attribute__((ns_returns_retained));
static id SGPreviewInitWithSession(id __attribute__((ns_consumed)) self, SEL selector, AVCaptureSession *session) {
    BOOL manual = selector == @selector(initWithSessionWithNoConnection:);
    AVCaptureVideoPreviewLayer *layer;
    SGPreviewState *state = nil;
    SGPreviewAttachment *request = nil;
    BOOL ready = SGPreviewIsReady();
    BOOL trackRecovery = ready && SGPreviewRecoveryReady && SGPreviewUsesBaseAttachmentMethods(self);
    NSUInteger revision = 0;
    BOOL completed = NO;
    SGPreviewInitialization initialization = {(__bridge const void *)self, (__bridge const void *)session, NO};
    SGPreviewInitialization *previous = SGPreviewInitializing;
    SGCaptureOriginalDepth++;
    @try {
        if (manual || (ready && SGPreviewNeedsUnconnectedAttach(session, trackRecovery, &request))) {
            if (request) {
                state = SGPreviewStateForLayer(self, YES);
                @synchronized (state) { revision = state->attachmentRevision; }
                SGPreviewStageAttachment(state, revision, request);
                SGPreviewInitializing = &initialization;
            }
            SGPreviewInitializer original =
                (SGPreviewInitializer)atomic_load_explicit(&SGPreviewInitUnconnectedPredecessor, memory_order_acquire);
            layer = original(self, @selector(initWithSessionWithNoConnection:), session);
        } else {
            SGPreviewInitializer original =
                (SGPreviewInitializer)atomic_load_explicit(&SGPreviewInitPredecessor, memory_order_acquire);
            layer = original(self, selector, session);
        }
        completed = YES;
    } @finally {
        SGPreviewInitializing = previous;
        SGCaptureOriginalDepth--;
        if (!completed && request) SGPreviewFinishAttachment(nil, state, request);
    }
    if (ready) SGPreviewTrack(layer);
    if (request) SGPreviewFinishAttachment(layer, state, request);
    return layer;
}

static BOOL SGPreviewCanRestoreAttachment(AVCaptureSession *session, AVCaptureVideoPreviewLayer *layer,
                                          AVCaptureInput *input, AVCaptureInputPort *port) {
    if (!SGPreviewUsesBaseAttachmentMethods(layer) || layer.session != session ||
        layer.connection || !input || !port) return NO;
    NSArray<AVCaptureInput *> *inputs;
    BOOL running;
    SGCaptureOriginalDepth++;
    @try {
        running = session.isRunning;
        inputs = session.inputs;
    }
    @finally { SGCaptureOriginalDepth--; }
    if (running || [inputs indexOfObjectIdenticalTo:input] == NSNotFound) return NO;
    for (AVCaptureInput *current in inputs)
        for (AVCaptureInputPort *endpoint in current.ports)
            if (endpoint != port && [endpoint.mediaType isEqual:AVMediaTypeVideo]) return NO;
    return [input.ports indexOfObjectIdenticalTo:port] != NSNotFound && port.input == input && port.enabled &&
        [port.mediaType isEqual:AVMediaTypeVideo] && layer.session == session && !layer.connection && !SGPreviewProtected();
}

void SGPreviewCaptureRestorePending(AVCaptureSession *session) {
    if (!session || !SGPreviewIsReady() || !SGPreviewRecoveryReady || SGPreviewProtected()) return;
    NSArray<SGPreviewState *> *states;
    @synchronized (SGPreviewLayers) { states = SGPreviewLayers.allObjects; }
    for (SGPreviewState *state in states) {
        SGPreviewAttachment *request;
        @synchronized (state) {
            request = state->pendingAttachment;
            if (!request || !request->associated || request->session != session || request->registering) continue;
        }
        AVCaptureVideoPreviewLayer *layer = state.layer;
        if (layer.connection || layer.session != session || !request->port) {
            @synchronized (state) {
                if (state->pendingAttachment == request) state->pendingAttachment = nil;
            }
            continue;
        }
        AVCaptureInput *input = request->input;
        AVCaptureInputPort *port = request->port;
        if (!SGPreviewCanRestoreAttachment(session, layer, input, port)) continue;
        AVCaptureConnection *connection = [[AVCaptureConnection alloc] initWithInputPort:port videoPreviewLayer:layer];
        if (!connection || ![session canAddConnection:connection] ||
            !SGPreviewCanRestoreAttachment(session, layer, input, port)) continue;
        @synchronized (state) {
            if (state->pendingAttachment != request || request->registering) continue;
            request->registering = YES;
        }
        @try {
            // Use the existing App entry point so it rechecks the live rule before native add.
            [session addConnection:connection];
        } @catch (NSException *exception) {
            // An App graph change can invalidate the native canAdd result before add.
            if (![exception.name isEqual:NSInvalidArgumentException] || layer.connection == connection) @throw;
        } @finally {
            BOOL protectedAndUnconnected = SGPreviewProtected() && !layer.connection && layer.session == session;
            @synchronized (state) {
                if (state->pendingAttachment == request && !protectedAndUnconnected) state->pendingAttachment = nil;
                request->registering = NO;
            }
        }
        if (layer.connection == connection && SGPreviewProtected()) SGPreviewRefreshConnection(connection);
    }
}

void SGPreviewCapturePolicyChanged(void) {
    if (!SGPreviewIsReady()) return;
    NSArray<SGPreviewState *> *states;
    @synchronized (SGPreviewLayers) { states = SGPreviewLayers.allObjects; }
    for (SGPreviewState *state in states) {
        SGPreviewUpdateAppearance(state);
        SGPreviewRefreshConnection(state.layer.connection);
    }
}

static BOOL SGPreviewInstallHook(Class cls, SEL selector, IMP replacement, _Atomic(IMP) *predecessor) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;
    IMP current = method_getImplementation(method);
    if (!current || current == replacement) return NO;
    // The backend can publish the replacement before returning its predecessor.
    atomic_store_explicit(predecessor, current, memory_order_release);
    IMP original = NULL;
    if (!SGInstallInstanceHook(cls, selector, replacement, &original)) return NO;
    atomic_store_explicit(predecessor, original, memory_order_release);
    return YES;
}

void SGInstallPreviewCaptureHooks(BOOL isolatedGraph,
    BOOL (*matchesMethod)(Class, SEL, const char *, NSUInteger, const char **)) {
    Class layer = NSClassFromString(@"AVCaptureVideoPreviewLayer");
    Class connection = NSClassFromString(@"AVCaptureConnection");
    Class session = NSClassFromString(@"AVCaptureSession");
    const char *object[] = {@encode(id)};
    const char *pair[] = {@encode(id), @encode(id)};
    const char *bounds[] = {@encode(CGRect)};
    const char *enabled[] = {@encode(BOOL)};
    SEL sessionConnections = sel_registerName("connections");
    if (matchesMethod(session, sessionConnections, @encode(id), 0, NULL))
        SGPreviewSessionConnections = sessionConnections;
    BOOL ready = isolatedGraph &&
        matchesMethod(layer, @selector(initWithSession:), @encode(id), 1, object) &&
        matchesMethod(layer, @selector(initWithSessionWithNoConnection:), @encode(id), 1, object) &&
        matchesMethod(layer, @selector(setSession:), @encode(void), 1, object) &&
        matchesMethod(layer, @selector(setSessionWithNoConnection:), @encode(void), 1, object) &&
        matchesMethod(layer, @selector(session), @encode(id), 0, NULL) &&
        matchesMethod(layer, @selector(connection), @encode(id), 0, NULL) &&
        matchesMethod(layer, @selector(setBounds:), @encode(void), 1, bounds) &&
        matchesMethod(layer, @selector(setFrame:), @encode(void), 1, bounds) &&
        matchesMethod(connection, @selector(initWithInputPort:videoPreviewLayer:), @encode(id), 2, pair) &&
        matchesMethod(connection, @selector(videoPreviewLayer), @encode(id), 0, NULL) &&
        matchesMethod(connection, @selector(inputPorts), @encode(id), 0, NULL) &&
        matchesMethod(connection, @selector(isEnabled), @encode(BOOL), 0, NULL) &&
        matchesMethod(connection, @selector(setEnabled:), @encode(void), 1, enabled);
    if (ready) {
        SGPreviewLayers = [NSHashTable weakObjectsHashTable];
#define SG_PREVIEW_HOOK(cls, sel, replacement, predecessor) \
        ready &= SGPreviewInstallHook(cls, @selector(sel), (IMP)replacement, &predecessor)
        SG_PREVIEW_HOOK(connection, setEnabled:, SGPreviewSetEnabled, SGPreviewSetEnabledPredecessor);
        SG_PREVIEW_HOOK(connection, initWithInputPort:videoPreviewLayer:, SGPreviewInitConnection, SGPreviewConnectionInitPredecessor);
        SG_PREVIEW_HOOK(layer, setSession:, SGPreviewSetSession, SGPreviewSetSessionPredecessor);
        SG_PREVIEW_HOOK(layer, setSessionWithNoConnection:, SGPreviewSetSession, SGPreviewSetUnconnectedPredecessor);
        SG_PREVIEW_HOOK(layer, initWithSession:, SGPreviewInitWithSession, SGPreviewInitPredecessor);
        SG_PREVIEW_HOOK(layer, initWithSessionWithNoConnection:, SGPreviewInitWithSession, SGPreviewInitUnconnectedPredecessor);
        SG_PREVIEW_HOOK(layer, setBounds:, SGPreviewSetGeometry, SGPreviewSetBoundsPredecessor);
        SG_PREVIEW_HOOK(layer, setFrame:, SGPreviewSetGeometry, SGPreviewSetFramePredecessor);
#undef SG_PREVIEW_HOOK
        SGPreviewRecoveryReady = ready && SGPreviewSessionConnections &&
            matchesMethod(NSClassFromString(@"AVCaptureInput"), @selector(ports), @encode(id), 0, NULL) &&
            matchesMethod(NSClassFromString(@"AVCaptureInputPort"), @selector(input), @encode(id), 0, NULL) &&
            matchesMethod(NSClassFromString(@"AVCaptureInputPort"), @selector(mediaType), @encode(id), 0, NULL) &&
            matchesMethod(NSClassFromString(@"AVCaptureInputPort"), @selector(isEnabled), @encode(BOOL), 0, NULL);
        atomic_store_explicit(&SGPreviewReady, ready, memory_order_release);
    }
    SGRegisterModule(@"capturePreview", ready ? @"partial" : @"unsupported", ready ? @[
        @"AVCaptureVideoPreviewLayer uses a blank presentation and disables camera connections while protected"
    ] : @[@"Preview layer, connection ABI, or input isolation is not available"]);
}
