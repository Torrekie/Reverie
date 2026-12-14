#import "SGARSpriteDraw.h"
#import "SGRuntime.h"
#import <dlfcn.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

@interface SGARSpriteTextureOwner : NSObject
@property(nonatomic) CVMetalTextureRef converted;
@property(nonatomic) CVPixelBufferRef source;
@property(nonatomic) unsigned char fill;
@property(nonatomic) size_t plane;
@property(nonatomic, weak) CAMetalLayer *layer;
@property(nonatomic, weak) id view;
@property(nonatomic, weak) id scene;
@property(nonatomic, strong) id<MTLTexture> preparedBlack;
@property(nonatomic, copy) SGARSpriteBackdropPresentation presentation;
@property(nonatomic, copy) SGARSpriteBackdropRestore restore;
@end

@implementation SGARSpriteTextureOwner
- (void)dealloc {
    CFRelease(_converted);
    CVPixelBufferRelease(_source);
}
@end

@interface SGARSpriteBlackPlanes : NSObject {
@public
    id<MTLTexture> planes[3];
}
@end

@implementation SGARSpriteBlackPlanes
@end

@interface SGARSpriteRenderScope : NSObject
@property(nonatomic, weak) id view;
@property(nonatomic, weak) id scene;
@property(nonatomic, strong) CAMetalLayer *layer;
@property(nonatomic, strong) id<MTLDevice> device;
@property(nonatomic, strong) id<CAMetalDrawable> drawable;
@property(nonatomic, strong) SGARSpriteBlackPlanes *black;
@property(nonatomic, strong) NSMutableArray<id<MTLTexture>> *convertedViews;
@property(nonatomic, weak) id<MTLCommandBuffer> backdropCommand;
@property(nonatomic, copy) void (^backdropPresentation)(CAMetalLayer *);
@end

@implementation SGARSpriteRenderScope
@end

@interface SGARSpriteEncoder : NSObject
@property(nonatomic, weak) SGARSpriteRenderScope *scope;
@property(nonatomic, weak) id<CAMetalDrawable> drawable;
@property(nonatomic, weak) id<MTLCommandBuffer> command;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, id<MTLTexture>> *freshTextures;
@end

@implementation SGARSpriteEncoder
@end

static _Thread_local __unsafe_unretained SGARSpriteRenderScope *SGARSpriteScope;
static char SGARSpriteOwnerKey, SGARSpriteBlackKey, SGARSpriteEncoderKey, SGARSpritePresentationCheckKey;
static _Atomic BOOL SGARSpriteDrawReady;
static Class SGARSpriteCommandClass, SGARSpriteEncoderClass;
static _Atomic(IMP) SGARSpriteDrawableOriginal, SGARSpritePassOriginal;
static _Atomic(IMP) SGARSpriteTextureOriginal, SGARSpriteTexturesOriginal;
static _Atomic(IMP) SGARSpriteDrawOriginal, SGARSpriteIndexedOriginal, SGARSpriteInstancedOriginal;
static _Atomic(IMP) SGARSpritePresentOriginal, SGARSpriteTimedPresentOriginal, SGARSpriteDurationPresentOriginal;
static IMP SGARSpriteCompletion, SGARSpriteCommandStatus;
static _Atomic BOOL SGARSpriteGuardsPresentation;

static void SGARSpritePresent(id<MTLCommandBuffer> command, SEL selector, id<MTLDrawable> drawable);
static void SGARSpritePresentAtTime(id<MTLCommandBuffer> command, SEL selector, id<MTLDrawable> drawable, CFTimeInterval time);
static void SGARSpritePresentAfterDuration(id<MTLCommandBuffer> command, SEL selector, id<MTLDrawable> drawable,
    CFTimeInterval duration);
static BOOL SGARSpriteCanGuardPresentation(id<MTLCommandBuffer> command);

typedef void (*SGARSpriteTextureSetter)(id<MTLRenderCommandEncoder>, SEL, id<MTLTexture>, NSUInteger);
typedef BOOL (^SGARSpritePresentationCheck)(id<MTLCommandBuffer>, id<MTLDrawable>);

static id<MTLTexture> SGARSpriteBlackPlane(SGARSpriteBlackPlanes *black, id<MTLTexture> original,
                                          unsigned char fill) {
    BOOL chroma = original.pixelFormat == MTLPixelFormatRG8Unorm;
    NSUInteger index = chroma ? 2 : fill != 0;
    @synchronized (black) {
        id<MTLTexture> texture = black->planes[index];
        if (texture.device == original.device && texture.width == original.width && texture.height == original.height)
            return texture;

        NSUInteger width = original.width, height = original.height, components = chroma ? 2 : 1;
        if (!width || !height || width > SIZE_MAX / components / height) return nil;
        Class descriptorClass = objc_getClass("MTLTextureDescriptor");
        MTLTextureDescriptor *descriptor = [descriptorClass texture2DDescriptorWithPixelFormat:original.pixelFormat
            width:width height:height mipmapped:NO];
        descriptor.storageMode = MTLStorageModeShared;
        descriptor.usage = MTLTextureUsageShaderRead;
        texture = [original.device newTextureWithDescriptor:descriptor];
        if (!texture) return nil;

        size_t pitch = width * components;
        void *bytes = malloc(pitch * height);
        if (!bytes) return nil;
        memset(bytes, fill, pitch * height);
        [texture replaceRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0 withBytes:bytes bytesPerRow:pitch];
        free(bytes);
        black->planes[index] = texture;
        return texture;
    }
}

static id<CAMetalDrawable> SGARSpriteNextDrawable(CAMetalLayer *layer, SEL selector) {
    id<CAMetalDrawable> (*original)(CAMetalLayer *, SEL) =
        (void *)atomic_load_explicit(&SGARSpriteDrawableOriginal, memory_order_acquire);
    id<CAMetalDrawable> drawable = original(layer, selector);
    if (drawable && SGARSpriteGuardsPresentation)
        objc_setAssociatedObject(drawable, &SGARSpritePresentationCheckKey, nil, OBJC_ASSOCIATION_COPY);
    SGARSpriteRenderScope *scope = SGARSpriteScope;
    if (scope.layer == layer) {
        scope.drawable = drawable.layer == layer ? drawable : nil;
        scope.backdropPresentation = nil;
    }
    return drawable;
}

static SGARSpriteEncoder *SGARSpriteCurrentEncoder(id<MTLRenderCommandEncoder> encoder) {
    SGARSpriteRenderScope *scope = SGARSpriteScope;
    if (!scope.drawable) return nil;
    SGARSpriteEncoder *state = objc_getAssociatedObject(encoder, &SGARSpriteEncoderKey);
    return state.scope == scope && state.drawable == scope.drawable ? state : nil;
}

static void SGARSpriteSetTexture(id<MTLRenderCommandEncoder> encoder, SEL selector,
                                id<MTLTexture> texture, NSUInteger slot) {
    SGARSpriteTextureSetter original = (void *)atomic_load_explicit(&SGARSpriteTextureOriginal, memory_order_acquire);
    original(encoder, selector, texture, slot);
    SGARSpriteEncoder *state = SGARSpriteCurrentEncoder(encoder);
    if (!state) return;

    SGARSpriteTextureOwner *owner = texture ? objc_getAssociatedObject(texture, &SGARSpriteOwnerKey) : nil;
    if (owner.layer == state.scope.layer) {
        if (!state.freshTextures) state.freshTextures = [NSMutableDictionary new];
        state.freshTextures[@(slot)] = texture;
    } else if (state.freshTextures.count) {
        [state.freshTextures removeObjectForKey:@(slot)];
    }
}

static void SGARSpriteSetTextures(id<MTLRenderCommandEncoder> encoder, SEL selector,
                                 const id<MTLTexture> __unsafe_unretained *textures, NSRange range) {
    void (*original)(id<MTLRenderCommandEncoder>, SEL, const id<MTLTexture> __unsafe_unretained *, NSRange) =
        (void *)atomic_load_explicit(&SGARSpriteTexturesOriginal, memory_order_acquire);
    original(encoder, selector, textures, range);
    // The verified backdrop emits single-texture bindings. A batch that
    // overlaps a pending binding makes that binding ineligible for this draw.
    SGARSpriteEncoder *state = SGARSpriteCurrentEncoder(encoder);
    for (NSNumber *slot in state.freshTextures.allKeys) {
        NSUInteger index = slot.unsignedIntegerValue;
        if (index >= range.location && index - range.location < range.length)
            [state.freshTextures removeObjectForKey:slot];
    }
}

static void SGARSpriteBindDrawTextures(id<MTLRenderCommandEncoder> encoder, SGARSpriteTextureSetter original,
                                      NSDictionary<NSNumber *, id<MTLTexture>> *textures) {
    SEL bind = @selector(setFragmentTexture:atIndex:);
    for (NSNumber *slot in textures)
        original(encoder, bind, textures[slot], slot.unsignedIntegerValue);
}

static BOOL SGARSpriteBackdropSlots(SGARSpriteRenderScope *scope,
    NSDictionary<NSNumber *, id<MTLTexture>> *sources, SGARSpriteTextureOwner **luma, SGARSpriteTextureOwner **chroma) {
    if (sources.count != 2 || !sources[@0] || !sources[@1]) return NO;
    *luma = objc_getAssociatedObject(sources[@0], &SGARSpriteOwnerKey);
    *chroma = objc_getAssociatedObject(sources[@1], &SGARSpriteOwnerKey);
    id view = scope.view, scene = scope.scene;
    return view && scene && (*luma).view == view && (*chroma).view == view &&
        (*luma).scene == scene && (*chroma).scene == scene &&
        (*luma).layer == scope.layer && (*chroma).layer == scope.layer &&
        (*luma).plane == 0 && (*chroma).plane == 1;
}

static void SGARSpriteRecordBackdropDraw(SGARSpriteEncoder *state,
    NSDictionary<NSNumber *, id<MTLTexture>> *sources) {
    SGARSpriteRenderScope *scope = state.scope;
    SGARSpriteTextureOwner *luma, *chroma;
    if (scope != SGARSpriteScope || state.drawable != scope.drawable ||
        !SGARSpriteBackdropSlots(scope, sources, &luma, &chroma)) return;
    SGARSpriteBackdropPresentation first = luma.presentation, second = chroma.presentation;
    if (!first || !second ||
        ((luma.preparedBlack || chroma.preparedBlack) && !SGARSpriteCanGuardPresentation(state.command))) return;
    if (luma.preparedBlack && chroma.preparedBlack) {
        // Only a complete camera submission can later be replayed and restored.
        if (first != second || luma.source != chroma.source) return;
        NSArray *planes = @[sources[@0], sources[@1]];
        scope.backdropPresentation = ^(CAMetalLayer *layer) { first(layer, luma.source, planes); };
    } else if (!luma.preparedBlack && !chroma.preparedBlack && first == second && luma.source == chroma.source) {
        // Both slots came from this App submission. A mixed draw cannot retire the camera background.
        scope.backdropPresentation = ^(CAMetalLayer *layer) { first(layer, luma.source, nil); };
    } else {
        // At least one plane belongs to the App. Only the current submission's
        // watcher can still accept this receipt, whichever slot it replaced.
        scope.backdropPresentation = ^(CAMetalLayer *layer) {
            first(layer, NULL, nil);
            if (first != second) second(layer, NULL, nil);
        };
    }
    scope.backdropCommand = state.command;
}

static BOOL SGARSpriteTextureFits(id<MTLTexture> texture, id<MTLTexture> slot) {
    return texture.device == slot.device && texture.pixelFormat == slot.pixelFormat &&
        texture.width == slot.width && texture.height == slot.height;
}

static BOOL SGARSpriteCanGuardPresentation(id<MTLCommandBuffer> command) {
    if (!SGARSpriteGuardsPresentation) return NO;
    Class cls = object_getClass(command);
    return class_getMethodImplementation(cls, @selector(presentDrawable:)) == (IMP)SGARSpritePresent &&
        class_getMethodImplementation(cls, @selector(presentDrawable:atTime:)) == (IMP)SGARSpritePresentAtTime &&
        class_getMethodImplementation(cls, @selector(presentDrawable:afterMinimumDuration:)) ==
            (IMP)SGARSpritePresentAfterDuration;
}

static void SGARSpriteGuardCameraPresentation(id<MTLCommandBuffer> command, id<CAMetalDrawable> drawable,
    BOOL (^stillRestorable)(void)) {
    if (!SGARSpriteCanGuardPresentation(command)) return;
    __weak id<MTLCommandBuffer> expectedCommand = command;
    NSUInteger drawableID = drawable.drawableID;
    SGARSpritePresentationCheck previous = objc_getAssociatedObject(drawable, &SGARSpritePresentationCheckKey);
    if (previous && !stillRestorable) return;
    // Keep an earlier camera draw's check too. Later drawing can leave its
    // pixels in the same drawable, even when that draw is fully native.
    objc_setAssociatedObject(drawable, &SGARSpritePresentationCheckKey,
        ^BOOL(id<MTLCommandBuffer> request, id<MTLDrawable> output) {
            if (output.drawableID != drawableID) return YES;
            return request == expectedCommand && (!stillRestorable || stillRestorable()) &&
                (!previous || previous(request, output)) && SGCurrentMode(@"camera") == SGModeNative;
        }, OBJC_ASSOCIATION_COPY);
}

static void SGARSpriteEncodeDraw(id<MTLRenderCommandEncoder> encoder, dispatch_block_t draw) {
    SGARSpriteEncoder *state = SGARSpriteCurrentEncoder(encoder);
    NSDictionary<NSNumber *, id<MTLTexture>> *sources = state.freshTextures;
    state.freshTextures = nil;
    id<MTLCommandBuffer> command = state.command;
    if (!sources.count || !command || command.status > MTLCommandBufferStatusEnqueued) {
        draw();
        return;
    }

    SGARSpriteRenderScope *scope = state.scope;
    NSMutableDictionary<NSNumber *, id<MTLTexture>> *replacements = nil;
    BOOL protecting = SGCurrentMode(@"camera") != SGModeNative;
    BOOL hasLegacyCamera = NO;
    BOOL hasAppPlane = NO;
    BOOL canReplaceAll = YES;
    SGARSpriteBackdropRestore restoreBackdrop = nil;
    NSArray *restoredPlanes = nil;
    SGARSpriteTextureOwner *luma, *chroma;
    if (!protecting && SGARSpriteBackdropSlots(scope, sources, &luma, &chroma) &&
        luma.source == chroma.source && luma.restore && luma.restore == chroma.restore &&
        SGARSpriteCanGuardPresentation(command)) {
        restoredPlanes = luma.restore(scope.view, scope.scene, scope.layer, NO);
        if (restoredPlanes && SGARSpriteTextureFits(restoredPlanes[0], sources[@0]) &&
            SGARSpriteTextureFits(restoredPlanes[1], sources[@1])) {
            replacements = [@{@0: restoredPlanes[0], @1: restoredPlanes[1]} mutableCopy];
            restoreBackdrop = luma.restore;
        }
    }
    for (NSNumber *slot in sources) {
        id<MTLTexture> source = sources[slot];
        SGARSpriteTextureOwner *owner = objc_getAssociatedObject(source, &SGARSpriteOwnerKey);
        if (owner.restore) continue;
        if (owner.presentation && !owner.preparedBlack) {
            hasAppPlane = YES;
            continue;
        }
        if (owner.preparedBlack) hasLegacyCamera = YES;
        id<MTLTexture> replacement = owner.layer == scope.layer ? owner.preparedBlack : nil;
        if (protecting && !replacement) {
            replacement = owner.layer == scope.layer ? SGARSpriteBlackPlane(scope.black, source, owner.fill) : nil;
            if (!replacement) canReplaceAll = NO;
        }
        if (replacement) {
            if (!replacements) replacements = [NSMutableDictionary new];
            replacements[slot] = replacement;
        }
    }
    if (!canReplaceAll) replacements = nil;

    // Some command buffers do not retain their resources. The views hold
    // their Core Video wrappers and source buffers through this same fence.
    __block NSDictionary *sourcesUntilComplete = sources;
    __block NSDictionary *replacementsUntilComplete = replacements;
    [command addCompletedHandler:^(__unused id<MTLCommandBuffer> completed) {
        __attribute__((objc_precise_lifetime)) NSDictionary *originals = sourcesUntilComplete;
        __attribute__((objc_precise_lifetime)) NSDictionary *substitutes = replacementsUntilComplete;
        sourcesUntilComplete = nil;
        replacementsUntilComplete = nil;
        (void)originals;
        (void)substitutes;
    }];
    if (!replacements.count || (!restoreBackdrop && SGCurrentMode(@"camera") == SGModeNative)) {
        if (hasLegacyCamera) SGARSpriteGuardCameraPresentation(command, scope.drawable, nil);
        draw();
        SGARSpriteRecordBackdropDraw(state, sources);
        return;
    }

    SGARSpriteTextureSetter original = (void *)atomic_load_explicit(&SGARSpriteTextureOriginal, memory_order_acquire);
    BOOL restore = YES;
    @try {
        SGARSpriteBindDrawTextures(encoder, original, replacements);
        BOOL useReplacement = restoreBackdrop
            ? restoreBackdrop(scope.view, scope.scene, scope.layer, NO) == restoredPlanes &&
                SGCurrentMode(@"camera") == SGModeNative
            : SGCurrentMode(@"camera") != SGModeNative;
        if (!useReplacement) {
            SGARSpriteBindDrawTextures(encoder, original, sources);
            restore = NO;
            if (hasLegacyCamera) SGARSpriteGuardCameraPresentation(command, scope.drawable, nil);
        } else if (restoreBackdrop) {
            // The drawable can be handed to Metal outside this render scope.
            __weak id view = scope.view, scene = scope.scene;
            __weak CAMetalLayer *layer = scope.layer;
            __weak NSArray *expectedPlanes = restoredPlanes;
            SGARSpriteGuardCameraPresentation(command, scope.drawable, ^BOOL{
                NSArray *planes = expectedPlanes;
                return planes && restoreBackdrop(view, scene, layer, YES) == planes;
            });
        }
        draw();
        if (hasAppPlane) SGARSpriteRecordBackdropDraw(state, sources);
    } @finally {
        if (restore) SGARSpriteBindDrawTextures(encoder, original, sources);
    }
}

static void SGARSpriteDrawPrimitives(id<MTLRenderCommandEncoder> encoder, SEL selector,
                                     MTLPrimitiveType type, NSUInteger start, NSUInteger count) {
    void (*original)(id<MTLRenderCommandEncoder>, SEL, MTLPrimitiveType, NSUInteger, NSUInteger) =
        (void *)atomic_load_explicit(&SGARSpriteDrawOriginal, memory_order_acquire);
    if (!SGARSpriteScope) {
        original(encoder, selector, type, start, count);
        return;
    }
    SGARSpriteEncodeDraw(encoder, ^{ original(encoder, selector, type, start, count); });
}

static void SGARSpriteDrawIndexed(id<MTLRenderCommandEncoder> encoder, SEL selector, MTLPrimitiveType type,
                                 NSUInteger count, MTLIndexType indexType, id<MTLBuffer> buffer, NSUInteger offset) {
    void (*original)(id<MTLRenderCommandEncoder>, SEL, MTLPrimitiveType, NSUInteger, MTLIndexType, id<MTLBuffer>, NSUInteger) =
        (void *)atomic_load_explicit(&SGARSpriteIndexedOriginal, memory_order_acquire);
    if (!SGARSpriteScope) {
        original(encoder, selector, type, count, indexType, buffer, offset);
        return;
    }
    SGARSpriteEncodeDraw(encoder, ^{ original(encoder, selector, type, count, indexType, buffer, offset); });
}

static void SGARSpriteDrawInstanced(id<MTLRenderCommandEncoder> encoder, SEL selector, MTLPrimitiveType type,
    NSUInteger count, MTLIndexType indexType, id<MTLBuffer> buffer, NSUInteger offset, NSUInteger instances) {
    void (*original)(id<MTLRenderCommandEncoder>, SEL, MTLPrimitiveType, NSUInteger, MTLIndexType, id<MTLBuffer>, NSUInteger, NSUInteger) =
        (void *)atomic_load_explicit(&SGARSpriteInstancedOriginal, memory_order_acquire);
    if (!SGARSpriteScope) {
        original(encoder, selector, type, count, indexType, buffer, offset, instances);
        return;
    }
    SGARSpriteEncodeDraw(encoder, ^{ original(encoder, selector, type, count, indexType, buffer, offset, instances); });
}

static BOOL SGARSpriteMetalClassMatches(Class cls, Class prepared) {
    if (!cls) return NO;
    if (cls == prepared) return YES;
    const char *path = class_getImageName(cls);
    const char prefix[] = "/System/Library/";
    return path && !strncmp(path, prefix, sizeof(prefix) - 1);
}

static BOOL SGARSpriteEncoderMatches(Class cls) {
    return SGARSpriteMetalClassMatches(cls, SGARSpriteEncoderClass) &&
        class_getMethodImplementation(cls, @selector(setFragmentTexture:atIndex:)) == (IMP)SGARSpriteSetTexture &&
        class_getMethodImplementation(cls, @selector(setFragmentTextures:withRange:)) == (IMP)SGARSpriteSetTextures &&
        class_getMethodImplementation(cls, @selector(drawPrimitives:vertexStart:vertexCount:)) == (IMP)SGARSpriteDrawPrimitives &&
        class_getMethodImplementation(cls, @selector(drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:)) == (IMP)SGARSpriteDrawIndexed &&
        class_getMethodImplementation(cls, @selector(drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:)) == (IMP)SGARSpriteDrawInstanced;
}

static id<MTLRenderCommandEncoder> SGARSpriteRenderPass(id<MTLCommandBuffer> command, SEL selector,
                                                       MTLRenderPassDescriptor *pass) {
    id<MTLRenderCommandEncoder> (*original)(id<MTLCommandBuffer>, SEL, MTLRenderPassDescriptor *) =
        (void *)atomic_load_explicit(&SGARSpritePassOriginal, memory_order_acquire);
    SGARSpriteRenderScope *scope = SGARSpriteScope;
    id<CAMetalDrawable> drawable = scope.drawable;
    id<MTLRenderCommandEncoder> encoder = original(command, selector, pass);
    if (!scope || !encoder || SGARSpriteScope != scope) return encoder;
    SGARSpriteEncoder *previous = objc_getAssociatedObject(encoder, &SGARSpriteEncoderKey);
    if (previous.scope == scope)
        objc_setAssociatedObject(encoder, &SGARSpriteEncoderKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    Class cls = object_getClass(command);
    if (!drawable || scope.drawable != drawable || !SGARSpriteMetalClassMatches(cls, SGARSpriteCommandClass) ||
        class_getMethodImplementation(cls, selector) != (IMP)SGARSpriteRenderPass) return encoder;
    MTLRenderPassColorAttachmentDescriptor *color = pass.colorAttachments[0];
    id<MTLTexture> output = color.resolveTexture ?: color.texture;
    if (!output || output != drawable.texture) return encoder;
    // A later pass may replace the drawable contents, even with another encoder.
    scope.backdropPresentation = nil;

    if (!SGARSpriteEncoderMatches(object_getClass(encoder)) ||
        class_getMethodImplementation(cls, @selector(addCompletedHandler:)) != SGARSpriteCompletion ||
        class_getMethodImplementation(cls, @selector(status)) != SGARSpriteCommandStatus) return encoder;

    SGARSpriteEncoder *state = [SGARSpriteEncoder new];
    state.scope = scope;
    state.drawable = drawable;
    state.command = command;
    objc_setAssociatedObject(encoder, &SGARSpriteEncoderKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return encoder;
}

static IMP SGARSpriteSystemMethod(Class cls, SEL selector, Protocol *protocol, const char *encoding, const char *path) {
    Method method = class_getInstanceMethod(cls, selector);
    if (protocol) {
        struct objc_method_description declaration = protocol_getMethodDescription(protocol, selector, YES, YES);
        if (!declaration.types || (encoding && strcmp(declaration.types, encoding))) return NULL;
        encoding = declaration.types;
    }
    if (!method || strcmp(method_getTypeEncoding(method), encoding)) return NULL;
    IMP implementation = method_getImplementation(method);
    const void *address = (const void *)implementation;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    const char prefix[] = "/System/Library/";
    return dladdr(address, &image) && image.dli_fname &&
        (path ? !strcmp(image.dli_fname, path) : !strncmp(image.dli_fname, prefix, sizeof(prefix) - 1))
        ? implementation : NULL;
}

static dispatch_block_t SGARSpriteObservePresentation(id<MTLCommandBuffer> command, id<MTLDrawable> drawable) {
    SGARSpriteRenderScope *scope = SGARSpriteScope;
    void (^presentation)(CAMetalLayer *) = scope.backdropPresentation;
    if (!presentation || scope.backdropCommand != command || scope.drawable != drawable ||
        command.status > MTLCommandBufferStatusEnqueued) return nil;
    scope.backdropPresentation = nil;
    Class cls = object_getClass(drawable);
    Protocol *protocol = objc_getProtocol("MTLDrawable");
    if (!protocol || !SGARSpriteSystemMethod(cls, @selector(addPresentedHandler:), protocol, "v24@0:8@?16", NULL) ||
        !SGARSpriteSystemMethod(cls, @selector(presentedTime), protocol, "d16@0:8", NULL)) return nil;

    enum { Requested = 1, Executed = 2, Presented = 4, Complete = Requested | Executed | Presented };
    __weak CAMetalLayer *layer = scope.layer;
    __weak id<MTLDrawable> expected = drawable;
    __block unsigned receipts = 0;
    void (^record)(unsigned) = ^(unsigned receipt) {
        dispatch_async(dispatch_get_main_queue(), ^{
            unsigned previous = receipts;
            receipts |= receipt;
            CAMetalLayer *currentLayer = layer;
            if (receipts == Complete && previous != Complete && currentLayer) presentation(currentLayer);
        });
    };
    [command addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        if (completed.status == MTLCommandBufferStatusCompleted) record(Executed);
    }];
    [drawable addPresentedHandler:^(id<MTLDrawable> presented) {
        if (presented == expected && presented.presentedTime > 0) record(Presented);
    }];
    return ^{ record(Requested); };
}

static BOOL SGARSpriteAllowsPresentation(id<MTLCommandBuffer> command, id<MTLDrawable> drawable) {
    if (!SGARSpriteGuardsPresentation) return YES;
    SGARSpritePresentationCheck allows = objc_getAssociatedObject(drawable, &SGARSpritePresentationCheckKey);
    return !allows || allows(command, drawable);
}

static void SGARSpritePresent(id<MTLCommandBuffer> command, SEL selector, id<MTLDrawable> drawable) {
    void (*original)(id<MTLCommandBuffer>, SEL, id<MTLDrawable>) =
        (void *)atomic_load_explicit(&SGARSpritePresentOriginal, memory_order_acquire);
    dispatch_block_t requested = SGARSpriteObservePresentation(command, drawable);
    if (!SGARSpriteAllowsPresentation(command, drawable)) return;
    original(command, selector, drawable);
    if (requested) requested();
}

static void SGARSpritePresentAtTime(id<MTLCommandBuffer> command, SEL selector, id<MTLDrawable> drawable, CFTimeInterval time) {
    void (*original)(id<MTLCommandBuffer>, SEL, id<MTLDrawable>, CFTimeInterval) =
        (void *)atomic_load_explicit(&SGARSpriteTimedPresentOriginal, memory_order_acquire);
    dispatch_block_t requested = SGARSpriteObservePresentation(command, drawable);
    if (!SGARSpriteAllowsPresentation(command, drawable)) return;
    original(command, selector, drawable, time);
    if (requested) requested();
}

static void SGARSpritePresentAfterDuration(id<MTLCommandBuffer> command, SEL selector,
    id<MTLDrawable> drawable, CFTimeInterval duration) {
    void (*original)(id<MTLCommandBuffer>, SEL, id<MTLDrawable>, CFTimeInterval) =
        (void *)atomic_load_explicit(&SGARSpriteDurationPresentOriginal, memory_order_acquire);
    dispatch_block_t requested = SGARSpriteObservePresentation(command, drawable);
    if (!SGARSpriteAllowsPresentation(command, drawable)) return;
    original(command, selector, drawable, duration);
    if (requested) requested();
}

static BOOL SGARSpriteInstallPresentHook(Class cls, Protocol *protocol, SEL selector, const char *encoding,
    IMP replacement, _Atomic(IMP) *predecessor) {
    IMP implementation = SGARSpriteSystemMethod(cls, selector, protocol, encoding, NULL);
    if (!implementation) return NO;
    atomic_store_explicit(predecessor, implementation, memory_order_release);
    IMP original = NULL;
    if (!SGInstallInstanceHook(cls, selector, replacement, &original)) return NO;
    atomic_store_explicit(predecessor, original, memory_order_release);
    return YES;
}

static BOOL SGARSpriteInstallDrawHooks(CAMetalLayer *layer, BOOL observePresentation, BOOL *started) {
    Class layerClass = object_getClass(layer);
    const char *quartz = "/System/Library/Frameworks/QuartzCore.framework/QuartzCore";
    if (!SGARSpriteSystemMethod(layerClass, @selector(nextDrawable), nil, "@16@0:8", quartz)) return NO;
    id<MTLDevice> device = layer.device;
    id<MTLCommandQueue> queue = [device newCommandQueue];
    id<MTLCommandBuffer> scratch = [queue commandBuffer];
    Class commandClass = object_getClass(scratch);
    Protocol *commandProtocol = objc_getProtocol("MTLCommandBuffer");
    Protocol *encoderProtocol = objc_getProtocol("MTLRenderCommandEncoder");
    if (!commandProtocol || !encoderProtocol) return NO;
    if (!SGARSpriteSystemMethod(commandClass, @selector(renderCommandEncoderWithDescriptor:), commandProtocol,
        "@24@0:8@16", NULL)) return NO;
    Class textureDescriptor = objc_getClass("MTLTextureDescriptor");
    Class passDescriptor = objc_getClass("MTLRenderPassDescriptor");
    if (!textureDescriptor || !passDescriptor) return NO;
    MTLTextureDescriptor *descriptor = [textureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
        width:2 height:2 mipmapped:NO];
    descriptor.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> target = [device newTextureWithDescriptor:descriptor];
    if (!scratch || !target) return NO;
    MTLRenderPassDescriptor *pass = [passDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    id<MTLRenderCommandEncoder> encoder = [scratch renderCommandEncoderWithDescriptor:pass];
    Class encoderClass = object_getClass(encoder);
    [encoder endEncoding];
    if (!encoderClass) return NO;

    SGARSpriteCompletion = SGARSpriteSystemMethod(commandClass, @selector(addCompletedHandler:), commandProtocol, "v24@0:8@?16", NULL);
    SGARSpriteCommandStatus = SGARSpriteSystemMethod(commandClass, @selector(status), commandProtocol, "Q16@0:8", NULL);
    if (!SGARSpriteCompletion || !SGARSpriteCommandStatus) return NO;

    const struct {
        __unsafe_unretained Class cls;
        SEL selector;
        Protocol *__unsafe_unretained protocol;
        const char *encoding, *path;
        IMP replacement;
        _Atomic(IMP) *predecessor;
    } hooks[] = {
        {layerClass, @selector(nextDrawable), nil, "@16@0:8", quartz,
            (IMP)SGARSpriteNextDrawable, &SGARSpriteDrawableOriginal},
        {commandClass, @selector(renderCommandEncoderWithDescriptor:), commandProtocol, "@24@0:8@16", NULL,
            (IMP)SGARSpriteRenderPass, &SGARSpritePassOriginal},
        {encoderClass, @selector(setFragmentTexture:atIndex:), encoderProtocol, "v32@0:8@16Q24", NULL,
            (IMP)SGARSpriteSetTexture, &SGARSpriteTextureOriginal},
        {encoderClass, @selector(setFragmentTextures:withRange:), encoderProtocol, NULL, NULL,
            (IMP)SGARSpriteSetTextures, &SGARSpriteTexturesOriginal},
        {encoderClass, @selector(drawPrimitives:vertexStart:vertexCount:), encoderProtocol, "v40@0:8Q16Q24Q32", NULL,
            (IMP)SGARSpriteDrawPrimitives, &SGARSpriteDrawOriginal},
        {encoderClass, @selector(drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:), encoderProtocol,
            "v56@0:8Q16Q24Q32@40Q48", NULL, (IMP)SGARSpriteDrawIndexed, &SGARSpriteIndexedOriginal},
        {encoderClass, @selector(drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:),
            encoderProtocol, "v64@0:8Q16Q24Q32@40Q48Q56", NULL, (IMP)SGARSpriteDrawInstanced, &SGARSpriteInstancedOriginal},
    };
    NSUInteger hookCount = sizeof(hooks) / sizeof(*hooks);
    for (NSUInteger i = 0; i < hookCount; i++) {
        IMP implementation = SGARSpriteSystemMethod(hooks[i].cls, hooks[i].selector, hooks[i].protocol,
            hooks[i].encoding, hooks[i].path);
        if (!implementation) return NO;
        atomic_store_explicit(hooks[i].predecessor, implementation, memory_order_release);
    }
    *started = YES;
    for (NSUInteger i = 0; i < hookCount; i++) {
        IMP original = NULL;
        if (!SGInstallInstanceHook(hooks[i].cls, hooks[i].selector, hooks[i].replacement, &original)) return NO;
        atomic_store_explicit(hooks[i].predecessor, original, memory_order_release);
    }
    if (observePresentation) {
        BOOL present = SGARSpriteInstallPresentHook(commandClass, commandProtocol, @selector(presentDrawable:),
            "v24@0:8@16", (IMP)SGARSpritePresent, &SGARSpritePresentOriginal);
        BOOL timed = SGARSpriteInstallPresentHook(commandClass, commandProtocol, @selector(presentDrawable:atTime:),
            "v32@0:8@16d24", (IMP)SGARSpritePresentAtTime, &SGARSpriteTimedPresentOriginal);
        if (present && timed)
            SGARSpriteGuardsPresentation = SGARSpriteInstallPresentHook(commandClass, commandProtocol,
                @selector(presentDrawable:afterMinimumDuration:), "v32@0:8@16d24",
                (IMP)SGARSpritePresentAfterDuration, &SGARSpriteDurationPresentOriginal);
    }
    SGARSpriteCommandClass = commandClass;
    SGARSpriteEncoderClass = encoderClass;
    return SGARSpriteEncoderMatches(encoderClass) &&
        class_getMethodImplementation(commandClass, @selector(renderCommandEncoderWithDescriptor:)) == (IMP)SGARSpriteRenderPass;
}

BOOL SGARPrepareSpriteDraw(CAMetalLayer *layer, BOOL observePresentation, BOOL legacyCamera) {
    if (!layer.device) return NO;
    // Both backdrop submissions are main-thread clients. An early legacy
    // camera preflight can fail before altering the renderer. Let the later
    // App handoff prepare it as before, but never retry a partial install.
    static dispatch_once_t cameraOnce, regularOnce;
    static BOOL started;
    dispatch_once(legacyCamera ? &cameraOnce : &regularOnce, ^{
        if (!started && SGARSpriteInstallDrawHooks(layer, observePresentation, &started))
            atomic_store_explicit(&SGARSpriteDrawReady, YES, memory_order_release);
    });
    return atomic_load_explicit(&SGARSpriteDrawReady, memory_order_acquire) &&
        class_getMethodImplementation(object_getClass(layer), @selector(nextDrawable)) == (IMP)SGARSpriteNextDrawable;
}

void SGARWithSpriteDrawLayer(id view, id scene, CAMetalLayer *layer, dispatch_block_t render) {
    SGARSpriteRenderScope *previous = SGARSpriteScope;
    __attribute__((objc_precise_lifetime)) SGARSpriteRenderScope *scope = nil;
    if (atomic_load_explicit(&SGARSpriteDrawReady, memory_order_acquire) && layer.device &&
        class_getMethodImplementation(object_getClass(layer), @selector(nextDrawable)) == (IMP)SGARSpriteNextDrawable) {
        scope = [SGARSpriteRenderScope new];
        scope.view = view;
        scope.scene = scene;
        scope.layer = layer;
        scope.device = layer.device;
        @synchronized (layer) {
            SGARSpriteBlackPlanes *black = objc_getAssociatedObject(layer, &SGARSpriteBlackKey);
            if (!black) {
                black = [SGARSpriteBlackPlanes new];
                objc_setAssociatedObject(layer, &SGARSpriteBlackKey, black, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            scope.black = black;
        }
    }
    SGARSpriteScope = scope;
    @try {
        render();
    } @finally {
        SGARSpriteScope = previous;
    }
}

BOOL SGARMarkSpriteTexture(id<MTLTexture> texture, CVMetalTextureRef converted,
                          CVPixelBufferRef originalBuffer, size_t plane, BOOL videoRange,
                          BOOL prepareBlack, SGARSpriteBackdropPresentation presentation,
                          SGARSpriteBackdropRestore restore) {
    SGARSpriteRenderScope *scope = SGARSpriteScope;
    if (!scope || !texture || !converted || !originalBuffer || plane > 1 || texture.device != scope.device ||
        texture.textureType != MTLTextureType2D || texture.mipmapLevelCount != 1) return NO;
    if (CVPixelBufferGetPixelFormatType(originalBuffer) == kCVPixelFormatType_32BGRA) {
        if (plane || prepareBlack || !presentation || restore ||
            (texture.pixelFormat != MTLPixelFormatBGRA8Unorm && texture.pixelFormat != MTLPixelFormatBGRA8Unorm_sRGB) ||
            texture.parentTexture.iosurface != CVPixelBufferGetIOSurface(originalBuffer)) return NO;
    } else if (texture.pixelFormat != (plane ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm)) return NO;

    unsigned char fill = plane ? 128 : (videoRange ? 16 : 0);
    id<MTLTexture> black = prepareBlack ? SGARSpriteBlackPlane(scope.black, texture, fill) : nil;
    // Keep a checked replacement with each legacy AR plane. The layer cache
    // may move on to another size before this scene next reads the texture.
    if (prepareBlack && !black) return NO;

    SGARSpriteTextureOwner *owner = [SGARSpriteTextureOwner new];
    owner.converted = (CVMetalTextureRef)CFRetain(converted);
    owner.source = CVPixelBufferRetain(originalBuffer);
    owner.fill = fill;
    owner.plane = plane;
    owner.layer = scope.layer;
    owner.view = scope.view;
    owner.scene = scope.scene;
    owner.preparedBlack = black;
    owner.presentation = presentation;
    owner.restore = restore;
    objc_setAssociatedObject(texture, &SGARSpriteOwnerKey, owner, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!scope.convertedViews) scope.convertedViews = [NSMutableArray new];
    [scope.convertedViews addObject:texture];
    return YES;
}
