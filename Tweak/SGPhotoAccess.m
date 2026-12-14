#import "SGRuntime.h"
#import "SGDepthAccess.h"
#import "SGPhotoMatteAccess.h"
#import "SGPhotoObjects.h"
#import "SGPhotoExportConsumer.h"
#import "../Shared/SGMethodArguments.h"
#import <CoreVideo/CoreVideo.h>
#import <CoreGraphics/CoreGraphics.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

typedef NS_ENUM(NSUInteger, SGPhotoReadKind) {
    SGPhotoReadObject,
    SGPhotoReadDepth,
    SGPhotoReadPortraitMatte,
    SGPhotoReadMetadata,
    SGPhotoReadPixelBuffer,
    SGPhotoReadPrivatePixelBuffer,
    SGPhotoReadPrivateObject,
    SGPhotoReadPrivateExport,
    SGPhotoReadImage,
    SGPhotoReadSemanticMatte,
    SGPhotoReadCustomizer,
    SGPhotoReadReplacements,
};

typedef struct {
    const char *name;
    SGPhotoReadKind kind;
    _Atomic(IMP) predecessors[2];
} SGPhotoReadEntry;

typedef id (*SGPhotoPrivateExporter)(id photo, SEL selector, id metadata, id thumbnailFormat,
    CVPixelBufferRef thumbnail, id depth, id portrait, id hair, id skin, id teeth, id glasses,
    id rawSettings, NSString * __autoreleasing *reason);

static const char SGPhotoReplacementsName[] =
    "fileDataRepresentationWithReplacementMetadata:replacementEmbeddedThumbnailPhotoFormat:"
    "replacementEmbeddedThumbnailPixelBuffer:replacementDepthData:";
static const char SGPhotoExportName[] =
    "_fileDataRepresentationWithReplacementMetadata:replacementEmbeddedThumbnailPhotoFormat:"
    "replacementEmbeddedThumbnailPixelBuffer:replacementDepthData:replacementPortraitEffectsMatte:"
    "replacementHairSegmentationMatte:replacementSkinSegmentationMatte:replacementTeethSegmentationMatte:"
    "replacementGlassesSegmentationMatte:replacementRawCompressionSettings:exceptionReason:";

static BOOL SGPhotoReadReturnsPixelBuffer(SGPhotoReadKind kind) {
    return kind == SGPhotoReadPixelBuffer || kind == SGPhotoReadPrivatePixelBuffer;
}

static BOOL SGPhotoReadIsPrivate(SGPhotoReadKind kind) {
    return kind == SGPhotoReadPrivatePixelBuffer || kind == SGPhotoReadPrivateObject || kind == SGPhotoReadPrivateExport;
}

static BOOL SGPhotoIsObjectIvar(Ivar ivar) {
    const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
    return type && type[0] == '@' && type[1] != '?';
}

static BOOL SGPhotoMethodImage(Method method, Dl_info *image) {
    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    return dladdr(address, image) != 0;
}

static BOOL SGPhotoOwnIvarMatches(Class cls, const char *name, const char *type) {
    Ivar ivar = class_getInstanceVariable(cls, name);
    return ivar && ivar != class_getInstanceVariable(class_getSuperclass(cls), name) &&
        !strcmp(ivar_getTypeEncoding(ivar), type);
}

static BOOL SGPhotoClassImage(Class cls, Dl_info *image) {
    const char *path = cls ? class_getImageName(cls) : NULL;
    return path && dladdr((__bridge const void *)cls, image) && image->dli_fname &&
        !strcmp(path, image->dli_fname);
}

static BOOL SGPhotoSystemClassImage(Class cls, Dl_info *image) {
    return SGPhotoClassImage(cls, image) && SGPhotoCaptureImage(image->dli_fname);
}

static BOOL SGPhotoOwnMethodInImage(Class cls, Method method, const Dl_info *image) {
    if (!method || method == class_getInstanceMethod(class_getSuperclass(cls), method_getName(method))) return NO;
    Dl_info methodImage = {0};
    return SGPhotoMethodImage(method, &methodImage) && methodImage.dli_fbase == image->dli_fbase;
}

static Class SGPhotoNativeBackingClass(Class photo, Dl_info *photoImage) {
    Class backing = objc_lookUpClass("AVCapturePhotoInternal");
    Dl_info backingImage = {0};
    if (!SGPhotoSystemClassImage(photo, photoImage) ||
        !SGPhotoClassImage(backing, &backingImage) || backingImage.dli_fbase != photoImage->dli_fbase ||
        !SGPhotoOwnIvarMatches(photo, "_internal", "@\"AVCapturePhotoInternal\"")) return Nil;
    return backing;
}

static BOOL SGPhotoLiveURLBackingContract(Class photo, Method method) {
    Dl_info photoImage = {0};
    Class backing = SGPhotoNativeBackingClass(photo, &photoImage);
    if (!backing || !SGPhotoOwnMethodInImage(photo, method, &photoImage)) return NO;

    Class settings = objc_lookUpClass("AVCapturePhotoSettings");
    Dl_info settingsImage = {0};
    if (!SGPhotoOwnIvarMatches(backing, "unresolvedSettings", "@\"AVCapturePhotoSettings\"") ||
        !SGPhotoOwnIvarMatches(backing, "expectedPhotoProcessingFlags", @encode(unsigned int)) ||
        !SGPhotoClassImage(settings, &settingsImage) || settingsImage.dli_fbase != photoImage.dli_fbase) return NO;

    const char *names[] = {"livePhotoMovieFileURL", "livePhotoMovieFileURLForOriginalPhoto"};
    for (NSUInteger i = 0; i < sizeof(names) / sizeof(*names); i++) {
        Method getter = class_getInstanceMethod(settings, sel_registerName(names[i]));
        if (!SGPhotoOwnMethodInImage(settings, getter, &settingsImage) ||
            strcmp(method_getTypeEncoding(getter), "@16@0:8")) return NO;
    }
    return YES;
}

static BOOL SGPhotoReadMethodMatches(Class cls, Class photo, Method method, SGPhotoReadKind kind) {
    if (!method) return NO;
    if (SGPhotoReadIsPrivate(kind)) {
        // Qualify the actual system implementation before calling any
        // private read, including an override on the native proxy.
        Dl_info image = {0};
        if (!SGPhotoSystemClassImage(photo, &image) || !SGPhotoOwnMethodInImage(cls, method, &image)) return NO;
        if (cls != photo) {
            Dl_info proxyImage = {0};
            if (class_getSuperclass(cls) != photo || !SGPhotoClassImage(cls, &proxyImage) ||
                proxyImage.dli_fbase != image.dli_fbase) return NO;
        }
        if (kind == SGPhotoReadPrivateExport) {
            SEL selector = sel_registerName(SGPhotoReplacementsName);
            Method consumer = class_getInstanceMethod(cls, selector);
            Class owner = consumer == class_getInstanceMethod(photo, selector) ? photo : cls;
            return !strcmp(method_getTypeEncoding(method), "@104@0:8@16@24^{__CVBuffer=}32@40@48@56@64@72@80@88^@96") &&
                SGPhotoOwnMethodInImage(owner, consumer, &image) &&
                !strcmp(method_getTypeEncoding(consumer), "@48@0:8@16@24^{__CVBuffer=}32@40") &&
                SGPhotoExportBorrowsReason(image.dli_fbase, consumer, method_getName(method));
        }
    }

    const char *result = SGPhotoReadReturnsPixelBuffer(kind) ? @encode(CVPixelBufferRef) :
        kind == SGPhotoReadImage ? @encode(CGImageRef) : @encode(id);
    NSUInteger count = kind == SGPhotoReadReplacements ? 4 :
        (kind == SGPhotoReadSemanticMatte || kind == SGPhotoReadCustomizer ? 1 : 0);
    const char *arguments[] = {@encode(id), @encode(id), @encode(CVPixelBufferRef), @encode(id)};
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (signature.numberOfArguments != count + 2 || strcmp(signature.methodReturnType, result) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    for (NSUInteger i = 0; i < count; i++)
        if (strcmp([signature getArgumentTypeAtIndex:i + 2], arguments[i])) return NO;
    return YES;
}

BOOL SGInstallPhotoReadHook(Class cls, Method method, IMP replacement, _Atomic(IMP) *predecessor) {
    IMP current = method_getImplementation(method);
    if (!current || current == replacement) return NO;
    // The backend can publish the replacement before returning its predecessor.
    atomic_store_explicit(predecessor, current, memory_order_release);
    IMP original = NULL;
    if (!SGInstallInstanceHook(cls, method_getName(method), replacement, &original)) return NO;
    atomic_store_explicit(predecessor, original, memory_order_release);
    return YES;
}

static IMP SGPhotoReadReplacement(SGPhotoReadEntry *entry, NSUInteger classIndex, SEL selector) {
    // Each installed class/method has its own original, including when a native
    // subclass calls super. Resolving an original from self's class would recurse.
    _Atomic(IMP) *predecessor = &entry->predecessors[classIndex];
    SGPhotoReadKind kind = entry->kind;
    BOOL privateRead = SGPhotoReadIsPrivate(kind);
    if (SGPhotoReadReturnsPixelBuffer(kind)) return imp_implementationWithBlock(^CVPixelBufferRef(id photo) {
        if ((privateRead && SGIsSyntheticPhoto(photo)) || SGCurrentMode(@"camera") != SGModeNative) return NULL;
        IMP original = atomic_load_explicit(predecessor, memory_order_acquire);
        CVPixelBufferRef value = ((CVPixelBufferRef (*)(id, SEL))original)(photo, selector);
        return SGCurrentMode(@"camera") == SGModeNative ? value : NULL;
    });
    if (kind == SGPhotoReadImage) return imp_implementationWithBlock(^CGImageRef(id photo) {
        if (SGCurrentMode(@"camera") != SGModeNative) return NULL;
        IMP original = atomic_load_explicit(predecessor, memory_order_acquire);
        CGImageRef value = ((CGImageRef (*)(id, SEL))original)(photo, selector);
        return SGCurrentMode(@"camera") == SGModeNative ? value : NULL;
    });
    if (kind == SGPhotoReadSemanticMatte || kind == SGPhotoReadCustomizer)
        return imp_implementationWithBlock(^id(id photo, id argument) {
            if (SGCurrentMode(@"camera") != SGModeNative) {
                if (kind == SGPhotoReadCustomizer && !argument)
                    [NSException raise:NSInvalidArgumentException format:@"A photo data customizer is required."];
                return nil;
            }
            IMP original = atomic_load_explicit(predecessor, memory_order_acquire);
            id value = ((id (*)(id, SEL, id))original)(photo, selector, argument);
            if (SGCurrentMode(@"camera") != SGModeNative) return nil;
            if (kind != SGPhotoReadSemanticMatte) return value;
            SGRememberPhotoMatte(value);
            return SGCurrentMode(@"camera") == SGModeNative ? value : nil;
        });
    if (kind == SGPhotoReadReplacements)
        return imp_implementationWithBlock(^id(id photo, id metadata, id format, CVPixelBufferRef buffer, id depth) {
            if (SGCurrentMode(@"camera") != SGModeNative) return nil;
            IMP original = atomic_load_explicit(predecessor, memory_order_acquire);
            id value = ((id (*)(id, SEL, id, id, CVPixelBufferRef, id))original)(photo, selector, metadata, format, buffer, depth);
            return SGCurrentMode(@"camera") == SGModeNative ? value : nil;
        });
    if (kind == SGPhotoReadPrivateExport)
        return imp_implementationWithBlock(^id(id photo, id metadata, id format, CVPixelBufferRef buffer,
            id depth, id portrait, id hair, id skin, id teeth, id glasses, id rawSettings, NSString * __autoreleasing *reason) {
            if (SGIsSyntheticPhoto(photo) || SGCurrentMode(@"camera") != SGModeNative) return nil;
            NSString *nativeReason = nil;
            SGPhotoPrivateExporter exportPhoto = (SGPhotoPrivateExporter)atomic_load_explicit(predecessor, memory_order_acquire);
            id value = exportPhoto(photo, selector, metadata, format, buffer, depth, portrait, hair, skin, teeth, glasses,
                                   rawSettings, reason ? &nativeReason : NULL);
            if (SGCurrentMode(@"camera") != SGModeNative) return nil;
            if (reason && nativeReason) *reason = nativeReason;
            return value;
        });
    return imp_implementationWithBlock(^id(id photo) {
        if ((privateRead && SGIsSyntheticPhoto(photo)) || SGCurrentMode(@"camera") != SGModeNative)
            return kind == SGPhotoReadMetadata ? @{} : nil;
        IMP original = atomic_load_explicit(predecessor, memory_order_acquire);
        id value = ((id (*)(id, SEL))original)(photo, selector);
        if (SGCurrentMode(@"camera") != SGModeNative) return kind == SGPhotoReadMetadata ? @{} : nil;
        if (kind == SGPhotoReadDepth) SGRememberDepthData(value);
        else if (kind == SGPhotoReadPortraitMatte) SGRememberPhotoMatte(value);
        else return value;
        return SGCurrentMode(@"camera") == SGModeNative ? value : nil;
    });
}

@interface SGPhotoBackingOrigin : NSObject
@property(nonatomic, weak) id photo;
@property(nonatomic, strong) id processedFileType;
@property(nonatomic, strong) id resolvedSettings;
@end

@implementation SGPhotoBackingOrigin
@end

typedef NS_ENUM(NSUInteger, SGPhotoBackingReadKind) {
    SGPhotoBackingPreserve = 1,
    SGPhotoBackingHide,
    SGPhotoBackingMetadata,
    SGPhotoBackingDepth,
    SGPhotoBackingMatte,
};

static Class SGPhotoBackingPhotoClass, SGPhotoBackingDeferredClass, SGPhotoBackingClass;
static char SGPhotoBackingOriginKey;
static NSDictionary<NSString *, NSNumber *> *SGPhotoBackingReadKinds;
typedef id (*SGPhotoKVCGetter)(id, SEL, NSString *);
static _Atomic(IMP) SGPhotoValueForKeyPredecessor, SGPhotoBackingValueForKeyPredecessor;

static id SGPhotoValueForKey(id photo, SEL selector, NSString *key) {
    SGPhotoKVCGetter original = (SGPhotoKVCGetter)atomic_load_explicit(&SGPhotoValueForKeyPredecessor, memory_order_acquire);
    if ([key isEqualToString:@"internal"] || [key isEqualToString:@"_internal"]) {
        Class cls = object_getClass(photo);
        if (cls == SGPhotoBackingPhotoClass || cls == SGPhotoBackingDeferredClass) {
            if (SGCurrentMode(@"camera") != SGModeNative) return nil;
            id backing = original(photo, selector, key);
            if (backing && object_getClass(backing) == SGPhotoBackingClass &&
                !objc_getAssociatedObject(backing, &SGPhotoBackingOriginKey)) {
                __attribute__((objc_precise_lifetime)) id owner = photo;
                SGPhotoBackingOrigin *origin = [SGPhotoBackingOrigin new];
                origin.photo = owner;
                // The photo releases these settings without clearing the backing slots.
                // Capture the native values before an app can retain this backing independently.
                SGPhotoKVCGetter readBacking = (SGPhotoKVCGetter)atomic_load_explicit(&SGPhotoBackingValueForKeyPredecessor,
                    memory_order_acquire);
                if (SGPhotoBackingReadKinds[@"processedFileType"])
                    origin.processedFileType = readBacking(backing, selector, @"processedFileType");
                if (SGPhotoBackingReadKinds[@"resolvedSettings"])
                    origin.resolvedSettings = readBacking(backing, selector, @"resolvedSettings");
                objc_setAssociatedObject(backing, &SGPhotoBackingOriginKey, origin, OBJC_ASSOCIATION_RETAIN);
            }
            return SGCurrentMode(@"camera") == SGModeNative ? backing : nil;
        }
    }
    return original(photo, selector, key);
}

static id SGPhotoBackingValueForKey(id backing, SEL selector, NSString *key) {
    SGPhotoKVCGetter original = (SGPhotoKVCGetter)atomic_load_explicit(&SGPhotoBackingValueForKeyPredecessor, memory_order_acquire);
    SGPhotoBackingOrigin *origin = objc_getAssociatedObject(backing, &SGPhotoBackingOriginKey);
    if (!origin) return original(backing, selector, key);
    SGPhotoBackingReadKind kind = [SGPhotoBackingReadKinds[key] unsignedIntegerValue];
    if (!kind) return original(backing, selector, key);

    __attribute__((objc_precise_lifetime)) id photo = origin.photo;
    if (kind == SGPhotoBackingPreserve) {
        if (photo) return original(backing, selector, key);
        return [key isEqualToString:@"processedFileType"] ? origin.processedFileType : origin.resolvedSettings;
    }
    // Sensitive fields may also have been released by the photo.
    if (!photo) return kind == SGPhotoBackingMetadata ? @{} : nil;
    id hidden = kind == SGPhotoBackingMetadata ? @{} : nil;
    if (SGCurrentMode(@"camera") != SGModeNative) return hidden;
    id value = original(backing, selector, key);
    if (SGCurrentMode(@"camera") != SGModeNative) return hidden;
    if (kind == SGPhotoBackingDepth) SGRememberDepthData(value);
    else if (kind == SGPhotoBackingMatte) SGRememberPhotoMatte(value);
    else return value;
    return SGCurrentMode(@"camera") == SGModeNative ? value : hidden;
}

static BOOL SGPhotoUsesDefaultKVC(Class cls) {
    Method method = class_getInstanceMethod(cls, @selector(valueForKey:));
    return method && method == class_getInstanceMethod(NSObject.class, @selector(valueForKey:)) &&
        !strcmp(method_getTypeEncoding(method), "@24@0:8@16") &&
        class_getClassMethod(cls, @selector(accessInstanceVariablesDirectly)) ==
            class_getClassMethod(NSObject.class, @selector(accessInstanceVariablesDirectly));
}

static BOOL SGPhotoUsesFoundationDirectKVC(Class cls) {
    if (!SGPhotoUsesDefaultKVC(cls)) return NO;
    Dl_info valueImage = {0}, directImage = {0};
    Method valueForKey = class_getInstanceMethod(cls, @selector(valueForKey:));
    Method direct = class_getClassMethod(cls, @selector(accessInstanceVariablesDirectly));
    return direct && !strcmp(method_getTypeEncoding(direct), "B16@0:8") &&
        SGPhotoMethodImage(valueForKey, &valueImage) && SGPhotoMethodImage(direct, &directImage) &&
        valueImage.dli_fbase == directImage.dli_fbase && valueImage.dli_fname &&
        SGPhotoFoundationImage(valueImage.dli_fname) &&
        [cls accessInstanceVariablesDirectly];
}

// A native -internal accessor can take priority over Foundation's ivar
// lookup. Require a side-effect-free read of the same typed field, including
// when the deferred proxy inherits the accessor. Never send it to a photo.
static BOOL SGPhotoGetterReadsBacking(Method getter, Ivar internal) {
#if defined(__arm64__)
    Class owner = objc_lookUpClass("AVCapturePhoto");
    Dl_info image = {0};
    if (!SGPhotoNativeBackingClass(owner, &image) || class_getInstanceVariable(owner, "_internal") != internal ||
        class_getInstanceMethod(owner, sel_registerName("internal")) != getter ||
        !SGPhotoOwnMethodInImage(owner, getter, &image) || strcmp(method_getTypeEncoding(getter), "@16@0:8"))
        return NO;
    const void *entry = (const void *)method_getImplementation(getter);
#if __has_feature(ptrauth_calls)
    entry = ptrauth_strip(entry, ptrauth_key_function_pointer);
#endif
    SGFunctionRange range;
    if (!SGResolveFunctionRanges(image.dli_fbase, &entry, &range, 1) ||
        (range.end - range.begin) % 4 || range.end - range.begin > 128) return NO;
    SGMethodValue x[32] = {{0}};
    x[0] = (SGMethodValue){SGValueInput, 0};
    for (uintptr_t pc = range.begin; pc < range.end; pc += 4) {
        uint32_t op = *(const uint32_t *)pc;
        if (op == 0xd65f03c0) return x[0].kind == SGValueReturn;
        if (op == 0xd503201f) continue;
        unsigned dst = op & 31;
        if (dst == 31) return NO;
        if ((op & 0xffe0ffe0) == 0xaa0003e0) {
            x[dst] = x[(op >> 16) & 31];
        } else if ((op & 0xffc00000) == 0xf9400000 && x[(op >> 5) & 31].kind == SGValueInput &&
                   ((op >> 10) & 4095) * 8 == ivar_getOffset(internal)) {
            x[dst] = (SGMethodValue){SGValueReturn, 0};
        } else return NO;
    }
#endif
    return NO;
}

static BOOL SGPhotoUsesDirectBackingKVC(Class photo, Ivar internal) {
    if (!internal || class_getInstanceVariable(photo, "_internal") != internal ||
        !SGPhotoUsesFoundationDirectKVC(photo)) return NO;

    // Both keys must resolve to the same owned ivar using Foundation's lookup order.
    Method getter = class_getInstanceMethod(photo, sel_registerName("internal"));
    if (getter && !SGPhotoGetterReadsBacking(getter, internal)) return NO;
    const char *accessors[] = {"getInternal", "isInternal", "_getInternal", "_internal", "countOfInternal",
        "get_internal", "is_internal", "_get_internal", "__internal", "countOf_internal"};
    for (NSUInteger i = 0; i < sizeof(accessors) / sizeof(*accessors); i++)
        if (class_getInstanceMethod(photo, sel_registerName(accessors[i]))) return NO;
    return !class_getInstanceVariable(photo, "__internal") && !class_getInstanceVariable(photo, "_is_internal");
}

static BOOL SGPhotoBackingUsesDirectField(Class backing, NSString *key, NSString *capitalizedKey) {
    // Foundation must reach the same field without an accessor or higher-priority ivar.
    NSString *underscored = [@"_" stringByAppendingString:key];
    NSString *is = [@"is" stringByAppendingString:capitalizedKey];
    NSString *accessors[] = {[@"get" stringByAppendingString:capitalizedKey], key, is,
        [@"_get" stringByAppendingString:capitalizedKey], underscored,
        [@"countOf" stringByAppendingString:capitalizedKey]};
    for (NSUInteger i = 0; i < sizeof(accessors) / sizeof(*accessors); i++)
        if (class_getInstanceMethod(backing, NSSelectorFromString(accessors[i]))) return NO;
    return !class_getInstanceVariable(backing, underscored.UTF8String) &&
        !class_getInstanceVariable(backing, [@"_" stringByAppendingString:is].UTF8String);
}

static BOOL SGPhotoRetainedBackingFieldMatches(Class photo, Class backing, const Dl_info *image,
    NSString *key, NSString *capitalizedKey, const char *type) {
    Method getter = class_getInstanceMethod(photo, NSSelectorFromString(key));
    return SGPhotoOwnMethodInImage(photo, getter, image) && !strcmp(method_getTypeEncoding(getter), "@16@0:8") &&
        SGPhotoOwnIvarMatches(backing, key.UTF8String, type) && SGPhotoBackingUsesDirectField(backing, key, capitalizedKey);
}

static BOOL SGPhotoRetainedUnresolvedSettingsMatches(Class photo, Class backing, const Dl_info *image) {
    Method liveURL = class_getInstanceMethod(photo, sel_registerName("livePhotoMovieFileURL"));
    if (!liveURL || strcmp(method_getTypeEncoding(liveURL), "@16@0:8") || !SGPhotoLiveURLBackingContract(photo, liveURL))
        return NO;

    // The native photo initializer retains the request's settings. The photo
    // has a native consumer of the typed field but no unresolvedSettings getter.
    Class request = objc_lookUpClass("AVCapturePhotoRequest");
    Dl_info requestImage = {0};
    Method getter = class_getInstanceMethod(request, sel_registerName("unresolvedSettings"));
    return SGPhotoClassImage(request, &requestImage) && requestImage.dli_fbase == image->dli_fbase &&
        SGPhotoOwnMethodInImage(request, getter, image) && !strcmp(method_getTypeEncoding(getter), "@16@0:8") &&
        SGPhotoBackingUsesDirectField(backing, @"unresolvedSettings", @"UnresolvedSettings");
}

static void SGQualifyRetainedPhotoBackingFields(Class photo, Class backing,
    NSMutableDictionary<NSString *, NSNumber *> *kinds) {
    Dl_info photoImage = {0};
    if (SGPhotoNativeBackingClass(photo, &photoImage) != backing || class_getSuperclass(backing) != NSObject.class ||
        !SGPhotoUsesFoundationDirectKVC(backing)) return;
    if (SGPhotoRetainedBackingFieldMatches(photo, backing, &photoImage, @"processedFileType", @"ProcessedFileType",
            "@\"NSString\""))
        kinds[@"processedFileType"] = @(SGPhotoBackingPreserve);
    if (SGPhotoRetainedBackingFieldMatches(photo, backing, &photoImage, @"resolvedSettings", @"ResolvedSettings",
            "@\"AVCaptureResolvedPhotoSettings\""))
        kinds[@"resolvedSettings"] = @(SGPhotoBackingPreserve);
    if (SGPhotoRetainedBackingFieldMatches(photo, backing, &photoImage, @"metadata", @"Metadata", "@\"NSDictionary\""))
        kinds[@"metadata"] = @(SGPhotoBackingMetadata);
    if (SGPhotoRetainedBackingFieldMatches(photo, backing, &photoImage, @"privateClientMetadata", @"PrivateClientMetadata",
            "@\"AVCapturePhotoPrivateClientMetadata\""))
        kinds[@"privateClientMetadata"] = @(SGPhotoBackingHide);
    if (SGPhotoRetainedBackingFieldMatches(photo, backing, &photoImage, @"portraitMetadata", @"PortraitMetadata",
            "@\"AVApplePortraitMetadata\""))
        kinds[@"portraitMetadata"] = @(SGPhotoBackingHide);
    if (SGPhotoRetainedBackingFieldMatches(photo, backing, &photoImage, @"portraitEffectsMatte", @"PortraitEffectsMatte",
            "@\"AVPortraitEffectsMatte\""))
        kinds[@"portraitEffectsMatte"] = @(SGPhotoBackingMatte);
    if (SGPhotoRetainedBackingFieldMatches(photo, backing, &photoImage, @"depthData", @"DepthData",
            "@\"AVDepthData\""))
        kinds[@"depthData"] = @(SGPhotoBackingDepth);
    Method semanticMatte = class_getInstanceMethod(photo, @selector(semanticSegmentationMatteForType:));
    if (SGPhotoOwnMethodInImage(photo, semanticMatte, &photoImage) &&
        !strcmp(method_getTypeEncoding(semanticMatte), "@24@0:8@16")) {
        const struct { NSString *__unsafe_unretained key; NSString *__unsafe_unretained capitalizedKey; } mattes[] = {
            {@"hairSegmentationMatte", @"HairSegmentationMatte"},
            {@"skinSegmentationMatte", @"SkinSegmentationMatte"},
            {@"teethSegmentationMatte", @"TeethSegmentationMatte"},
            {@"glassesSegmentationMatte", @"GlassesSegmentationMatte"},
        };
        for (NSUInteger i = 0; i < sizeof(mattes) / sizeof(*mattes); i++) {
            NSString *key = mattes[i].key;
            // KVC borrows the existing slot. The public getter can decode and populate it.
            if (SGPhotoOwnIvarMatches(backing, key.UTF8String, "@\"AVSemanticSegmentationMatte\"") &&
                SGPhotoBackingUsesDirectField(backing, key, mattes[i].capitalizedKey))
                kinds[key] = @(SGPhotoBackingMatte);
        }
    }
    if (SGPhotoRetainedBackingFieldMatches(photo, backing, &photoImage, @"bracketSettings", @"BracketSettings",
            "@\"AVCaptureBracketedStillImageSettings\""))
        kinds[@"bracketSettings"] = @(SGPhotoBackingHide);
    if (SGPhotoRetainedBackingFieldMatches(photo, backing, &photoImage, @"sourceDeviceType", @"SourceDeviceType", "@\"NSString\""))
        kinds[@"sourceDeviceType"] = @(SGPhotoBackingHide);
    if (SGPhotoRetainedBackingFieldMatches(photo, backing, &photoImage, @"cameraCalibrationData", @"CameraCalibrationData",
            "@\"AVCameraCalibrationData\""))
        kinds[@"cameraCalibrationData"] = @(SGPhotoBackingHide);
    if (SGPhotoRetainedBackingFieldMatches(photo, backing, &photoImage, @"embeddedThumbnailPhotoFormat",
            @"EmbeddedThumbnailPhotoFormat", "@\"NSDictionary\""))
        kinds[@"embeddedThumbnailPhotoFormat"] = @(SGPhotoBackingHide);
    if (SGPhotoRetainedUnresolvedSettingsMatches(photo, backing, &photoImage))
        kinds[@"unresolvedSettings"] = @(SGPhotoBackingHide);
}

static void SGInstallRetainedPhotoBackingReadHook(Class photo, Class backing) {
    NSMutableDictionary<NSString *, NSNumber *> *kinds = [NSMutableDictionary new];
    SGQualifyRetainedPhotoBackingFields(photo, backing, kinds);
    if (!kinds.count) return;
    SEL selector = @selector(valueForKey:);
    Method method = class_getInstanceMethod(backing, selector);
    SGPhotoBackingReadKinds = [kinds copy];
    if (SGInstallPhotoReadHook(backing, method, (IMP)SGPhotoBackingValueForKey, &SGPhotoBackingValueForKeyPredecessor))
        SGPhotoBackingClass = backing;
}

static void SGInstallPhotoBackingReadHooks(Class photo, Class deferred) {
    Dl_info nativeImage = {0};
    Ivar internal = class_getInstanceVariable(photo, "_internal");
    if (!SGPhotoSystemClassImage(photo, &nativeImage) ||
        internal == class_getInstanceVariable(class_getSuperclass(photo), "_internal") ||
        !SGPhotoIsObjectIvar(internal) || !SGPhotoUsesDirectBackingKVC(photo, internal)) {
        SGRegisterModule(@"capturePhotoBacking", @"unsupported", @[]);
        return;
    }

    SGPhotoBackingPhotoClass = photo;
    // Foundation reads the owning object's ivar. Retained field reads qualify the actual backing separately.
    if (deferred && class_getSuperclass(deferred) == photo) {
        Dl_info proxyImage = {0};
        Method cleanup = class_getInstanceMethod(deferred, sel_registerName("dealloc"));
        if (SGPhotoClassImage(deferred, &proxyImage) && proxyImage.dli_fbase == nativeImage.dli_fbase &&
            SGPhotoOwnMethodInImage(deferred, cleanup, &nativeImage) &&
            !strcmp(method_getTypeEncoding(cleanup), "v16@0:8") && SGPhotoUsesDirectBackingKVC(deferred, internal))
            SGPhotoBackingDeferredClass = deferred;
    }

    Class backing = objc_getClass("AVCapturePhotoInternal");
    SGInstallRetainedPhotoBackingReadHook(photo, backing);
    SEL selector = @selector(valueForKey:);
    Method method = class_getInstanceMethod(photo, selector);
    BOOL installed = SGInstallPhotoReadHook(photo, method, (IMP)SGPhotoValueForKey, &SGPhotoValueForKeyPredecessor);
    NSMutableArray<NSString *> *entries = [NSMutableArray new];
    if (installed) {
        [entries addObject:@"Saved photos withhold their underlying camera object while protection is active"];
        if (SGPhotoBackingClass) [entries addObject:@"Known readings from a saved underlying photo object follow the current camera setting"];
    }
    SGRegisterModule(@"capturePhotoBacking", installed ? @"partial" : @"unsupported", entries);
}

void SGInstallPhotoReadHooks(void) {
    SGInstallPhotoMatteReadHooks();
    static SGPhotoReadEntry getters[] = {
        {.name = "pixelBuffer", .kind = SGPhotoReadPixelBuffer},
        {.name = "previewPixelBuffer", .kind = SGPhotoReadPixelBuffer},
        {.name = "CGImageRepresentation", .kind = SGPhotoReadImage},
        {.name = "previewCGImageRepresentation", .kind = SGPhotoReadImage},
        {.name = "fileDataRepresentation", .kind = SGPhotoReadObject},
        {.name = "fileDataRepresentationWithCustomizer:", .kind = SGPhotoReadCustomizer},
        {.name = SGPhotoReplacementsName, .kind = SGPhotoReadReplacements},
        {.name = "metadata", .kind = SGPhotoReadMetadata},
        {.name = "embeddedThumbnailPhotoFormat", .kind = SGPhotoReadObject},
        {.name = "depthData", .kind = SGPhotoReadDepth},
        {.name = "portraitEffectsMatte", .kind = SGPhotoReadPortraitMatte},
        {.name = "semanticSegmentationMatteForType:", .kind = SGPhotoReadSemanticMatte},
        {.name = "cameraCalibrationData", .kind = SGPhotoReadObject},
        {.name = "sourceDeviceType", .kind = SGPhotoReadObject},
        {.name = "bracketSettings", .kind = SGPhotoReadObject},
        {.name = "_embeddedThumbnailSourcePixelBuffer", .kind = SGPhotoReadPrivatePixelBuffer},
        {.name = "privateClientMetadata", .kind = SGPhotoReadPrivateObject},
        {.name = "portraitMetadata", .kind = SGPhotoReadPrivateObject},
        {.name = "livePhotoMovieFileURL", .kind = SGPhotoReadPrivateObject},
        {.name = SGPhotoExportName, .kind = SGPhotoReadPrivateExport},
    };
    Class photo = NSClassFromString(@"AVCapturePhoto");
    Class classes[] = {photo, NSClassFromString(@"AVCaptureDeferredPhotoProxy")};
    // Resolve the public consumer before its own replacement is installed.
    // The proxy can inherit it while owning a separate private export.
    IMP exporters[2] = {NULL, NULL};
    SEL exportSelector = sel_registerName(SGPhotoExportName);
    for (NSUInteger c = 0; c < 2; c++) {
        Method method = class_getInstanceMethod(classes[c], exportSelector);
        if (!method) continue;
        IMP current = method_getImplementation(method);
        if (SGPhotoReadMethodMatches(classes[c], photo, method, SGPhotoReadPrivateExport)) exporters[c] = current;
    }
    SGInstallPhotoBackingReadHooks(photo, classes[1]);
    NSMutableArray<NSString *> *entries = [NSMutableArray array];
    NSUInteger installed = 0;
    for (NSUInteger c = 0; c < sizeof(classes) / sizeof(classes[0]); c++) {
        Class cls = classes[c];
        if (!cls || !photo || (c && ![cls isSubclassOfClass:photo])) continue;
        for (NSUInteger i = 0; i < sizeof(getters) / sizeof(getters[0]); i++) {
            SGPhotoReadEntry *entry = &getters[i];
            SEL selector = sel_registerName(entry->name);
            Method method = class_getInstanceMethod(cls, selector);
            if (!method) continue;
            // Inherited proxy methods already enter the base hook. Do not add
            // another forwarding layer or intercept our synthetic photo subclass.
            if (c && method == class_getInstanceMethod(class_getSuperclass(cls), selector)) continue;
            BOOL ready = entry->kind == SGPhotoReadPrivateExport ?
                exporters[c] && method_getImplementation(method) == exporters[c] :
                SGPhotoReadMethodMatches(cls, photo, method, entry->kind);
            IMP replacement = ready ? SGPhotoReadReplacement(entry, c, selector) : NULL;
            ready = replacement && SGInstallPhotoReadHook(cls, method, replacement, &entry->predecessors[c]);
            if (!ready && replacement) imp_removeBlock(replacement);
            [entries addObject:[NSString stringWithFormat:@"%s %s%@", class_getName(cls), entry->name,
                ready ? @"" : @": not installed (ABI or hook unavailable)"]];
            if (ready) installed++;
        }
    }
    [entries addObject:@"Protected native photo reads return no image/file/auxiliary data and an empty metadata dictionary; no native conversion is performed"];
    [entries addObject:@"Synthetic photos keep their own black-image implementations; permissions and capture entry gating are unchanged"];
    [entries addObject:@"Other overriding subclasses, earlier copies, capture time, resolved settings, counters and stabilization status are not replaced"];
    SGRegisterModule(@"capturePhotoRead", installed ? @"partial" : @"unavailable", entries);
}
