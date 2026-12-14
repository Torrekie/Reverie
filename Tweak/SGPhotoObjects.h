#import <AVFoundation/AVCapturePhotoOutput.h>

NS_ASSUME_NONNULL_BEGIN

__attribute__((visibility("hidden"))) BOOL SGPhotoCaptureImage(const char *path);
__attribute__((visibility("hidden"))) BOOL SGPhotoFoundationImage(const char *path);
FOUNDATION_EXPORT BOOL SGPreparePhotoObjects(NSString * _Nullable * _Nullable failure);
FOUNDATION_EXPORT BOOL SGIsSyntheticPhoto(id photo);
FOUNDATION_EXPORT AVCaptureResolvedPhotoSettings * _Nullable SGCreatePhotoResolvedSettings(
    int64_t uniqueID, CMVideoDimensions dimensions, NSUInteger expectedCount);
// A nil JPEG represents a processing error. RAW results are error placeholders;
// this factory does not encode RAW data or auxiliary photo resources.
FOUNDATION_EXPORT AVCapturePhoto * _Nullable SGCreateBlackPhoto(
    NSData * _Nullable jpeg, CMTime timestamp, AVCaptureResolvedPhotoSettings *resolvedSettings,
    NSInteger photoCount, BOOL raw, AVCaptureBracketedStillImageSettings * _Nullable bracketSettings,
    NSInteger sequenceCount);

NS_ASSUME_NONNULL_END
