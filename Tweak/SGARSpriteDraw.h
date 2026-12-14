#pragma once

#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <dispatch/dispatch.h>

typedef void (^SGARSpriteBackdropPresentation)(CAMetalLayer *layer, CVPixelBufferRef buffer,
    NSArray<id<MTLTexture>> *planes);
typedef NSArray<id<MTLTexture>> * (^SGARSpriteBackdropRestore)(id view, id scene, CAMetalLayer *layer, BOOL presenting);

BOOL SGARPrepareSpriteDraw(CAMetalLayer *layer, BOOL observePresentation, BOOL legacyCamera);
void SGARWithSpriteDrawLayer(id view, id scene, CAMetalLayer *layer, dispatch_block_t render);

// The caller supplies a distinct view of a texture from this backdrop conversion.
BOOL SGARMarkSpriteTexture(id<MTLTexture> texture, CVMetalTextureRef converted,
                          CVPixelBufferRef originalBuffer, size_t plane, BOOL videoRange,
                          BOOL prepareBlack, SGARSpriteBackdropPresentation presentation,
                          SGARSpriteBackdropRestore restore);
