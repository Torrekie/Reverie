#include "SGModuleIcons.h"
#include "SGModuleIconPaint.h"
#include <math.h>
#include <string.h>

static void SetFill(CGContextRef ctx, unsigned color, CGFloat alpha) {
    CGContextSetRGBFillColor(ctx, (color >> 16) / 255., ((color >> 8) & 255) / 255., (color & 255) / 255., alpha);
}

void SGIconFill(CGContextRef ctx, unsigned color) {
    SetFill(ctx, color, 1);
}

void SGIconStroke(CGContextRef ctx, unsigned color, CGFloat width) {
    CGContextSetRGBStrokeColor(ctx, (color >> 16) / 255., ((color >> 8) & 255) / 255., (color & 255) / 255., 1);
    CGContextSetLineWidth(ctx, width);
}

void SGIconEllipse(CGContextRef ctx, CGFloat x, CGFloat y, CGFloat w, CGFloat h, unsigned color) {
    SGIconFill(ctx, color);
    CGContextFillEllipseInRect(ctx, CGRectMake(x, y, w, h));
}

void SGIconRoundRect(CGContextRef ctx, CGFloat x, CGFloat y, CGFloat w, CGFloat h, CGFloat r, unsigned color) {
    CGPathRef path = CGPathCreateWithRoundedRect(CGRectMake(x, y, w, h), r, r, NULL);
    SGIconFill(ctx, color);
    CGContextAddPath(ctx, path);
    CGContextFillPath(ctx);
    CGPathRelease(path);
}

void SGIconLine(CGContextRef ctx, CGFloat x1, CGFloat y1, CGFloat x2, CGFloat y2, CGFloat width, unsigned color) {
    SGIconStroke(ctx, color, width);
    CGContextMoveToPoint(ctx, x1, y1);
    CGContextAddLineToPoint(ctx, x2, y2);
    CGContextStrokePath(ctx);
}

void SGIconPolygon(CGContextRef ctx, const CGPoint *points, size_t count, unsigned color) {
    SGIconFill(ctx, color);
    CGContextAddLines(ctx, points, count);
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);
}

static void DrawPaperTile(CGContextRef ctx, unsigned ground) {
    CGPathRef tile = CGPathCreateWithRoundedRect(CGRectMake(.5, .5, 31, 31), 7.5, 7.5, NULL);
    CGContextAddPath(ctx, tile);
    CGContextClip(ctx);
    CGPathRelease(tile);

    // Light travels across the paper in the same direction as on the butterfly mark.
    const CGFloat colors[] = {
        .15, .12, .26, 1,
        (ground >> 16) / 255., ((ground >> 8) & 255) / 255., (ground & 255) / 255., 1
    };
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGGradientRef wash = CGGradientCreateWithColorComponents(space, colors, NULL, 2);
    CGContextDrawLinearGradient(ctx, wash, CGPointMake(6.4, 0), CGPointMake(25.6, 32),
                                kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(wash);
    CGColorSpaceRelease(space);

    // Only the low edge of the landscape shows behind a Settings-size silhouette.
    SetFill(ctx, SGIconMist, .17);
    CGContextMoveToPoint(ctx, 0, 27.5);
    CGContextAddCurveToPoint(ctx, 9, 25.5, 17, 33, 32, 24.5);
    CGContextAddLineToPoint(ctx, 32, 32);
    CGContextAddLineToPoint(ctx, 0, 32);
    CGContextFillPath(ctx);
}

bool SGDrawModuleIcon(CGContextRef ctx, const char *identifier, CGSize size) {
    const SGModuleGlyph *groups[] = {SGDeviceGlyphs, SGServiceGlyphs};
    for (size_t i = 0; i < sizeof(groups) / sizeof(groups[0]); i++) {
        for (const SGModuleGlyph *glyph = groups[i]; glyph->identifier; glyph++) {
            if (strcmp(identifier, glyph->identifier) != 0) continue;
            CGFloat side = fmin(size.width, size.height);
            CGContextSaveGState(ctx);
            CGContextTranslateCTM(ctx, (size.width - side) / 2, (size.height - side) / 2);
            CGContextScaleCTM(ctx, side / 32, side / 32);
            CGContextSetLineCap(ctx, kCGLineCapRound);
            CGContextSetLineJoin(ctx, kCGLineJoinRound);
            DrawPaperTile(ctx, glyph->ground);
            glyph->draw(ctx);
            CGContextRestoreGState(ctx);
            return true;
        }
    }
    return false;
}
