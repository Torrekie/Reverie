#import <Foundation/Foundation.h>

@class AVCaptureSession;
BOOL SGCaptureSessionHasNativeStop(AVCaptureSession *session);

typedef NS_ENUM(NSUInteger, SGSystemCameraPickerTracking) {
    SGSystemCameraPickerUntracked,
    SGSystemCameraPickerTracksResults,
    SGSystemCameraPickerTracksCancellation,
};

SGSystemCameraPickerTracking SGTrackSystemCameraPickerResults(id picker, id cameraChild);
BOOL SGPrepareSystemCameraPickerResults(BOOL observeCancellation);
void SGCancelSystemCameraPickerResults(id cameraChild);
BOOL SGSuspendSystemCameraPickerChild(id cameraChild);
BOOL SGSystemCameraPickerRejectResult(id picker, const void *caller);

typedef NS_ENUM(NSUInteger, SGSystemCameraPickerCancellation) {
    SGSystemCameraPickerUnrelatedCancellation,
    SGSystemCameraPickerCurrentCancellation,
    SGSystemCameraPickerReplacedProtectedCancellation,
};

SGSystemCameraPickerCancellation SGSystemCameraPickerCancellationOrigin(id picker, id cameraChild, const void *caller);
