// Standalone guest. Capture the predecessors selected by the real camera code
// and call the three readers directly. Do not change any class's dispatch table.
#import <UIKit/UIKit.h>
#import <ARKit/ARKit.h>
#import <AVFoundation/AVFoundation.h>
#define REVERIE_SENSOR_MODULE 1
#import "../../../Tweak/SGAR.m"

#define L(key) NSLocalizedString((key), nil)

static SGMode checkMode;
static SGMode cameraMode(NSString *module) { return checkMode; }
static NSDictionary *cameraRule(NSString *module) { return @{@"yaw": @90, @"pitch": @0, @"roll": @0}; }

static BOOL recordMethod(Class cls, SEL selector, IMP replacement, IMP *previous) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;
    *previous = method_getImplementation(method);
    return YES;
}

SGHostInterface SGHost = {.mode = cameraMode, .rule = cameraRule, .instanceHook = recordMethod};

static SEL viewAngle, projectAngle, unprojectAngle;

static NSString *prepareReadings(void) {
    viewAngle = sel_registerName("viewMatrixForViewRotationAngle:");
    projectAngle = sel_registerName("projectPoint:viewRotationAngle:viewportSize:");
    unprojectAngle = sel_registerName("unprojectPoint:ontoPlaneWithTransform:viewRotationAngle:viewportSize:");
    BOOL archive = NO;
    if (!SGARConnectFixedPose(ARFrame.class, &archive)) SGARConnectCameraCopy();
    SGARConnectCameraCopyGeometryReads();
    if (SGARCameraViewForRotationAnglePredecessor && SGARCameraProjectForRotationAnglePredecessor &&
        SGARCameraUnprojectForRotationAnglePredecessor) return nil;
    NSMutableArray *details = [NSMutableArray arrayWithObjects:
        SGARCameraCopyHook.installed ? L(@"Check the angle methods.") : L(@"Camera copying is unavailable."),
        @(class_getImageName(ARCamera.class)), nil];
    for (NSString *name in @[NSStringFromSelector(viewAngle), NSStringFromSelector(projectAngle),
                             NSStringFromSelector(unprojectAngle), @"copyWithZone:"]) {
        SEL selector = NSSelectorFromString(name);
        Method method = class_getInstanceMethod(ARCamera.class, selector);
        Dl_info info = {0};
        NSString *provider = SGARMethodImage(method, &info) && info.dli_fname ?
            @(info.dli_fname).lastPathComponent : L(@"Missing");
        NSString *owner = method == class_getInstanceMethod(class_getSuperclass(ARCamera.class), selector) ?
            L(@"Inherited") : @"ARCamera";
        NSString *signature = method ? @(method_getTypeEncoding(method)) : L(@"Missing");
        [details addObject:[NSString stringWithFormat:@"%@\n%@\n%@  %@", name, signature, owner, provider]];
    }
    return [details componentsJoinedByString:@"\n\n"];
}

typedef struct {
    simd_float4x4 view;
    CGPoint pixel;
    simd_float3 hit;
} Geometry;

static Geometry readGeometry(ARCamera *camera, simd_float4x4 pose, BOOL product) {
    const CGFloat angle = 37;
    const CGSize size = {480, 640};
    // Keep the point and plane in front of each camera. The plane's local Y
    // axis is the normal. Its origin lies 1.5 metres along the viewing direction.
    simd_float4x4 plane = {{{1,0,0,0}, {0,0,1,0}, {0,-1,0,0}, {0,0,-1.5f,1}}};
    plane = simd_mul(pose, plane);
    simd_float3 point = simd_mul(pose, (simd_float4){0.1f, 0.06f, -1.5f, 1}).xyz;
    CGPoint sample = CGPointMake(248, 301);
    __typeof__(&SGARCameraViewForRotationAngle) view = product ? SGARCameraViewForRotationAngle :
        (__typeof__(view))method_getImplementation(class_getInstanceMethod(ARCamera.class, viewAngle));
    __typeof__(&SGARCameraProjectForRotationAngle) project = product ? SGARCameraProjectForRotationAngle :
        (__typeof__(project))method_getImplementation(class_getInstanceMethod(ARCamera.class, projectAngle));
    __typeof__(&SGARCameraUnprojectForRotationAngle) unproject = product ? SGARCameraUnprojectForRotationAngle :
        (__typeof__(unproject))method_getImplementation(class_getInstanceMethod(ARCamera.class, unprojectAngle));
    return (Geometry){view(camera, viewAngle, angle), project(camera, projectAngle, point, angle, size),
                      unproject(camera, unprojectAngle, sample, plane, angle, size)};
}

static BOOL sameMatrix(simd_float4x4 a, simd_float4x4 b) {
    for (int i = 0; i < 4; i++) {
        if (!(simd_distance(a.columns[i], b.columns[i]) < 0.0002f)) return NO;
    }
    return YES;
}

static BOOL samePoint(CGPoint a, CGPoint b) {
    return hypot(a.x - b.x, a.y - b.y) < 0.05;
}

static BOOL sameGeometry(Geometry a, Geometry b) {
    return sameMatrix(a.view, b.view) && samePoint(a.pixel, b.pixel) && simd_distance(a.hit, b.hit) < 0.002f;
}

static NSString *result(BOOL matched) { return matched ? L(@"Match") : L(@"Mismatch"); }

static NSString *inspectCamera(ARCamera *camera) {
    if (object_getClass(camera) != SGARCopyCameraClass) {
        return [NSString stringWithFormat:@"%@\n%@", L(@"The frame has a different camera class."),
            NSStringFromClass(object_getClass(camera))];
    }
    simd_float4x4 original = camera.transform;
    // The test rule rotates the camera 90 degrees about world Y.
    simd_float4x4 fixed = {{{0,0,-1,0}, {0,1,0,0}, {1,0,0,0}, {0,0,0,1}}};
    if (sameMatrix(original, fixed)) return L(@"The two poses already match.");
    Geometry reference = readGeometry(camera, original, NO);
    Geometry before = readGeometry(camera, original, YES);
    if (!sameGeometry(before, reference)) return L(@"No matching finite native baseline.");
    checkMode = SGModeSpoof;
    Geometry masked;
    @try {
        masked = readGeometry(camera, fixed, YES);
    } @finally {
        checkMode = SGModeNative;
    }
    Geometry after = readGeometry(camera, original, YES);
    // Compare in camera coordinates. A mere pass-through cannot put both
    // geometries in the same camera space after the requested rotation.
    simd_float4 hit = simd_mul(simd_inverse(original), simd_make_float4(reference.hit, 1));
    BOOL view = sameMatrix(simd_mul(reference.view, original), simd_mul(masked.view, fixed));
    BOOL unproject = simd_distance(simd_mul(fixed, hit).xyz, masked.hit) < 0.002f;
    NSString *readings = [NSString stringWithFormat:L(@"Original  Match\nView matrix  %@\nProjection  %@\nPlane intersection  %@\nRestored  %@"),
        result(view && !sameMatrix(reference.view, masked.view)), result(samePoint(reference.pixel, masked.pixel)),
        result(unproject), result(sameMatrix(original, camera.transform) && sameGeometry(after, reference))];
    return [NSString stringWithFormat:@"%@\n\n%@", L(@"Native camera copy"), readings];
}

@interface RotationCheck : UIViewController <ARSessionDelegate>
@end

@implementation RotationCheck {
    ARSession *_session;
    UITextView *_reading;
    NSTimer *_timeout;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = L(@"Camera rotation");
    _reading = [[UITextView alloc] initWithFrame:self.view.bounds];
    _reading.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _reading.editable = NO;
    _reading.textContainerInset = UIEdgeInsetsMake(20, 16, 20, 16);
    _reading.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    _reading.adjustsFontForContentSizeCategory = YES;
    [self.view addSubview:_reading];
    NSString *issue = prepareReadings();
    if (issue || !ARWorldTrackingConfiguration.isSupported) {
        _reading.text = issue ?: L(@"World tracking is unavailable.");
        return;
    }
    _reading.text = L(@"Start uses one camera frame to compare the original, fixed and restored readings. No image or pose is saved.");
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:L(@"Start")
        style:UIBarButtonItemStylePlain target:self action:@selector(start)];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(enteredBackground:)
        name:UIApplicationDidEnterBackgroundNotification object:nil];
}

- (void)start {
    self.navigationItem.rightBarButtonItem.enabled = NO;
    _reading.text = L(@"Waiting for a frame…");
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.navigationItem.rightBarButtonItem.enabled) return;
            if (!granted) { [self finish:L(@"Camera access is off.")]; return; }
            self->_session = [ARSession new];
            self->_session.delegate = self;
            ARWorldTrackingConfiguration *configuration = [ARWorldTrackingConfiguration new];
            configuration.providesAudioData = NO;
            [self->_session runWithConfiguration:configuration];
            self->_timeout = [NSTimer scheduledTimerWithTimeInterval:6 repeats:NO block:^(NSTimer *timer) {
                [self finish:L(@"No camera frame arrived.")];
            }];
        });
    }];
}

- (void)finish:(NSString *)message {
    [_timeout invalidate];
    _timeout = nil;
    _session.delegate = nil;
    [_session pause];
    _session = nil;
    self.navigationItem.rightBarButtonItem.enabled = YES;
    _reading.text = message;
}

- (void)enteredBackground:(NSNotification *)note { [self finish:L(@"Stopped")]; }

- (void)session:(ARSession *)session didFailWithError:(NSError *)error {
    if (_session == session) [self finish:error.localizedDescription];
}

- (void)session:(ARSession *)session didUpdateFrame:(ARFrame *)frame {
    if (_session != session) return;
    ARCamera *camera = frame.camera;
    [self finish:inspectCamera(camera)];
}
@end

@interface RotationApp : UIResponder <UIApplicationDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation RotationApp
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [[UINavigationController alloc] initWithRootViewController:[RotationCheck new]];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(RotationApp.class)); }
}
