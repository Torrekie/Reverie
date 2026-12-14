#import "SGScreenCaptureCheck.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#include <string.h>

static const char * const SGScreenCaptureFramework = "/System/Library/Frameworks/ScreenCaptureKit.framework/ScreenCaptureKit";
static const NSInteger SGScreenCaptureScreenOutput = 0;
static const NSInteger SGScreenCaptureMicrophoneOutput = 2;
static const int64_t SGScreenCaptureCheckSeconds = 10;
static const int64_t SGScreenCaptureRecordingSeconds = 4;
static const NSTimeInterval SGScreenCaptureClipSeconds = 3;

static NSURL *SGScreenCaptureScratchDirectory(void) {
    NSURL *tmp = [NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES];
    return [tmp URLByAppendingPathComponent:@"ReverieScreenOutput" isDirectory:YES];
}

typedef id (*SGScreenCaptureGetObject)(id, SEL);
typedef void (*SGScreenCaptureSetObject)(id, SEL, id);
typedef BOOL (*SGScreenCaptureGetFlag)(id, SEL);
typedef void (*SGScreenCaptureSetFlag)(id, SEL, BOOL);
// The dynamically dispatched initializer has the same ARC ownership as an ordinary -init call.
typedef id (*SGScreenCaptureInitStream)(id __attribute__((ns_consumed)), SEL, id, id, id) __attribute__((ns_returns_retained));
typedef void (^SGScreenCaptureCompletion)(NSError *);
typedef void (*SGScreenCaptureStreamAction)(id, SEL, SGScreenCaptureCompletion);
#if REVERIE_CAPTURE_START_CHECK
extern void SGObserveCaptureStart(id stream, SEL selector, SGScreenCaptureCompletion reply);
#endif
typedef BOOL (*SGScreenCaptureAddOutput)(id, SEL, id, NSInteger, dispatch_queue_t, NSError **);
typedef BOOL (*SGScreenCaptureRemoveOutput)(id, SEL, id, NSInteger, NSError **);
typedef BOOL (*SGScreenCaptureChangeFileOutput)(id, SEL, id, NSError **);
typedef id (*SGScreenCaptureInitClip)(id __attribute__((ns_consumed)), SEL, id) __attribute__((ns_returns_retained));
typedef id (*SGScreenCaptureInitRecording)(id __attribute__((ns_consumed)), SEL, id, id) __attribute__((ns_returns_retained));
typedef void (*SGScreenCaptureExportClip)(id, SEL, NSURL *, NSTimeInterval, SGScreenCaptureCompletion);

static Class SGScreenCaptureClass(NSString *name) {
    Class cls = NSClassFromString(name);
    const char *image = cls ? class_getImageName(cls) : NULL;
    return image && strcmp(image, SGScreenCaptureFramework) == 0 ? cls : Nil;
}

static BOOL SGScreenCaptureTypeMatches(const char *actual, const char *expected) {
    actual += strspn(actual, "rnNoORV");
    if (strcmp(expected, @encode(id)) == 0) return actual[0] == '@' && actual[1] != '?';
    return strcmp(actual, expected) == 0;
}

static BOOL SGScreenCaptureMethodMatches(Class cls, const char *name, const char *result,
                                        NSUInteger count, const char *const arguments[]) {
    Method method = class_getInstanceMethod(cls, sel_registerName(name));
    if (!method) return NO;
    // Compare method metadata even when a tweak replaces the implementation.
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (signature.numberOfArguments != count + 2 ||
        !SGScreenCaptureTypeMatches(signature.methodReturnType, result)) return NO;
    for (NSUInteger i = 0; i < count; i++) {
        if (!SGScreenCaptureTypeMatches([signature getArgumentTypeAtIndex:i + 2], arguments[i])) return NO;
    }
    return YES;
}

static const char *SGScreenCaptureFileOutputSelector(SGScreenCaptureCheckOutput output, BOOL add) {
    if (output == SGScreenCaptureCheckClip)
        return add ? "addClipBufferingOutput:error:" : "removeClipBufferingOutput:error:";
    return add ? "addRecordingOutput:error:" : "removeRecordingOutput:error:";
}

static BOOL SGScreenCaptureRuntimeAvailable(SGScreenCaptureCheckOutput output) {
    static dispatch_once_t loadOnce;
    dispatch_once(&loadOnce, ^{
        if (!SGScreenCaptureClass(@"SCContentSharingPicker")) dlopen(SGScreenCaptureFramework, RTLD_LAZY | RTLD_LOCAL);
    });
    Class picker = SGScreenCaptureClass(@"SCContentSharingPicker");
    Class pickerSettings = SGScreenCaptureClass(@"SCContentSharingPickerConfiguration");
    Class filter = SGScreenCaptureClass(@"SCContentFilter");
    Class stream = SGScreenCaptureClass(@"SCStream");
    Class configuration = SGScreenCaptureClass(@"SCStreamConfiguration");
    if (!picker || !pickerSettings || !filter || !stream || !configuration ||
        !objc_getProtocol("SCContentSharingPickerObserver") || !objc_getProtocol("SCStreamDelegate") ||
        !objc_getProtocol("SCStreamOutput")) return NO;

    const char *object[] = {@encode(id)};
    const char *flag[] = {@encode(BOOL)};
    const char *completion[] = {"@?"};
    const char *initialize[] = {@encode(id), @encode(id), @encode(id)};
    const char *add[] = {@encode(id), @encode(NSInteger), @encode(dispatch_queue_t), "^@"};
    const char *remove[] = {@encode(id), @encode(NSInteger), "^@"};
    BOOL streamAvailable = SGScreenCaptureMethodMatches(object_getClass(picker), "sharedPicker", @encode(id), 0, NULL) &&
           SGScreenCaptureMethodMatches(picker, "isActive", @encode(BOOL), 0, NULL) &&
           SGScreenCaptureMethodMatches(picker, "setActive:", @encode(void), 1, flag) &&
           SGScreenCaptureMethodMatches(picker, "defaultConfiguration", @encode(id), 0, NULL) &&
           SGScreenCaptureMethodMatches(picker, "setDefaultConfiguration:", @encode(void), 1, object) &&
           SGScreenCaptureMethodMatches(picker, "addObserver:", @encode(void), 1, object) &&
           SGScreenCaptureMethodMatches(picker, "removeObserver:", @encode(void), 1, object) &&
           SGScreenCaptureMethodMatches(picker, "presentPickerForCurrentApplication", @encode(void), 0, NULL) &&
           SGScreenCaptureMethodMatches(pickerSettings, "setShowsMicrophoneControl:", @encode(void), 1, flag) &&
           SGScreenCaptureMethodMatches(pickerSettings, "setShowsCameraControl:", @encode(void), 1, flag) &&
           SGScreenCaptureMethodMatches(filter, "isMicrophoneEnabled", @encode(BOOL), 0, NULL) &&
           SGScreenCaptureMethodMatches(stream, "initWithFilter:configuration:delegate:", @encode(id), 3, initialize) &&
           SGScreenCaptureMethodMatches(stream, "addStreamOutput:type:sampleHandlerQueue:error:", @encode(BOOL), 4, add) &&
           SGScreenCaptureMethodMatches(stream, "removeStreamOutput:type:error:", @encode(BOOL), 3, remove) &&
           SGScreenCaptureMethodMatches(stream, "startCaptureWithCompletionHandler:", @encode(void), 1, completion) &&
           SGScreenCaptureMethodMatches(stream, "stopCaptureWithCompletionHandler:", @encode(void), 1, completion);
    if (!streamAvailable || output == SGScreenCaptureCheckSamples) return streamAvailable;

    const char *outputAndError[] = {@encode(id), "^@"};
    if (!SGScreenCaptureMethodMatches(configuration, "setCapturesAudio:", @encode(void), 1, flag) ||
        !SGScreenCaptureMethodMatches(configuration, "capturesAudio", @encode(BOOL), 0, NULL) ||
        !SGScreenCaptureMethodMatches(stream, SGScreenCaptureFileOutputSelector(output, YES), @encode(BOOL), 2, outputAndError) ||
        !SGScreenCaptureMethodMatches(stream, SGScreenCaptureFileOutputSelector(output, NO), @encode(BOOL), 2, outputAndError)) return NO;
    if (output == SGScreenCaptureCheckClip) {
        Class clip = SGScreenCaptureClass(@"SCClipBufferingOutput");
        const char *export[] = {@encode(id), @encode(NSTimeInterval), "@?"};
        return SGScreenCaptureMethodMatches(clip, "initWithDelegate:", @encode(id), 1, object) &&
            SGScreenCaptureMethodMatches(clip, "exportClipToURL:duration:completionHandler:", @encode(void), 3, export);
    }
    const char *twoObjects[] = {@encode(id), @encode(id)};
    return SGScreenCaptureMethodMatches(SGScreenCaptureClass(@"SCRecordingOutputConfiguration"), "setOutputURL:", @encode(void), 1, object) &&
        SGScreenCaptureMethodMatches(SGScreenCaptureClass(@"SCRecordingOutput"), "initWithConfiguration:delegate:", @encode(id), 2, twoObjects);
}

static NSError *SGScreenCaptureCheckError(NSString *message) {
    return [NSError errorWithDomain:@"dev.torrekie.reverie.check.screenCapture" code:1
                           userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(message, nil)}];
}

typedef NS_ENUM(NSUInteger, SGScreenCapturePhase) {
    SGScreenCapturePicking,
    SGScreenCaptureStarting,
    SGScreenCaptureRunning,
    SGScreenCaptureFinishingOutput,
    SGScreenCaptureStopping,
    SGScreenCaptureFinished,
};

@interface SGScreenCaptureCheck ()
@property (nonatomic, copy, readwrite, nullable) NSDictionary<NSString *, NSString *> *movieReadings;
@end

@interface SGScreenCaptureSession : NSObject
@property (nonatomic, strong) SGScreenCaptureCheck *check;
@property (nonatomic, readonly) SGScreenCapturePhase phase;
@property (nonatomic) SGScreenCaptureCheckOutput output;
- (void)presentPicker;
- (void)requestStop;
@end

static SGScreenCaptureSession *SGCurrentScreenCaptureSession;

@implementation SGScreenCaptureSession {
    id _picker;
    id _originalPickerConfiguration;
    BOOL _activatedPicker;
    BOOL _observingPicker;
    id _stream;
    BOOL _attachedScreen;
    BOOL _attachedMicrophone;
    BOOL _stopRequested;
    NSError *_interruption;
    NSURL *_movieDirectory;
    NSURL *_movie;
    id _fileOutput;
    BOOL _fileOutputAttached;
    BOOL _fileOutputStarted;
    BOOL _microphoneSelected;
    BOOL _movieReady;
}

- (void)presentPicker {
    Class pickerClass = SGScreenCaptureClass(@"SCContentSharingPicker");
    _picker = ((SGScreenCaptureGetObject)objc_msgSend)(pickerClass, sel_registerName("sharedPicker"));
    id configuration = [SGScreenCaptureClass(@"SCContentSharingPickerConfiguration") new];
    if (!_picker || !configuration) {
        [self finish:SGScreenCaptureCheckError(@"Screen capture is unavailable right now.") cancelled:NO];
        return;
    }
    _originalPickerConfiguration = ((SGScreenCaptureGetObject)objc_msgSend)(_picker, sel_registerName("defaultConfiguration"));
    ((SGScreenCaptureSetFlag)objc_msgSend)(configuration, sel_registerName("setShowsMicrophoneControl:"), YES);
    ((SGScreenCaptureSetFlag)objc_msgSend)(configuration, sel_registerName("setShowsCameraControl:"), NO);
    ((SGScreenCaptureSetObject)objc_msgSend)(_picker, sel_registerName("setDefaultConfiguration:"), configuration);
    _observingPicker = YES;
    ((SGScreenCaptureSetObject)objc_msgSend)(_picker, sel_registerName("addObserver:"), self);
    if (!((SGScreenCaptureGetFlag)objc_msgSend)(_picker, sel_registerName("isActive"))) {
        _activatedPicker = YES;
        ((SGScreenCaptureSetFlag)objc_msgSend)(_picker, sel_registerName("setActive:"), YES);
    }
    ((void (*)(id, SEL))objc_msgSend)(_picker, sel_registerName("presentPickerForCurrentApplication"));
}

- (void)clearPicker {
    if (_observingPicker) {
        _observingPicker = NO;
        ((SGScreenCaptureSetObject)objc_msgSend)(_picker, sel_registerName("removeObserver:"), self);
    }
    if (_originalPickerConfiguration) {
        ((SGScreenCaptureSetObject)objc_msgSend)(_picker, sel_registerName("setDefaultConfiguration:"), _originalPickerConfiguration);
        _originalPickerConfiguration = nil;
    }
    if (_activatedPicker) {
        _activatedPicker = NO;
        ((SGScreenCaptureSetFlag)objc_msgSend)(_picker, sel_registerName("setActive:"), NO);
    }
    _picker = nil;
}

- (void)finish:(NSError *)error cancelled:(BOOL)cancelled {
    if (SGCurrentScreenCaptureSession != self || _phase == SGScreenCaptureFinished) return;
    _phase = SGScreenCaptureFinished;
    SEL remove = sel_registerName("removeStreamOutput:type:error:");
    if (_attachedMicrophone)
        ((SGScreenCaptureRemoveOutput)objc_msgSend)(_stream, remove, self, SGScreenCaptureMicrophoneOutput, NULL);
    if (_attachedScreen)
        ((SGScreenCaptureRemoveOutput)objc_msgSend)(_stream, remove, self, SGScreenCaptureScreenOutput, NULL);
    _stream = nil;
    _fileOutput = nil;
    [self clearPicker];
    SGScreenCaptureCheck *check = self.check;
    self.check = nil;
    if (!_movieDirectory) {
        SGCurrentScreenCaptureSession = nil;
        if (check.finished) check.finished(error, cancelled);
        return;
    }

    NSURL *directory = _movieDirectory;
    NSURL *movie = _movieReady && !cancelled ? _movie : nil;
    _movieDirectory = nil;
    _movie = nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSMutableDictionary<NSString *, NSString *> *readings = [NSMutableDictionary dictionary];
        if (movie && check.inspectMovie) [readings addEntriesFromDictionary:check.inspectMovie(movie)];
        NSError *cleanupError = nil;
        if ([NSFileManager.defaultManager removeItemAtURL:directory error:&cleanupError] ||
            ([cleanupError.domain isEqualToString:NSCocoaErrorDomain] && cleanupError.code == NSFileNoSuchFileError)) {
            readings[@"Temporary file cleanup"] = NSLocalizedString(@"Deleted", nil);
        } else {
            readings[@"Temporary file cleanup"] = [NSString stringWithFormat:@"%@ (%@ %ld)",
                NSLocalizedString(@"Could not delete the temporary clip.", nil), cleanupError.domain, (long)cleanupError.code];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            check.movieReadings = readings;
            SGCurrentScreenCaptureSession = nil;
            if (check.finished) check.finished(error, cancelled);
        });
    });
}

- (void)stopStreamWithError:(NSError *)error cancelled:(BOOL)cancelled {
    _phase = SGScreenCaptureStopping;
    _stopRequested = cancelled;
    if (error) _interruption = error;
    if (self.output == SGScreenCaptureCheckClip && _fileOutputAttached) {
        SEL remove = sel_registerName(SGScreenCaptureFileOutputSelector(self.output, NO));
        ((SGScreenCaptureChangeFileOutput)objc_msgSend)(_stream, remove, _fileOutput, NULL);
        _fileOutputAttached = NO;
    }
    ((SGScreenCaptureStreamAction)objc_msgSend)(_stream, sel_registerName("stopCaptureWithCompletionHandler:"), ^(NSError *stopError) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self finish:stopError ?: self->_interruption cancelled:cancelled && !self->_interruption];
        });
    });
}

- (void)addFileOutput {
    NSURL *scratch = SGScreenCaptureScratchDirectory();
    NSURL *directory = [scratch URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
    NSFileManager *manager = NSFileManager.defaultManager;
    // A previous app interruption may have left a movie in this check's directory.
    if (([manager fileExistsAtPath:scratch.path] && ![manager removeItemAtURL:scratch error:NULL]) ||
        ![manager createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:NULL]) {
        [self stopStreamWithError:SGScreenCaptureCheckError(@"Could not prepare a temporary recording.") cancelled:NO];
        return;
    }
    _movieDirectory = scratch;
    _movie = [directory URLByAppendingPathComponent:@"Capture.mp4"];
    if (self.output == SGScreenCaptureCheckClip) {
        _fileOutput = ((SGScreenCaptureInitClip)objc_msgSend)([SGScreenCaptureClass(@"SCClipBufferingOutput") alloc],
                                                            sel_registerName("initWithDelegate:"), self);
    } else {
        id configuration = [SGScreenCaptureClass(@"SCRecordingOutputConfiguration") new];
        ((SGScreenCaptureSetObject)objc_msgSend)(configuration, sel_registerName("setOutputURL:"), _movie);
        _fileOutput = ((SGScreenCaptureInitRecording)objc_msgSend)([SGScreenCaptureClass(@"SCRecordingOutput") alloc],
                                    sel_registerName("initWithConfiguration:delegate:"), configuration, self);
    }
    NSError *error = nil;
    SEL add = sel_registerName(SGScreenCaptureFileOutputSelector(self.output, YES));
    _fileOutputAttached = _fileOutput && ((SGScreenCaptureChangeFileOutput)objc_msgSend)(_stream, add, _fileOutput, &error);
    if (!_fileOutputAttached)
        [self stopStreamWithError:error ?: SGScreenCaptureCheckError(@"Screen capture is unavailable right now.") cancelled:NO];
}

- (void)finishFileOutput {
    _phase = SGScreenCaptureFinishingOutput;
    if (self.output == SGScreenCaptureCheckClip) {
        ((SGScreenCaptureExportClip)objc_msgSend)(_fileOutput, sel_registerName("exportClipToURL:duration:completionHandler:"),
            _movie, SGScreenCaptureClipSeconds, ^(NSError *error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self->_phase != SGScreenCaptureFinishingOutput) return;
                    self->_movieReady = error == nil;
                    [self stopStreamWithError:error cancelled:NO];
                });
            });
        return;
    }
    NSError *error = nil;
    SEL remove = sel_registerName(SGScreenCaptureFileOutputSelector(self.output, NO));
    if (((SGScreenCaptureChangeFileOutput)objc_msgSend)(_stream, remove, _fileOutput, &error)) {
        _fileOutputAttached = NO;
    } else {
        [self stopStreamWithError:error ?: SGScreenCaptureCheckError(@"Screen capture is unavailable right now.") cancelled:NO];
    }
}

- (void)fileOutputStarted:(id)output {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (output != self->_fileOutput || self->_phase != SGScreenCaptureRunning || self->_fileOutputStarted) return;
        self->_fileOutputStarted = YES;
        if (self.check.started) self.check.started(self->_microphoneSelected);
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, SGScreenCaptureRecordingSeconds * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            SGScreenCaptureSession *session = weakSelf;
            if (session && session.phase == SGScreenCaptureRunning) [session finishFileOutput];
        });
    });
}

- (void)fileOutputFinished:(id)output error:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (output != self->_fileOutput ||
            (self->_phase != SGScreenCaptureRunning && self->_phase != SGScreenCaptureFinishingOutput)) return;
        self->_movieReady = error == nil && self->_fileOutputStarted;
        if (!self->_movieReady && !error) {
            [self stopStreamWithError:SGScreenCaptureCheckError(@"No movie file was written.") cancelled:NO];
        } else {
            [self stopStreamWithError:error cancelled:NO];
        }
    });
}

- (void)recordingOutputDidStartRecording:(id)output { [self fileOutputStarted:output]; }
- (void)recordingOutputDidFinishRecording:(id)output { [self fileOutputFinished:output error:nil]; }
- (void)recordingOutput:(id)output didFailWithError:(NSError *)error { [self fileOutputFinished:output error:error]; }
- (void)clipBufferingOutputDidStartBuffering:(id)output { [self fileOutputStarted:output]; }
- (void)clipBufferingOutputDidStopBuffering:(id)output {
    // A successful export removes the output after the movie is ready.
    [self fileOutputFinished:output error:SGScreenCaptureCheckError(@"Screen sharing stopped before the clip was ready.")];
}
- (void)clipBufferingOutput:(id)output didFailWithError:(NSError *)error { [self fileOutputFinished:output error:error]; }

- (void)startStreamForFilter:(id)filter {
    _phase = SGScreenCaptureStarting;
    if (![filter isKindOfClass:SGScreenCaptureClass(@"SCContentFilter")]) {
        [self finish:SGScreenCaptureCheckError(@"This reading method is not available.") cancelled:NO];
        return;
    }
    BOOL microphone = ((SGScreenCaptureGetFlag)objc_msgSend)(filter, sel_registerName("isMicrophoneEnabled"));
    id configuration = [SGScreenCaptureClass(@"SCStreamConfiguration") new];
    SGScreenCaptureStreamAction start = (SGScreenCaptureStreamAction)objc_msgSend;
    BOOL disableAppAudio = self.output != SGScreenCaptureCheckSamples;
#if REVERIE_CAPTURE_START_CHECK
    // The standalone check observes only its own start, with no movie output.
    start = SGObserveCaptureStart;
    disableAppAudio = YES;
#endif
    if (configuration) {
        if (disableAppAudio) {
            ((SGScreenCaptureSetFlag)objc_msgSend)(configuration, sel_registerName("setCapturesAudio:"), NO);
            if (((SGScreenCaptureGetFlag)objc_msgSend)(configuration, sel_registerName("capturesAudio"))) {
                [self finish:SGScreenCaptureCheckError(@"Could not confirm that app audio was off.") cancelled:NO];
                return;
            }
        }
        SGScreenCaptureInitStream initStream = (SGScreenCaptureInitStream)objc_msgSend;
        _stream = initStream([SGScreenCaptureClass(@"SCStream") alloc], sel_registerName("initWithFilter:configuration:delegate:"),
                             filter, configuration, self);
    }
    NSError *error = nil;
    SEL add = sel_registerName("addStreamOutput:type:sampleHandlerQueue:error:");
    SGScreenCaptureAddOutput addOutput = (SGScreenCaptureAddOutput)objc_msgSend;
    if (_stream) {
        _attachedScreen = addOutput(_stream, add, self, SGScreenCaptureScreenOutput, dispatch_get_main_queue(), &error);
        if (_attachedScreen && microphone)
            _attachedMicrophone = addOutput(_stream, add, self, SGScreenCaptureMicrophoneOutput, dispatch_get_main_queue(), &error);
    }
    if (!_attachedScreen || (microphone && !_attachedMicrophone)) {
        [self finish:error ?: SGScreenCaptureCheckError(@"Screen capture is unavailable right now.") cancelled:NO];
        return;
    }

    start(_stream, sel_registerName("startCaptureWithCompletionHandler:"), ^(NSError *startError) {
        // Leave the native callback before starting another operation on the stream.
        dispatch_async(dispatch_get_main_queue(), ^{
            if (SGCurrentScreenCaptureSession != self || self->_phase != SGScreenCaptureStarting) return;
            if (startError) {
                [self finish:startError cancelled:self->_stopRequested && !self->_interruption];
                return;
            }
            self->_phase = SGScreenCaptureRunning;
            if (self->_stopRequested) {
                [self requestStop];
                return;
            }
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, SGScreenCaptureCheckSeconds * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                SGScreenCaptureSession *session = weakSelf;
                if (!session || session != SGCurrentScreenCaptureSession ||
                    (session.phase != SGScreenCaptureRunning && session.phase != SGScreenCaptureFinishingOutput)) return;
                if (session.output == SGScreenCaptureCheckSamples) [session requestStop];
                else [session stopStreamWithError:SGScreenCaptureCheckError(@"The screen recording check timed out.") cancelled:NO];
            });
            if (self.output != SGScreenCaptureCheckSamples) {
                self->_microphoneSelected = microphone;
                [self addFileOutput];
                return;
            }
            if (self.check.started) self.check.started(microphone);
        });
    });
}

- (void)requestStop {
    if (SGCurrentScreenCaptureSession != self) return;
    switch (_phase) {
        case SGScreenCapturePicking:
            [self finish:nil cancelled:YES];
            break;
        case SGScreenCaptureStarting:
            _stopRequested = YES;
            break;
        case SGScreenCaptureRunning:
        case SGScreenCaptureFinishingOutput:
            [self stopStreamWithError:nil cancelled:(_stopRequested || self.output != SGScreenCaptureCheckSamples) && !_interruption];
            break;
        case SGScreenCaptureStopping:
        case SGScreenCaptureFinished:
            break;
    }
}

- (void)contentSharingPicker:(id)picker didUpdateWithFilter:(id)filter forStream:(id)stream {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (SGCurrentScreenCaptureSession == self && self->_phase == SGScreenCapturePicking &&
            picker == self->_picker && !stream) [self startStreamForFilter:filter];
    });
}

- (void)contentSharingPicker:(id)picker didCancelForStream:(id)stream {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (SGCurrentScreenCaptureSession == self && self->_phase == SGScreenCapturePicking &&
            picker == self->_picker && !stream) [self finish:nil cancelled:YES];
    });
}

- (void)contentSharingPickerStartDidFailWithError:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (SGCurrentScreenCaptureSession == self && self->_phase == SGScreenCapturePicking)
            [self finish:error cancelled:NO];
    });
}

- (void)stream:(id)stream didStopWithError:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (SGCurrentScreenCaptureSession != self || stream != self->_stream) return;
        if (self->_phase == SGScreenCaptureStarting) {
            self->_interruption = error;
            self->_stopRequested = YES;
        } else [self finish:error ?: self->_interruption cancelled:self->_stopRequested && !self->_interruption];
    });
}

- (void)stream:(id)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(NSInteger)type {
    // Both outputs are registered on the main queue; the system owns the sample.
    if (SGCurrentScreenCaptureSession != self || _phase != SGScreenCaptureRunning || stream != _stream || !sample ||
        (type != SGScreenCaptureScreenOutput && (type != SGScreenCaptureMicrophoneOutput || !_attachedMicrophone))) return;
    if (self.check.sample) self.check.sample(sample, type);
}
@end

@implementation SGScreenCaptureCheck
+ (BOOL)isAvailable {
    return [self isAvailableForOutput:SGScreenCaptureCheckSamples];
}

+ (BOOL)isAvailableForOutput:(SGScreenCaptureCheckOutput)output {
    return SGScreenCaptureRuntimeAvailable(output);
}

+ (void)discardInterruptedMovie {
    if (!SGCurrentScreenCaptureSession)
        [NSFileManager.defaultManager removeItemAtURL:SGScreenCaptureScratchDirectory() error:NULL];
}

- (BOOL)isPicking {
    return SGCurrentScreenCaptureSession.check == self && SGCurrentScreenCaptureSession.phase == SGScreenCapturePicking;
}

- (void)start {
    if (SGCurrentScreenCaptureSession) {
        if (SGCurrentScreenCaptureSession.check != self && self.finished)
            self.finished(SGScreenCaptureCheckError(@"A screen capture is already starting, running, or stopping."), NO);
        return;
    }
    if (![[self class] isAvailableForOutput:self.output]) {
        if (self.finished) self.finished(SGScreenCaptureCheckError(@"This reading method is not available."), NO);
        return;
    }
    static dispatch_once_t addConformance;
    dispatch_once(&addConformance, ^{
        Class sessionClass = SGScreenCaptureSession.class;
        class_addProtocol(sessionClass, objc_getProtocol("SCContentSharingPickerObserver"));
        class_addProtocol(sessionClass, objc_getProtocol("SCStreamDelegate"));
        class_addProtocol(sessionClass, objc_getProtocol("SCStreamOutput"));
        // Some releases expose the output methods without registering the protocol objects.
        Protocol *recording = objc_getProtocol("SCRecordingOutputDelegate");
        if (recording) class_addProtocol(sessionClass, recording);
        Protocol *clips = objc_getProtocol("SCClipBufferingOutputDelegate");
        if (clips) class_addProtocol(sessionClass, clips);
    });
    SGScreenCaptureSession *session = [SGScreenCaptureSession new];
    session.check = self;
    session.output = self.output;
    self.movieReadings = nil;
    SGCurrentScreenCaptureSession = session;
    [session presentPicker];
}

- (void)stop {
    if (SGCurrentScreenCaptureSession.check == self) [SGCurrentScreenCaptureSession requestStop];
}
@end
