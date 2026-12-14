#include "SGModuleIconPaint.h"

// Battery and Low Power Mode share the casing used by the Settings battery glyph.
static void BatteryCase(CGContextRef ctx) {
    SGIconRoundRect(ctx, 4.2, 9.9, 21.7, 12.2, 3.5, SGIconPaper);
    SGIconRoundRect(ctx, 5.7, 11.4, 18.7, 9.2, 2.1, SGIconInk);
    SGIconRoundRect(ctx, 26.7, 13.6, 1.9, 4.8, .9, SGIconPaper);
}

static void Battery(CGContextRef ctx) {
    BatteryCase(ctx);
    SGIconRoundRect(ctx, 7, 12.7, 16, 6.6, 1.2, SGIconPaper);
    SGIconFill(ctx, SGIconSun);
    CGContextMoveToPoint(ctx, 17.2, 19.3);
    CGContextAddQuadCurveToPoint(ctx, 20.9, 16.8, 23, 13.2);
    CGContextAddLineToPoint(ctx, 23, 18);
    CGContextAddQuadCurveToPoint(ctx, 23, 19.3, 21.8, 19.3);
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);
}

static void LowPower(CGContextRef ctx) {
    BatteryCase(ctx);
    SGIconRoundRect(ctx, 7, 12.7, 6.7, 6.6, 1.2, SGIconSun);
}

static void Brightness(CGContextRef ctx) {
    // Control Center uses a circular disc with eight round-ended rays.
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 16, 16);
    for (int i = 0; i < 8; i++) {
        SGIconLine(ctx, 0, -8, 0, -10.7, 2.2, SGIconPaper);
        CGContextRotateCTM(ctx, 0.7853981634);
    }
    CGContextRestoreGState(ctx);
    SGIconEllipse(ctx, 10.2, 10.2, 11.6, 11.6, SGIconSun);
    SGIconFill(ctx, SGIconPaper);
    CGContextMoveToPoint(ctx, 11.2, 19.2);
    CGContextAddCurveToPoint(ctx, 8, 14.1, 13.5, 7.6, 19, 11.1);
    CGContextAddQuadCurveToPoint(ctx, 19.9, 15.9, 11.2, 19.2);
    CGContextFillPath(ctx);
}

static void Thermal(CGContextRef ctx) {
    SGIconRoundRect(ctx, 10.3, 4.6, 7.3, 16.4, 3.6, SGIconPaper);
    SGIconEllipse(ctx, 7.8, 15.3, 12.3, 12.3, SGIconPaper);
    SGIconLine(ctx, 14, 8.3, 14, 19.8, 2.8, SGIconInk);
    SGIconLine(ctx, 14, 13.1, 14, 20, 2.8, SGIconBlush);
    SGIconEllipse(ctx, 10.1, 17.6, 7.7, 7.7, SGIconBlush);
    SGIconLine(ctx, 20.7, 9.2, 24.2, 9.2, 1.8, SGIconSun);
    SGIconLine(ctx, 20.7, 13.5, 22.7, 13.5, 1.8, SGIconSun);
}

static void Proximity(CGContextRef ctx) {
    // A profile approaching an upright handset leaves a wedge of air at the sensor.
    SGIconRoundRect(ctx, 4.9, 7.9, 6.4, 16.8, 1.9, SGIconMist);
    SGIconRoundRect(ctx, 6.2, 10.7, 3.8, 10.8, .7, SGIconInk);
    SGIconFill(ctx, SGIconPaper);
    CGContextMoveToPoint(ctx, 26.2, 5.7);
    CGContextAddCurveToPoint(ctx, 20.8, 4.7, 18.6, 7.5, 18, 10.8);
    CGContextAddQuadCurveToPoint(ctx, 17.7, 14.1, 14.2, 16.5);
    CGContextAddQuadCurveToPoint(ctx, 13.6, 17.2, 14.6, 17.6);
    CGContextAddLineToPoint(ctx, 17.7, 18.2);
    CGContextAddQuadCurveToPoint(ctx, 17.8, 22.8, 21, 22.9);
    CGContextAddLineToPoint(ctx, 22.8, 22.8);
    CGContextAddLineToPoint(ctx, 22.8, 26);
    CGContextAddQuadCurveToPoint(ctx, 26, 26.5, 27, 24.3);
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);
    SGIconLine(ctx, 19.4, 12.5, 21.4, 12.1, 1.4, SGIconInk);
}

static void Orientation(CGContextRef ctx) {
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 13.3, 17.1);
    CGContextRotateCTM(ctx, -.33);
    SGIconRoundRect(ctx, -6.1, -9.6, 12.2, 19.2, 2.6, SGIconPaper);
    SGIconRoundRect(ctx, -4.2, -7.4, 8.4, 12.9, 1.1, SGIconMist);
    SGIconLine(ctx, -1.3, 7.2, 1.3, 7.2, 1.3, SGIconInk);
    CGContextRestoreGState(ctx);
    SGIconStroke(ctx, SGIconSun, 2);
    CGContextMoveToPoint(ctx, 17.8, 5.4);
    CGContextAddQuadCurveToPoint(ctx, 24.7, 6.2, 25.3, 13.5);
    CGContextStrokePath(ctx);
    const CGPoint head[] = {{21.4, 12.8}, {28, 11.8}, {25.7, 17.5}};
    SGIconPolygon(ctx, head, 3, SGIconSun);
}

static void Motion(CGContextRef ctx) {
    // The Privacy > Motion & Fitness row pairs a sprinting figure with speed lines.
    SGIconLine(ctx, 6.8, 9.2, 11, 9.2, 1.5, SGIconMist);
    SGIconLine(ctx, 4.8, 14.2, 9.1, 14.2, 1.5, SGIconMist);
    SGIconLine(ctx, 5.4, 20.2, 8.5, 20.2, 1.5, SGIconMist);
    SGIconStroke(ctx, SGIconSun, 2.5);
    CGContextMoveToPoint(ctx, 17.8, 10.6);
    CGContextAddLineToPoint(ctx, 13.4, 11.1);
    CGContextAddLineToPoint(ctx, 12, 15.2);
    CGContextStrokePath(ctx);
    SGIconStroke(ctx, SGIconSun, 2.9);
    CGContextMoveToPoint(ctx, 16.5, 17.3);
    CGContextAddLineToPoint(ctx, 21.7, 19.2);
    CGContextAddLineToPoint(ctx, 18.7, 23.7);
    CGContextStrokePath(ctx);
    SGIconStroke(ctx, SGIconPaper, 3);
    CGContextMoveToPoint(ctx, 16.4, 16.7);
    CGContextAddLineToPoint(ctx, 14.3, 21.4);
    CGContextAddLineToPoint(ctx, 10.2, 26);
    CGContextStrokePath(ctx);
    SGIconLine(ctx, 18.2, 11.2, 16.5, 16.8, 4.3, SGIconPaper);
    SGIconStroke(ctx, SGIconPaper, 2.4);
    CGContextMoveToPoint(ctx, 18.7, 10.9);
    CGContextAddLineToPoint(ctx, 22.3, 14.4);
    CGContextAddLineToPoint(ctx, 26, 12.6);
    CGContextStrokePath(ctx);
    SGIconEllipse(ctx, 17.6, 4.5, 4.8, 4.8, SGIconPaper);
}

static void MotionHistory(CGContextRef ctx) {
    // Recorded acceleration is a time series; varying sample heights keep it
    // distinct from the runner and from the adjacent fitness and step categories.
    SGIconFill(ctx, SGIconPaper);
    CGContextMoveToPoint(ctx, 9.3, 5.5);
    CGContextAddLineToPoint(ctx, 19, 5.5);
    CGContextAddLineToPoint(ctx, 24.6, 11.2);
    CGContextAddLineToPoint(ctx, 24.6, 24.1);
    CGContextAddQuadCurveToPoint(ctx, 24.6, 26.5, 22.2, 26.5);
    CGContextAddLineToPoint(ctx, 9.3, 26.5);
    CGContextAddQuadCurveToPoint(ctx, 7.2, 26.5, 7.2, 24.2);
    CGContextAddLineToPoint(ctx, 7.2, 7.7);
    CGContextAddQuadCurveToPoint(ctx, 7.2, 5.5, 9.3, 5.5);
    CGContextFillPath(ctx);
    const CGPoint fold[] = {{19, 5.5}, {24.6, 11.3}, {19, 11.3}};
    SGIconPolygon(ctx, fold, 3, SGIconBlush);
    SGIconLine(ctx, 10.9, 18.7, 10.9, 21.4, 2.1, SGIconInk);
    SGIconLine(ctx, 14.3, 14.8, 14.3, 21.4, 2.1, SGIconInk);
    SGIconLine(ctx, 17.6, 16.6, 17.6, 21.4, 2.1, SGIconInk);
    SGIconLine(ctx, 20.9, 18.7, 20.9, 21.4, 2.1, SGIconInk);
}

static void Location(CGContextRef ctx) {
    const CGPoint arrow[] = {{5.2, 16.6}, {26.5, 5.5}, {15.4, 26.9}, {15.4, 16.6}};
    const CGPoint fold[] = {{26.5, 5.5}, {15.4, 26.9}, {15.4, 16.6}};
    SGIconPolygon(ctx, arrow, 4, SGIconPaper);
    SGIconPolygon(ctx, fold, 3, SGIconMist);
}

static void Microphone(CGContextRef ctx) {
    SGIconRoundRect(ctx, 11.9, 4.5, 8.2, 14.1, 4.1, SGIconPaper);
    SGIconFill(ctx, SGIconSun);
    CGContextMoveToPoint(ctx, 12.3, 16);
    CGContextAddQuadCurveToPoint(ctx, 17.5, 15.7, 20.1, 11.5);
    CGContextAddLineToPoint(ctx, 20.1, 14.4);
    CGContextAddCurveToPoint(ctx, 20.1, 19.2, 13.7, 20.1, 12.3, 16);
    CGContextFillPath(ctx);
    SGIconStroke(ctx, SGIconPaper, 2.3);
    CGContextMoveToPoint(ctx, 8.5, 13.5);
    CGContextAddLineToPoint(ctx, 8.5, 14.6);
    CGContextAddCurveToPoint(ctx, 8.5, 24.1, 23.5, 24.1, 23.5, 14.6);
    CGContextAddLineToPoint(ctx, 23.5, 13.5);
    CGContextStrokePath(ctx);
    SGIconLine(ctx, 16, 21.8, 16, 26, 2.2, SGIconPaper);
    SGIconLine(ctx, 12, 26, 20, 26, 2.3, SGIconPaper);
}

static void Camera(CGContextRef ctx) {
    SGIconRoundRect(ctx, 4.7, 10.4, 22.6, 14.1, 2.8, SGIconPaper);
    const CGPoint prism[] = {{10, 11}, {12.3, 7.5}, {18.8, 7.5}, {21.2, 11}};
    SGIconPolygon(ctx, prism, 4, SGIconPaper);
    SGIconEllipse(ctx, 11.2, 12.2, 10.2, 10.2, SGIconInk);
    SGIconEllipse(ctx, 13, 14, 6.6, 6.6, SGIconMist);
    SGIconEllipse(ctx, 14.7, 15.7, 3.2, 3.2, SGIconInk);
    SGIconEllipse(ctx, 22.8, 12.5, 2.1, 2.1, SGIconBlush);
}

static void Sole(CGContextRef ctx, CGFloat x, CGFloat y, CGFloat angle, CGFloat mirror, unsigned color) {
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, x, y);
    CGContextRotateCTM(ctx, angle);
    CGContextScaleCTM(ctx, mirror, 1);
    SGIconFill(ctx, color);
    CGContextMoveToPoint(ctx, -2.9, 2);
    CGContextAddCurveToPoint(ctx, -4.1, -1.8, -3.6, -6.4, -.5, -6.9);
    CGContextAddCurveToPoint(ctx, 2.2, -7.5, 4.2, -5.3, 3.6, -2.7);
    CGContextAddQuadCurveToPoint(ctx, 3.1, -.7, 1.5, 2.8);
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);
    SGIconRoundRect(ctx, -2.9, 4, 4.8, 4.1, 1.8, color);
    CGContextRestoreGState(ctx);
}

static void Pedometer(CGContextRef ctx) {
    Sole(ctx, 11, 12.1, -.2, 1, SGIconPaper);
    Sole(ctx, 21.1, 18.9, .2, -1, SGIconSun);
}

const SGModuleGlyph SGDeviceGlyphs[] = {
    {"battery", SGTileMoss, Battery},
    {"brightness", SGTileClay, Brightness},
    {"thermal", SGTileClay, Thermal},
    {"lowPower", SGTileMoss, LowPower},
    {"proximity", SGTilePlum, Proximity},
    {"orientation", SGTileIndigo, Orientation},
    {"motion", SGTileMoss, Motion},
    {"motionHistory", SGTileIndigo, MotionHistory},
    {"location", SGTileLake, Location},
    {"microphone", SGTileClay, Microphone},
    {"camera", SGTilePlum, Camera},
    {"pedometer", SGTileMoss, Pedometer},
    {NULL, 0, NULL}
};
