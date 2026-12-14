#import "SGRuntime.h"
#import "SGARSpriteDraw.h"
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/CAMetalLayer.h>

struct mach_header_64;
BOOL SGARInstallSpriteTextureHooks(SGResolvedFunctionHook install, const struct mach_header_64 *spriteKit);
CVPixelBufferRef SGARCreateSpriteTextureBuffer(CVPixelBufferRef frame, id view, id scene,
    BOOL prepareBlack, SGARSpriteBackdropPresentation presentation,
    SGARSpriteBackdropRestore restore) CF_RETURNS_RETAINED;
void SGARWithSpriteTextureRender(id view, id scene, CAMetalLayer *layer, dispatch_block_t render);
