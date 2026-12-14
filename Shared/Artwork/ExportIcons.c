#include "SGArtworkDrawing.h"

#include <ImageIO/ImageIO.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static bool WriteIcon(const char *path, size_t side, bool appIcon) {
    CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGBitmapInfo alpha = appIcon ? kCGImageAlphaNoneSkipLast : kCGImageAlphaPremultipliedLast;
    CGContextRef context = CGBitmapContextCreate(NULL, side, side, 8, 0, colorSpace, alpha);
    CGColorSpaceRelease(colorSpace);
    if (!context) return false;

    CGContextTranslateCTM(context, 0, side);
    CGContextScaleCTM(context, 1, -1);
    if (appIcon) SGDrawAppIcon(context, side);
    else SGDrawArtwork(context, SGArtworkMark, CGSizeMake(side, side));

    CGImageRef image = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    if (!image) return false;

    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, strlen(path), false);
    CGImageDestinationRef destination = CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, NULL);
    CFRelease(url);
    bool written = false;
    if (destination) {
        CGImageDestinationAddImage(destination, image, NULL);
        written = CGImageDestinationFinalize(destination);
        CFRelease(destination);
    }
    CGImageRelease(image);
    return written;
}

int main(void) {
    const struct {
        const char *path;
        size_t side;
        bool appIcon;
    } icons[] = {
        {"Preferences/Resources/icon.png", 29, false},
        {"Preferences/Resources/icon@2x.png", 58, false},
        {"Preferences/Resources/icon@3x.png", 87, false},
        {"Playground/Resources/AppIcon60@2x.png", 120, true},
        {"Playground/Resources/AppIcon60@3x.png", 180, true},
        {"Playground/Resources/AppIcon76@2x.png", 152, true},
        {"Playground/Resources/AppIconPadPro@2x.png", 167, true},
    };
    for (size_t i = 0; i < sizeof(icons) / sizeof(icons[0]); i++) {
        if (!WriteIcon(icons[i].path, icons[i].side, icons[i].appIcon)) {
            fprintf(stderr, "Could not write %s\n", icons[i].path);
            return EXIT_FAILURE;
        }
    }
    return EXIT_SUCCESS;
}
