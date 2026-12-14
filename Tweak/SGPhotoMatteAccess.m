#import "SGPhotoMatteAccess.h"
#import "SGPhotoObjects.h"
#import "SGRuntime.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <ImageIO/ImageIO.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

typedef struct {
    Class cls;
    SEL replaceSelector;
    _Atomic(IMP) image;
    _Atomic(IMP) export;
    _Atomic(IMP) orient;
    id (*replace)(id, SEL, CVPixelBufferRef, NSError * __autoreleasing *);
} SGMatteReaders;

static SGMatteReaders SGPortrait, SGSemantic;
static char SGPhotoMatteSourceKey, SGPhotoMatteBlankKey;
static _Atomic(IMP) SGPortraitValueForKeyPredecessor;
static _Thread_local const void *SGMatteExportSource;

void SGRememberPhotoMatte(id matte) {
    Class cls = object_getClass(matte);
    if (matte && (cls == SGPortrait.cls || cls == SGSemantic.cls))
        objc_setAssociatedObject(matte, &SGPhotoMatteSourceKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static BOOL SGMatteHide(id matte) {
    return objc_getAssociatedObject(matte, &SGPhotoMatteSourceKey) && SGCurrentMode(@"camera") != SGModeNative;
}

static id SGMatteCreateBlank(SGMatteReaders *readers, id matte, size_t width, size_t height) {
    // Both native factories accept linear L008. The semantic factory keeps the receiver's matte type.
    CVPixelBufferRef blank = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_OneComponent8, NULL, &blank) != kCVReturnSuccess)
        return nil;
    if (CVPixelBufferLockBaseAddress(blank, 0) != kCVReturnSuccess) {
        CVPixelBufferRelease(blank);
        return nil;
    }
    memset(CVPixelBufferGetBaseAddress(blank), 0, CVPixelBufferGetBytesPerRow(blank) * height);
    CVPixelBufferUnlockBaseAddress(blank, 0);
    CVBufferSetAttachment(blank, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_Linear,
                          kCVAttachmentMode_ShouldPropagate);
    id replacement = readers->replace(matte, readers->replaceSelector, blank, NULL);
    CVPixelBufferRelease(blank);
    // Its public getters dispatch normally. A marked source would re-enter protection.
    return objc_getAssociatedObject(replacement, &SGPhotoMatteSourceKey) ? nil : replacement;
}

static CVPixelBufferRef SGMatteOriginalImage(SGMatteReaders *readers, id matte) {
    CVPixelBufferRef (*original)(id, SEL) = (void *)atomic_load_explicit(&readers->image, memory_order_acquire);
    return original(matte, @selector(mattingImage));
}

static id SGMatteBlank(SGMatteReaders *readers, id matte) {
    id blank = objc_getAssociatedObject(matte, &SGPhotoMatteBlankKey);
    if (blank) return blank;
    @synchronized (matte) {
        blank = objc_getAssociatedObject(matte, &SGPhotoMatteBlankKey);
        if (!blank) {
            CVPixelBufferRef source = SGMatteOriginalImage(readers, matte);
            if (source) blank = SGMatteCreateBlank(readers, matte, CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source));
            // The original matte owns the substitute for as long as its borrowed buffer can be used.
            if (blank) objc_setAssociatedObject(matte, &SGPhotoMatteBlankKey, blank, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    return blank;
}

static CVPixelBufferRef SGMatteImage(SGMatteReaders *readers, id matte) {
    if (SGMatteExportSource == (__bridge const void *)matte) return SGMatteOriginalImage(readers, matte);
    if (!SGMatteHide(matte)) {
        CVPixelBufferRef result = SGMatteOriginalImage(readers, matte);
        if (!SGMatteHide(matte)) return result;
    }
    id blank = SGMatteBlank(readers, matte);
    return [blank mattingImage];
}

static id SGMatteExport(SGMatteReaders *readers, id matte, SEL selector, NSString * __autoreleasing *outType) {
    id (*original)(id, SEL, NSString * __autoreleasing *) = (void *)atomic_load_explicit(&readers->export, memory_order_acquire);
    if (!objc_getAssociatedObject(matte, &SGPhotoMatteSourceKey)) return original(matte, selector, outType);
    NSString *type = nil;
    id dictionary = nil;
    BOOL hidden = SGMatteHide(matte);
    if (!hidden) {
        // Native export can read mattingImage repeatedly for layout and bytes. Use one backing
        // throughout, then recheck the rule before delivering the completed dictionary.
        const void *previous = SGMatteExportSource;
        SGMatteExportSource = (__bridge const void *)matte;
        @try { dictionary = original(matte, selector, outType ? &type : NULL); }
        @finally { SGMatteExportSource = previous; }
        hidden = SGMatteHide(matte);
    }
    if (hidden) {
        id blank = SGMatteBlank(readers, matte);
        if (!blank) return nil;
        type = nil;
        dictionary = [blank dictionaryRepresentationForAuxiliaryDataType:outType ? &type : NULL];
    }
    if (outType && dictionary) *outType = type;
    return dictionary;
}

static id SGMatteBlankWithOrientation(SGMatteReaders *readers, id matte, CVPixelBufferRef source,
                                     CGImagePropertyOrientation orientation) {
    size_t width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source);
    // Rotating an empty mask only changes its dimensions and needs no IOSurface.
    if (orientation >= kCGImagePropertyOrientationLeftMirrored) return SGMatteCreateBlank(readers, matte, height, width);
    return SGMatteCreateBlank(readers, matte, width, height);
}

static id SGMatteOrient(SGMatteReaders *readers, id matte, SEL selector, CGImagePropertyOrientation orientation) {
    BOOL valid = orientation >= kCGImagePropertyOrientationUp && orientation <= kCGImagePropertyOrientationLeft;
    CVPixelBufferRef source;
    if (valid && SGMatteHide(matte) && (source = SGMatteOriginalImage(readers, matte)))
        return SGMatteBlankWithOrientation(readers, matte, source, orientation);
    id (*original)(id, SEL, CGImagePropertyOrientation) = (void *)atomic_load_explicit(&readers->orient, memory_order_acquire);
    id oriented = original(matte, selector, orientation);
    // Source registration must finish before the final policy check, as for derived depth data.
    if (objc_getAssociatedObject(matte, &SGPhotoMatteSourceKey)) SGRememberPhotoMatte(oriented);
    if (oriented && valid && SGMatteHide(matte) && (source = SGMatteOriginalImage(readers, matte)))
        return SGMatteBlankWithOrientation(readers, matte, source, orientation);
    return oriented;
}

static id SGPortraitValueForKey(id matte, SEL selector, NSString *key) {
    id (*original)(id, SEL, NSString *) = (void *)atomic_load_explicit(&SGPortraitValueForKeyPredecessor, memory_order_acquire);
    if ([key isEqualToString:@"internal"] || [key isEqualToString:@"_internal"]) {
        if (!SGMatteHide(matte)) {
            id backing = original(matte, selector, key);
            if (!SGMatteHide(matte)) return backing;
        }
        matte = SGMatteBlank(&SGPortrait, matte);
        // The private keys were qualified on the exact native class.
        if (object_getClass(matte) != SGPortrait.cls) return nil;
    }
    return original(matte, selector, key);
}

static BOOL SGMatteMethodImage(Method method, Dl_info *image) {
    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    return dladdr(address, image) != 0;
}

static Method SGMatteOwnMethod(Class cls, SEL selector, const char *encoding, const Dl_info *classImage) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method == class_getInstanceMethod(class_getSuperclass(cls), selector) ||
        strcmp(method_getTypeEncoding(method), encoding)) return NULL;
    Dl_info image = {0};
    return SGMatteMethodImage(method, &image) && image.dli_fbase == classImage->dli_fbase ? method : NULL;
}

static BOOL SGInstallMatteReaders(SGMatteReaders *readers, Class cls, SEL replace, SEL orient) {
    const char *classImage = cls ? class_getImageName(cls) : NULL;
    if (!classImage || !SGPhotoCaptureImage(classImage)) return NO;
    Dl_info owner = {0};
    if (!dladdr((__bridge const void *)cls, &owner) || !owner.dli_fname || strcmp(owner.dli_fname, classImage)) return NO;
    SEL image = @selector(mattingImage), export = @selector(dictionaryRepresentationForAuxiliaryDataType:);
    Method replacement = SGMatteOwnMethod(cls, replace, "@32@0:8^{__CVBuffer=}16^@24", &owner);
    Method imageMethod = SGMatteOwnMethod(cls, image, "^{__CVBuffer=}16@0:8", &owner);
    Method exportMethod = SGMatteOwnMethod(cls, export, "@24@0:8^@16", &owner);
    Method orientMethod = SGMatteOwnMethod(cls, orient, "@20@0:8I16", &owner);
    if (!replacement || !imageMethod || !exportMethod || !orientMethod) return NO;
    readers->replaceSelector = replace;
    readers->replace = (id (*)(id, SEL, CVPixelBufferRef, NSError * __autoreleasing *))method_getImplementation(replacement);
    const struct { Method method; IMP replacement; _Atomic(IMP) *original; } methods[] = {
        {imageMethod, imp_implementationWithBlock(^CVPixelBufferRef(id matte) { return SGMatteImage(readers, matte); }), &readers->image},
        {exportMethod, imp_implementationWithBlock(^id(id matte, NSString * __autoreleasing *outType) {
            return SGMatteExport(readers, matte, export, outType);
        }), &readers->export},
        {orientMethod, imp_implementationWithBlock(^id(id matte, CGImagePropertyOrientation orientation) {
            return SGMatteOrient(readers, matte, orient, orientation);
        }), &readers->orient},
    };
    BOOL ready = YES;
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(*methods); i++) {
        if (ready && SGInstallPhotoReadHook(cls, methods[i].method, methods[i].replacement, methods[i].original)) continue;
        ready = NO;
        imp_removeBlock(methods[i].replacement);
    }
    if (ready) readers->cls = cls;
    return ready;
}

static BOOL SGPortraitDeclaresDirectBacking(Class cls, Ivar backing, Method getter, Method directMethod) {
    Class backingClass = objc_lookUpClass("AVPortraitEffectsMatteInternal");
    const char *backingImage = backingClass ? class_getImageName(backingClass) : NULL;
    if (backing == class_getInstanceVariable(class_getSuperclass(cls), "_internal") ||
        !backingImage || strcmp(backingImage, class_getImageName(cls))) return NO;

    Dl_info getterImage = {0}, directImage = {0};
    if (strcmp(method_getTypeEncoding(directMethod), "B16@0:8") ||
        !SGMatteMethodImage(getter, &getterImage) || !SGMatteMethodImage(directMethod, &directImage) ||
        getterImage.dli_fbase != directImage.dli_fbase || !getterImage.dli_fname ||
        !SGPhotoFoundationImage(getterImage.dli_fname) ||
        ![cls accessInstanceVariablesDirectly]) return NO;

    // Include Foundation's compatibility getters. The "_internal" key also checks two earlier ivar names.
    const char *accessors[] = {"getInternal", "internal", "isInternal", "_getInternal", "_internal", "countOfInternal",
        "get_internal", "is_internal", "_get_internal", "__internal", "countOf_internal"};
    for (NSUInteger i = 0; i < sizeof(accessors) / sizeof(*accessors); i++)
        if (class_getInstanceMethod(cls, sel_registerName(accessors[i]))) return NO;
    return !class_getInstanceVariable(cls, "__internal") && !class_getInstanceVariable(cls, "_is_internal");
}

static BOOL SGInstallPortraitBackingRead(Class cls) {
    Ivar backing = class_getInstanceVariable(cls, "_internal");
    SEL selector = @selector(valueForKey:);
    SEL direct = @selector(accessInstanceVariablesDirectly);
    Method getter = class_getInstanceMethod(cls, selector);
    Method directMethod = class_getClassMethod(cls, direct);
    if (!backing || strcmp(ivar_getTypeEncoding(backing), "@\"AVPortraitEffectsMatteInternal\"") ||
        !getter || getter != class_getInstanceMethod(NSObject.class, selector) ||
        strcmp(method_getTypeEncoding(getter), "@24@0:8@16") ||
        !directMethod || directMethod != class_getClassMethod(NSObject.class, direct) ||
        !SGPortraitDeclaresDirectBacking(cls, backing, getter, directMethod)) return NO;

    return SGInstallPhotoReadHook(cls, getter, (IMP)SGPortraitValueForKey, &SGPortraitValueForKeyPredecessor);
}

void SGInstallPhotoMatteReadHooks(void) {
    Class portrait = objc_getClass("AVPortraitEffectsMatte");
    BOOL portraitReady = SGInstallMatteReaders(&SGPortrait, portrait,
        @selector(portraitEffectsMatteByReplacingPortraitEffectsMatteWithPixelBuffer:error:),
        @selector(portraitEffectsMatteByApplyingExifOrientation:));
    NSMutableArray<NSString *> *portraitEntries = [NSMutableArray new];
    if (portraitReady) {
        [portraitEntries addObject:@"Saved portrait mattes and their rotated copies return an empty mask while camera protection is active"];
        if (SGInstallPortraitBackingRead(portrait))
            [portraitEntries addObject:@"Reading the saved mask's underlying object also returns the empty mask"];
    }
    SGRegisterModule(@"capturePortraitMatte", portraitReady ? @"partial" : @"unsupported", portraitEntries);

    Class semantic = objc_getClass("AVSemanticSegmentationMatte");
    BOOL semanticReady = SGInstallMatteReaders(&SGSemantic, semantic,
        sel_registerName("semanticSegmentationMatteByReplacingSemanticSegmentationMatteWithPixelBuffer:error:"),
        sel_registerName("semanticSegmentationMatteByApplyingExifOrientation:"));
    SGRegisterModule(@"captureSemanticMatte", semanticReady ? @"partial" : @"unsupported", semanticReady ? @[
        @"Saved semantic segmentation mattes and their rotated copies return an empty mask of the same type while camera protection is active",
    ] : @[]);
}
