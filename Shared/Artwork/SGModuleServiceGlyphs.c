#include "SGModuleIconPaint.h"
#include <math.h>

static void Altimeter(CGContextRef ctx) {
    const CGPoint farRidge[] = {{13,24}, {21.3,12.4}, {28.2,24}};
    const CGPoint peak[] = {{3.8,24}, {14.7,6.8}, {25.6,24}};
    const CGPoint face[] = {{14.7,6.8}, {25.6,24}, {13.1,24}, {16.2,17.5}, {13.8,15.8}};
    const CGPoint snow[] = {{10.1,14.1}, {14.7,6.8}, {19.4,14.2}, {16.8,13.5},
                            {15.2,15}, {13.3,13.3}};
    SGIconPolygon(ctx, farRidge, 3, SGIconMist);
    SGIconPolygon(ctx, peak, 3, SGIconSun);
    SGIconPolygon(ctx, face, 5, SGIconBlush);
    SGIconPolygon(ctx, snow, 6, SGIconPaper);
}

static void Activity(CGContextRef ctx) {
    // An upright walker holds a heel strike, distinct from Motion's sprint.
    SGIconEllipse(ctx, 15.2, 4.3, 4.8, 4.8, SGIconPaper);
    SGIconStroke(ctx, SGIconMist, 2.9);
    CGContextMoveToPoint(ctx, 15.9, 16.5);
    CGContextAddLineToPoint(ctx, 13.7, 21.7);
    CGContextAddLineToPoint(ctx, 10.1, 25.7);
    CGContextStrokePath(ctx);
    SGIconStroke(ctx, SGIconPaper, 2.8);
    CGContextMoveToPoint(ctx, 15.9, 17.3);
    CGContextAddLineToPoint(ctx, 18.8, 21.2);
    CGContextAddLineToPoint(ctx, 21.2, 26);
    CGContextMoveToPoint(ctx, 11, 18.1);
    CGContextAddLineToPoint(ctx, 11.7, 14.1);
    CGContextAddLineToPoint(ctx, 16.6, 11.6);
    CGContextAddLineToPoint(ctx, 18.8, 15.1);
    CGContextAddLineToPoint(ctx, 22.3, 16.5);
    CGContextStrokePath(ctx);
    SGIconLine(ctx, 16.5, 11.5, 15.8, 17.2, 4.1, SGIconSun);
}

static void Wifi(CGContextRef ctx) {
    // Concentric fan bands end on radial cuts, including the solid bottom tip.
    SGIconFill(ctx, SGIconPaper);
    CGContextMoveToPoint(ctx, 5.3, 12.5);
    CGContextAddCurveToPoint(ctx, 11.3, 6.9, 20.7, 6.9, 26.7, 12.5);
    CGContextAddLineToPoint(ctx, 24.3, 15);
    CGContextAddCurveToPoint(ctx, 19.6, 10.7, 12.4, 10.7, 7.7, 15);
    CGContextFillPath(ctx);

    SGIconFill(ctx, SGIconMist);
    CGContextMoveToPoint(ctx, 9.2, 16.7);
    CGContextAddCurveToPoint(ctx, 13, 13, 19, 13, 22.8, 16.7);
    CGContextAddLineToPoint(ctx, 20.4, 19.2);
    CGContextAddCurveToPoint(ctx, 17.9, 16.9, 14.1, 16.9, 11.6, 19.2);
    CGContextFillPath(ctx);

    SGIconFill(ctx, SGIconSun);
    CGContextMoveToPoint(ctx, 12.9, 20.7);
    CGContextAddQuadCurveToPoint(ctx, 16, 17.9, 19.1, 20.7);
    CGContextAddLineToPoint(ctx, 16, 24.1);
    CGContextFillPath(ctx);
}

static void Cellular(CGContextRef ctx) {
    SGIconStroke(ctx, SGIconPaper, 1.9);
    CGContextMoveToPoint(ctx, 8.1, 6.9);
    CGContextAddQuadCurveToPoint(ctx, 3.1, 12.8, 8.1, 18.7);
    CGContextMoveToPoint(ctx, 23.9, 6.9);
    CGContextAddQuadCurveToPoint(ctx, 28.9, 12.8, 23.9, 18.7);
    CGContextStrokePath(ctx);
    SGIconStroke(ctx, SGIconFoam, 1.9);
    CGContextMoveToPoint(ctx, 11.3, 9.1);
    CGContextAddQuadCurveToPoint(ctx, 8.1, 12.8, 11.3, 16.5);
    CGContextMoveToPoint(ctx, 20.7, 9.1);
    CGContextAddQuadCurveToPoint(ctx, 23.9, 12.8, 20.7, 16.5);
    CGContextStrokePath(ctx);
    SGIconLine(ctx, 16, 13, 16, 25.7, 2, SGIconPaper);
    SGIconEllipse(ctx, 13.8, 10.4, 4.4, 4.4, SGIconPaper);
}

static void NetworkPath(CGContextRef ctx) {
    // A path can resolve to different connections. The two broad arrows share a stem.
    SGIconStroke(ctx, SGIconMist, 2.9);
    CGContextMoveToPoint(ctx, 9, 16);
    CGContextAddCurveToPoint(ctx, 16.7, 16, 14, 22.4, 20.6, 22.4);
    CGContextAddLineToPoint(ctx, 24.1, 22.4);
    CGContextMoveToPoint(ctx, 21.2, 19.5);
    CGContextAddLineToPoint(ctx, 24.5, 22.4);
    CGContextAddLineToPoint(ctx, 21.2, 25.5);
    CGContextStrokePath(ctx);
    SGIconStroke(ctx, SGIconPaper, 2.9);
    CGContextMoveToPoint(ctx, 5.8, 16);
    CGContextAddLineToPoint(ctx, 9, 16);
    CGContextAddCurveToPoint(ctx, 16.6, 16, 14, 9.6, 20.6, 9.6);
    CGContextAddLineToPoint(ctx, 24.1, 9.6);
    CGContextMoveToPoint(ctx, 21.2, 6.5);
    CGContextAddLineToPoint(ctx, 24.5, 9.6);
    CGContextAddLineToPoint(ctx, 21.2, 12.5);
    CGContextStrokePath(ctx);
}

static void Research(CGContextRef ctx) {
    // SensorKit's opposing curves each have a long trace and a shorter inner one.
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 16, 16);
    for (int half = 0; half < 2; half++) {
        unsigned color = half ? SGIconMist : SGIconPaper;
        SGIconStroke(ctx, color, 1.8);
        CGContextMoveToPoint(ctx, -8.1, -2.5);
        CGContextAddQuadCurveToPoint(ctx, -6.9, -8.2, -.8, -8.2);
        CGContextAddLineToPoint(ctx, 8.1, -8.2);
        CGContextMoveToPoint(ctx, -2.8, -.7);
        CGContextAddQuadCurveToPoint(ctx, -1.8, -2.8, .9, -2.8);
        CGContextAddLineToPoint(ctx, 8.1, -2.8);
        CGContextStrokePath(ctx);
        SGIconEllipse(ctx, -9.9, -4.3, 3.6, 3.6, color);
        SGIconEllipse(ctx, 6.3, -10, 3.6, 3.6, color);
        SGIconEllipse(ctx, 6.3, -4.6, 3.6, 3.6, color);
        CGContextScaleCTM(ctx, -1, -1);
    }
    CGContextRestoreGState(ctx);
}

static void Photos(CGContextRef ctx) {
    // Multiply only inside the paper flower, so its overlaps keep their colour on a dark tile.
    const unsigned petals[] = {SGIconSun, SGIconPaper, SGIconFoam, SGIconMist,
                               0xb6a2e5, SGIconMist, SGIconBlush, 0xffe1af};
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 16, 16);
    CGContextBeginTransparencyLayer(ctx, NULL);
    CGContextSetBlendMode(ctx, kCGBlendModeMultiply);
    for (size_t i = 0; i < sizeof(petals) / sizeof(petals[0]); i++) {
        SGIconRoundRect(ctx, -3.7, -11.5, 7.4, 10.8, 3.7, petals[i]);
        CGContextRotateCTM(ctx, M_PI / 4);
    }
    CGContextEndTransparencyLayer(ctx);
    CGContextRestoreGState(ctx);
}

static void ExternalLinks(CGContextRef ctx) {
    SGIconStroke(ctx, SGIconMist, 2.9);
    CGContextMoveToPoint(ctx, 16.8, 21.1);
    CGContextAddLineToPoint(ctx, 13.8, 24.1);
    CGContextAddCurveToPoint(ctx, 9, 28.8, 3.3, 22.6, 7.5, 18.3);
    CGContextAddLineToPoint(ctx, 12, 13.8);
    CGContextAddQuadCurveToPoint(ctx, 14.1, 11.8, 16.7, 13.2);
    CGContextStrokePath(ctx);
    SGIconStroke(ctx, SGIconPaper, 2.9);
    CGContextMoveToPoint(ctx, 15.2, 10.9);
    CGContextAddLineToPoint(ctx, 18.2, 7.9);
    CGContextAddCurveToPoint(ctx, 23, 3.2, 28.7, 9.4, 24.5, 13.7);
    CGContextAddLineToPoint(ctx, 20, 18.2);
    CGContextAddQuadCurveToPoint(ctx, 17.9, 20.2, 15.3, 18.8);
    CGContextStrokePath(ctx);
}

static void AppList(CGContextRef ctx) {
    SGIconRoundRect(ctx, 6.4, 6.4, 8.4, 8.4, 2.7, SGIconPaper);
    SGIconRoundRect(ctx, 17.2, 6.4, 8.4, 8.4, 2.7, SGIconSun);
    SGIconRoundRect(ctx, 6.4, 17.2, 8.4, 8.4, 2.7, SGIconMist);
    SGIconFill(ctx, SGIconPaper);
    CGContextMoveToPoint(ctx, 19.7, 17.2);
    CGContextAddLineToPoint(ctx, 22.2, 17.2);
    CGContextAddLineToPoint(ctx, 25.6, 20.6);
    CGContextAddLineToPoint(ctx, 25.6, 22.9);
    CGContextAddQuadCurveToPoint(ctx, 25.6, 25.6, 22.9, 25.6);
    CGContextAddLineToPoint(ctx, 19.7, 25.6);
    CGContextAddQuadCurveToPoint(ctx, 17.2, 25.6, 17.2, 23);
    CGContextAddLineToPoint(ctx, 17.2, 19.9);
    CGContextAddQuadCurveToPoint(ctx, 17.2, 17.2, 19.7, 17.2);
    CGContextFillPath(ctx);
    const CGPoint fold[] = {{22.2,17.2}, {25.6,20.6}, {22.2,20.6}};
    SGIconPolygon(ctx, fold, 3, SGIconBlush);
}

static void DeviceInfo(CGContextRef ctx) {
    SGIconRoundRect(ctx, 8.5, 4.8, 15, 22.4, 3.5, SGIconMist);
    SGIconRoundRect(ctx, 8.5, 4.8, 14, 21.4, 3.3, SGIconPaper);
    SGIconRoundRect(ctx, 10.4, 7, 10.2, 16.9, 1.7, SGIconInk);
    SGIconEllipse(ctx, 14.3, 10.1, 2.5, 2.5, SGIconSun);
    SGIconRoundRect(ctx, 14.4, 14.2, 2.4, 6.3, 1.1, SGIconPaper);
}

static void Region(CGContextRef ctx) {
    SGIconStroke(ctx, SGIconPaper, 1.8);
    CGContextStrokeEllipseInRect(ctx, CGRectMake(6, 6, 20, 20));
    CGContextMoveToPoint(ctx, 16, 6.2);
    CGContextAddCurveToPoint(ctx, 9.7, 11.3, 9.7, 20.7, 16, 25.8);
    CGContextAddCurveToPoint(ctx, 22.3, 20.7, 22.3, 11.3, 16, 6.2);
    CGContextClosePath(ctx);
    CGContextMoveToPoint(ctx, 16, 6.2);
    CGContextAddLineToPoint(ctx, 16, 25.8);
    CGContextStrokePath(ctx);
    SGIconStroke(ctx, SGIconMist, 1.65);
    CGContextMoveToPoint(ctx, 6.4, 16);
    CGContextAddLineToPoint(ctx, 25.6, 16);
    CGContextMoveToPoint(ctx, 8.1, 10.2);
    CGContextAddQuadCurveToPoint(ctx, 16, 12.9, 23.9, 10.2);
    CGContextMoveToPoint(ctx, 8.1, 21.8);
    CGContextAddQuadCurveToPoint(ctx, 16, 19.1, 23.9, 21.8);
    CGContextStrokePath(ctx);
}

static void VPN(CGContextRef ctx) {
    // The Settings tile is lettered. Draw the three open capitals on one baseline.
    SGIconStroke(ctx, SGIconPaper, 1.55);
    CGContextSetLineCap(ctx, kCGLineCapButt);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextMoveToPoint(ctx, 3.6, 11.1);
    CGContextAddLineToPoint(ctx, 7.2, 20.7);
    CGContextAddLineToPoint(ctx, 10.8, 11.1);
    CGContextMoveToPoint(ctx, 13, 21);
    CGContextAddLineToPoint(ctx, 13, 11.4);
    CGContextAddLineToPoint(ctx, 16.4, 11.4);
    CGContextAddCurveToPoint(ctx, 20.3, 11.4, 20.3, 17, 16.4, 17);
    CGContextAddLineToPoint(ctx, 13, 17);
    CGContextMoveToPoint(ctx, 21.5, 21);
    CGContextAddLineToPoint(ctx, 21.5, 11.3);
    CGContextAddLineToPoint(ctx, 28, 20.7);
    CGContextAddLineToPoint(ctx, 28, 11);
    CGContextStrokePath(ctx);
}

static void Clipboard(CGContextRef ctx) {
    SGIconRoundRect(ctx, 7.1, 7, 17.8, 20, 2.8, SGIconMist);
    SGIconRoundRect(ctx, 7.1, 7, 16.4, 18.4, 2.5, SGIconPaper);

    // The top clip breaks the page silhouette, even at 29 pt.
    SGIconRoundRect(ctx, 9.9, 6, 12.2, 5.7, 1.8, SGIconInk);
    SGIconEllipse(ctx, 13.3, 3.9, 5.4, 5.4, SGIconSun);
    SGIconRoundRect(ctx, 11.2, 6.4, 9.6, 3.9, 1.2, SGIconSun);
    SGIconLine(ctx, 11, 15.6, 20, 15.6, 1.9, SGIconInk);
    SGIconLine(ctx, 11, 20, 17, 20, 1.9, SGIconInk);
}

const SGModuleGlyph SGServiceGlyphs[] = {
    {"altimeter", SGTilePlum, Altimeter},
    {"activity", SGTileMoss, Activity},
    {"wifi", SGTileLake, Wifi},
    {"cellular", SGTileMoss, Cellular},
    {"networkPath", SGTileLake, NetworkPath},
    {"research", SGTileLake, Research},
    {"photos", SGTilePlum, Photos},
    {"url", SGTileIndigo, ExternalLinks},
    {"appList", SGTilePlum, AppList},
    {"deviceInfo", SGTileIndigo, DeviceInfo},
    {"region", SGTileLake, Region},
    {"vpn", SGTileLake, VPN},
    {"clipboardAutomatic", SGTilePlum, Clipboard},
    {"clipboard", SGTilePlum, Clipboard},
    {NULL, 0, NULL}
};
