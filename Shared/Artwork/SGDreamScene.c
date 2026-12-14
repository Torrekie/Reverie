#include "SGDreamScene.h"
#include "SGScenePaint.h"
#include <dispatch/dispatch.h>

void SGSceneFill(CGContextRef ctx, unsigned rgb, CGFloat alpha) {
    CGContextSetRGBFillColor(ctx, ((rgb >> 16) & 255) / 255., ((rgb >> 8) & 255) / 255.,
                             (rgb & 255) / 255., alpha);
}

void SGSceneStroke(CGContextRef ctx, unsigned rgb, CGFloat alpha) {
    CGContextSetRGBStrokeColor(ctx, ((rgb >> 16) & 255) / 255., ((rgb >> 8) & 255) / 255.,
                               (rgb & 255) / 255., alpha);
}

static CGColorSpaceRef SceneColorSpace;
static void CreateSceneColorSpace(void *unused) {
    SceneColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
}

static CGGradientRef Gradient(const SGSceneStop *stops, size_t count) {
    CGFloat components[count * 4], locations[count];
    for (size_t i = 0; i < count; ++i) {
        unsigned rgb = stops[i].rgb;
        components[i * 4] = ((rgb >> 16) & 255) / 255.;
        components[i * 4 + 1] = ((rgb >> 8) & 255) / 255.;
        components[i * 4 + 2] = (rgb & 255) / 255.;
        components[i * 4 + 3] = stops[i].alpha;
        locations[i] = stops[i].offset;
    }
    static dispatch_once_t once;
    dispatch_once_f(&once, NULL, CreateSceneColorSpace);
    return CGGradientCreateWithColorComponents(SceneColorSpace, components, locations, count);
}

void SGSceneLinearGradient(CGContextRef ctx, CGPoint start, CGPoint end, const SGSceneStop *stops, size_t count) {
    CGGradientRef gradient = Gradient(stops, count);
    CGContextDrawLinearGradient(ctx, gradient, start, end, kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(gradient);
}

void SGSceneRadialGradient(CGContextRef ctx, CGPoint center, CGFloat rx, CGFloat ry, const SGSceneStop *stops, size_t count) {
    CGGradientRef gradient = Gradient(stops, count);
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, center.x, center.y);
    CGContextScaleCTM(ctx, rx, ry);
    CGContextDrawRadialGradient(ctx, gradient, CGPointZero, 0, CGPointZero, 1,
                                  stops[count - 1].alpha > 0 ? kCGGradientDrawsAfterEndLocation : 0);
    CGContextRestoreGState(ctx);
    CGGradientRelease(gradient);
}

static void DrawScene(CGContextRef ctx, CGRect rect, bool square, CGFloat progress, double time,
                      SGDreamSceneOptions options, const SGDreamSceneMix *mix) {
    CGSize canvas = square ? CGSizeMake(180, 180) : CGSizeMake(360, 132);
    CGFloat scale = fmin(rect.size.width / canvas.width, rect.size.height / canvas.height);
    if (scale <= 0) return;
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, CGRectGetMidX(rect), CGRectGetMidY(rect));
    CGContextScaleCTM(ctx, scale, scale);
    CGRect bounds = CGRectMake(-canvas.width / 2, -canvas.height / 2, canvas.width, canvas.height);
    CGFloat corner = square ? 39.6 : 16;
    CGPathRef clip = CGPathCreateWithRoundedRect(bounds, corner, corner, NULL);
    CGContextAddPath(ctx, clip);
    CGContextClip(ctx);
    CGPathRelease(clip);
    SGDrawSceneWater(ctx, progress, time, square);
    CGFloat protection = 1 - progress * progress * (3 - 2 * progress);
    if (mix && !square) SGDrawSceneMicrophoneWaveform(ctx, progress, time, mix->microphoneSilence * protection);
    if (options & SGDreamSceneByteCurrent) SGDrawSceneByteCurrent(ctx, progress, time, square);
    if (mix && (options & SGDreamScenePearlShell)) {
        SGDrawSceneLakeWithBearing(ctx, progress, time, square, mix->fixedLocation * protection,
                                   mix->unavailableLocation * protection);
    } else {
        SGDrawSceneLake(ctx, progress, time, square, (options & SGDreamScenePearlShell) != 0);
    }
    SGDrawSceneAnimal(ctx, progress, time, square);
    SGDrawSceneFilm(ctx, progress, time, square);
    CGContextRestoreGState(ctx);
}

void SGDrawDreamScene(CGContextRef ctx, CGRect rect, bool square, CGFloat progress, double time) {
    SGDrawDreamSceneWithOptions(ctx, rect, square, progress, time, 0);
}

void SGDrawDreamSceneWithOptions(CGContextRef ctx, CGRect rect, bool square, CGFloat progress,
                                double time, SGDreamSceneOptions options) {
    DrawScene(ctx, rect, square, progress, time, options, NULL);
}

void SGDrawDreamScenePreview(CGContextRef ctx, CGRect rect, bool square, CGFloat progress,
                             double time, SGDreamSceneOptions options, SGDreamSceneMix mix) {
    DrawScene(ctx, rect, square, progress, time, options, &mix);
}
