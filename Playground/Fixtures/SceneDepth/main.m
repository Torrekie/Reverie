// Standalone LiveContainer guest. Record frame readers without modifying
// ARKit. For plane events install the product methods on guest subclasses only.
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <ARKit/ARKit.h>
#include <unistd.h>
#define REVERIE_SENSOR_MODULE 1
#import "../../../Tweak/SGAR.m"

#define L(key) NSLocalizedString((key), nil)

@interface RVPlaneSession : ARSession {
@public
    atomic_uint incomingPlanes;
    atomic_bool otherInput;
    atomic_uint inAddReads, mainReads, workerReads;
    __weak ARAnchor *firstPlane;
    NSUUID *firstIdentifier;
    BOOL knownPlane;
}
@end
@implementation RVPlaneSession
@end

@interface RVPlaneReader : NSObject <ARSessionDelegate>
@property(nonatomic, weak) id<ARSessionDelegate> owner;
@property(nonatomic, weak) ARSession *session;
@property(nonatomic, strong) NSUUID *marker;
@property(nonatomic) NSUInteger planes, markers, empty;
@property(nonatomic) BOOL nativeSend, samePlane, sameIdentifier, bound, localRead;
@end
@interface RVProtectedPlaneReader : RVPlaneReader
@end

static _Atomic(SGMode) mode;
static atomic_uint matchedAdds;
static SGMode cameraMode(NSString *module) {
    // The delegate check runs without frame readers and implements only
    // didAddAnchors: among the three events. Its mode query follows the
    // product's native read-and-send match and precedes array filtering.
    SGMode value = mode;
    if (value == SGModeSpoof) matchedAdds++;
    return value;
}

static void (*nativeAdd)(ARSession *, SEL, NSArray *);
static void countAdd(RVPlaneSession *session, SEL selector, NSArray *anchors) {
    unsigned planes = 0;
    for (ARAnchor *item in anchors) {
        if (![item isKindOfClass:ARPlaneAnchor.class]) continue;
        planes++;
        @synchronized (session) {
            if (!session->firstIdentifier) {
                session->firstPlane = item;
                session->firstIdentifier = item.identifier;
                session->knownPlane = SGARIsDetectionAnchor(item);
            }
        }
    }
    if (!planes || planes != anchors.count) session->otherInput = true;
    session->incomingPlanes += planes;
    nativeAdd(session, selector, anchors);
}

static id (*nativeDelegate)(ARSession *, SEL);
static id countDelegate(RVPlaneSession *session, SEL selector) {
    id result = nativeDelegate(session, selector);
    if (result && session->incomingPlanes) {
        const SGARSyncAnchorEvent *scope = SGARSyncAnchorScope;
        if (scope && scope->session == session && scope->callback == @selector(session:didAddAnchors:))
            session->inAddReads++;
        if (pthread_main_np()) session->mainReads++;
        else session->workerReads++;
    }
    return result;
}

static BOOL recordMethod(Class cls, SEL selector, IMP replacement, IMP *previous) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;
    *previous = method_getImplementation(method);
    if (cls == ARSession.class) {
        if (replacement == (IMP)SGARObserveAddedAnchors) {
            nativeAdd = (void *)*previous;
            *previous = (IMP)countAdd;
        } else if (replacement == (IMP)SGARSessionAnchorDelegate) {
            nativeDelegate = (void *)*previous;
            *previous = (IMP)countDelegate;
        }
        return class_addMethod(RVPlaneSession.class, selector, replacement, method_getTypeEncoding(method));
    }
    if (cls == RVProtectedPlaneReader.class && selector == @selector(session:didAddAnchors:))
        return class_addMethod(cls, selector, replacement, method_getTypeEncoding(method));
    if (cls != ARFrame.class && cls != ARDepthData.class) return NO;
    return YES;
}

static void ignoreStatus(NSString *module, NSString *state, NSArray *entries) {}
SGHostInterface SGHost = {.mode = cameraMode, .instanceHook = recordMethod, .registerModule = ignoreStatus};

static BOOL preparePlaneCallbacks(void) {
    static dispatch_once_t once;
    static BOOL available;
    dispatch_once(&once, ^{
        SGARStatusLock = [NSObject new];
        SGARHookEntries = [NSMutableArray array];
        available = SGARConnectTypedAnchorDelegates() && (atomic_load(&SGARTypedAnchorEvents) & 1);
    });
    return available;
}

static NSString *processKind(void) {
    int (*status)(pid_t, unsigned int, void *, size_t) = dlsym(RTLD_DEFAULT, "csops");
    uint32_t flags = 0;
    if (!status || status(0, 0, &flags, sizeof(flags))) return L(@"Signing status unavailable");
    if (flags & 0x04000000) return L(@"Platform process");
    return getuid() == 501 && geteuid() == 501 ? L(@"Mobile process without platform status") : L(@"Other user");
}

static BOOL pairedKeys;

// Include both owners so a split framework can be distinguished from an
// inherited getter. No session is needed for this part.
static NSString *unavailable(NSString *reason, Class cls, SEL first, SEL second) {
    NSMutableString *message = [reason mutableCopy];
    NSArray *owners = cls == ARSession.class ? @[cls] : @[ARFrame.class, ARDepthData.class];
    for (Class owner in owners) {
        const char *path = class_getImageName(owner);
        [message appendFormat:@"\n\n%@ < %@\n%@", NSStringFromClass(owner),
            NSStringFromClass(class_getSuperclass(owner)), path ? @(path) : @"?"];
    }
    for (NSString *name in @[NSStringFromSelector(first), NSStringFromSelector(second)]) {
        Method method = class_getInstanceMethod(cls, NSSelectorFromString(name));
        Dl_info info = {0};
        NSString *image = method && SGARMethodImage(method, &info) && info.dli_fname ? @(info.dli_fname) : @"?";
        [message appendFormat:@"\n\n%@  %@\n%@", name, method ? @(method_getTypeEncoding(method)) : @"?", image];
    }
    return message;
}

static NSString *prepareReadings(void) {
    Class frame = ARFrame.class;
    if (!SGAROwnSystemImplementation(frame, @selector(sceneDepth), "@16@0:8") ||
        !SGAROwnSystemImplementation(frame, @selector(smoothedSceneDepth), "@16@0:8"))
        return unavailable(L(@"The frame getters could not be verified."), frame, @selector(sceneDepth), @selector(smoothedSceneDepth));
    if (!SGARConnectRetainedSceneDepth(frame, ARDepthData.class))
        return unavailable(L(@"The depth and confidence map readers could not be verified."),
            ARDepthData.class, @selector(depthMap), @selector(confidenceMap));
    SGARSceneDepthSourceVerified = SGARSmoothedSceneDepthSourceVerified = YES;
    if (!SGARConnectPublished(frame, @selector(sceneDepth), @encode(id), 0, NULL,
            (IMP)SGARSceneDepth, &SGARSceneDepthOriginal) ||
        !SGARConnectPublished(frame, @selector(smoothedSceneDepth), @encode(id), 0, NULL,
            (IMP)SGARSmoothedSceneDepth, &SGARSmoothedSceneDepthOriginal))
        return L(@"The frame getters could not be verified.");
    SGARSceneDepthKeys keys = SGARResolveSceneDepthKeys(frame);
    pairedKeys = keys.scene && keys.smoothed && SGARConnectSceneDepthKeys(frame, keys, YES);
    SGARConnectFrameAnchors(frame, SGARResolveDetectionAnchors());
    return nil;
}

// Only the existence of a usable native sample and the all-NaN result leave this function.
static BOOL checkMap(CVPixelBufferRef map, BOOL blank) {
    if (!map || CVPixelBufferGetPixelFormatType(map) != kCVPixelFormatType_DepthFloat32 ||
        CVPixelBufferIsPlanar(map)) return NO;
    size_t width = CVPixelBufferGetWidth(map), height = CVPixelBufferGetHeight(map);
    if (!width || !height || (blank && (width != 16 || height != 16)) ||
        CVPixelBufferLockBaseAddress(map, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return NO;
    BOOL valid = NO, allMissing = YES;
    const uint8_t *base = CVPixelBufferGetBaseAddress(map);
    for (size_t y = 0; y < height; y++) {
        const float *row = (const float *)(base + y * CVPixelBufferGetBytesPerRow(map));
        for (size_t x = 0; x < width; x++) {
            if (isfinite(row[x]) && row[x] > 0) valid = YES;
            if (!isnan(row[x])) allMissing = NO;
        }
    }
    CVPixelBufferUnlockBaseAddress(map, kCVPixelBufferLock_ReadOnly);
    return blank ? allMissing : valid;
}

static ARDepthData *readDepth(ARFrame *frame, BOOL smooth, BOOL key) {
    if (key) return SGARFrameValueForKey(frame, @selector(valueForKey:),
        smooth ? @"_smoothedSceneDepth" : @"_sceneDepth");
    return smooth ? SGARSmoothedSceneDepth(frame, @selector(smoothedSceneDepth)) :
                    SGARSceneDepth(frame, @selector(sceneDepth));
}

static NSString *match(BOOL ok) { return ok ? L(@"Pass") : L(@"Mismatch"); }

static NSString *compareDepth(ARFrame *frame, ARDepthData *original, BOOL smooth) {
    if (object_getClass(original) != SGARSceneDepthClass) return L(@"Different depth class");
    CVPixelBufferRef map = original.depthMap, confidence = original.confidenceMap;
    // When KVC is available, check the held object's protection before any
    // public reader can register the source on the same object.
    ARDepthData *held = readDepth(frame, smooth, pairedKeys);
    if (held != original || SGARSceneDepthMap(held, @selector(depthMap)) != map ||
        SGARSceneConfidenceMap(held, @selector(confidenceMap)) != confidence)
        return L(@"Native reading mismatch");

    BOOL hidden, masked, restored;
    mode = SGModeSpoof;
    @try {
        masked = checkMap(SGARSceneDepthMap(held, @selector(depthMap)), YES) &&
            !SGARSceneConfidenceMap(held, @selector(confidenceMap));
        hidden = !readDepth(frame, smooth, NO) && (!pairedKeys || !readDepth(frame, smooth, YES));
    } @finally {
        mode = SGModeNative;
    }
    restored = readDepth(frame, smooth, NO) == original && (!pairedKeys || readDepth(frame, smooth, YES) == original) &&
        SGARSceneDepthMap(held, @selector(depthMap)) == map &&
        SGARSceneConfidenceMap(held, @selector(confidenceMap)) == confidence && checkMap(map, NO);
    return [NSString stringWithFormat:L(@"Frame  %@\nSaved maps  %@\nRestored  %@"), match(hidden), match(masked), match(restored)];
}

static BOOL hasMarker(NSArray<ARAnchor *> *anchors, NSUUID *marker) {
    for (ARAnchor *anchor in anchors) if ([anchor.identifier isEqual:marker]) return YES;
    return NO;
}

static BOOL hasPlane(NSArray<ARAnchor *> *anchors) {
    for (ARAnchor *anchor in anchors) if ([anchor isKindOfClass:ARPlaneAnchor.class]) return YES;
    return NO;
}

@implementation RVPlaneReader
- (void)session:(ARSession *)session didAddAnchors:(NSArray<ARAnchor *> *)anchors {
    if (session != self.session) return;
    if (!anchors.count) self.empty++;
    for (ARAnchor *anchor in anchors) {
        if ([anchor isKindOfClass:ARPlaneAnchor.class]) {
            if (!self.planes) {
                const void *site = SGARAnchorCaller(__builtin_return_address(0));
                self.nativeSend = SGARAnchorNativeCaller(site) && SGARAnchorFunction(site).begin;
                if ([session isKindOfClass:RVPlaneSession.class]) {
                    RVPlaneSession *source = (RVPlaneSession *)session;
                    @synchronized (session) {
                        self.samePlane = source->firstPlane == anchor;
                        self.sameIdentifier = [source->firstIdentifier isEqual:anchor.identifier];
                    }
                    SGARAnchorReadContext *read = (__bridge id)pthread_getspecific(SGARAnchorReadKey);
                    self.localRead = read.session == session && read.target == self;
                    NSMapTable<id, SGARAnchorInput *> *pending = objc_getAssociatedObject(session, &SGARAnchorInputKeys[0]);
                    @synchronized (pending) {
                        self.bound = [pending objectForKey:anchor].delegate == self;
                    }
                }
            }
            self.planes++;
        }
        if ([anchor.identifier isEqual:self.marker]) self.markers++;
    }
}
- (void)session:(ARSession *)session didUpdateFrame:(ARFrame *)frame {
    [self.owner session:session didUpdateFrame:frame];
}
- (void)session:(ARSession *)session didFailWithError:(NSError *)error {
    [self.owner session:session didFailWithError:error];
}
@end
@implementation RVProtectedPlaneReader
@end

// Compare the native sender with the actual product path using a single
// app marker. No tracking configuration runs and no camera access is requested.
typedef struct {
    const void *address;
    SGFunctionRange function;
    const char *path;
} RVSendSite;

static RVSendSite sendSite(const void *pc) {
    RVSendSite site = {.address = SGARAnchorCaller(pc)};
    Dl_info image = {0};
    if (site.address && dladdr(site.address, &image)) {
        site.path = image.dli_fname;
        SGResolveContainingFunctionRange(image.dli_fbase, site.address, &site.function);
    }
    return site;
}

static NSString *siteLabel(RVSendSite site) {
    if (!site.address) return @"—";
    NSString *image = site.path ? @(site.path).lastPathComponent : @"?";
    return [NSString stringWithFormat:L(@"%@  range %d"), image, !!site.function.begin];
}

@interface RVSourceReader : RVPlaneReader {
@public
    NSArray *_input;
    RVSendSite _read, _send;
    unsigned _total;
    BOOL _synchronous, _sameArray, _sameItem, _sameThread;
}
@end

@interface RVSourceSession : ARSession {
@public
    unsigned _reads;
    const void *_lastRead;
    pthread_t _readThread;
}
@end
static _Thread_local RVSourceSession *__unsafe_unretained submitting;
@implementation RVSourceSession
- (id<ARSessionDelegate>)delegate {
    id<ARSessionDelegate> target = [super delegate];
    if ([target isKindOfClass:RVSourceReader.class]) {
        @synchronized (self) {
            _reads++;
            _lastRead = __builtin_return_address(0);
            _readThread = pthread_self();
        }
    }
    return target;
}
@end

@implementation RVSourceReader
- (void)session:(ARSession *)session didAddAnchors:(NSArray<ARAnchor *> *)anchors {
    RVSourceSession *source = (RVSourceSession *)session;
    @synchronized (source) {
        _total = source->_reads;
        _read = sendSite(source->_lastRead);
        _sameThread = _total && pthread_equal(source->_readThread, pthread_self());
    }
    _send = sendSite(__builtin_return_address(0));
    _synchronous = submitting == source;
    _sameArray = anchors == _input;
    _sameItem = anchors.count == 1 && anchors.firstObject == _input.firstObject;
    [super session:session didAddAnchors:anchors];
}
@end

@interface RVBlockReader : RVPlaneReader {
@public
    RVSendSite _send;
}
@end
@implementation RVBlockReader
@end

static void readEventSources(void (^completion)(NSString *)) {
    SEL add = @selector(session:didAddAnchors:);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Method callback = class_getInstanceMethod(RVPlaneReader.class, add);
        void (*original)(id, SEL, ARSession *, NSArray *) = (void *)method_getImplementation(callback);
        IMP replacement = imp_implementationWithBlock(^(RVBlockReader *reader, ARSession *session, NSArray *items) {
            reader->_send = sendSite(__builtin_return_address(0));
            original(reader, add, session, items);
        });
        class_addMethod(RVBlockReader.class, add, replacement, method_getTypeEncoding(callback));
    });

    RVSourceSession *plain = [RVSourceSession new];
    RVSourceSession *block = [RVSourceSession new];
    RVPlaneSession *product = [RVPlaneSession new];
    RVSourceReader *direct = [RVSourceReader new];
    RVBlockReader *bridge = [RVBlockReader new];
    RVProtectedPlaneReader *protected = [RVProtectedPlaneReader new];
    ARAnchor *marker = [[ARAnchor alloc] initWithTransform:matrix_identity_float4x4];
    NSArray *input = @[marker];
    if (![plain isKindOfClass:RVSourceSession.class] || ![product isKindOfClass:RVPlaneSession.class]) {
        completion(L(@"The session did not use the test subclass."));
        return;
    }
    NSArray *sessions = @[plain, block, product];
    NSArray *targets = @[direct, bridge, protected];
    direct->_input = input;
    SEL event = sel_registerName("_sessionDidAddAnchors:");
    matchedAdds = 0;
    mode = SGModeSpoof;
    for (NSUInteger i = 0; i < targets.count; i++) {
        ARSession *session = sessions[i];
        RVPlaneReader *reader = targets[i];
        reader.session = session;
        reader.marker = marker.identifier;
        session.delegateQueue = dispatch_get_main_queue();
        session.delegate = reader;
        if (session == plain) {
            @synchronized (plain) {
                plain->_reads = 0;
                plain->_lastRead = NULL;
            }
        }
    }
    // Let ARKit read and send on different queues, as it can during tracking.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (ARSession *session in sessions) {
            if (session == plain) submitting = plain;
            ((void (*)(id, SEL, id))objc_msgSend)(session, event, input);
            submitting = nil;
        }
    });

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        mode = SGModeNative;
        for (ARSession *session in sessions) session.delegate = nil;
        BOOL same = direct->_read.function.begin && direct->_read.function.begin == direct->_send.function.begin;
        unsigned ranges, prepared, installed = 0;
        @synchronized (SGARAnchorDelegateLock) {
            ranges = (unsigned)SGARAnchorCallerRanges.count;
            prepared = SGARPreparedAnchorDelegates[[NSValue valueWithPointer:(__bridge const void *)protected.class]].unsignedIntValue & 1;
            for (SGARAnchorDelegateEntry *item in SGARAnchorDelegateEntries)
                if (item.delegateClass == protected.class && item.selector == add) installed++;
        }
        NSString *summary = [NSString stringWithFormat:L(@"%@\nMarker only, camera off\nSession  %@\nMarkers  %lu / %lu / %lu\nDelegate reads  %u  %@\nCallback  %@\nBlock callback  %@\nSame thread %d  Same function %d\nSynchronous %d  Same array %d  Same item %d\nInput %d  Call sites %u\nFound %u  Installed %u  Matched %u"),
            processKind(), @(class_getImageName(ARSession.class)).lastPathComponent,
            (unsigned long)direct.markers, (unsigned long)bridge.markers, (unsigned long)protected.markers,
            direct->_total, siteLabel(direct->_read), siteLabel(direct->_send), siteLabel(bridge->_send), direct->_sameThread, same,
            direct->_synchronous, direct->_sameArray, direct->_sameItem, atomic_load(&product->otherInput),
            ranges, prepared, installed, atomic_load(&matchedAdds)];
        completion(summary);
    });
}

static NSString *compareAnchors(ARFrame *frame, NSUUID *marker) {
    if (!SGARFrameAnchorsPredecessor) return L(@"The anchor reader could not be verified.");
    NSArray *original = frame.anchors;
    NSArray *before = SGARFrameAnchors(frame, @selector(anchors));
    NSArray *protected;
    mode = SGModeSpoof;
    @try {
        protected = SGARFrameAnchors(frame, @selector(anchors));
    } @finally {
        mode = SGModeNative;
    }
    NSArray *after = SGARFrameAnchors(frame, @selector(anchors));
    return match([original isEqualToArray:before] && !hasPlane(protected) && hasMarker(protected, marker) &&
        [original isEqualToArray:after]);
}

@interface DepthCheck : UIViewController <ARSessionDelegate>
@end

@implementation DepthCheck {
    ARSession *_session;
    RVPlaneReader *_reader;
    NSUInteger _nativePlanes;
    unsigned _inputPlanes, _matched;
    unsigned _inAddReads, _mainReads, _workerReads, _offlineMatch;
    BOOL _planesOnly, _nativeSend;
    NSUUID *_marker;
    UITextView *_reading;
    NSTimer *_timeout;
    NSString *_depthResults;
    NSString *_anchors;
    BOOL _sawPair;
    NSUInteger _request;
    BOOL _active;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = L(@"Scene depth");
    _reading = [[UITextView alloc] initWithFrame:self.view.bounds];
    _reading.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _reading.editable = NO;
    _reading.textContainerInset = UIEdgeInsetsMake(20, 16, 20, 16);
    _reading.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    _reading.adjustsFontForContentSizeCategory = YES;
    [self.view addSubview:_reading];
    if (!ARWorldTrackingConfiguration.isSupported || ![ARWorldTrackingConfiguration
            supportsFrameSemantics:ARFrameSemanticSceneDepth | ARFrameSemanticSmoothedSceneDepth]) {
        _reading.text = L(@"This device cannot provide both depth readings together.");
        return;
    }
    NSString *issue = prepareReadings();
    if (issue) { _reading.text = issue; return; }
    NSString *instructions = L(@"Choose Plane events for two rounds lasting up to 24 seconds in total, or Start for a depth check lasting up to 10 seconds. Move the rear camera slowly over a well-lit, textured table without personal items. No images, depth maps or coordinates are saved.");
    _reading.text = instructions;
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:L(@"Plane events")
        style:UIBarButtonItemStylePlain target:self action:@selector(checkPlanes)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:L(@"Start")
        style:UIBarButtonItemStylePlain target:self action:@selector(toggle)];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(enteredBackground:)
        name:UIApplicationDidEnterBackgroundNotification object:nil];
    if (preparePlaneCallbacks()) {
        self.navigationItem.rightBarButtonItem.enabled = NO;
        self.navigationItem.leftBarButtonItem.enabled = NO;
        _reading.text = L(@"Checking the app marker without starting the camera…");
        readEventSources(^(NSString *sources) {
            self->_offlineMatch = matchedAdds;
            [self finish:[NSString stringWithFormat:@"%@\n\n%@", sources, instructions]];
        });
    }
}

- (void)toggle { [self begin:NO]; }
- (void)checkPlanes {
    if (!preparePlaneCallbacks()) {
        _reading.text = unavailable(L(@"The native plane event or delegate reader could not be verified."),
            ARSession.class, sel_registerName("_sessionDidAddAnchors:"), @selector(delegate));
        return;
    }
    [self begin:YES];
}

- (void)begin:(BOOL)planes {
    if (_session) { [self finish:L(@"Stopped")]; return; }
    _active = YES;
    NSUInteger request = ++_request;
    self.navigationItem.rightBarButtonItem.enabled = NO;
    self.navigationItem.leftBarButtonItem.enabled = NO;
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (request != self->_request) return;
            if (!granted) { [self finish:L(@"Camera access is off.")]; return; }
            self->_depthResults = nil;
            self->_anchors = nil;
            self->_sawPair = NO;
            self.navigationItem.rightBarButtonItem.title = L(@"Stop");
            self.navigationItem.rightBarButtonItem.enabled = YES;
            if (planes) {
                self->_nativePlanes = self->_inputPlanes = self->_matched = 0;
                self->_planesOnly = NO;
                self->_inAddReads = self->_mainReads = self->_workerReads = 0;
                [self startPlaneRound:NO];
                return;
            }
            ARWorldTrackingConfiguration *configuration = [ARWorldTrackingConfiguration new];
            configuration.frameSemantics = ARFrameSemanticSceneDepth | ARFrameSemanticSmoothedSceneDepth;
            configuration.planeDetection = ARPlaneDetectionHorizontal;
            configuration.providesAudioData = NO;
            self->_reading.text = L(@"Move slowly over the tabletop…");
            self->_session = [ARSession new];
            self->_session.delegate = self;
            self->_session.delegateQueue = dispatch_get_main_queue();
            [self->_session runWithConfiguration:configuration];
            self->_timeout = [NSTimer scheduledTimerWithTimeInterval:10 repeats:NO block:^(NSTimer *timer) {
                [self showResults];
            }];
        });
    }];
}

- (void)stopSession {
    [_timeout invalidate];
    _timeout = nil;
    _session.delegate = nil;
    [_session pause];
    _session = nil;
    _reader = nil;
    _marker = nil;
    mode = SGModeNative;
}

- (void)finish:(NSString *)message {
    _active = NO;
    ++_request;
    [self stopSession];
    self.navigationItem.rightBarButtonItem.title = L(@"Start");
    self.navigationItem.rightBarButtonItem.enabled = YES;
    self.navigationItem.leftBarButtonItem.enabled = YES;
    _reading.text = message;
    [_reading setContentOffset:CGPointMake(0, -_reading.adjustedContentInset.top) animated:NO];
}

- (void)startPlaneRound:(BOOL)protect {
    [self stopSession];
    _reading.text = protect ? L(@"2 of 2. Keep moving slowly over the table.") :
                              L(@"1 of 2. Move slowly over a well-lit table.");
    _session = protect ? [RVPlaneSession new] : [ARSession new];
    if (protect && ![_session isKindOfClass:RVPlaneSession.class]) {
        [self finish:L(@"The session did not use the test subclass.")];
        return;
    }
    _reader = protect ? [RVProtectedPlaneReader new] : [RVPlaneReader new];
    _reader.owner = self;
    _reader.session = _session;
    matchedAdds = 0;
    mode = protect ? SGModeSpoof : SGModeNative;
    _session.delegateQueue = dispatch_get_main_queue();
    _session.delegate = _reader;
    ARWorldTrackingConfiguration *config = [ARWorldTrackingConfiguration new];
    config.planeDetection = ARPlaneDetectionHorizontal;
    config.providesAudioData = NO;
    _timeout = [NSTimer scheduledTimerWithTimeInterval:12 repeats:NO block:^(NSTimer *timer) {
        [self showPlaneResults:NO];
    }];
    [_session runWithConfiguration:config];
}

- (void)showPlaneResults:(BOOL)markerInFrame {
    if (!_nativePlanes) {
        [self finish:L(@"The first round did not confirm both a plane and the app marker. The second round did not run.")];
        return;
    }
    NSString *result;
    if (_reader.planes || _reader.empty) result = match(NO);
    else if (!_marker || !_inputPlanes || !_matched || !_planesOnly)
        result = L(@"No verified plane event before the app marker.");
    else result = match(markerInFrame && _reader.markers == 1);
    RVPlaneSession *session = (RVPlaneSession *)_session;
    BOOL known;
    @synchronized (session) { known = session->knownPlane; }
    NSString *extra = [NSString stringWithFormat:L(@"Offline match %u  Native sender %d\nPlane type %d  Reads during add %u\nMain reads %u  Worker reads %u"),
        _offlineMatch, _nativeSend, known, _inAddReads, _mainReads, _workerReads];
    if (_reader.planes) {
        extra = [extra stringByAppendingFormat:L(@"\nSame object %d  Same identifier %d\nDelegate bound %d  Local read %d\nDirect system send %d"),
            _reader.samePlane, _reader.sameIdentifier, _reader.bound, _reader.localRead, _reader.nativeSend];
    }
    [self finish:[NSString stringWithFormat:L(@"%@\n%@\n\nNative planes  %lu\nProtected input  %u\nMatched sends  %u\nPlanes received  %lu\nEmpty callbacks  %lu\nApp markers received  %lu\n\n%@"),
        processKind(), result, (unsigned long)_nativePlanes, _inputPlanes, _matched, (unsigned long)_reader.planes,
        (unsigned long)_reader.empty, (unsigned long)_reader.markers, extra]];
}

- (void)observePlaneFrame:(ARFrame *)frame {
    if (!_marker) {
        // Do not count the marker as evidence of a matched plane callback.
        // Read the original frame independently of the delegate.
        if (_nativePlanes) {
            RVPlaneSession *session = (RVPlaneSession *)_session;
            _inputPlanes = session->incomingPlanes;
            _matched = matchedAdds;
            _planesOnly = !session->otherInput;
            _inAddReads = session->inAddReads;
            _mainReads = session->mainReads;
            _workerReads = session->workerReads;
            if (!_inputPlanes || (!_matched && !_reader.planes)) return;
        } else if (!_reader.planes) return;
        if (!hasPlane(frame.anchors)) return;
        ARAnchor *anchor = [[ARAnchor alloc] initWithTransform:matrix_identity_float4x4];
        _marker = _reader.marker = anchor.identifier;
        [_session addAnchor:anchor];
    } else if (_reader.markers && hasMarker(frame.anchors, _marker)) {
        if (!_nativePlanes) {
            _nativePlanes = _reader.planes;
            _nativeSend = _reader.nativeSend;
            [self startPlaneRound:YES];
        } else [self showPlaneResults:YES];
    }
}

- (void)showResults {
    [self finish:[NSString stringWithFormat:@"%@\n%@ → %@\n\n%@\n\n%@\n%@", processKind(),
        @(class_getImageName(ARFrame.class)).lastPathComponent, @(class_getImageName(ARDepthData.class)),
        _depthResults ?: (_sawPair ? L(@"No usable pair of depth and confidence maps.") : L(@"No paired depth frame arrived.")), L(@"Plane and app marker"), _anchors ?: L(@"No frame with both a plane and the app marker")]];
}

- (void)enteredBackground:(NSNotification *)note { if (_active) [self finish:L(@"Stopped")]; }

- (void)session:(ARSession *)session didFailWithError:(NSError *)error {
    if (session == _session) [self finish:error.localizedDescription];
}

- (void)session:(ARSession *)session didUpdateFrame:(ARFrame *)frame {
    if (session != _session) return;
    if (_reader) { [self observePlaneFrame:frame]; return; }
    if (!_marker) {
        ARAnchor *anchor = [[ARAnchor alloc] initWithTransform:matrix_identity_float4x4];
        _marker = anchor.identifier;
        [session addAnchor:anchor];
    }
    if (!_depthResults) {
        ARDepthData *raw = frame.sceneDepth, *smooth = frame.smoothedSceneDepth;
        if (raw && smooth) {
            _sawPair = YES;
            if (raw.confidenceMap && smooth.confidenceMap && checkMap(raw.depthMap, NO) && checkMap(smooth.depthMap, NO))
                _depthResults = [NSString stringWithFormat:@"%@\n\n%@\n%@\n\n%@\n%@",
                    pairedKeys ? L(@"Saved through KVC") : L(@"Saved through public getters"), L(@"Scene depth"),
                    compareDepth(frame, raw, NO), L(@"Smoothed depth"), compareDepth(frame, smooth, YES)];
        }
    }
    if (!_anchors && hasPlane(frame.anchors) && hasMarker(frame.anchors, _marker))
        _anchors = compareAnchors(frame, _marker);
    if (_depthResults && _anchors) [self showResults];
}
@end

@interface DepthApp : UIResponder <UIApplicationDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation DepthApp
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [[UINavigationController alloc] initWithRootViewController:[DepthCheck new]];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(DepthApp.class)); }
}
