#include "SGScenePaint.h"
#include <stdbool.h>

typedef struct { unsigned char row[5]; } Glyph;
typedef struct { Glyph command[2], byte[2]; } Inscription;

// Fictional instruction mnemonics and byte pairs share the same five scanlines.
static const Inscription Inscriptions[] = {
    { {{{6,5,6,5,5}}, {{6,5,5,5,6}}}, {{{7,1,7,1,7}}, {{2,5,7,5,5}}} }, // RD / 3A
    { {{{7,2,2,2,2}}, {{5,5,2,5,5}}}, {{{7,4,7,5,7}}, {{7,4,4,4,7}}} }, // TX / 6C
    { {{{7,4,4,4,7}}, {{6,5,6,4,4}}}, {{{7,4,6,4,7}}, {{7,1,2,2,2}}} }, // CP / E7
};

static CGFloat Smooth(CGFloat t) {
    t = fmax(0, fmin(1, t));
    return t * t * (3 - 2 * t);
}

// Adjacent lit cells on a scanline share a rectangle. This preserves the
// lettering on fractional coordinates as the water carries it through a turn.
static void DrawBits(CGContextRef ctx, unsigned bits, CGFloat x, CGFloat y,
                     unsigned color, CGFloat opacity) {
    const CGFloat cell = 1.28;
    if (!bits || opacity <= 0) return;
    SGSceneFill(ctx, color, opacity);
    for (int col = 0; col < 3; ) {
        if (!(bits & (4u >> col))) { ++col; continue; }
        int start = col++;
        while (col < 3 && (bits & (4u >> col))) ++col;
        CGContextFillRect(ctx, CGRectMake(x + start*cell, y, (col-start)*cell, cell + .04));
    }
}

static void DrawPair(CGContextRef ctx, const Inscription *inscription, bool isOpcode,
                     CGFloat focus, CGFloat opacity, CGFloat damage, CGFloat slip) {
    static const CGFloat offsets[] = {0, 0, -3.25, 2.5, .45};
    unsigned ink = SGSceneMixColor(0xffe4ce, 0x345f64, focus);
    for (int letter = 0; letter < 2; ++letter) {
        for (int row = 0; row < 5; ++row) {
            unsigned target = inscription->byte[letter].row[row];
            unsigned source = isOpcode ? inscription->command[letter].row[row] : target;
            CGFloat x = letter * 5.2 - 4.55 + offsets[row] * slip;
            CGFloat y = (row - 2.5) * 1.28;
            CGFloat strength = opacity;
            // A single scanline tears away from the operand. A thin displaced
            // chroma trace persists after the tape has slipped out of register.
            if (row == 2 || row == 3) {
                unsigned ghost = row == 2 ? 0xa6f5e6 : 0xffa097;
                DrawBits(ctx, source, x + (row==2 ? -1.55 : 1.65)*slip,
                         y - .38 * damage, ghost, opacity * damage * .86);
                if (letter == 1 && row == 2) strength *= 1 - .9*damage;
            }
            DrawBits(ctx, source & target, x, y, ink, strength);
            DrawBits(ctx, source & ~target, x, y, ink, strength * (1-focus));
            DrawBits(ctx, target & ~source, x, y, ink, strength * focus);
        }
    }
}

static void DrawStrand(CGContextRef ctx, int index, CGFloat focus, CGFloat opacity,
                       CGFloat age, double time) {
    const CGFloat spacing = 15.7;
    CGFloat damage = Smooth((age - .235) / .013) * (1 - focus);
    CGFloat slip = damage * (1 + .45 * (1 - Smooth((age - .248) / .027)));
    for (int pair = 0; pair < 3; ++pair) {
        CGFloat x = (pair - 1) * spacing;
        double phase = time*.62 - .068*x;
        CGFloat y = 1.8 * sin(phase);
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, x, y);
        CGContextRotateCTM(ctx, atan(-.068 * 1.8 * cos(phase)));

        if (pair == 0) {
            // The prompt opens up into a short wake at the head of the stream.
            CGFloat tip = SGSceneMix(-7.3, -7.9, focus);
            CGFloat spread = SGSceneMix(2.4, .15, focus);
            SGSceneStroke(ctx, SGSceneMixColor(0xb0eddf, 0x52877d, focus),
                          opacity * SGSceneMix(.95, .55, focus));
            CGContextSetLineWidth(ctx, 1);
            CGContextBeginPath(ctx);
            CGContextMoveToPoint(ctx, -11.2, -spread);
            CGContextAddLineToPoint(ctx, tip, 0);
            CGContextAddLineToPoint(ctx, -11.2, spread);
            CGContextStrokePath(ctx);
        }
        if (damage > 0 && pair < 2) {
            // A local tracking streak spans the gap, visible without a dark plate.
            SGSceneFill(ctx, pair ? 0xffaaa3 : 0x9af0e2, opacity * .82 * damage);
            CGContextFillRect(ctx, CGRectMake(3.25 - 1.65*slip, pair ? .85 : -.7,
                                              5.7 + slip*2, .75));
        }
        DrawPair(ctx, &Inscriptions[(index+pair)%3], pair==0, focus,
                 opacity * (pair == 1 ? .89 : 1), damage, slip);
        CGContextRestoreGState(ctx);
    }
}

void SGDrawSceneByteCurrent(CGContextRef ctx, CGFloat progress, double time, int square) {
    CGFloat w = square ? 90 : 180, h = square ? 90 : 66;
    CGFloat focus = Smooth(progress);

    // Two currents leave the central animal and the compass undisturbed.
    for (int lane = 0; lane < (square ? 1 : 2); lane++) {
        double clock = time / (lane ? 24.5 : 29.0) + (lane ? .53 : .18);
        double cycle = floor(clock);
        CGFloat age = clock - cycle;
        CGFloat visibility = Smooth(age / .12) * Smooth((1 - age) / .15);
        CGFloat startX = (lane ? .43 : -1.04) * w;
        CGFloat span = (lane ? .68 : 2.10) * w;
        CGFloat x = startX + age * span;
        double phase = 2 * M_PI * age + (lane ? -.3 : 1.1);
        CGFloat swell = lane ? 4.8 : 3.6;
        CGFloat y = (lane ? .45 : -.73) * h + swell * sin(phase);
        CGFloat tangent = atan2(swell * 2 * M_PI * cos(phase), span);
        CGFloat unit = square ? 1.23 : (lane ? .96 : 1.24);
        int index = ((int)fmod(cycle, 3) + lane + 3) % 3;

        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, x, y);
        CGContextRotateCTM(ctx, tangent);
        CGContextScaleCTM(ctx, unit, unit);
        DrawStrand(ctx, index, focus, visibility * (lane ? .80 : 1), age, time + 3*lane);
        CGContextRestoreGState(ctx);
    }
}
