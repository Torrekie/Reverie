#include "SGScenePaint.h"
#include <math.h>

// The shell and compass share dial coordinates and the same bed of silt.
static CGRect Ellipse(CGFloat x, CGFloat y, CGFloat rx, CGFloat ry) {
    return CGRectMake(x - rx, y - ry, 2 * rx, 2 * ry);
}

static void SolidEllipse(CGContextRef ctx, CGFloat x, CGFloat y, CGFloat rx, CGFloat ry,
                         unsigned color, CGFloat alpha) {
    SGSceneFill(ctx, color, alpha);
    CGContextFillEllipseInRect(ctx, Ellipse(x, y, rx, ry));
}

static void FillPath(CGContextRef ctx, unsigned color, CGFloat alpha) {
    SGSceneFill(ctx, color, alpha);
    CGContextFillPath(ctx);
}

static void StrokePath(CGContextRef ctx, unsigned color, CGFloat width) {
    SGSceneStroke(ctx, color, 1);
    CGContextSetLineWidth(ctx, width);
    CGContextStrokePath(ctx);
}

static void GradientDisc(CGContextRef ctx, CGFloat rx, CGFloat ry,
                         const SGSceneStop *stops, size_t count) {
    CGContextSaveGState(ctx);
    CGContextScaleCTM(ctx, rx, ry);
    CGContextAddEllipseInRect(ctx, Ellipse(0, 0, 1, 1));
    CGContextClip(ctx);
    SGSceneLinearGradient(ctx, CGPointMake(-.7, -1), CGPointMake(.6, 1), stops, count);
    CGContextRestoreGState(ctx);
}

static void Polygon(CGContextRef ctx, const CGPoint *points, size_t count, unsigned color) {
    CGContextAddLines(ctx, points, count);
    FillPath(ctx, color, 1);
}

static CGFloat Smooth(CGFloat start, CGFloat end, CGFloat value) {
    CGFloat t = fmin(1, fmax(0, (value - start) / (end - start)));
    return t * t * (3 - 2 * t);
}

// The open valve folds back into the small brass loop. Keeping the same
// hinge behind the bowl makes the turn readable even at card size.
static void Hinge(CGContextRef ctx, CGFloat metal, CGFloat closed, double time) {
    CGFloat shell = 1 - metal;
    if (shell > 0) {
        CGContextSaveGState(ctx);
        // The scalloped valve tips forward over the pearl as the aperture closes.
        CGFloat open = shell - closed;
        CGContextTranslateCTM(ctx, 0, -16.2 * metal + 4.9 * closed);
        CGContextScaleCTM(ctx, SGSceneMix(1, .30, metal),
                          open * (1 + .045 * sin(time * .85)) + .64 * closed + .39 * metal);
        CGContextMoveToPoint(ctx, -14.2, 6);
        CGContextAddCurveToPoint(ctx, -19, -.5, -21, -8.5, -15.7, -12);
        CGContextAddCurveToPoint(ctx, -16, -16.7, -12.8, -19.6, -8.7, -18.8);
        CGContextAddCurveToPoint(ctx, -7.1, -23.2, -2.9, -24, .4, -21.8);
        CGContextAddCurveToPoint(ctx, 4.3, -24.1, 8.8, -22.2, 10.1, -19.2);
        CGContextAddCurveToPoint(ctx, 15.2, -19.8, 18.3, -15.2, 17.3, -11.7);
        CGContextAddCurveToPoint(ctx, 21.1, -7.8, 19.9, -.1, 13.7, 5.6);
        CGContextAddQuadCurveToPoint(ctx, 0, 10, -14.2, 6);
        CGContextClip(ctx);
        const SGSceneStop shellLining[] = {
            {0, 0xf2dbcb, shell}, {.36, 0xdfbfd9, shell},
            {.68, 0xa8a8ce, shell}, {1, 0x826d9a, shell}
        };
        SGSceneLinearGradient(ctx, CGPointMake(-2,-22), CGPointMake(1,6), shellLining, 4);
        // Just three ribs fan out from the common hinge.
        SGSceneStroke(ctx, 0xffe3da, .62 * shell);
        CGContextSetLineWidth(ctx, .95);
        for (int i = -1; i <= 1; ++i) {
            CGContextMoveToPoint(ctx, i*1.8, 4);
            CGContextAddQuadCurveToPoint(ctx, i*7.0, -10, i*11.4+.5, -19.5);
        }
        CGContextStrokePath(ctx);
        CGContextRestoreGState(ctx);
    }
    if (metal > 0) {
        CGContextSaveGState(ctx);
        CGContextSetAlpha(ctx, metal);
        CGContextMoveToPoint(ctx, -3, -16);
        CGContextAddLineToPoint(ctx, -3.5, -19);
        CGContextAddCurveToPoint(ctx, -7, -20, -6.4, -25, -.7, -25.4);
        CGContextAddCurveToPoint(ctx, 5.4, -25.9, 7.5, -21.1, 3.6, -19);
        CGContextAddLineToPoint(ctx, 3, -16);
        StrokePath(ctx, 0x807f63, 2.3);
        CGContextRestoreGState(ctx);
    }
}

static void CompassFace(CGContextRef ctx, CGFloat metal, CGFloat closed, double time) {
    const SGSceneStop rim[] = {
        {0, SGSceneMixColor(0xffe6d4, 0xe6cb8e, metal), 1},
        {.4, SGSceneMixColor(0xbbdae1, 0xc4aa79, metal), 1},
        {.75, SGSceneMixColor(0xd9bbd4, 0xa8a080, metal), 1},
        {1, SGSceneMixColor(0xb497b4, 0x78a399, metal), 1}
    };
    const SGSceneStop lining[] = {
        {0, SGSceneMixColor(0x8e81aa, 0xe9dfba, metal), 1},
        {.68, SGSceneMixColor(0xb9b1d2, 0xd1d3b1, metal), 1},
        {1, SGSceneMixColor(0xefd5d2, 0xa1beaa, metal), 1}
    };
    static const CGPoint rose[] = {
        {0,-9}, {1.8,-2.1}, {10.7,.1}, {1.9,2}, {0,11.2}, {-1.8,2}, {-10.7,.1}, {-1.9,-2}
    };
    static const CGPoint roseShade[] = {{-10.7,.1}, {0,0}, {1.8,-2.1}, {0,-9}, {-1.9,-2}};
    static const CGPoint needle[] = {{0,-12.6}, {3.35,.5}, {0,11.8}, {-3.1,.3}};
    static const CGPoint needleTip[] = {{0,-12.6}, {3.35,.5}, {0,1.5}, {-3.1,.3}};
    static const CGPoint needleFacet[] = {{0,-12.6}, {0,1.5}, {-3.1,.3}};

    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    Hinge(ctx, metal, closed, time);
    CGFloat shell = 1 - metal;
    // The near valve opens towards the viewer. Its lip becomes the bezel.
    CGContextTranslateCTM(ctx, 0, shell * 5.2 + closed * 3.9);
    CGContextScaleCTM(ctx, 1 - .11 * closed, SGSceneMix(.53, 1, metal) - .44 * closed);
    CGContextMoveToPoint(ctx, -19, -1);
    CGContextAddCurveToPoint(ctx, -18, -10, -10, -16, 0, -16);
    CGContextAddCurveToPoint(ctx, 10, -16, 19, -8, 19, -1);
    CGContextAddLineToPoint(ctx, 19, 3);
    CGContextAddCurveToPoint(ctx, 19, 13, 10, 20, 0, 20);
    CGContextAddCurveToPoint(ctx, -11, 20, -19, 13, -19, 3);
    FillPath(ctx, SGSceneMixColor(0x827498, 0x68867a, metal), 1);
    GradientDisc(ctx, 19.3, 18.5, rim, 4);
    SolidEllipse(ctx, 0, 0, 16.25, 15.65, SGSceneMixColor(0xab9ebc, 0x717e70, metal), 1);
    // The two lips meet before any direction can be read through their seam.
    if (closed >= 1) return;
    CGContextScaleCTM(ctx, 1, 1 - closed);
    GradientDisc(ctx, 15.3, 14.65, lining, 3);
    CGFloat marks = Smooth(.28, .93, metal);
    CGContextSaveGState(ctx);
    CGContextSetAlpha(ctx, marks);
    Polygon(ctx, rose, 8, 0x94ae9c);
    Polygon(ctx, roseShade, 5, 0xb9c6ab);

    // A hand-drawn N and three cardinal marks stay legible on the small dial.
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextMoveToPoint(ctx, -1.65, -10);
    CGContextAddLineToPoint(ctx, -1.65, -13.2);
    CGContextAddLineToPoint(ctx, 1.45, -10);
    CGContextAddLineToPoint(ctx, 1.45, -13.2);
    CGContextMoveToPoint(ctx, -13.8, 0);
    CGContextAddLineToPoint(ctx, -12, 0);
    CGContextMoveToPoint(ctx, 12, 0);
    CGContextAddLineToPoint(ctx, 13.8, 0);
    CGContextMoveToPoint(ctx, 0, 12);
    CGContextAddLineToPoint(ctx, 0, 13.3);
    StrokePath(ctx, 0x6c8276, 1);
    CGContextRestoreGState(ctx);

    double phase = fmod(time + 1.2, 11.5);
    double drift = 14 * exp(-.69 * phase) * sin(1.9 * phase);
    CGContextSaveGState(ctx);
    // The pearl catches the same 5.25 s wingbeat as the near wing. Its
    // wandering stops before the markings finish resolving on the dial.
    double wing = cos(time * 2 * M_PI / 5.25);
    double angle = SGSceneMix(65 + 25 * wing, 22 + drift, Smooth(0, .68, metal));
    CGContextTranslateCTM(ctx, 1.65 * wing * shell, 0);
    CGContextRotateCTM(ctx, angle * M_PI / 180);
    CGContextScaleCTM(ctx, SGSceneMix(.66, 1, metal), 1);
    Polygon(ctx, needle, 4, SGSceneMixColor(0xcbe6e8, 0x526e70, metal));
    Polygon(ctx, needleTip, 4, SGSceneMixColor(0xfff1d5, 0xc47b60, metal));
    Polygon(ctx, needleFacet, 3, SGSceneMixColor(0xfff7e0, 0xe4a078, metal));
    CGContextRestoreGState(ctx);
    SolidEllipse(ctx, 0, 0, 1.85, 1.85, 0xead3a0, marks);
    SolidEllipse(ctx, 0, 0, .68, .68, 0x877e62, marks);

    CGContextMoveToPoint(ctx, -13, -5);
    CGContextAddCurveToPoint(ctx, -14.5, -11, -6.4, -14, 1.2, -13.1);
    CGContextAddCurveToPoint(ctx, -6.9, -11.4, -10.6, -7.6, -13, -5);
    FillPath(ctx, 0xfff3cb, .41 + .14 * sin(time * .55));
    CGContextMoveToPoint(ctx, 8.4, 15.45);
    CGContextAddCurveToPoint(ctx, 11.2, 14.2, 14.4, 11.9, 16.1, 8.6);
    CGContextAddLineToPoint(ctx, 17.85, 7.3);
    CGContextAddCurveToPoint(ctx, 17.2, 10.3, 14.4, 14.6, 11.1, 16);
    CGContextAddLineToPoint(ctx, 9.6, 15.5);
    CGContextAddLineToPoint(ctx, 8.9, 16.05);
    FillPath(ctx, SGSceneMixColor(0xbab7d4, 0x78a595, metal), 1);
}

static void Compass(CGContextRef ctx, CGFloat clarity, double time, int square,
                    CGFloat shellAmount, CGFloat closedAmount, int visibleInDream) {
    static const SGSceneStop vapour[] = {
        {0, 0xe1ebf8, .31}, {.45, 0xe3c8e4, .22}, {1, 0xdac0dc, 0}
    };
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, square ? -43 : -91, square ? 60 : 45);
    CGFloat scale = square ? .97 : 1.08;
    CGContextScaleCTM(ctx, scale, scale);
    if (visibleInDream || clarity > 0) {
        CGContextSaveGState(ctx);
        CGFloat presence = visibleInDream ? SGSceneMix(.83, .95, clarity) : .95 * clarity * clarity;
        CGContextSetAlpha(ctx, presence);
        CGContextBeginTransparencyLayerWithRect(ctx, CGRectMake(-26, -27, 53, 49), NULL);
        SolidEllipse(ctx, 2, 10, 23, 4.8, 0x366e64, .21);
        CGContextSaveGState(ctx);
        CGContextRotateCTM(ctx, -12 * M_PI / 180);
        CGContextScaleCTM(ctx, 1, .77);
        CompassFace(ctx, fmax(0, 1 - shellAmount - closedAmount), closedAmount, time);
        CGContextRestoreGState(ctx);

        CGContextMoveToPoint(ctx, -22, 12);
        CGContextAddCurveToPoint(ctx, -18, 10.4, -14.4, 9, -12.5, 9.4);
        CGContextAddCurveToPoint(ctx, -10.1, 9.8, -9.4, 12, -7.3, 12.9);
        CGContextAddCurveToPoint(ctx, -5, 13.8, -1.2, 13.9, 2, 14.1);
        CGContextAddCurveToPoint(ctx, -5, 15.6, -15, 16, -22, 12);
        FillPath(ctx, visibleInDream ? SGSceneMixColor(0x998aa9, 0x91b399, clarity) : 0x91b399, 1);
        CGContextEndTransparencyLayer(ctx);
        CGContextRestoreGState(ctx);
    }
    if (!visibleInDream && clarity < 1) {
        CGContextRotateCTM(ctx, -12 * M_PI / 180);
        CGContextSetAlpha(ctx, .58 * (1 - clarity));
        SGSceneRadialGradient(ctx, CGPointZero, 15, 3.5, vapour, 3);
    }
    CGContextRestoreGState(ctx);
}

static void LightDisc(CGContextRef ctx, CGFloat opacity, int warm) {
    // Defocus softens the whole aperture, including its brighter inner rim.
    static const SGSceneStop pearl[] = {
        {0,0xfff1cc,.55}, {.40,0xe4e3f2,.42}, {.66,0xcbdff4,.47},
        {.78,0xf1cce1,.67}, {.88,0xe8d6da,.29}, {1,0xa8dae7,0}
    };
    static const SGSceneStop opal[] = {
        {0,0xffddd8,.64}, {.40,0xf3d7e7,.46}, {.66,0xead7dc,.57},
        {.77,0xffe5bf,.75}, {.90,0xe4c7e2,.25}, {1,0xe8bfdc,0}
    };
    CGContextSaveGState(ctx);
    CGContextSetAlpha(ctx, opacity);
    SGSceneRadialGradient(ctx, CGPointZero, 1, .98, warm ? opal : pearl, 6);
    CGContextRestoreGState(ctx);
}

static void AirBubble(CGContextRef ctx, CGFloat opacity) {
    static const SGSceneStop glass[] = {
        {0,0xeffff7,.43}, {.27,0xe2fff4,.13}, {.64,0xc6eee4,.06},
        {.80,0xa3d4ca,.27}, {.93,0x48857f,.68}, {1,0xe1f6db,.72}
    };
    CGRect circle = Ellipse(0, 0, 1, 1);
    CGContextSaveGState(ctx);
    CGContextSetAlpha(ctx, opacity);
    CGContextBeginTransparencyLayerWithRect(ctx, CGRectInset(circle, -.2, -.2), NULL);
    CGContextSaveGState(ctx);
    CGContextAddEllipseInRect(ctx, circle);
    CGContextClip(ctx);
    SGSceneRadialGradient(ctx, CGPointMake(-.28, -.44), 1.56, 1.56, glass, 6);
    CGContextRestoreGState(ctx);
    SGSceneStroke(ctx, 0xc7f2ec, .85);
    CGContextSetLineWidth(ctx, .075);
    CGContextStrokeEllipseInRect(ctx, circle);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextMoveToPoint(ctx, -.71, -.18);
    CGContextAddQuadCurveToPoint(ctx, -.61, -.65, -.23, -.73);
    StrokePath(ctx, 0xffffec, .17);
    CGContextMoveToPoint(ctx, .83, .17);
    CGContextAddQuadCurveToPoint(ctx, .69, .74, .16, .83);
    CGContextAddQuadCurveToPoint(ctx, .57, .65, .83, .17);
    FillPath(ctx, 0x477f7b, .56);
    SolidEllipse(ctx, .02, -.75, .095, .095, 0xfff8dc, 1);
    CGContextEndTransparencyLayer(ctx);
    CGContextRestoreGState(ctx);
}

// Stable over a bubble's entire lifetime and independent of frame rate, so
// reversing from fish to butterfly preserves every droplet's current path.
static double Sample(int lane, double life, int salt) {
    double value = sin((lane + 1) * 27.163 + (life + 1) * 54.951 + salt * 15.117) * 24601.329;
    return value - floor(value);
}

static void Bubbles(CGContextRef ctx, CGFloat focus, double time, int square) {
    static const struct { CGFloat lane, period, start; } bubbles[] = {
        {-.69,13.1,.43}, {.57,11.4,.70}, {-.26,16.2,.15}, {.82,12.65,.23},
        {.35,15.1,.96}, {-.84,13.9,.77}, {.02,17.6,.90}
    };
    CGFloat halfWidth = square ? 90 : 180, halfHeight = square ? 90 : 66;
    for (int i = 0; i < 7; i++) {
        double clock = bubbles[i].start + time / bubbles[i].period;
        double life = floor(clock), age = clock - life;
        double depth = Sample(i, life, 1);
        double wind = Sample(i, life, 2) - .5;
        CGFloat lane = bubbles[i].lane + .24 * (Sample(i, life, 3) - .5);
        CGFloat surface = -.60 + .06 * sin(lane * 4);
        CGFloat rising = fmin(1, age / .855);
        CGFloat lift = rising * (.84 + .16 * rising);
        CGFloat sway = sin(rising * 5.5 + i * .94) * (.018 + .012 * depth);
        CGFloat x = halfWidth * (lane + wind * .14 * lift + sway);
        CGFloat startY = SGSceneMix(.40 + .78 * Sample(i, life, 4), .82 + .18 * depth, focus);
        CGFloat endY = SGSceneMix(-.70 - .36 * Sample(i, life, 5), surface, focus);
        CGFloat y = halfHeight * SGSceneMix(startY, endY, lift);
        CGFloat entry = Smooth(0, .13, age);
        CGFloat mist = entry * (1 - Smooth(.62, .96, age));
        CGFloat intact = entry * (1 - Smooth(.845, .879, age));
        CGFloat dreamRadius = (10.6 + 13.4 * depth) * (square ? .81 : 1) * (.8 + .32 * lift);
        CGFloat bubbleRadius = (3.1 + 3.9 * depth) * (.73 + .36 * lift);
        CGFloat radius = SGSceneMix(dreamRadius, bubbleRadius, focus);
        CGFloat contact = Smooth(.79, .86, age) * (1 - Smooth(.87, .93, age)) * focus;
        CGFloat discOpacity = (1 - focus) * mist * (.15 + .16 * depth);
        CGFloat beadOpacity = focus * intact * (.72 + .23 * depth);
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, x, y);
        CGContextScaleCTM(ctx, radius * (1 + contact * .15), radius * (1 - contact * .46));
        if (discOpacity > 0) LightDisc(ctx, discOpacity, i % 3 == 0);
        if (beadOpacity > 0) AirBubble(ctx, beadOpacity);
        CGContextRestoreGState(ctx);

        // The bead flattens against the surface before its expanding ring.
        CGFloat release = Smooth(.847, 1, age);
        CGFloat ringOpacity = .70 * focus * Smooth(.843, .88, age) * (1 - release);
        if (ringOpacity > 0) {
            CGFloat rx = bubbleRadius * (.62 + 2.2 * release);
            CGFloat ry = bubbleRadius * (.10 + .32 * release);
            SGSceneStroke(ctx, 0xeeffe8, ringOpacity);
            CGContextSetLineWidth(ctx, .63);
            CGContextStrokeEllipseInRect(ctx, Ellipse(x, halfHeight * endY, rx, ry));
        }
    }
}

static void DrawLake(CGContextRef ctx, CGFloat clarity, double time, int square,
                     CGFloat shellAmount, CGFloat closedAmount, int visibleInDream) {
    CGContextSaveGState(ctx);
    Compass(ctx, clarity, time, square, shellAmount, closedAmount, visibleInDream);
    Bubbles(ctx, clarity, time, square);
    CGContextRestoreGState(ctx);
}

void SGDrawSceneLake(CGContextRef ctx, CGFloat progress, double time, int square, int showsShell) {
    CGFloat clarity = Smooth(0, 1, progress);
    DrawLake(ctx, clarity, time, square, showsShell ? 1 - clarity : 0, 0, showsShell);
}

void SGDrawSceneLakeWithBearing(CGContextRef ctx, CGFloat progress, double time, int square,
                                CGFloat shellAmount, CGFloat closedAmount) {
    DrawLake(ctx, Smooth(0, 1, progress), time, square, shellAmount, closedAmount, 1);
}
