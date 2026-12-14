#import <UIKit/UIKit.h>
#import <mach-o/dyld.h>
#import <objc/runtime.h>
#include <string.h>
#import "../../Tweak/SGPhotoObjects.h"

static NSString *LoadedProductImage(void) {
    for (uint32_t index = 0; index < _dyld_image_count(); index++) {
        const char *path = _dyld_get_image_name(index);
        if (!path) continue;
        const char *slash = strrchr(path, '/');
        const char *name = slash ? slash + 1 : path;
        if (!strcmp(name, "Reverie.dylib") || !strcmp(name, "ReverieSensors.dylib"))
            return @(path);
    }
    return nil;
}

static id NativeBacking(id object) {
    Ivar ivar = object ? class_getInstanceVariable(object_getClass(object), "_internal") : NULL;
    const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
    return type && type[0] == '@' ? object_getIvar(object, ivar) : nil;
}

static NSData *BlackJPEG(void) {
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(16, 12), YES, 1);
    [UIColor.blackColor setFill];
    UIRectFill(CGRectMake(0, 0, 16, 12));
    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return image ? UIImageJPEGRepresentation(image, 1) : nil;
}

static BOOL AllPixelsBlack(CGImageRef image) {
    if (!image || CGImageGetWidth(image) != 16 || CGImageGetHeight(image) != 12) return NO;
    uint8_t pixels[16 * 12][4];
    memset(pixels, 0xa5, sizeof(pixels));
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels, 16, 12, 8, 16 * 4, rgb,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(rgb);
    if (!context) return NO;
    CGContextSetBlendMode(context, kCGBlendModeCopy);
    CGContextDrawImage(context, CGRectMake(0, 0, 16, 12), image);
    CGContextRelease(context);
    for (NSUInteger i = 0; i < 16 * 12; i++)
        if (pixels[i][0] || pixels[i][1] || pixels[i][2] || pixels[i][3] != 255) return NO;
    return YES;
}

static NSDictionary *ReadPhotoObjects(void) {
    NSString *product = LoadedProductImage();
    if (product) return @{@"passed": @NO, @"error": @"请停用此 App 的蝶梦注入后重新启动。", @"loadedImage": product};
    NSString *reason = nil;
    if (!SGPreparePhotoObjects(&reason))
        return @{@"passed": @NO, @"error": reason ?: @"照片工厂未就绪"};

    NSMutableDictionary<NSString *, NSNumber *> *checks = [NSMutableDictionary dictionary];
    __weak id weakResolved, weakResolvedBacking, weakErrorPhoto, weakErrorBacking, weakJPEGPhoto, weakJPEGBacking;
    CGImageRef retainedImage = NULL;
    @autoreleasepool {
        AVCaptureResolvedPhotoSettings *resolved = SGCreatePhotoResolvedSettings(417, (CMVideoDimensions){64, 48}, 3);
        if (!resolved) return @{@"passed": @NO, @"error": @"照片设置构造失败"};
        weakResolved = resolved;
        weakResolvedBacking = NativeBacking(resolved);
        checks[@"resolvedBacking"] = @(weakResolvedBacking != nil);
        CMVideoDimensions dimensions = resolved.photoDimensions;
        checks[@"resolvedFields"] = @(resolved.uniqueID == 417 && dimensions.width == 64 &&
            dimensions.height == 48 && resolved.expectedPhotoCount == 3);

        AVCapturePhoto *errorPhoto = SGCreateBlackPhoto(nil, kCMTimeZero, resolved, 2, YES, nil, 4);
        weakErrorPhoto = errorPhoto;
        weakErrorBacking = NativeBacking(errorPhoto);
        checks[@"errorPhotoBacking"] = @(weakErrorBacking != nil);
        checks[@"errorPhotoType"] = @(SGIsSyntheticPhoto(errorPhoto));
        checks[@"errorPhotoFields"] = @(errorPhoto && errorPhoto.resolvedSettings == resolved &&
            errorPhoto.photoCount == 2 && errorPhoto.rawPhoto && errorPhoto.sequenceCount == 4 &&
            !errorPhoto.bracketSettings && CMTIME_IS_INVALID(errorPhoto.timestamp));
        checks[@"errorPhotoEmptyResources"] = @(errorPhoto && !errorPhoto.fileDataRepresentation &&
            !errorPhoto.CGImageRepresentation && !errorPhoto.pixelBuffer && !errorPhoto.previewPixelBuffer &&
            !errorPhoto.previewCGImageRepresentation && !errorPhoto.depthData && !errorPhoto.portraitEffectsMatte &&
            !errorPhoto.cameraCalibrationData && [errorPhoto.metadata isEqual:@{}]);

        NSData *jpeg = BlackJPEG();
        CMTime timestamp = CMTimeMake(9, 2);
        AVCapturePhoto *photo = jpeg ? SGCreateBlackPhoto(jpeg, timestamp, resolved, 1, NO, nil, 0) : nil;
        weakJPEGPhoto = photo;
        weakJPEGBacking = NativeBacking(photo);
        checks[@"jpegPhotoBacking"] = @(weakJPEGBacking != nil);
        checks[@"jpegPhotoFields"] = @(SGIsSyntheticPhoto(photo) && photo.resolvedSettings == resolved &&
            !photo.rawPhoto && photo.photoCount == 1 && photo.sequenceCount == 0 &&
            CMTIME_COMPARE_INLINE(photo.timestamp, ==, timestamp));
        checks[@"jpegPhotoData"] = @(jpeg.length && [photo.fileDataRepresentation isEqual:jpeg]);
        CGImageRef image = photo.CGImageRepresentation;
        if (image) retainedImage = CGImageRetain(image);
        checks[@"jpegImageBlack"] = @(AllPixelsBlack(image));
    }
    checks[@"resolvedReleased"] = @(weakResolved == nil);
    checks[@"resolvedBackingReleased"] = @(weakResolvedBacking == nil);
    checks[@"errorPhotoReleased"] = @(weakErrorPhoto == nil);
    checks[@"errorPhotoBackingReleased"] = @(weakErrorBacking == nil);
    checks[@"jpegPhotoReleased"] = @(weakJPEGPhoto == nil);
    checks[@"jpegPhotoBackingReleased"] = @(weakJPEGBacking == nil);
    checks[@"retainedImageBlackAfterPhotoRelease"] = @(weakJPEGPhoto == nil && AllPixelsBlack(retainedImage));
    if (retainedImage) CGImageRelease(retainedImage);
    return @{@"passed": @(![checks.allValues containsObject:@NO]), @"checks": checks};
}

@interface PhotoFixtureApp : UIResponder <UIApplicationDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

@implementation PhotoFixtureApp
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIViewController *controller = [UIViewController new];
    UITextView *text = [[UITextView alloc] initWithFrame:controller.view.bounds];
    text.editable = NO;
    text.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    text.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    [controller.view addSubview:text];
    self.window.rootViewController = controller;
    [self.window makeKeyAndVisible];
    NSDictionary *result = ReadPhotoObjects();
    NSURL *directory = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *url = [directory URLByAppendingPathComponent:@"photo-objects.plist"];
    BOOL saved = [result writeToURL:url atomically:YES];
    text.text = [NSString stringWithFormat:@"%@\n%@", saved ? @"照片工厂检查" : @"检查结果写入失败", result];
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(PhotoFixtureApp.class)); }
}
