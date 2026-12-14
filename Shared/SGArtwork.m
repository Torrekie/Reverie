#import "SGArtwork.h"

UIImage *SGArtworkImage(SGArtwork artwork, CGSize size) {
    NSString *key = [NSString stringWithFormat:@"%d:%@", artwork, NSStringFromCGSize(size)];
    static NSCache<NSString *, UIImage *> *images;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        images = [NSCache new];
        images.countLimit = 24;
    });
    UIImage *image = [images objectForKey:key];
    if (image) return image;

    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    image = [[renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        SGDrawArtwork(context.CGContext, artwork, size);
    }] imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    [images setObject:image forKey:key];
    return image;
}

UIImage *SGReadingModeImage(NSString *module, NSString *mode, CGSize size) {
    if ([mode isEqual:@"native"]) return SGArtworkImage(SGArtworkAwake, size);
    if ([mode isEqual:@"spoof"]) {
        return SGArtworkImage([module isEqual:@"appList"] ? SGArtworkHiddenReading : SGArtworkDreaming, size);
    }
    if ([mode isEqual:@"unavailable"]) {
        BOOL substitutesValue = [module isEqual:@"region"] || [module isEqual:@"vpn"];
        return SGArtworkImage(substitutesValue ? SGArtworkDreaming : SGArtworkHiddenReading, size);
    }
    return nil;
}
