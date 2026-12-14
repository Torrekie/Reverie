#pragma once

#include "SGArtworkPalette.h"
#include <CoreGraphics/CoreGraphics.h>
#include <stddef.h>

void SGIconFill(CGContextRef ctx, unsigned color);
void SGIconStroke(CGContextRef ctx, unsigned color, CGFloat width);
void SGIconEllipse(CGContextRef ctx, CGFloat x, CGFloat y, CGFloat w, CGFloat h, unsigned color);
void SGIconRoundRect(CGContextRef ctx, CGFloat x, CGFloat y, CGFloat w, CGFloat h, CGFloat r, unsigned color);
void SGIconLine(CGContextRef ctx, CGFloat x1, CGFloat y1, CGFloat x2, CGFloat y2, CGFloat width, unsigned color);
void SGIconPolygon(CGContextRef ctx, const CGPoint *points, size_t count, unsigned color);

enum {
    SGTilePlum = SGIconIris, SGTileClay = 0x975F6C, SGTileMoss = SGIconJade,
    SGTileLake = 0x4A7696, SGTileIndigo = 0x59598B
};

typedef struct {
    const char *identifier;
    unsigned ground;
    void (*draw)(CGContextRef);
} SGModuleGlyph;

extern const SGModuleGlyph SGDeviceGlyphs[];
extern const SGModuleGlyph SGServiceGlyphs[];
