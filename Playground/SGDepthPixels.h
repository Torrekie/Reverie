#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#include <math.h>
#include <string.h>

typedef struct {
    size_t sampled, valid, undefined;
} SGDepthPixelCounts;

static SGDepthPixelCounts SGSampleDepthPixels(CVPixelBufferRef map, size_t side) {
    SGDepthPixelCounts counts = {0};
    if (!map) return counts;
    OSType format = CVPixelBufferGetPixelFormatType(map);
    BOOL half = format == kCVPixelFormatType_DepthFloat16 || format == kCVPixelFormatType_DisparityFloat16;
    if (!half && format != kCVPixelFormatType_DepthFloat32 && format != kCVPixelFormatType_DisparityFloat32)
        return counts;
    size_t width = CVPixelBufferGetWidth(map), height = CVPixelBufferGetHeight(map);
    size_t stride = CVPixelBufferGetBytesPerRow(map), pixelSize = half ? sizeof(uint16_t) : sizeof(float);
    if (!width || !height || CVPixelBufferIsPlanar(map) || width > stride / pixelSize ||
        CVPixelBufferLockBaseAddress(map, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess)
        return counts;

    const uint8_t *base = CVPixelBufferGetBaseAddress(map);
    size_t rows = MIN(height, side), columns = MIN(width, side);
    for (size_t y = 0; base && y < rows; y++) {
        const uint8_t *row = base + ((2 * y + 1) * height / (2 * rows)) * stride;
        for (size_t x = 0; x < columns; x++) {
            const uint8_t *pixel = row + ((2 * x + 1) * width / (2 * columns)) * pixelSize;
            counts.sampled++;
            if (half) {
                // Core Video's half formats use IEEE binary16. Inspect sign,
                // magnitude and exponent without converting the retained map.
                uint16_t bits;
                memcpy(&bits, pixel, sizeof(bits));
                if (bits > 0 && bits < 0x7c00) counts.valid++;
                if ((bits & 0x7fff) > 0x7c00) counts.undefined++;
            } else {
                float value;
                memcpy(&value, pixel, sizeof(value));
                if (isfinite(value) && value > 0) counts.valid++;
                if (isnan(value)) counts.undefined++;
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(map, kCVPixelBufferLock_ReadOnly);
    return counts;
}
