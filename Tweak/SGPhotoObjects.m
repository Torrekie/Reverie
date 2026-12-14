#import "SGPhotoObjects.h"
#import "../Shared/SGSystemImagePath.h"
#import <ImageIO/ImageIO.h>
#import <IOSurface/IOSurfaceRef.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static Class SGPhotoClass;
static Class SGPhotoResolvedClass;
static char SGPhotoValuesKey;
static char SGPhotoResolvedValuesKey;

// Each declaration also supplies the selector and the compiler's complete method
// encoding for the runtime comparison. ARC calls both as consuming initializers.
@protocol SGNativePhotoInitializer
- (instancetype)initWithTimestamp:(CMTime)timestamp
                     photoSurface:(IOSurfaceRef)photoSurface
                 photoSurfaceSize:(uint64_t)photoSurfaceSize
                processedFileType:(AVFileType)fileType
              previewPhotoSurface:(IOSurfaceRef)preview
   embeddedThumbnailSourceSurface:(IOSurfaceRef)thumbnail
                         metadata:(NSDictionary *)metadata
                 depthDataSurface:(IOSurfaceRef)depth
          depthMetadataDictionary:(NSDictionary *)depthMetadata
      portraitEffectsMatteSurface:(IOSurfaceRef)portrait
portraitEffectsMatteMetadataDictionary:(NSDictionary *)portraitMetadata
     hairSegmentationMatteSurface:(IOSurfaceRef)hair
hairSegmentationMatteMetadataDictionary:(NSDictionary *)hairMetadata
     skinSegmentationMatteSurface:(IOSurfaceRef)skin
skinSegmentationMatteMetadataDictionary:(NSDictionary *)skinMetadata
    teethSegmentationMatteSurface:(IOSurfaceRef)teeth
teethSegmentationMatteMetadataDictionary:(NSDictionary *)teethMetadata
  glassesSegmentationMatteSurface:(IOSurfaceRef)glasses
glassesSegmentationMatteMetadataDictionary:(NSDictionary *)glassesMetadata
                   captureRequest:(id)request
                  bracketSettings:(AVCaptureBracketedStillImageSettings *)bracketSettings
                    sequenceCount:(uint64_t)sequenceCount
                       photoCount:(uint64_t)photoCount
     expectedPhotoProcessingFlags:(uint32_t)flags
                 sourceDeviceType:(AVCaptureDeviceType)sourceDeviceType __attribute__((objc_method_family(init)));
@end

@protocol SGNativeResolvedPhotoInitializer
- (instancetype)_initWithUniqueID:(int64_t)uniqueID
                  photoDimensions:(CMVideoDimensions)dimensions
               rawPhotoDimensions:(CMVideoDimensions)rawDimensions
                previewDimensions:(CMVideoDimensions)preview
      embeddedThumbnailDimensions:(CMVideoDimensions)thumbnail
   rawEmbeddedThumbnailDimensions:(CMVideoDimensions)rawThumbnail
            livePhotoMovieEnabled:(BOOL)livePhotoEnabled
         livePhotoMovieDimensions:(CMVideoDimensions)livePhoto
    portraitEffectsMatteDimensions:(CMVideoDimensions)portrait
  hairSegmentationMatteDimensions:(CMVideoDimensions)hair
  skinSegmentationMatteDimensions:(CMVideoDimensions)skin
 teethSegmentationMatteDimensions:(CMVideoDimensions)teeth
glassesSegmentationMatteDimensions:(CMVideoDimensions)glasses
spatialOverCapturePhotoDimensions:(CMVideoDimensions)spatialOverCapture
                 turboModeEnabled:(BOOL)turboMode
                     flashEnabled:(BOOL)flash
           redEyeReductionEnabled:(BOOL)redEye
                       HDREnabled:(BOOL)hdr
      adjustedPhotoFiltersEnabled:(BOOL)adjustedFilters
          EV0PhotoDeliveryEnabled:(BOOL)ev0Delivery
   stillImageStabilizationEnabled:(BOOL)stabilization
       virtualDeviceFusionEnabled:(BOOL)fusion
               squareCropEnabled:(BOOL)squareCrop
     deferredPhotoProxyDimensions:(CMVideoDimensions)deferred
         photoProcessingTimeRange:(CMTimeRange)timeRange
contentAwareDistortionCorrectionEnabled:(BOOL)distortionCorrection
                    photoManifest:(id)manifest
   digitalFlashUserInterfaceHints:(uint64_t)flashHints
digitalFlashUserInterfaceRGBEstimate:(id)flashEstimate
captureBeforeResolvingSettingsEnabled:(BOOL)captureBeforeResolving __attribute__((objc_method_family(init)));
@end

// The portrait-only selector has two encodings for all five surfaces.
// Both use the same resolved settings. Keep the pointer types exact even
// though the factory always passes null surfaces.
@protocol SGPortraitPhotoInitializer
- (instancetype)initWithTimestamp:(CMTime)timestamp photoSurface:(void *)photoSurface photoSurfaceSize:(uint64_t)size
    previewPhotoSurface:(void *)preview embeddedThumbnailSourceSurface:(void *)thumbnail metadata:(NSDictionary *)metadata
    depthDataSurface:(void *)depth depthMetadataDictionary:(NSDictionary *)depthMetadata
    portraitEffectsMatteSurface:(void *)portrait portraitEffectsMatteMetadataDictionary:(NSDictionary *)portraitMetadata
    captureRequest:(id)request bracketSettings:(AVCaptureBracketedStillImageSettings *)bracketSettings
    sequenceCount:(uint64_t)sequenceCount photoCount:(uint64_t)photoCount expectedPhotoProcessingFlags:(uint32_t)flags
    sourceDeviceType:(AVCaptureDeviceType)sourceDeviceType __attribute__((objc_method_family(init)));
@end

@protocol SGPortraitSurfacePhotoInitializer
- (instancetype)initWithTimestamp:(CMTime)timestamp photoSurface:(IOSurfaceRef)photoSurface photoSurfaceSize:(uint64_t)size
    previewPhotoSurface:(IOSurfaceRef)preview embeddedThumbnailSourceSurface:(IOSurfaceRef)thumbnail metadata:(NSDictionary *)metadata
    depthDataSurface:(IOSurfaceRef)depth depthMetadataDictionary:(NSDictionary *)depthMetadata
    portraitEffectsMatteSurface:(IOSurfaceRef)portrait portraitEffectsMatteMetadataDictionary:(NSDictionary *)portraitMetadata
    captureRequest:(id)request bracketSettings:(AVCaptureBracketedStillImageSettings *)bracketSettings
    sequenceCount:(uint64_t)sequenceCount photoCount:(uint64_t)photoCount expectedPhotoProcessingFlags:(uint32_t)flags
    sourceDeviceType:(AVCaptureDeviceType)sourceDeviceType __attribute__((objc_method_family(init)));
@end

@protocol SGPortraitResolvedPhotoInitializer
- (instancetype)_initWithUniqueID:(int64_t)uniqueID photoDimensions:(CMVideoDimensions)dimensions
    rawPhotoDimensions:(CMVideoDimensions)rawDimensions previewDimensions:(CMVideoDimensions)preview
    embeddedThumbnailDimensions:(CMVideoDimensions)thumbnail rawEmbeddedThumbnailDimensions:(CMVideoDimensions)rawThumbnail
    livePhotoMovieEnabled:(BOOL)livePhotoEnabled livePhotoMovieDimensions:(CMVideoDimensions)livePhoto
    portraitEffectsMatteDimensions:(CMVideoDimensions)portrait turboModeEnabled:(BOOL)turboMode
    flashEnabled:(BOOL)flash redEyeReductionEnabled:(BOOL)redEye HDREnabled:(BOOL)hdr
    adjustedPhotoFiltersEnabled:(BOOL)adjustedFilters EV0PhotoDeliveryEnabled:(BOOL)ev0Delivery
    stillImageStabilizationEnabled:(BOOL)stabilization dualCameraFusionEnabled:(BOOL)fusion
    squareCropEnabled:(BOOL)squareCrop photoManifest:(id)manifest __attribute__((objc_method_family(init)));
@end

@protocol SGSemanticPhotoInitializer
- (instancetype)initWithTimestamp:(CMTime)timestamp photoSurface:(IOSurfaceRef)photoSurface photoSurfaceSize:(uint64_t)size
    processedFileType:(AVFileType)fileType previewPhotoSurface:(IOSurfaceRef)preview
    embeddedThumbnailSourceSurface:(IOSurfaceRef)thumbnail metadata:(NSDictionary *)metadata
    depthDataSurface:(IOSurfaceRef)depth depthMetadataDictionary:(NSDictionary *)depthMetadata
    portraitEffectsMatteSurface:(IOSurfaceRef)portrait portraitEffectsMatteMetadataDictionary:(NSDictionary *)portraitMetadata
    hairSegmentationMatteSurface:(IOSurfaceRef)hair hairSegmentationMatteMetadataDictionary:(NSDictionary *)hairMetadata
    skinSegmentationMatteSurface:(IOSurfaceRef)skin skinSegmentationMatteMetadataDictionary:(NSDictionary *)skinMetadata
    teethSegmentationMatteSurface:(IOSurfaceRef)teeth teethSegmentationMatteMetadataDictionary:(NSDictionary *)teethMetadata
    captureRequest:(id)request bracketSettings:(AVCaptureBracketedStillImageSettings *)bracketSettings
    sequenceCount:(uint64_t)sequenceCount photoCount:(uint64_t)photoCount expectedPhotoProcessingFlags:(uint32_t)flags
    sourceDeviceType:(AVCaptureDeviceType)sourceDeviceType __attribute__((objc_method_family(init)));
@end

@protocol SGSemanticResolvedPhotoInitializer
- (instancetype)_initWithUniqueID:(int64_t)uniqueID photoDimensions:(CMVideoDimensions)dimensions
    rawPhotoDimensions:(CMVideoDimensions)rawDimensions previewDimensions:(CMVideoDimensions)preview
    embeddedThumbnailDimensions:(CMVideoDimensions)thumbnail rawEmbeddedThumbnailDimensions:(CMVideoDimensions)rawThumbnail
    livePhotoMovieEnabled:(BOOL)livePhotoEnabled livePhotoMovieDimensions:(CMVideoDimensions)livePhoto
    portraitEffectsMatteDimensions:(CMVideoDimensions)portrait hairSegmentationMatteDimensions:(CMVideoDimensions)hair
    skinSegmentationMatteDimensions:(CMVideoDimensions)skin teethSegmentationMatteDimensions:(CMVideoDimensions)teeth
    spatialOverCapturePhotoDimensions:(CMVideoDimensions)spatialOverCapture turboModeEnabled:(BOOL)turboMode
    flashEnabled:(BOOL)flash redEyeReductionEnabled:(BOOL)redEye HDREnabled:(BOOL)hdr
    adjustedPhotoFiltersEnabled:(BOOL)adjustedFilters EV0PhotoDeliveryEnabled:(BOOL)ev0Delivery
    stillImageStabilizationEnabled:(BOOL)stabilization virtualDeviceFusionEnabled:(BOOL)fusion
    squareCropEnabled:(BOOL)squareCrop deferredPhotoProxyDimensions:(CMVideoDimensions)deferred
    photoProcessingTimeRange:(CMTimeRange)timeRange photoManifest:(id)manifest __attribute__((objc_method_family(init)));
@end

typedef NS_ENUM(NSUInteger, SGPhotoInitializerPair) {
    SGPhotoPairGlasses,
    SGPhotoPairSemantic,
    SGPhotoPairPortrait,
    SGPhotoPairPortraitSurface,
};

static SGPhotoInitializerPair SGPhotoPair;

BOOL SGIsSyntheticPhoto(id photo) {
    return SGPhotoClass && object_getClass(photo) == SGPhotoClass;
}

@interface SGPhotoValues : NSObject
@property(nonatomic, copy) NSData *jpeg;
@property(nonatomic) CMTime timestamp;
@property(nonatomic, strong) AVCaptureResolvedPhotoSettings *resolvedSettings;
@property(nonatomic) NSInteger photoCount;
@property(nonatomic) BOOL raw;
@property(nonatomic, strong) AVCaptureBracketedStillImageSettings *bracketSettings;
@property(nonatomic) NSInteger sequenceCount;
@end
@implementation SGPhotoValues
@end

@interface SGPhotoResolvedValues : NSObject
@property(nonatomic) int64_t uniqueID;
@property(nonatomic) CMVideoDimensions dimensions;
@property(nonatomic) NSUInteger expectedCount;
@end
@implementation SGPhotoResolvedValues
@end

static SGPhotoValues *SGPhotoPayload(id photo) {
    return objc_getAssociatedObject(photo, &SGPhotoValuesKey);
}

static SGPhotoResolvedValues *SGPhotoResolvedPayload(id settings) {
    return objc_getAssociatedObject(settings, &SGPhotoResolvedValuesKey);
}

static CGImageRef SGPhotoImage(NSData *jpeg) CF_RETURNS_NOT_RETAINED {
    if (!jpeg) return NULL;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)jpeg, NULL);
    if (!source) return NULL;
    CGImageRef created = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    CFRelease(source);
    // Each getter call creates its own image. The +0 result lives in the caller's
    // autorelease pool; retaining it also makes it independent of the photo.
    __autoreleasing id image = CFBridgingRelease(created);
    return (__bridge CGImageRef)image;
}

// The runtime subclasses use only ABI-matching getters present on the native
// classes. Their getter implementations read the synthetic payload.
@interface SGPhotoMethods : NSObject
- (CMTime)timestamp;
- (BOOL)isRawPhoto;
- (CVPixelBufferRef)pixelBuffer NS_RETURNS_INNER_POINTER;
- (CVPixelBufferRef)previewPixelBuffer NS_RETURNS_INNER_POINTER;
- (NSDictionary *)embeddedThumbnailPhotoFormat;
- (AVDepthData *)depthData;
- (AVPortraitEffectsMatte *)portraitEffectsMatte;
- (id)semanticSegmentationMatteForType:(NSString *)type;
- (NSDictionary *)metadata;
- (AVCameraCalibrationData *)cameraCalibrationData;
- (AVCaptureResolvedPhotoSettings *)resolvedSettings;
- (NSInteger)photoCount;
- (AVCaptureDeviceType)sourceDeviceType;
- (NSData *)fileDataRepresentation;
- (NSData *)fileDataRepresentationWithCustomizer:(id<AVCapturePhotoFileDataRepresentationCustomizer>)customizer;
- (NSData *)fileDataRepresentationWithReplacementMetadata:(NSDictionary *)metadata
    replacementEmbeddedThumbnailPhotoFormat:(NSDictionary *)format
    replacementEmbeddedThumbnailPixelBuffer:(CVPixelBufferRef)buffer
    replacementDepthData:(AVDepthData *)depth;
- (CGImageRef)CGImageRepresentation CF_RETURNS_NOT_RETAINED;
- (CGImageRef)previewCGImageRepresentation CF_RETURNS_NOT_RETAINED;
- (AVCaptureBracketedStillImageSettings *)bracketSettings;
- (NSInteger)sequenceCount;
- (AVCaptureLensStabilizationStatus)lensStabilizationStatus;
@end

@implementation SGPhotoMethods
- (CMTime)timestamp { return SGPhotoPayload(self).timestamp; }
- (BOOL)isRawPhoto { return SGPhotoPayload(self).raw; }
- (CVPixelBufferRef)pixelBuffer { return NULL; }
- (CVPixelBufferRef)previewPixelBuffer { return NULL; }
- (NSDictionary *)embeddedThumbnailPhotoFormat { return nil; }
- (AVDepthData *)depthData { return nil; }
- (AVPortraitEffectsMatte *)portraitEffectsMatte { return nil; }
- (id)semanticSegmentationMatteForType:(NSString *)type { return nil; }
- (NSDictionary *)metadata { return @{}; }
- (AVCameraCalibrationData *)cameraCalibrationData { return nil; }
- (AVCaptureResolvedPhotoSettings *)resolvedSettings { return SGPhotoPayload(self).resolvedSettings; }
- (NSInteger)photoCount { return SGPhotoPayload(self).photoCount; }
- (AVCaptureDeviceType)sourceDeviceType { return nil; }
- (NSData *)fileDataRepresentation { return SGPhotoPayload(self).jpeg; }
- (NSData *)fileDataRepresentationWithCustomizer:(id<AVCapturePhotoFileDataRepresentationCustomizer>)customizer {
    if (!customizer) [NSException raise:NSInvalidArgumentException format:@"A photo data customizer is required."];
    // A successful conversion must apply the caller's replacements. This bounded
    // factory offers no customized container conversion rather than ignoring them.
    return nil;
}
- (NSData *)fileDataRepresentationWithReplacementMetadata:(NSDictionary *)metadata
    replacementEmbeddedThumbnailPhotoFormat:(NSDictionary *)format
    replacementEmbeddedThumbnailPixelBuffer:(CVPixelBufferRef)buffer
    replacementDepthData:(AVDepthData *)depth { return nil; }
- (CGImageRef)CGImageRepresentation { return SGPhotoImage(SGPhotoPayload(self).jpeg); }
- (CGImageRef)previewCGImageRepresentation { return NULL; }
- (AVCaptureBracketedStillImageSettings *)bracketSettings { return SGPhotoPayload(self).bracketSettings; }
- (NSInteger)sequenceCount { return SGPhotoPayload(self).sequenceCount; }
- (AVCaptureLensStabilizationStatus)lensStabilizationStatus { return AVCaptureLensStabilizationStatusOff; }
- (NSString *)description {
    SGPhotoValues *values = SGPhotoPayload(self);
    return [NSString stringWithFormat:@"<AVCapturePhoto: photoCount=%ld; raw=%@>",
        (long)values.photoCount, values.raw ? @"YES" : @"NO"];
}
- (NSString *)debugDescription { return [self description]; }
@end

@interface SGPhotoResolvedMethods : NSObject
- (int64_t)uniqueID;
- (CMVideoDimensions)photoDimensions;
- (CMVideoDimensions)rawPhotoDimensions;
- (CMVideoDimensions)previewDimensions;
- (CMVideoDimensions)embeddedThumbnailDimensions;
- (CMVideoDimensions)rawEmbeddedThumbnailDimensions;
- (CMVideoDimensions)portraitEffectsMatteDimensions;
- (CMVideoDimensions)dimensionsForSemanticSegmentationMatteOfType:(NSString *)type;
- (CMVideoDimensions)livePhotoMovieDimensions;
- (BOOL)isFlashEnabled;
- (BOOL)isRedEyeReductionEnabled;
- (CMVideoDimensions)deferredPhotoProxyDimensions;
- (BOOL)isStillImageStabilizationEnabled;
- (BOOL)isVirtualDeviceFusionEnabled;
- (BOOL)isDualCameraFusionEnabled;
- (NSUInteger)expectedPhotoCount;
- (CMTimeRange)photoProcessingTimeRange;
- (BOOL)isContentAwareDistortionCorrectionEnabled;
- (BOOL)isFastCapturePrioritizationEnabled;
@end

@implementation SGPhotoResolvedMethods
- (int64_t)uniqueID { return SGPhotoResolvedPayload(self).uniqueID; }
- (CMVideoDimensions)photoDimensions { return SGPhotoResolvedPayload(self).dimensions; }
- (CMVideoDimensions)rawPhotoDimensions { return (CMVideoDimensions){0, 0}; }
- (CMVideoDimensions)previewDimensions { return (CMVideoDimensions){0, 0}; }
- (CMVideoDimensions)embeddedThumbnailDimensions { return (CMVideoDimensions){0, 0}; }
- (CMVideoDimensions)rawEmbeddedThumbnailDimensions { return (CMVideoDimensions){0, 0}; }
- (CMVideoDimensions)portraitEffectsMatteDimensions { return (CMVideoDimensions){0, 0}; }
- (CMVideoDimensions)dimensionsForSemanticSegmentationMatteOfType:(NSString *)type { return (CMVideoDimensions){0, 0}; }
- (CMVideoDimensions)livePhotoMovieDimensions { return (CMVideoDimensions){0, 0}; }
- (BOOL)isFlashEnabled { return NO; }
- (BOOL)isRedEyeReductionEnabled { return NO; }
- (CMVideoDimensions)deferredPhotoProxyDimensions { return (CMVideoDimensions){0, 0}; }
- (BOOL)isStillImageStabilizationEnabled { return NO; }
- (BOOL)isVirtualDeviceFusionEnabled { return NO; }
- (BOOL)isDualCameraFusionEnabled { return NO; }
- (NSUInteger)expectedPhotoCount { return SGPhotoResolvedPayload(self).expectedCount; }
- (CMTimeRange)photoProcessingTimeRange { return (CMTimeRange){kCMTimeZero, kCMTimeZero}; }
- (BOOL)isContentAwareDistortionCorrectionEnabled { return NO; }
- (BOOL)isFastCapturePrioritizationEnabled { return NO; }
- (NSString *)description {
    SGPhotoResolvedValues *values = SGPhotoResolvedPayload(self);
    return [NSString stringWithFormat:@"<AVCaptureResolvedPhotoSettings: uniqueID=%lld; expectedPhotoCount=%lu>",
        (long long)values.uniqueID, (unsigned long)values.expectedCount];
}
- (NSString *)debugDescription { return [self description]; }
@end

static const void *SGPhotoImplementationAddress(IMP implementation) {
    const void *address = (const void *)implementation;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    return address;
}

static BOOL SGPhotoMethodMatchesTypes(Method actual, const char *types) {
    if (!actual || !types) return NO;
    NSMethodSignature *left = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(actual)];
    NSMethodSignature *right = [NSMethodSignature signatureWithObjCTypes:types];
    if (left.numberOfArguments != right.numberOfArguments || strcmp(left.methodReturnType, right.methodReturnType)) return NO;
    for (NSUInteger i = 0; i < left.numberOfArguments; i++)
        if (strcmp([left getArgumentTypeAtIndex:i], [right getArgumentTypeAtIndex:i])) return NO;
    return YES;
}

BOOL SGPhotoCaptureImage(const char *path) {
    return SGSystemImagePathMatches(path, "/System/Library/PrivateFrameworks/AVFCapture.framework/AVFCapture") ||
        SGSystemImagePathMatches(path, "/System/Library/Frameworks/AVFoundation.framework/AVFoundation");
}

BOOL SGPhotoFoundationImage(const char *path) {
    return SGSystemImagePathMatches(path, "/System/Library/Frameworks/Foundation.framework/Foundation");
}

static BOOL SGPhotoHasNativeInitializer(Class cls, Protocol *declaration, const char *path) {
    unsigned int count = 0;
    struct objc_method_description *methods = protocol_copyMethodDescriptionList(declaration, YES, YES, &count);
    BOOL matches = NO;
    if (count == 1) {
        SEL selector = methods[0].name;
        Method method = class_getInstanceMethod(cls, selector);
        if (SGPhotoMethodMatchesTypes(method, methods[0].types) &&
            method != class_getInstanceMethod(class_getSuperclass(cls), selector)) {
            Dl_info image = {0};
            matches = dladdr(SGPhotoImplementationAddress(method_getImplementation(method)), &image) &&
                image.dli_fname && !strcmp(image.dli_fname, path);
        }
    }
    free(methods);
    return matches;
}

static BOOL SGPhotoCopyMethods(Class native, Class provider, Class subclass, NSArray<NSString *> *required, NSString **failure) {
    for (NSString *name in required)
        if (!class_getInstanceMethod(native, NSSelectorFromString(name))) {
            if (failure) *failure = [NSString stringWithFormat:@"%@ required selector -%@ is missing", NSStringFromClass(native), name];
            return NO;
        }
    unsigned int count = 0;
    Method *methods = class_copyMethodList(provider, &count);
    BOOL copied = YES;
    for (unsigned int i = 0; i < count; i++) {
        SEL selector = method_getName(methods[i]);
        Method actual = class_getInstanceMethod(native, selector);
        // Optional newer getters retain their native absence on older images.
        if (!actual) continue;
        if (!SGPhotoMethodMatchesTypes(actual, method_getTypeEncoding(methods[i]))) {
            if (failure) *failure = [NSString stringWithFormat:@"%@ -%@ ABI differs from provider (native: %s; provider: %s)",
                NSStringFromClass(native), NSStringFromSelector(selector), method_getTypeEncoding(actual), method_getTypeEncoding(methods[i])];
            copied = NO; break;
        }
        if (!class_addMethod(subclass, selector, method_getImplementation(methods[i]), method_getTypeEncoding(actual))) {
            if (failure) *failure = [NSString stringWithFormat:@"%@ -%@ could not be added to %@", NSStringFromClass(native), NSStringFromSelector(selector), NSStringFromClass(subclass)];
            copied = NO; break;
        }
    }
    free(methods);
    return copied;
}

BOOL SGPreparePhotoObjects(NSString **failure) {
    static dispatch_once_t once;
    static BOOL ready;
    static NSString *firstFailure;
    dispatch_once(&once, ^{
        Class photo = NSClassFromString(@"AVCapturePhoto"), resolved = NSClassFromString(@"AVCaptureResolvedPhotoSettings");
        NSString *reason;
        const char *path = photo ? class_getImageName(photo) : NULL;
        const char *resolvedPath = resolved ? class_getImageName(resolved) : NULL;
        if (!path || !resolvedPath || strcmp(path, resolvedPath) || !SGPhotoCaptureImage(path)) {
            firstFailure = @"Photo and resolved settings must come from the same system capture framework";
            return;
        }
        Protocol *resolvedInitializer;
        if (SGPhotoHasNativeInitializer(photo, @protocol(SGNativePhotoInitializer), path)) {
            SGPhotoPair = SGPhotoPairGlasses;
            resolvedInitializer = @protocol(SGNativeResolvedPhotoInitializer);
        } else if (SGPhotoHasNativeInitializer(photo, @protocol(SGSemanticPhotoInitializer), path)) {
            SGPhotoPair = SGPhotoPairSemantic;
            resolvedInitializer = @protocol(SGSemanticResolvedPhotoInitializer);
        } else if (SGPhotoHasNativeInitializer(photo, @protocol(SGPortraitSurfacePhotoInitializer), path)) {
            SGPhotoPair = SGPhotoPairPortraitSurface;
            resolvedInitializer = @protocol(SGPortraitResolvedPhotoInitializer);
        } else if (SGPhotoHasNativeInitializer(photo, @protocol(SGPortraitPhotoInitializer), path)) {
            SGPhotoPair = SGPhotoPairPortrait;
            resolvedInitializer = @protocol(SGPortraitResolvedPhotoInitializer);
        } else {
            firstFailure = @"AVCapturePhoto native initializer is missing or its ABI or implementation differs";
            return;
        }
        if (!SGPhotoHasNativeInitializer(resolved, resolvedInitializer, path)) {
            firstFailure = @"AVCaptureResolvedPhotoSettings native initializer does not match the photo initializer";
            return;
        }
        Class photoSubclass = objc_allocateClassPair(photo, "SGReverieCapturePhoto", 0);
        Class resolvedSubclass = objc_allocateClassPair(resolved, "SGReverieResolvedPhotoSettings", 0);
        if (!photoSubclass || !resolvedSubclass) {
            firstFailure = [NSString stringWithFormat:@"Could not allocate %@ subclass", !photoSubclass ? @"AVCapturePhoto" : @"AVCaptureResolvedPhotoSettings"];
            if (photoSubclass) objc_disposeClassPair(photoSubclass);
            if (resolvedSubclass) objc_disposeClassPair(resolvedSubclass);
            return;
        }
        NSArray *photoRequired = @[@"timestamp", @"isRawPhoto", @"pixelBuffer", @"previewPixelBuffer", @"metadata",
            @"resolvedSettings", @"photoCount", @"fileDataRepresentation", @"CGImageRepresentation", @"description", @"debugDescription"];
        NSArray *resolvedRequired = @[@"uniqueID", @"photoDimensions", @"rawPhotoDimensions", @"previewDimensions",
            @"expectedPhotoCount", @"description", @"debugDescription"];
        if (!SGPhotoCopyMethods(photo, SGPhotoMethods.class, photoSubclass, photoRequired, &reason) ||
            !SGPhotoCopyMethods(resolved, SGPhotoResolvedMethods.class, resolvedSubclass, resolvedRequired, &reason)) {
            firstFailure = reason;
            objc_disposeClassPair(photoSubclass); objc_disposeClassPair(resolvedSubclass); return;
        }
        objc_registerClassPair(resolvedSubclass);
        objc_registerClassPair(photoSubclass);
        SGPhotoResolvedClass = resolvedSubclass;
        SGPhotoClass = photoSubclass;
        ready = YES;
    });
    if (failure) *failure = firstFailure;
    return ready;
}

AVCaptureResolvedPhotoSettings *SGCreatePhotoResolvedSettings(int64_t uniqueID, CMVideoDimensions dimensions, NSUInteger expectedCount) {
    if (!SGPhotoResolvedClass) return nil;
    CMVideoDimensions zero = {0, 0};
    id resolved;
    if (SGPhotoPair == SGPhotoPairPortrait || SGPhotoPair == SGPhotoPairPortraitSurface) {
        resolved = [(id<SGPortraitResolvedPhotoInitializer>)[SGPhotoResolvedClass alloc]
            _initWithUniqueID:uniqueID photoDimensions:dimensions rawPhotoDimensions:zero previewDimensions:zero
            embeddedThumbnailDimensions:zero rawEmbeddedThumbnailDimensions:zero
            livePhotoMovieEnabled:NO livePhotoMovieDimensions:zero portraitEffectsMatteDimensions:zero
            turboModeEnabled:NO flashEnabled:NO redEyeReductionEnabled:NO HDREnabled:NO
            adjustedPhotoFiltersEnabled:NO EV0PhotoDeliveryEnabled:NO stillImageStabilizationEnabled:NO
            dualCameraFusionEnabled:NO squareCropEnabled:NO photoManifest:nil];
    } else if (SGPhotoPair == SGPhotoPairSemantic) {
        resolved = [(id<SGSemanticResolvedPhotoInitializer>)[SGPhotoResolvedClass alloc]
            _initWithUniqueID:uniqueID photoDimensions:dimensions rawPhotoDimensions:zero previewDimensions:zero
            embeddedThumbnailDimensions:zero rawEmbeddedThumbnailDimensions:zero
            livePhotoMovieEnabled:NO livePhotoMovieDimensions:zero portraitEffectsMatteDimensions:zero
            hairSegmentationMatteDimensions:zero skinSegmentationMatteDimensions:zero
            teethSegmentationMatteDimensions:zero spatialOverCapturePhotoDimensions:zero
            turboModeEnabled:NO flashEnabled:NO redEyeReductionEnabled:NO HDREnabled:NO
            adjustedPhotoFiltersEnabled:NO EV0PhotoDeliveryEnabled:NO stillImageStabilizationEnabled:NO
            virtualDeviceFusionEnabled:NO squareCropEnabled:NO deferredPhotoProxyDimensions:zero
            photoProcessingTimeRange:(CMTimeRange){kCMTimeZero, kCMTimeZero} photoManifest:nil];
    } else {
        resolved = [(id<SGNativeResolvedPhotoInitializer>)[SGPhotoResolvedClass alloc]
            _initWithUniqueID:uniqueID photoDimensions:dimensions rawPhotoDimensions:zero previewDimensions:zero
            embeddedThumbnailDimensions:zero rawEmbeddedThumbnailDimensions:zero
            livePhotoMovieEnabled:NO livePhotoMovieDimensions:zero portraitEffectsMatteDimensions:zero
            hairSegmentationMatteDimensions:zero skinSegmentationMatteDimensions:zero
            teethSegmentationMatteDimensions:zero glassesSegmentationMatteDimensions:zero
            spatialOverCapturePhotoDimensions:zero turboModeEnabled:NO flashEnabled:NO redEyeReductionEnabled:NO
            HDREnabled:NO adjustedPhotoFiltersEnabled:NO EV0PhotoDeliveryEnabled:NO stillImageStabilizationEnabled:NO
            virtualDeviceFusionEnabled:NO squareCropEnabled:NO deferredPhotoProxyDimensions:zero
            photoProcessingTimeRange:(CMTimeRange){kCMTimeZero, kCMTimeZero} contentAwareDistortionCorrectionEnabled:NO
            photoManifest:nil digitalFlashUserInterfaceHints:0 digitalFlashUserInterfaceRGBEstimate:nil
            captureBeforeResolvingSettingsEnabled:NO];
    }
    if (!resolved) return nil;
    SGPhotoResolvedValues *values = [SGPhotoResolvedValues new];
    values.uniqueID = uniqueID; values.dimensions = dimensions; values.expectedCount = expectedCount;
    objc_setAssociatedObject(resolved, &SGPhotoResolvedValuesKey, values, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return resolved;
}

AVCapturePhoto *SGCreateBlackPhoto(NSData *jpeg, CMTime timestamp, AVCaptureResolvedPhotoSettings *resolvedSettings,
    NSInteger photoCount, BOOL raw, AVCaptureBracketedStillImageSettings *bracketSettings, NSInteger sequenceCount) {
    if (!SGPhotoClass || !resolvedSettings) return nil;
    SGPhotoValues *values = [SGPhotoValues new];
    values.jpeg = raw ? nil : jpeg;
    values.timestamp = values.jpeg ? timestamp : kCMTimeInvalid;
    values.resolvedSettings = resolvedSettings;
    values.photoCount = photoCount; values.raw = raw;
    values.bracketSettings = bracketSettings; values.sequenceCount = sequenceCount;
    // Native storage owns its normal lifetime. Supply no surfaces or real
    // request, and specify JPEG on the two forms that take a file type.
    id photo;
    if (SGPhotoPair == SGPhotoPairPortraitSurface) {
        photo = [(id<SGPortraitSurfacePhotoInitializer>)[SGPhotoClass alloc]
            initWithTimestamp:values.timestamp photoSurface:NULL photoSurfaceSize:0
            previewPhotoSurface:NULL embeddedThumbnailSourceSurface:NULL metadata:nil
            depthDataSurface:NULL depthMetadataDictionary:nil
            portraitEffectsMatteSurface:NULL portraitEffectsMatteMetadataDictionary:nil
            captureRequest:nil bracketSettings:bracketSettings sequenceCount:sequenceCount photoCount:photoCount
            expectedPhotoProcessingFlags:0 sourceDeviceType:nil];
    } else if (SGPhotoPair == SGPhotoPairPortrait) {
        photo = [(id<SGPortraitPhotoInitializer>)[SGPhotoClass alloc]
            initWithTimestamp:values.timestamp photoSurface:NULL photoSurfaceSize:0
            previewPhotoSurface:NULL embeddedThumbnailSourceSurface:NULL metadata:nil
            depthDataSurface:NULL depthMetadataDictionary:nil
            portraitEffectsMatteSurface:NULL portraitEffectsMatteMetadataDictionary:nil
            captureRequest:nil bracketSettings:bracketSettings sequenceCount:sequenceCount photoCount:photoCount
            expectedPhotoProcessingFlags:0 sourceDeviceType:nil];
    } else if (SGPhotoPair == SGPhotoPairSemantic) {
        photo = [(id<SGSemanticPhotoInitializer>)[SGPhotoClass alloc]
            initWithTimestamp:values.timestamp photoSurface:NULL photoSurfaceSize:0 processedFileType:AVFileTypeJPEG
            previewPhotoSurface:NULL embeddedThumbnailSourceSurface:NULL metadata:nil
            depthDataSurface:NULL depthMetadataDictionary:nil
            portraitEffectsMatteSurface:NULL portraitEffectsMatteMetadataDictionary:nil
            hairSegmentationMatteSurface:NULL hairSegmentationMatteMetadataDictionary:nil
            skinSegmentationMatteSurface:NULL skinSegmentationMatteMetadataDictionary:nil
            teethSegmentationMatteSurface:NULL teethSegmentationMatteMetadataDictionary:nil
            captureRequest:nil bracketSettings:bracketSettings sequenceCount:sequenceCount photoCount:photoCount
            expectedPhotoProcessingFlags:0 sourceDeviceType:nil];
    } else {
        photo = [(id<SGNativePhotoInitializer>)[SGPhotoClass alloc]
            initWithTimestamp:values.timestamp photoSurface:NULL photoSurfaceSize:0 processedFileType:AVFileTypeJPEG
            previewPhotoSurface:NULL embeddedThumbnailSourceSurface:NULL metadata:nil
            depthDataSurface:NULL depthMetadataDictionary:nil
            portraitEffectsMatteSurface:NULL portraitEffectsMatteMetadataDictionary:nil
            hairSegmentationMatteSurface:NULL hairSegmentationMatteMetadataDictionary:nil
            skinSegmentationMatteSurface:NULL skinSegmentationMatteMetadataDictionary:nil
            teethSegmentationMatteSurface:NULL teethSegmentationMatteMetadataDictionary:nil
            glassesSegmentationMatteSurface:NULL glassesSegmentationMatteMetadataDictionary:nil
            captureRequest:nil bracketSettings:bracketSettings sequenceCount:sequenceCount photoCount:photoCount
            expectedPhotoProcessingFlags:0 sourceDeviceType:nil];
    }
    if (!photo) return nil;
    objc_setAssociatedObject(photo, &SGPhotoValuesKey, values, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return photo;
}
