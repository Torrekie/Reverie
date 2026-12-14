#pragma once

#include <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>

// Visual choices, independent of playback and the global protection state.
// A Preferences or Playground owner can translate its resolved settings into
// these bits once per configuration change. The renderer never reads defaults.
typedef unsigned SGDreamSceneOptions;
enum {
    SGDreamScenePearlShell = 1u << 0,  // Give the submerged compass a dream counterpart.
    SGDreamSceneByteCurrent = 1u << 1, // Drift fictional commands and bytes through both poses.
};

// Top-left origin. progress 0 = protection on (butterfly), 1 = off (fish).
// time is the elapsed animation time in seconds, independent of progress.
// The canvas is aspect-fitted in rect with transparent rounded corners.
void SGDrawDreamScene(CGContextRef ctx, CGRect rect, bool square, CGFloat progress, double time);

// Zero options renders the original composition, like SGDrawDreamScene above.
// Changing options rebases neither the animation clock nor the reversible morph.
void SGDrawDreamSceneWithOptions(CGContextRef ctx, CGRect rect, bool square, CGFloat progress,
                                double time, SGDreamSceneOptions options);

// Local preview choices as continuous weights for reversible transitions.
// fixedLocation + unavailableLocation <= 1; the remainder shows original heading.
// microphoneSilence runs from original (0) to silent (1). All weights are in [0, 1].
typedef struct {
    CGFloat fixedLocation, unavailableLocation, microphoneSilence;
} SGDreamSceneMix;

// The global fish pose shows original readings. The 82 pt card omits the microphone waveform.
// Values are illustrative; callers keep their own selections while protection is off.
void SGDrawDreamScenePreview(CGContextRef ctx, CGRect rect, bool square, CGFloat progress,
                             double time, SGDreamSceneOptions options, SGDreamSceneMix mix);
