#import "SGARSpriteTexture.h"
#import "SGARSpriteDraw.h"
#import "../Shared/SGFunctionRange.h"
#import <CoreMedia/CMAttachment.h>
#import <CoreVideo/CVMetalTextureCache.h>
#import <CoreVideo/CVPixelBufferIOSurface.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

@interface SGARSpriteTextureSource : NSObject
@property (nonatomic, weak) id view;
@property (nonatomic, weak) id scene;
@property (nonatomic, assign) CVPixelBufferRef alias;
@property (nonatomic, readonly) CVPixelBufferRef frame;
@property (nonatomic) BOOL prepareBlack;
@property (nonatomic, copy) SGARSpriteBackdropPresentation presentation;
@property (nonatomic, copy) SGARSpriteBackdropRestore restore;
- (instancetype)initWithFrame:(CVPixelBufferRef)frame;
@end

@implementation SGARSpriteTextureSource
- (instancetype)initWithFrame:(CVPixelBufferRef)frame {
    if ((self = [super init])) _frame = CVPixelBufferRetain(frame);
    return self;
}
- (void)dealloc {
    CVPixelBufferRelease(_frame);
}
@end

typedef CVReturn (*SGSpriteConvert)(CFAllocatorRef, CVMetalTextureCacheRef, CVImageBufferRef, CFDictionaryRef,
    MTLPixelFormat, size_t, size_t, size_t, CVMetalTextureRef *);
typedef id<MTLTexture> (*SGSpriteGetTexture)(CVMetalTextureRef);
typedef CFDictionaryRef (*SGSpriteCopyAttachments)(CVBufferRef, CVAttachmentMode);
typedef CFTypeRef (*SGSpriteCopyAttachment)(CVBufferRef, CFStringRef, CVAttachmentMode *);
typedef CFDictionaryRef (*SGSpriteCopyMediaAttachments)(CFAllocatorRef, CMAttachmentBearerRef, CMAttachmentMode);

typedef struct {
    CVMetalTextureRef wrapper;
    CFTypeRef source;
    SGFunctionRange function;
    size_t plane;
} SGSpriteConversion;

typedef struct {
    __unsafe_unretained id view;
    __unsafe_unretained id scene;
    SGSpriteConversion conversion;
} SGSpriteRender;

static _Thread_local SGSpriteRender *SGSpriteCurrentRender;
static _Thread_local SGFunctionRange SGSpriteLastConversion;
static const struct mach_header_64 *SGSpriteKitImage;
static SGSpriteCopyAttachments SGSpriteCopyAllAttachments;
static SGSpriteCopyAttachment SGSpriteCopySourceAttachment;
static SGSpriteCopyMediaAttachments SGSpriteCopyCoreMediaAttachments;
static _Atomic(SGSpriteConvert) SGSpriteConvertOriginal;
static _Atomic(SGSpriteGetTexture) SGSpriteGetOriginal;
static atomic_bool SGSpriteTextureReady;
static pthread_mutex_t SGSpriteInstallLock = PTHREAD_MUTEX_INITIALIZER;
static const CFStringRef SGSpriteSourceKey = CFSTR("dev.torrekie.reverie.spritekit.backgroundSource");

static void SGSpriteReleaseConversion(SGSpriteConversion conversion) {
    if (conversion.wrapper) CFRelease(conversion.wrapper);
    if (conversion.source) CFRelease(conversion.source);
}

static const void *SGSpriteCallInstruction(const void *returnAddress) {
#if __has_feature(ptrauth_calls)
    returnAddress = ptrauth_strip(returnAddress, ptrauth_key_return_address);
#endif
    return (const void *)((uintptr_t)returnAddress - 1);
}

static const void *SGSpriteFunctionAddress(const void *pointer) {
#if __has_feature(ptrauth_calls)
    return ptrauth_strip(pointer, ptrauth_key_function_pointer);
#else
    return pointer;
#endif
}

static CFDictionaryRef SGSpriteCopyLegacyAttachments(CVBufferRef image, CVAttachmentMode mode) CF_RETURNS_RETAINED {
    // Core Media accepts CVBuffer and returns an owned snapshot for each mode.
    return SGSpriteCopyCoreMediaAttachments(kCFAllocatorDefault, image, (CMAttachmentMode)mode);
}

static CFTypeRef SGSpriteCopyLegacySourceAttachment(CVBufferRef image, CFStringRef key,
    CVAttachmentMode *mode) CF_RETURNS_RETAINED {
    const CVAttachmentMode sourceMode = kCVAttachmentMode_ShouldNotPropagate;
    CFDictionaryRef attachments = SGSpriteCopyLegacyAttachments(image, sourceMode);
    if (!attachments) return NULL;
    CFTypeRef value = CFDictionaryGetValue(attachments, key);
    if (value) {
        CFRetain(value);
        if (mode) *mode = sourceMode;
    }
    CFRelease(attachments);
    return value;
}

static CVReturn SGSpriteConvertImage(CFAllocatorRef allocator, CVMetalTextureCacheRef cache,
    CVImageBufferRef image, CFDictionaryRef attributes, MTLPixelFormat format, size_t width, size_t height,
    size_t plane, CVMetalTextureRef *output) {
    SGSpriteConvert original = atomic_load_explicit(&SGSpriteConvertOriginal, memory_order_acquire);
    if (!original) {
        pthread_mutex_lock(&SGSpriteInstallLock);
        original = atomic_load_explicit(&SGSpriteConvertOriginal, memory_order_relaxed);
        pthread_mutex_unlock(&SGSpriteInstallLock);
        if (!original) return kCVReturnError;
    }

    SGSpriteRender *render = SGSpriteCurrentRender;
    if (render && render->conversion.wrapper) {
        SGSpriteReleaseConversion(render->conversion);
        render->conversion = (SGSpriteConversion){0};
    }
    CVReturn status = original(allocator, cache, image, attributes, format, width, height, plane, output);
    if (!render || status != kCVReturnSuccess || !output || !*output || !image ||
        !((plane == 0 && (format == MTLPixelFormatR8Unorm || format == MTLPixelFormatBGRA8Unorm ||
            format == MTLPixelFormatBGRA8Unorm_sRGB)) || (plane == 1 && format == MTLPixelFormatRG8Unorm)))
        return status;

    id attachment = CFBridgingRelease(SGSpriteCopySourceAttachment(image, SGSpriteSourceKey, NULL));
    if (object_getClass(attachment) != SGARSpriteTextureSource.class) return status;
    SGARSpriteTextureSource *source = attachment;
    if (source.alias != image || source.view != render->view || source.scene != render->scene) return status;

    const void *site = SGSpriteCallInstruction(__builtin_return_address(0));
    SGFunctionRange function = SGSpriteLastConversion;
    if ((uintptr_t)site < function.begin || (uintptr_t)site >= function.end) {
        Dl_info imageOwner = {0};
        if (!dladdr(site, &imageOwner) || imageOwner.dli_fbase != SGSpriteKitImage ||
            !SGResolveContainingFunctionRange(SGSpriteKitImage, site, &function)) return status;
    }
    SGSpriteReleaseConversion(render->conversion);
    render->conversion = (SGSpriteConversion){CVBufferRetain(*output), CFBridgingRetain(source), function, plane};
    return status;
}

static id<MTLTexture> SGSpriteGetImageTexture(CVMetalTextureRef wrapper) {
    SGSpriteGetTexture original = atomic_load_explicit(&SGSpriteGetOriginal, memory_order_acquire);
    if (!original) {
        pthread_mutex_lock(&SGSpriteInstallLock);
        original = atomic_load_explicit(&SGSpriteGetOriginal, memory_order_relaxed);
        pthread_mutex_unlock(&SGSpriteInstallLock);
        if (!original) return nil;
    }
    SGSpriteRender *render = SGSpriteCurrentRender;
    if (!render || !wrapper || render->conversion.wrapper != wrapper) return original(wrapper);
    uintptr_t site = (uintptr_t)SGSpriteCallInstruction(__builtin_return_address(0));
    SGSpriteConversion conversion = render->conversion;
    if (site < conversion.function.begin || site >= conversion.function.end) return original(wrapper);
    // The matching get consumes this one conversion, even if view creation fails.
    render->conversion = (SGSpriteConversion){0};
    SGSpriteLastConversion = conversion.function;
    @try {
        id<MTLTexture> parent = original(wrapper);
        if (!parent || parent.textureType != MTLTextureType2D || parent.mipmapLevelCount != 1) return parent;
        id<MTLTexture> texture = [parent newTextureViewWithPixelFormat:parent.pixelFormat];
        if (!texture || texture == parent || texture.parentTexture != parent || texture.device != parent.device ||
            texture.pixelFormat != parent.pixelFormat || texture.textureType != parent.textureType ||
            texture.width != parent.width || texture.height != parent.height || texture.parentRelativeLevel ||
            texture.parentRelativeSlice) return parent;
        SGARSpriteTextureSource *source = (__bridge SGARSpriteTextureSource *)conversion.source;
        BOOL videoRange = CVPixelBufferGetPixelFormatType(source.frame) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
        return SGARMarkSpriteTexture(texture, wrapper, source.frame, conversion.plane, videoRange,
            source.prepareBlack, source.presentation, source.restore) ? texture : parent;
    } @finally {
        SGSpriteReleaseConversion(conversion);
    }
}

BOOL SGARInstallSpriteTextureHooks(SGResolvedFunctionHook install, const struct mach_header_64 *spriteKit) {
    if (!install || !spriteKit) return NO;
    void *convert = dlsym(RTLD_DEFAULT, "CVMetalTextureCacheCreateTextureFromImage");
    void *get = dlsym(RTLD_DEFAULT, "CVMetalTextureGetTexture");
    const void *starts[] = {SGSpriteFunctionAddress(convert), SGSpriteFunctionAddress(get)};
    Dl_info convertImage = {0}, getImage = {0};
    SGFunctionRange ranges[2];
    if (!starts[0] || !starts[1] || !dladdr(starts[0], &convertImage) ||
        !convertImage.dli_fname || strcmp(convertImage.dli_fname, "/System/Library/Frameworks/CoreVideo.framework/CoreVideo") ||
        !dladdr(starts[1], &getImage) || getImage.dli_fbase != convertImage.dli_fbase ||
        !SGResolveFunctionRanges(convertImage.dli_fbase, starts, ranges, 2)) return NO;
    for (size_t i = 0; i < sizeof(ranges) / sizeof(*ranges); i++) {
        // Require the entry span used by the backend's ordinary long branch.
        if (ranges[i].end - ranges[i].begin < 16) return NO;
    }

    void *copyAll = dlsym(RTLD_DEFAULT, "CVBufferCopyAttachments");
    void *copyOne = dlsym(RTLD_DEFAULT, "CVBufferCopyAttachment");
    Dl_info copyAllImage = {0}, copyOneImage = {0};
    if (copyAll && copyOne &&
        dladdr(SGSpriteFunctionAddress(copyAll), &copyAllImage) && copyAllImage.dli_fbase == convertImage.dli_fbase &&
        dladdr(SGSpriteFunctionAddress(copyOne), &copyOneImage) && copyOneImage.dli_fbase == convertImage.dli_fbase) {
        SGSpriteCopyAllAttachments = (SGSpriteCopyAttachments)copyAll;
        SGSpriteCopySourceAttachment = (SGSpriteCopyAttachment)copyOne;
    } else {
        void *copyMedia = dlsym(RTLD_DEFAULT, "CMCopyDictionaryOfAttachments");
        Dl_info copyMediaImage = {0};
        if (!copyMedia || !dladdr(SGSpriteFunctionAddress(copyMedia), &copyMediaImage) ||
            !copyMediaImage.dli_fname || strcmp(copyMediaImage.dli_fname, "/System/Library/Frameworks/CoreMedia.framework/CoreMedia")) return NO;
        SGSpriteCopyCoreMediaAttachments = (SGSpriteCopyMediaAttachments)copyMedia;
        SGSpriteCopyAllAttachments = SGSpriteCopyLegacyAttachments;
        SGSpriteCopySourceAttachment = SGSpriteCopyLegacySourceAttachment;
    }
    SGSpriteKitImage = spriteKit;
    pthread_mutex_lock(&SGSpriteInstallLock);
    SGSpriteGetTexture getOriginal = NULL;
    BOOL hasGet = install("CVMetalTextureGetTexture", get, (void *)SGSpriteGetImageTexture, (void **)&getOriginal);
    atomic_store_explicit(&SGSpriteGetOriginal, getOriginal, memory_order_release);
    SGSpriteConvert convertOriginal = NULL;
    BOOL hasConvert = hasGet && getOriginal && install("CVMetalTextureCacheCreateTextureFromImage", convert,
        (void *)SGSpriteConvertImage, (void **)&convertOriginal) && convertOriginal;
    atomic_store_explicit(&SGSpriteConvertOriginal, convertOriginal, memory_order_release);
    pthread_mutex_unlock(&SGSpriteInstallLock);
    atomic_store_explicit(&SGSpriteTextureReady, hasConvert, memory_order_release);
    return hasConvert;
}

CVPixelBufferRef SGARCreateSpriteTextureBuffer(CVPixelBufferRef frame, id view, id scene,
    BOOL prepareBlack, SGARSpriteBackdropPresentation presentation, SGARSpriteBackdropRestore restore) {
    if (!atomic_load_explicit(&SGSpriteTextureReady, memory_order_acquire)) return NULL;
    OSType format = CVPixelBufferGetPixelFormatType(frame);
    size_t planes = CVPixelBufferGetPlaneCount(frame);
    BOOL nv12 = planes == 2 && (format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
        format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    // A packed App image can replace just the first slot of the old NV12 background.
    BOOL appBGRA = !planes && format == kCVPixelFormatType_32BGRA && presentation && !prepareBlack && !restore;
    if (!nv12 && !appBGRA) return NULL;
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(frame);
    CVPixelBufferRef buffer = NULL;
    if (!surface || CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surface, NULL, &buffer) != kCVReturnSuccess)
        return NULL;
    if (buffer == frame || CVPixelBufferGetIOSurface(buffer) != surface || CVPixelBufferGetPixelFormatType(buffer) != format ||
        CVPixelBufferGetWidth(buffer) != CVPixelBufferGetWidth(frame) || CVPixelBufferGetHeight(buffer) != CVPixelBufferGetHeight(frame) ||
        CVPixelBufferGetPlaneCount(buffer) != planes ||
        (appBGRA && CVPixelBufferGetBytesPerRow(buffer) != CVPixelBufferGetBytesPerRow(frame))) {
        CVPixelBufferRelease(buffer);
        return NULL;
    }
    for (size_t plane = 0; plane < planes; plane++) {
        if (CVPixelBufferGetWidthOfPlane(buffer, plane) != CVPixelBufferGetWidthOfPlane(frame, plane) ||
            CVPixelBufferGetHeightOfPlane(buffer, plane) != CVPixelBufferGetHeightOfPlane(frame, plane) ||
            CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) != CVPixelBufferGetBytesPerRowOfPlane(frame, plane)) {
            CVPixelBufferRelease(buffer);
            return NULL;
        }
    }
    const CVAttachmentMode modes[] = {kCVAttachmentMode_ShouldNotPropagate, kCVAttachmentMode_ShouldPropagate};
    for (size_t index = 0; index < sizeof(modes) / sizeof(*modes); index++) {
        CVAttachmentMode mode = modes[index];
        CFDictionaryRef attachments = SGSpriteCopyAllAttachments(frame, mode);
        if (!attachments) continue;
        CVBufferSetAttachments(buffer, attachments, mode);
        CFRelease(attachments);
    }
    SGARSpriteTextureSource *source = [[SGARSpriteTextureSource alloc] initWithFrame:frame];
    source.alias = buffer;
    source.view = view;
    source.scene = scene;
    source.prepareBlack = prepareBlack;
    source.presentation = presentation;
    source.restore = restore;
    CVBufferSetAttachment(buffer, SGSpriteSourceKey, (__bridge CFTypeRef)source, kCVAttachmentMode_ShouldNotPropagate);
    return buffer;
}

void SGARWithSpriteTextureRender(id view, id scene, CAMetalLayer *layer, dispatch_block_t render) {
    if (!atomic_load_explicit(&SGSpriteTextureReady, memory_order_acquire)) {
        render();
        return;
    }
    SGSpriteRender *previous = SGSpriteCurrentRender;
    if (!view || !scene || !layer) {
        if (!previous) {
            render();
            return;
        }
        SGSpriteCurrentRender = NULL;
        @try {
            SGARWithSpriteDrawLayer(nil, nil, nil, render);
        } @finally {
            SGSpriteCurrentRender = previous;
        }
        return;
    }
    __attribute__((objc_precise_lifetime)) id renderView = view;
    __attribute__((objc_precise_lifetime)) id renderScene = scene;
    SGSpriteRender scope = {.view = renderView, .scene = renderScene};
    SGSpriteCurrentRender = &scope;
    @try {
        SGARWithSpriteDrawLayer(view, scene, layer, render);
    } @finally {
        SGSpriteCurrentRender = previous;
        SGSpriteReleaseConversion(scope.conversion);
    }
}
