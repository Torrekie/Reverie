// Standalone reader. Keep AVFoundation's dispatch untouched and call each
// qualified product reader explicitly on the same captured objects.
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#include <unistd.h>
#import "../../SGDepthPixels.h"
#import "../../../Tweak/SGPhotoAccess.m"

#define L(key) NSLocalizedString((key), nil)

static SGMode mode;
static IMP readPhotoDepth, readPhotoKey, readBackingKey, readMap;
static IMP exports[3];
static NSString *depthIssue;

static SGMode cameraMode(NSString *module) { return mode; }

static BOOL recordReader(Class cls, SEL selector, IMP replacement, IMP *previous) {
    *previous = class_getMethodImplementation(cls, selector);
    if (cls == AVCapturePhoto.class) {
        if (selector == @selector(depthData)) readPhotoDepth = replacement;
        else if (selector == @selector(valueForKey:)) readPhotoKey = replacement;
        else if (selector == @selector(fileDataRepresentation)) exports[0] = replacement;
        else if (selector == sel_registerName(SGPhotoReplacementsName)) exports[1] = replacement;
        else if (selector == sel_registerName(SGPhotoExportName)) exports[2] = replacement;
    } else if (cls == AVDepthData.class && selector == @selector(depthDataMap)) {
        readMap = replacement;
    } else if (cls == objc_lookUpClass("AVCapturePhotoInternal") && selector == @selector(valueForKey:)) {
        readBackingKey = replacement;
    }
    return YES;
}

static void recordStatus(NSString *name, NSString *state, NSArray<NSString *> *entries) {
    if ([name isEqual:@"captureDepthRead"] && [state isEqual:@"unavailable"]) depthIssue = entries.firstObject;
}

SGHostInterface SGHost = {.mode = cameraMode, .instanceHook = recordReader, .registerModule = recordStatus};

static NSString *processKind(void) {
    int (*status)(pid_t, unsigned int, void *, size_t) = dlsym(RTLD_DEFAULT, "csops");
    uint32_t flags = 0;
    if (!status || status(0, 0, &flags, sizeof(flags))) return L(@"Signing status unavailable");
    if (flags & 0x04000000) return L(@"Platform process");
    return getuid() == 501 && geteuid() == 501 ? L(@"Mobile process without platform status") : L(@"Other user");
}

#import "Interfaces.h"
#if !REVERIE_PHOTO_INTERFACES
static BOOL decodes(NSData *bytes) {
    if (!bytes.length) return NO;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)bytes, NULL);
    if (!source) return NO;
    NSDictionary *options = @{(id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                              (id)kCGImageSourceThumbnailMaxPixelSize: @8};
    CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    BOOL ok = image && CGImageGetWidth(image) && CGImageGetHeight(image) &&
        CGImageSourceGetStatus(source) == kCGImageStatusComplete;
    if (image) CGImageRelease(image);
    CFRelease(source);
    return ok;
}

static NSString *outcome(BOOL supported, BOOL passed) {
    if (!supported) return L(@"Not verified");
    return passed ? L(@"Pass") : L(@"Mismatch");
}

static NSData *exportPhoto(AVCapturePhoto *photo, NSUInteger index, BOOL native) {
    SEL selectors[] = {@selector(fileDataRepresentation), sel_registerName(SGPhotoReplacementsName),
                       sel_registerName(SGPhotoExportName)};
    SEL selector = selectors[index];
    IMP implementation = native ? class_getMethodImplementation(AVCapturePhoto.class, selector) : exports[index];
    if (index == 0) return ((id (*)(id, SEL))implementation)(photo, selector);
    if (index == 1) return ((id (*)(id, SEL, id, id, CVPixelBufferRef, id))implementation)(
        photo, selector, nil, nil, NULL, nil);
    NSString *reason = nil;
    return ((SGPhotoPrivateExporter)implementation)(photo, selector, nil, nil, NULL, nil, nil,
        nil, nil, nil, nil, nil, &reason);
}

static NSString *checkExport(AVCapturePhoto *photo, NSUInteger index) {
    if (!exports[index]) return L(@"Not verified");
    for (unsigned phase = 0; phase < 4; phase++) @autoreleasepool {
        mode = phase == 2 ? SGModeSpoof : SGModeNative;
        NSData *bytes = exportPhoto(photo, index, phase == 0);
        BOOL ok = mode == SGModeSpoof ? !bytes : decodes(bytes);
        mode = SGModeNative;
        if (!ok) return @[L(@"No native image"), L(@"Original mismatch"), L(@"Not hidden"), L(@"Not restored")][phase];
    }
    return L(@"Pass");
}

#endif

@interface PhotoDepthCheck : UIViewController
#if !REVERIE_PHOTO_INTERFACES
    <AVCapturePhotoCaptureDelegate>
@property(atomic) BOOL cancelled;
#endif
@end

@implementation PhotoDepthCheck {
    UITextView *_reading;
#if !REVERIE_PHOTO_INTERFACES
    dispatch_queue_t _work;
    AVCaptureSession *_session;
    AVCapturePhotoOutput *_output;
    AVCapturePhoto *_photo;
    __weak AVCapturePhoto *_weakPhoto;
    id _backing;
    int64_t _request;
    NSUInteger _processed, _ended;
    BOOL _finished;
#endif
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = L(@"Photo depth");
    _reading = [[UITextView alloc] initWithFrame:self.view.bounds];
    _reading.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _reading.editable = NO;
    _reading.textContainerInset = UIEdgeInsetsMake(20, 16, 20, 16);
    _reading.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    _reading.adjustsFontForContentSizeCategory = YES;
    [self.view addSubview:_reading];
    if (dlsym(RTLD_DEFAULT, "SGCopyStatus")) {
        _reading.text = L(@"Reopen with an empty tweak folder.");
        return;
    }
    // Collect qualified readers once. The capture button is only offered
    // if a new photo can settle all of the outstanding comparisons.
    SGInstallDepthReadHooks();
    SGInstallPhotoReadHooks();
    if (REVERIE_PHOTO_INTERFACES || !readPhotoDepth || !readMap || !readPhotoKey || !readBackingKey ||
        [SGPhotoBackingReadKinds[@"depthData"] unsignedIntegerValue] != SGPhotoBackingDepth ||
        !exports[0] || !exports[1] || !exports[2]) {
        self.title = L(@"Photo interfaces");
        _reading.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        _reading.text = interfaceReport();
        self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction
            target:self action:@selector(share:)];
        return;
    }
#if !REVERIE_PHOTO_INTERFACES
    _work = dispatch_queue_create("dev.torrekie.reverie.check.photo-depth", DISPATCH_QUEUE_SERIAL);
    _reading.text = [NSString stringWithFormat:@"%@\n\n%@", processKind(),
        L(@"Point the front camera at a plain object. Keep faces and private items out of view. Start takes one photo. The photo and depth map stay in memory and are discarded after the check.")];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:L(@"Start")
        style:UIBarButtonItemStylePlain target:self action:@selector(begin)];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(background:)
        name:UIApplicationDidEnterBackgroundNotification object:nil];
#endif
}

- (void)share:(UIBarButtonItem *)button {
    UIActivityViewController *view = [[UIActivityViewController alloc] initWithActivityItems:@[_reading.text]
        applicationActivities:nil];
    view.popoverPresentationController.barButtonItem = button;
    [self presentViewController:view animated:YES completion:nil];
}

#if !REVERIE_PHOTO_INTERFACES
- (void)closeCamera {
    if (_session.running) [_session stopRunning];
    _output = nil;
    _session = nil;
}

- (void)finish:(NSString *)message {
    if (_finished) return;
    _finished = YES;
    [self closeCamera];
    _photo = nil;
    _backing = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_reading.text = [NSString stringWithFormat:@"%@\n\n%@", processKind(), message];
        [self->_reading setContentOffset:CGPointMake(0, -self->_reading.adjustedContentInset.top) animated:NO];
    });
}

- (void)background:(NSNotification *)note {
    if (self.navigationItem.rightBarButtonItem.enabled) return;
    self.cancelled = YES;
    dispatch_async(_work, ^{ [self finish:L(@"Stopped")]; });
}

- (void)begin {
    self.navigationItem.rightBarButtonItem.enabled = NO;
    _reading.text = L(@"Preparing the front camera…");
    void (^start)(BOOL) = ^(BOOL allowed) {
        dispatch_async(self->_work, ^{
            if (!allowed) { [self finish:L(@"Camera access is required.")]; return; }
            if (!self.cancelled) [self capture];
        });
    };
    AVAuthorizationStatus state = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (state == AVAuthorizationStatusNotDetermined)
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:start];
    else start(state == AVAuthorizationStatusAuthorized);
}

- (void)capture {
    AVCaptureDevice *device = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInTrueDepthCamera
        mediaType:AVMediaTypeVideo position:AVCaptureDevicePositionFront];
    if (!device) { [self finish:L(@"No front TrueDepth camera.")]; return; }
    _session = [AVCaptureSession new];
    NSError *error = nil;
    AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:&error];
    if (!input || ![_session canAddInput:input]) { [self finish:L(@"Camera input unavailable.")]; return; }
    [_session addInput:input];
    if ([_session canSetSessionPreset:AVCaptureSessionPresetPhoto]) _session.sessionPreset = AVCaptureSessionPresetPhoto;
    _output = [AVCapturePhotoOutput new];
    if (![_session canAddOutput:_output]) { [self finish:L(@"Photo output unavailable.")]; return; }
    [_session addOutput:_output];
    if (!_output.depthDataDeliverySupported || ![_output.availablePhotoCodecTypes containsObject:AVVideoCodecTypeJPEG]) {
        [self finish:L(@"This configuration cannot deliver JPEG with depth.")];
        return;
    }
    _output.depthDataDeliveryEnabled = YES;
    AVCapturePhotoSettings *settings = [AVCapturePhotoSettings photoSettingsWithFormat:@{AVVideoCodecKey:AVVideoCodecTypeJPEG}];
    settings.depthDataDeliveryEnabled = YES;
    settings.embedsDepthDataInPhoto = NO;
    settings.flashMode = AVCaptureFlashModeOff;
    _request = settings.uniqueID;
    if (self.cancelled) return;
    [_session startRunning];
    if (!_session.running) { [self finish:L(@"Camera did not start.")]; return; }
    if (self.cancelled) { [self closeCamera]; return; }
    [_output capturePhotoWithSettings:settings delegate:self];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 12 * NSEC_PER_SEC), _work, ^{
        if (self->_output) [self finish:L(@"Photo delivery timed out.")];
    });
}

- (void)captureOutput:(AVCapturePhotoOutput *)output didFinishProcessingPhoto:(AVCapturePhoto *)photo error:(NSError *)error {
    dispatch_async(_work, ^{
        if (output != self->_output) return;
        self->_processed++;
        if (error || !photo || photo.resolvedSettings.uniqueID != self->_request) {
            [self finish:[NSString stringWithFormat:L(@"Photo processing failed (%ld)."), (long)error.code]];
            return;
        }
        self->_photo = photo;
    });
}

- (void)captureOutput:(AVCapturePhotoOutput *)output didFinishCaptureForResolvedSettings:(AVCaptureResolvedPhotoSettings *)settings
                error:(NSError *)error {
    dispatch_async(_work, ^{
        if (output != self->_output) return;
        self->_ended++;
        if (error || settings.uniqueID != self->_request || self->_processed != 1 || !self->_photo) {
            [self finish:[NSString stringWithFormat:L(@"Incomplete capture (%ld). Processing callbacks  %lu"),
                (long)error.code, (unsigned long)self->_processed]];
            return;
        }
        [self closeCamera];
        dispatch_async(self->_work, ^{ if (!self.cancelled) [self compare]; });
    });
}

- (NSString *)readPhoto {
    AVCapturePhoto *photo = _photo;
    AVDepthData *depth = photo.depthData;
    CVPixelBufferRef original = depth.depthDataMap;
    SGDepthPixelCounts native = SGSampleDepthPixels(original, 16);
    NSMutableString *message = [NSMutableString stringWithFormat:L(@"Processing  %lu    Finished  %lu"),
        (unsigned long)_processed, (unsigned long)_ended];
    if (original) {
        [message appendFormat:L(@"\nNative  %zu × %zu    Valid  %zu/%zu"),
            CVPixelBufferGetWidth(original), CVPixelBufferGetHeight(original), native.valid, native.sampled];
    } else [message appendFormat:@"\n%@", L(@"No native depth map.")];
    if (object_getClass(photo) != AVCapturePhoto.class) {
        [message appendFormat:@"\n%@", NSStringFromClass(object_getClass(photo))];
        return message;
    }

    mode = SGModeNative;
    SEL key = @selector(valueForKey:);
    BOOL checkDepth = readPhotoDepth && native.valid;
    BOOL checkMap = checkDepth && readMap && object_getClass(depth) == AVDepthData.class;
    BOOL checkBacking = checkDepth && readPhotoKey && readBackingKey && SGPhotoBackingClass &&
        [SGPhotoBackingReadKinds[@"depthData"] unsignedIntegerValue] == SGPhotoBackingDepth;
    if (checkBacking) {
        _backing = [photo valueForKey:@"internal"];
        BOOL typed = _backing && object_getClass(_backing) == SGPhotoBackingClass;
        BOOL sameOwner = typed && [photo valueForKey:@"_internal"] == _backing;
        BOOL sameDepth = typed && [_backing valueForKey:@"depthData"] == depth;
        checkBacking = sameOwner && sameDepth;
        if (!checkBacking) [message appendFormat:@"\nKVC  %@  _internal %d  depthData %d",
            NSStringFromClass(object_getClass(_backing)), sameOwner, sameDepth];
    }
    BOOL publicOK = YES, backingOK = YES, mapOK = YES;
    for (unsigned phase = 0; phase < 3; phase++) {
        BOOL hide = phase == 1;
        mode = hide ? SGModeSpoof : SGModeNative;
        if (checkDepth) {
            id exposed = ((id (*)(id, SEL))readPhotoDepth)(photo, @selector(depthData));
            publicOK &= exposed == (hide ? nil : depth);
        }
        if (checkBacking) {
            id first = ((SGPhotoKVCGetter)readPhotoKey)(photo, key, @"internal");
            id second = ((SGPhotoKVCGetter)readPhotoKey)(photo, key, @"_internal");
            id held = ((SGPhotoKVCGetter)readBackingKey)(_backing, key, @"depthData");
            backingOK &= first == (hide ? nil : _backing) && second == first && held == (hide ? nil : depth);
        }
        if (checkMap) {
            CVPixelBufferRef pixels = ((CVPixelBufferRef (*)(id, SEL))readMap)(depth, @selector(depthDataMap));
            if (hide) {
                SGDepthPixelCounts counts = SGSampleDepthPixels(pixels, 16);
                size_t w = pixels ? CVPixelBufferGetWidth(pixels) : 0, h = pixels ? CVPixelBufferGetHeight(pixels) : 0;
                mapOK &= pixels != original && w == 16 && h == 16 && counts.undefined == 256;
                [message appendFormat:L(@"\nProtected  %zu × %zu    NaN  %zu/%zu"), w, h, counts.undefined, counts.sampled];
            } else mapOK &= pixels == original;
        }
    }
    [message appendFormat:L(@"\n\nOriginal, protected, restored\nPhoto depth  %@\nSaved map  %@\nPhoto and backing KVC  %@"),
        outcome(checkDepth, publicOK), outcome(checkMap, mapOK), outcome(checkBacking, backingOK)];
    [message appendFormat:L(@"\n\nStandard export  %@\nReplacement export  %@\nCombined export  %@"),
        checkExport(photo, 0), checkExport(photo, 1), checkExport(photo, 2)];

    // Do not touch the retained backing after release unless this owner was
    // actually registered. Its native field may no longer be valid.
    SGPhotoBackingOrigin *origin = _backing ? objc_getAssociatedObject(_backing, &SGPhotoBackingOriginKey) : nil;
    if (!checkBacking || origin.photo != photo) _backing = nil;
    if (!checkMap && depth) [message appendFormat:@"\n%@", NSStringFromClass(object_getClass(depth))];
    return message;
}

- (void)compare {
    NSString *report;
    @autoreleasepool {
        _weakPhoto = _photo;
        report = [self readPhoto];
        _photo = nil;
    }
    [self checkRelease:report remaining:20];
}

- (void)checkRelease:(NSString *)report remaining:(unsigned)remaining {
    if (_finished) return;
    if (_weakPhoto && remaining) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 10), _work, ^{
            [self checkRelease:report remaining:remaining - 1];
        });
        return;
    }
    NSString *result = L(@"Not verified");
    if (_weakPhoto) result = L(@"Photo still held");
    else if (_backing) {
        id depth = ((SGPhotoKVCGetter)readBackingKey)(_backing, @selector(valueForKey:), @"depthData");
        result = outcome(YES, depth == nil);
    }
    [self finish:[report stringByAppendingFormat:L(@"\nAfter photo release  %@"), result]];
}
#endif
@end

@interface PhotoDepthApp : UIResponder <UIApplicationDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation PhotoDepthApp
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [[UINavigationController alloc] initWithRootViewController:[PhotoDepthCheck new]];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(PhotoDepthApp.class)); }
}
