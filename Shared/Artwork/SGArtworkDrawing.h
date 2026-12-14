#pragma once

#include <CoreGraphics/CoreGraphics.h>

typedef enum {
    SGArtworkMark,
    SGArtworkSensorCard,
    SGArtworkDreaming,
    SGArtworkResting,
    SGArtworkAwake,
    SGArtworkHiddenReading,
    SGArtworkEmpty,
    SGArtworkPermission,
} SGArtwork;

// Draws into a top-left-origin context. The reusable artwork fits within size.
void SGDrawArtwork(CGContextRef context, SGArtwork artwork, CGSize size);
void SGDrawAppIcon(CGContextRef context, CGFloat side);
