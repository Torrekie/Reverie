#include "SGArtworkDrawing.h"
#include "SGArtworkPalette.h"

#include <math.h>
#include <stdbool.h>
#include <stdint.h>

static const uint32_t Ink = SGIconInk;
static const uint32_t Iris = SGIconIris;
static const uint32_t Lilac = SGIconMist;
static const uint32_t Cream = SGIconPaper;
static const uint32_t Apricot = SGIconSun;
static const uint32_t Coral = SGIconBlush;
static const uint32_t Mint = SGIconFoam;
static const uint32_t Jade = SGIconJade;

static void FillColor(CGContextRef context, uint32_t rgb, CGFloat alpha) {
    CGContextSetRGBFillColor(context, ((rgb >> 16) & 255) / 255.0,
                            ((rgb >> 8) & 255) / 255.0, (rgb & 255) / 255.0, alpha);
}

static void StrokeColor(CGContextRef context, uint32_t rgb, CGFloat alpha) {
    CGContextSetRGBStrokeColor(context, ((rgb >> 16) & 255) / 255.0,
                              ((rgb >> 8) & 255) / 255.0, (rgb & 255) / 255.0, alpha);
}

static void Oval(CGContextRef context, CGRect rect, uint32_t color) {
    FillColor(context, color, 1);
    CGContextFillEllipseInRect(context, rect);
}

static void Line(CGContextRef context, CGPoint start, CGPoint end, CGFloat width, uint32_t color) {
    StrokeColor(context, color, 1);
    CGContextSetLineWidth(context, width);
    CGContextMoveToPoint(context, start.x, start.y);
    CGContextAddLineToPoint(context, end.x, end.y);
    CGContextStrokePath(context);
}

static void Star(CGContextRef context, CGFloat x, CGFloat y, CGFloat radius, uint32_t color) {
    FillColor(context, color, 1);
    CGFloat waist = radius * 0.28;
    CGContextMoveToPoint(context, x, y - radius);
    CGContextAddQuadCurveToPoint(context, x + waist, y - waist, x + radius, y);
    CGContextAddQuadCurveToPoint(context, x + waist, y + waist, x, y + radius);
    CGContextAddQuadCurveToPoint(context, x - waist, y + waist, x - radius, y);
    CGContextAddQuadCurveToPoint(context, x - waist, y - waist, x, y - radius);
    CGContextFillPath(context);
}

// A hinged paper wing. The reversed half shares the cut, with its own ink colors.
static void Wing(CGContextRef context, uint32_t upper, uint32_t lower, uint32_t marking) {
    FillColor(context, lower, 1);
    CGContextMoveToPoint(context, 1, 0);
    CGContextAddCurveToPoint(context, 15, -4, 29, 1, 28, 9);
    CGContextAddCurveToPoint(context, 27, 16, 17, 15, 15, 21);
    CGContextAddCurveToPoint(context, 12, 30, 3, 23, 1, 12);
    CGContextFillPath(context);

    FillColor(context, upper, 1);
    CGContextMoveToPoint(context, 0, 3);
    CGContextAddCurveToPoint(context, 5, -10, 17, -25, 28, -25);
    CGContextAddCurveToPoint(context, 41, -25, 38, -7, 28, 0);
    CGContextAddCurveToPoint(context, 20, 7, 10, 8, 0, 3);
    CGContextFillPath(context);

    FillColor(context, marking, 1);
    CGContextMoveToPoint(context, 10, 0);
    CGContextAddCurveToPoint(context, 17, -2, 24, -10, 27, -16);
    CGContextAddCurveToPoint(context, 31, -9, 23, -1, 10, 0);
    CGContextFillPath(context);
    Oval(context, CGRectMake(25, -6, 3.5, 3.5), marking);
}

static void Butterfly(CGContextRef context, CGFloat x, CGFloat y, CGFloat scale, CGFloat angle) {
    CGContextSaveGState(context);
    CGContextTranslateCTM(context, x, y);
    CGContextRotateCTM(context, angle);
    CGContextScaleCTM(context, scale, scale);

    CGContextSaveGState(context);
    CGContextScaleCTM(context, -0.88, 0.91);
    Wing(context, Coral, 0xB6A2E5, 0xFFE1AF);
    CGContextRestoreGState(context);
    Wing(context, Apricot, Lilac, Cream);

    StrokeColor(context, Cream, 1);
    CGContextSetLineWidth(context, 2);
    CGContextMoveToPoint(context, 0, -3);
    CGContextAddQuadCurveToPoint(context, -1, -14, -8, -17);
    CGContextMoveToPoint(context, 0, -3);
    CGContextAddQuadCurveToPoint(context, 2, -13, 8, -15);
    CGContextStrokePath(context);
    Line(context, CGPointMake(0, -3), CGPointMake(0, 13), 4.4, Ink);
    Oval(context, CGRectMake(-3, -8, 6, 6), Ink);
    CGContextRestoreGState(context);
}

static void Mark(CGContextRef context, bool appIcon) {
    CGContextSaveGState(context);
    const CGRect tile = CGRectMake(0, 0, 100, 100);
    if (appIcon) {
        CGContextClipToRect(context, tile);
    } else {
        CGRect inset = CGRectInset(tile, 2, 2);
        CGPathRef clip = CGPathCreateWithRoundedRect(inset, 23, 23, NULL);
        CGContextAddPath(context, clip);
        CGContextClip(context);
        CGPathRelease(clip);
    }

    const CGFloat colors[] = {0.15, 0.12, 0.26, 1, 0.32, 0.26, 0.48, 1};
    CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGGradientRef gradient = CGGradientCreateWithColorComponents(colorSpace, colors, NULL, 2);
    CGContextDrawLinearGradient(context, gradient, CGPointMake(20, 0), CGPointMake(80, 100),
                                kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(gradient);
    CGColorSpaceRelease(colorSpace);

    // The orbit stays faint so the wing silhouette still reads in the Settings row.
    StrokeColor(context, Lilac, 0.32);
    CGContextSetLineWidth(context, 1.3);
    CGContextMoveToPoint(context, 17, 62);
    CGContextAddCurveToPoint(context, 5, 44, 29, 19, 57, 16);
    CGContextMoveToPoint(context, 85, 42);
    CGContextAddCurveToPoint(context, 93, 58, 70, 81, 40, 85);
    CGContextStrokePath(context);
    Star(context, 78, 22, 6, Cream);
    Star(context, 22, 75, 4.6, Lilac);
    Oval(context, CGRectMake(68, 76, 3, 3), Apricot);
    Butterfly(context, 49, 51, 0.93, -0.23);
    CGContextRestoreGState(context);
}

static void Crescent(CGContextRef context, CGFloat x, CGFloat y, CGFloat scale, uint32_t color) {
    CGContextSaveGState(context);
    CGContextTranslateCTM(context, x, y);
    CGContextScaleCTM(context, scale, scale);
    FillColor(context, color, 1);
    CGContextMoveToPoint(context, 13, -15);
    CGContextAddCurveToPoint(context, 0, -15, -9, -6, -8, 6);
    CGContextAddCurveToPoint(context, -7, 21, 13, 24, 22, 10);
    CGContextAddCurveToPoint(context, 6, 13, 0, -5, 13, -15);
    CGContextFillPath(context);
    CGContextRestoreGState(context);
}

static void SensorCard(CGContextRef context) {
    // Overlapping paper hills inside an asymmetric window, leaving an alpha margin.
    CGContextSaveGState(context);
    CGContextMoveToPoint(context, 12, 60);
    CGContextAddCurveToPoint(context, 7, 29, 32, 10, 61, 10);
    CGContextAddCurveToPoint(context, 93, 10, 106, 1, 129, 12);
    CGContextAddCurveToPoint(context, 151, 23, 157, 46, 145, 67);
    CGContextAddCurveToPoint(context, 133, 89, 102, 87, 74, 88);
    CGContextAddCurveToPoint(context, 40, 91, 17, 85, 12, 60);
    CGContextClosePath(context);
    CGContextClip(context);
    FillColor(context, 0x51416E, 1);
    CGContextFillRect(context, CGRectMake(0, 0, 160, 96));
    FillColor(context, 0x7862A0, 1);
    CGContextMoveToPoint(context, 0, 65);
    CGContextAddCurveToPoint(context, 33, 40, 63, 66, 90, 65);
    CGContextAddCurveToPoint(context, 117, 64, 139, 37, 160, 41);
    CGContextAddLineToPoint(context, 160, 96);
    CGContextAddLineToPoint(context, 0, 96);
    CGContextFillPath(context);
    FillColor(context, 0xAC92C6, 1);
    CGContextMoveToPoint(context, 0, 77);
    CGContextAddCurveToPoint(context, 39, 59, 63, 76, 100, 78);
    CGContextAddCurveToPoint(context, 130, 80, 147, 63, 160, 62);
    CGContextAddLineToPoint(context, 160, 96);
    CGContextAddLineToPoint(context, 0, 96);
    CGContextFillPath(context);
    Crescent(context, 40, 31, 0.75, Cream);
    Star(context, 126, 31, 5.2, Cream);
    Star(context, 62, 25, 3, Lilac);
    Oval(context, CGRectMake(65, 66, 3, 3), Cream);
    Oval(context, CGRectMake(54, 71, 2.5, 2.5), Cream);
    Butterfly(context, 91, 48, 0.77, -0.31);
    CGContextRestoreGState(context);
}

// The banner's split tail stays open around a notch wide enough to see at 24 pt.
static void LakeFish(CGContextRef context) {
    FillColor(context, Lilac, 1);
    CGContextMoveToPoint(context, 38, 51);
    CGContextAddCurveToPoint(context, 30, 51, 21, 56, 17, 63);
    CGContextAddCurveToPoint(context, 13, 71, 23, 69, 29, 64);
    CGContextAddQuadCurveToPoint(context, 35, 59, 38, 51);
    CGContextFillPath(context);

    FillColor(context, Coral, 1);
    CGContextMoveToPoint(context, 38, 53);
    CGContextAddCurveToPoint(context, 33, 44, 25, 33, 18, 33);
    CGContextAddCurveToPoint(context, 11, 33, 16, 43, 23, 48);
    CGContextAddQuadCurveToPoint(context, 30, 54, 38, 53);
    CGContextFillPath(context);

    FillColor(context, Apricot, 1);
    CGContextMoveToPoint(context, 33, 52);
    CGContextAddCurveToPoint(context, 42, 45, 43, 31, 57, 29);
    CGContextAddCurveToPoint(context, 73, 26, 85, 37, 85, 49);
    CGContextAddCurveToPoint(context, 85, 69, 65, 77, 50, 68);
    CGContextAddQuadCurveToPoint(context, 40, 63, 33, 52);
    CGContextFillPath(context);

    FillColor(context, 0xDD8B76, 1);
    CGContextMoveToPoint(context, 59, 51);
    CGContextAddQuadCurveToPoint(context, 50, 50, 47, 58);
    CGContextAddCurveToPoint(context, 46, 65, 58, 59, 59, 51);
    CGContextFillPath(context);
    Oval(context, CGRectMake(69, 40, 9, 9), Ink);
}

static void ReadingBadge(CGContextRef context, SGArtwork artwork) {
    const CGRect disc = CGRectMake(5, 5, 90, 90);
    switch (artwork) {
        case SGArtworkDreaming:
            Oval(context, disc, 0x554170);
            Butterfly(context, 49, 49, 0.83, -0.22);
            Star(context, 77, 23, 7, Cream);
            break;
        case SGArtworkResting:
            Oval(context, disc, 0x497772);
            LakeFish(context);
            break;
        case SGArtworkAwake:
            Oval(context, disc, Mint);
            Oval(context, CGRectMake(32, 34, 36, 36), 0xEBA659);
            Line(context, CGPointMake(24, 61), CGPointMake(76, 61), 5, Jade);
            Line(context, CGPointMake(34, 72), CGPointMake(66, 72), 5, Jade);
            Line(context, CGPointMake(50, 23), CGPointMake(50, 27), 4.5, Jade);
            Line(context, CGPointMake(27, 34), CGPointMake(30, 37), 4.5, Jade);
            Line(context, CGPointMake(73, 34), CGPointMake(70, 37), 4.5, Jade);
            break;
        case SGArtworkHiddenReading:
            Oval(context, disc, 0xEEE0DC);
            StrokeColor(context, 0x8B5A69, 1);
            CGContextSetLineWidth(context, 5.5);
            CGContextMoveToPoint(context, 29, 46);
            CGContextAddQuadCurveToPoint(context, 50, 68, 71, 46);
            CGContextStrokePath(context);
            Line(context, CGPointMake(37, 53), CGPointMake(32, 61), 4, 0x8B5A69);
            Line(context, CGPointMake(50, 57), CGPointMake(50, 66), 4, 0x8B5A69);
            Line(context, CGPointMake(63, 53), CGPointMake(68, 61), 4, 0x8B5A69);
            break;
        default:
            break;
    }
}

static void Empty(CGContextRef context) {
    Oval(context, CGRectMake(26, 6, 76, 68), Lilac);
    StrokeColor(context, Iris, 1);
    CGContextSetLineWidth(context, 2.6);
    CGContextMoveToPoint(context, 43, 55);
    CGContextAddCurveToPoint(context, 34, 47, 47, 34, 59, 38);
    CGContextAddCurveToPoint(context, 73, 43, 60, 57, 52, 50);
    CGContextAddCurveToPoint(context, 43, 42, 57, 29, 73, 27);
    CGContextStrokePath(context);
    Star(context, 85, 24, 9, Ink);
    Oval(context, CGRectMake(35, 60, 3.8, 3.8), Iris);
}

static void Permission(CGContextRef context) {
    Oval(context, CGRectMake(5, 5, 90, 90), 0x53436E);
    Butterfly(context, 48, 47, 0.78, -0.18);

    // A translucent folded veil partly covers the wings, with no lock or alert badge.
    FillColor(context, 0xF0E6FF, 0.82);
    CGContextMoveToPoint(context, 75, 22);
    CGContextAddQuadCurveToPoint(context, 82, 23, 86, 32);
    CGContextAddQuadCurveToPoint(context, 72, 59, 42, 76);
    CGContextAddQuadCurveToPoint(context, 28, 72, 23, 63);
    CGContextAddQuadCurveToPoint(context, 57, 53, 75, 22);
    CGContextFillPath(context);
    StrokeColor(context, Cream, 1);
    CGContextSetLineWidth(context, 2);
    CGContextMoveToPoint(context, 82, 32);
    CGContextAddQuadCurveToPoint(context, 63, 60, 35, 71);
    CGContextStrokePath(context);
}

void SGDrawArtwork(CGContextRef context, SGArtwork artwork, CGSize size) {
    CGSize canvas = CGSizeMake(100, 100);
    if (artwork == SGArtworkSensorCard) canvas = CGSizeMake(160, 96);
    if (artwork == SGArtworkEmpty) canvas = CGSizeMake(128, 80);
    CGFloat scale = fmin(size.width / canvas.width, size.height / canvas.height);
    CGContextSaveGState(context);
    CGContextTranslateCTM(context, (size.width - canvas.width * scale) / 2,
                          (size.height - canvas.height * scale) / 2);
    CGContextScaleCTM(context, scale, scale);
    CGContextSetLineCap(context, kCGLineCapRound);
    switch (artwork) {
        case SGArtworkMark: Mark(context, false); break;
        case SGArtworkSensorCard: SensorCard(context); break;
        case SGArtworkEmpty: Empty(context); break;
        case SGArtworkPermission: Permission(context); break;
        case SGArtworkDreaming:
        case SGArtworkResting:
        case SGArtworkAwake:
        case SGArtworkHiddenReading:
            ReadingBadge(context, artwork);
            break;
    }
    CGContextRestoreGState(context);
}

void SGDrawAppIcon(CGContextRef context, CGFloat side) {
    CGContextSaveGState(context);
    CGContextScaleCTM(context, side / 100, side / 100);
    CGContextSetLineCap(context, kCGLineCapRound);
    Mark(context, true);
    CGContextRestoreGState(context);
}
