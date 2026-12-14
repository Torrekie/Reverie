#pragma once

#include <CoreGraphics/CoreGraphics.h>
#include <math.h>

// Private layer interface. Coordinates are centered, with y increasing downwards.
typedef struct {
    CGFloat offset;
    unsigned rgb;
    CGFloat alpha;
} SGSceneStop;

static inline CGFloat SGSceneMix(CGFloat a, CGFloat b, CGFloat p) {
    return a + (b - a) * p;
}

static inline unsigned SGSceneMixColor(unsigned a, unsigned b, CGFloat p) {
    unsigned rgb = 0;
    for (int shift = 0; shift <= 16; shift += 8) {
        rgb |= (unsigned)lround(SGSceneMix((a >> shift) & 255, (b >> shift) & 255, p)) << shift;
    }
    return rgb;
}

void SGSceneFill(CGContextRef ctx, unsigned rgb, CGFloat alpha);
void SGSceneStroke(CGContextRef ctx, unsigned rgb, CGFloat alpha);
void SGSceneLinearGradient(CGContextRef ctx, CGPoint start, CGPoint end, const SGSceneStop *stops, size_t count);
void SGSceneRadialGradient(CGContextRef ctx, CGPoint center, CGFloat rx, CGFloat ry, const SGSceneStop *stops, size_t count);

void SGDrawSceneWater(CGContextRef ctx, CGFloat progress, double time, int square);
void SGDrawSceneMicrophoneWaveform(CGContextRef ctx, CGFloat progress, double time, CGFloat silence);
void SGDrawSceneLakeWithBearing(CGContextRef ctx, CGFloat progress, double time, int square,
                                CGFloat shellAmount, CGFloat closedAmount);
void SGDrawSceneByteCurrent(CGContextRef ctx, CGFloat progress, double time, int square);
void SGDrawSceneLake(CGContextRef ctx, CGFloat progress, double time, int square, int showsShell);
void SGDrawSceneAnimal(CGContextRef ctx, CGFloat progress, double time, int square);
void SGDrawSceneRefractedAnimal(CGContextRef ctx, CGFloat progress, double time, int square);
void SGDrawSceneFilm(CGContextRef ctx, CGFloat progress, double time, int square);
