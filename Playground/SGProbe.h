#import <Foundation/Foundation.h>

@class AVCaptureVideoPreviewLayer;
@class CMMotionManager;
@class UIView;
@class UIViewController;

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSArray<NSDictionary *> *SGProbeCatalog(void);

typedef NS_ENUM(NSInteger, SGProbePresentationPermission) {
    SGProbePresentationPermissionNotRequired,
    SGProbePresentationPermissionNotDetermined,
    SGProbePresentationPermissionAuthorized,
    SGProbePresentationPermissionDenied,
    SGProbePresentationPermissionRestricted,
};

typedef NS_ENUM(NSUInteger, SGProbeRegionRegistrationAction) {
    SGProbeRegionRegistrationStop = 1,
    SGProbeRegionRegistrationReplace,
    SGProbeRegionRegistrationDisableEntryInReply,
    SGProbeRegionRegistrationEnableEntryInReply,
};

typedef NS_ENUM(NSUInteger, SGProbeCameraMode) {
    SGProbeCameraModeUnknown,
    SGProbeCameraModeUninjected,
    SGProbeCameraModeOriginal,
    SGProbeCameraModeBlank,
};

@interface SGProbe : NSObject
@property (nonatomic, copy, readonly) NSString *identifier;
@property (atomic, readonly, getter=isRunning) BOOL running;
@property (nonatomic, readonly) BOOL canStart;
@property (nonatomic, readonly) BOOL canStop;
@property (nonatomic, readonly, nullable) NSString *audioQueuePreparationAction;
@property (nonatomic, readonly) BOOL canPrepareAudioQueue;
@property (nonatomic, readonly) BOOL showsCameraPreview;
@property (nonatomic, readonly) BOOL canFocusCameraOnce;
@property (nonatomic, readonly) BOOL showsARSurfaceView;
@property (nonatomic, readonly) BOOL canRequestARWorldMap;
@property (nonatomic, readonly) BOOL canRequestARReferenceObject;
@property (nonatomic, readonly) BOOL canCheckARSurfaces;
@property (nonatomic, readonly) BOOL canRemoveARCheckAnchor;
@property (nonatomic, readonly) BOOL canToggleARRendering;
@property (nonatomic, readonly, getter=isARRenderingPaused) BOOL arRenderingPaused;
@property (nonatomic, readonly) BOOL presentingCameraCheck;
@property (nonatomic, readonly) BOOL presentingScreenCapturePicker;
@property (nonatomic, weak, nullable) AVCaptureVideoPreviewLayer *cameraPreviewLayer;
@property (nonatomic, weak, nullable) UIView *arSurfaceContainer;
@property (nonatomic, weak, nullable) UIViewController *cameraCheckPresenter;
@property (nonatomic, copy, nullable) void (^updated)(NSDictionary<NSString *, NSString *> *readings);
@property (nonatomic, copy, nullable) SGProbeCameraMode (^readObjectDetectionCameraMode)(void);
// The dashboard observes the existing checks on the main queue. A nil sample means no usable data.
@property (atomic, copy, nullable) void (^presentationUpdated)(NSDictionary<NSString *, id> * _Nullable sample);
@property (nonatomic, readonly) BOOL presentationAvailable;
@property (nonatomic, readonly) SGProbePresentationPermission presentationPermission;
// When provided for a dashboard motion check, start and stop affect only its own channel.
@property (nonatomic, strong, nullable) CMMotionManager *presentationMotionManager;
- (instancetype)initWithIdentifier:(NSString *)identifier;
- (void)readPermission;
- (void)prepareForDisplay;
- (void)requestPermission;
- (void)prepareAudioQueue;
- (void)requestARWorldMap;
- (void)requestARReferenceObject;
- (void)focusCameraOnce;
+ (void)discardInterruptedDocumentScanExport;
- (void)checkDocumentScanExport;
- (void)checkARSurfaces;
- (void)sampleARRenderedView;
- (void)toggleARRendering;
- (void)removeARCheckAnchor;
- (void)startWithRegionRegistrationAction:(SGProbeRegionRegistrationAction)action;
- (void)start;
- (void)startPairedSceneDepth;
- (void)startMetadataOutputOnly;
- (void)requestStop;
- (void)stop;
@end

NS_ASSUME_NONNULL_END
