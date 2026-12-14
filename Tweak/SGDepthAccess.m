#import "SGDepthAccess.h"
#import "SGDepthConsumer.h"
#import "SGPhotoObjects.h"
#import "SGRuntime.h"
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#include <math.h>
#include <stdatomic.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

typedef id (*SGDepthInitializer)(id __attribute__((ns_consumed)), SEL, CVPixelBufferRef, NSDictionary *) __attribute__((ns_returns_retained));
typedef AVDepthData *(*SGDepthDictionaryFactory)(Class, SEL, NSDictionary *, NSError * __autoreleasing *);
typedef CFStringRef (*SGDepthAuxiliaryTypeReader)(id, SEL);

static Class SGDepthClass;
static atomic_bool SGDepthReady;
static SGDepthInitializer SGDepthInit;
static SGDepthDictionaryFactory SGDepthImport;
static char SGDepthSourceKey, SGDepthMissingKey;
static NSDictionary<NSNumber *, AVDepthData *> *SGDepthTemplates;
static _Atomic(IMP) SGSynchronizedDepthPredecessor;
static BOOL (*SGSynchronizedDepthDropped)(id, SEL);

enum { SGMissingDepthSide = 16 };

static BOOL SGDepthUsesHalfFloat(OSType format) {
    return format == kCVPixelFormatType_DepthFloat16 || format == kCVPixelFormatType_DisparityFloat16;
}

static BOOL SGDepthTemplatesUseSystemAuxiliaryTypes(NSDictionary<NSNumber *, AVDepthData *> *templates,
    SGDepthAuxiliaryTypeReader read, SEL selector) {
    for (NSNumber *key in templates) {
        OSType format = key.unsignedIntValue;
        CFStringRef expected = format == kCVPixelFormatType_DepthFloat16 || format == kCVPixelFormatType_DepthFloat32 ?
            kCGImageAuxiliaryDataTypeDepth : kCGImageAuxiliaryDataTypeDisparity;
        if (read(templates[key], selector) != expected) return NO;
    }
    return YES;
}

static void SGFillMissingDepthMap(void *baseAddress, size_t rowBytes, BOOL half) {
    uint8_t *bytes = baseAddress;
    memset(bytes, 0, rowBytes * SGMissingDepthSide);
    for (size_t y = 0; y < SGMissingDepthSide; y++) {
        uint8_t *row = bytes + y * rowBytes;
        if (half) {
            for (size_t x = 0; x < SGMissingDepthSide; x++) ((uint16_t *)row)[x] = 0x7e00; // binary16 quiet NaN
        } else {
            for (size_t x = 0; x < SGMissingDepthSide; x++) ((float *)row)[x] = NAN;
        }
    }
}

CVPixelBufferRef SGCreateMissingDepthMap(OSType format) {
    // Square geometry lets AVDepthData preserve the missing map across
    // orientations without running its IOSurface-based rotation.
    const size_t side = SGMissingDepthSide;
    CVPixelBufferRef buffer = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, side, side, format, NULL, &buffer) != kCVReturnSuccess) return NULL;
    if (CVPixelBufferLockBaseAddress(buffer, 0) != kCVReturnSuccess) {
        CFRelease(buffer);
        return NULL;
    }
    SGFillMissingDepthMap(CVPixelBufferGetBaseAddress(buffer), CVPixelBufferGetBytesPerRow(buffer), SGDepthUsesHalfFloat(format));
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    return buffer;
}

static AVDepthData *SGMakeMissingDepth(Class cls, OSType format, BOOL useImporter, AVDepthData *blankTemplate) {
    AVDepthData *depth;
    if (useImporter) {
        BOOL half = SGDepthUsesHalfFloat(format);
        size_t stride = SGMissingDepthSide * (half ? sizeof(uint16_t) : sizeof(float));
        NSMutableData *pixels = [NSMutableData dataWithLength:stride * SGMissingDepthSide];
        SGFillMissingDepthMap(pixels.mutableBytes, stride, half);
        NSDictionary *description = @{
            (__bridge NSString *)kCGImagePropertyPixelFormat: @(format),
            (__bridge NSString *)kCGImagePropertyWidth: @(SGMissingDepthSide),
            (__bridge NSString *)kCGImagePropertyHeight: @(SGMissingDepthSide),
            (__bridge NSString *)kCGImagePropertyBytesPerRow: @(stride),
        };
        depth = SGDepthImport(cls, @selector(depthDataFromDictionaryRepresentation:error:), @{
            (__bridge NSString *)kCGImageAuxiliaryDataInfoData: pixels,
            (__bridge NSString *)kCGImageAuxiliaryDataInfoDataDescription: description,
        }, NULL);
    } else {
        CVPixelBufferRef buffer = SGCreateMissingDepthMap(format);
        if (!buffer) return nil;
        depth = SGDepthInit([cls alloc], sel_registerName("initWithPixelBuffer:depthMetadataDictionary:"), buffer, nil);
        if (!depth && blankTemplate) {
            // Replacement inherits metadata from its receiver. Use a missing-depth template.
            AVDepthData *replacement = [blankTemplate depthDataByReplacingDepthDataMapWithPixelBuffer:buffer error:NULL];
            if (object_getClass(replacement) == cls && replacement != blankTemplate && replacement.depthDataMap == buffer)
                depth = replacement;
        }
        CFRelease(buffer);
    }
    if (depth) objc_setAssociatedObject(depth, &SGDepthMissingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return depth;
}

static BOOL SGDepthIsMissingMap(CVPixelBufferRef map, OSType format) {
    BOOL half = SGDepthUsesHalfFloat(format);
    size_t stride = CVPixelBufferGetBytesPerRow(map);
    if (CVPixelBufferGetWidth(map) != SGMissingDepthSide || CVPixelBufferGetHeight(map) != SGMissingDepthSide ||
        CVPixelBufferGetPixelFormatType(map) != format || stride < SGMissingDepthSide * (half ? sizeof(uint16_t) : sizeof(float)) ||
        CVPixelBufferLockBaseAddress(map, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return NO;
    const uint8_t *bytes = CVPixelBufferGetBaseAddress(map);
    BOOL missing = bytes != NULL;
    for (size_t y = 0; missing && y < SGMissingDepthSide; y++) {
        const uint8_t *row = bytes + y * stride;
        for (size_t x = 0; missing && x < SGMissingDepthSide; x++)
            missing = half ? (((const uint16_t *)row)[x] & 0x7fff) > 0x7c00 : isnan(((const float *)row)[x]);
    }
    CVPixelBufferUnlockBaseAddress(map, kCVPixelBufferLock_ReadOnly);
    return missing;
}

static NSDictionary<NSNumber *, AVDepthData *> *SGMakeDepthTemplates(Class cls, BOOL useImporter,
    SGDepthAuxiliaryTypeReader readAuxiliaryType, SEL auxiliaryType) {
    NSMutableDictionary<NSNumber *, AVDepthData *> *templates = [NSMutableDictionary new];
    for (NSNumber *format in @[@(kCVPixelFormatType_DepthFloat16), @(kCVPixelFormatType_DepthFloat32),
            @(kCVPixelFormatType_DisparityFloat16), @(kCVPixelFormatType_DisparityFloat32)]) {
        AVDepthData *missing = SGMakeMissingDepth(cls, format.unsignedIntValue, useImporter, nil);
        if (object_getClass(missing) != cls) return nil;
        CVPixelBufferRef map = missing.depthDataMap;
        if (!map || missing.depthDataType != format.unsignedIntValue ||
            missing.cameraCalibrationData || missing.depthDataFiltered ||
            missing.depthDataQuality != AVDepthDataQualityLow || missing.depthDataAccuracy != AVDepthDataAccuracyRelative ||
            !SGDepthIsMissingMap(map, format.unsignedIntValue)) return nil;
        templates[format] = missing;
    }
    return SGDepthTemplatesUseSystemAuxiliaryTypes(templates, readAuxiliaryType, auxiliaryType) ? [templates copy] : nil;
}

static AVDepthData *SGMissingDepth(OSType format) {
    AVDepthData *blankTemplate = SGDepthTemplates[@(format)];
    AVDepthData *missing = SGDepthImport ? SGMakeMissingDepth(SGDepthClass, format, YES, nil) : nil;
    // An IOSurface allocation can fail even after the initial import succeeded.
    if (!missing) missing = SGMakeMissingDepth(SGDepthClass, format, NO, blankTemplate);
    return missing ?: blankTemplate;
}

void SGRememberDepthData(id depth) {
    if (!atomic_load_explicit(&SGDepthReady, memory_order_acquire) || object_getClass(depth) != SGDepthClass ||
        objc_getAssociatedObject(depth, &SGDepthMissingKey)) return;
    @synchronized (depth) {
        if (!objc_getAssociatedObject(depth, &SGDepthSourceKey))
            objc_setAssociatedObject(depth, &SGDepthSourceKey, NSNull.null, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static id SGDepthReceiver(id depth) {
    id missing = objc_getAssociatedObject(depth, &SGDepthSourceKey);
    if (!missing || SGCurrentMode(@"camera") == SGModeNative) return depth;
    if (missing == NSNull.null) @synchronized (depth) {
        if (SGCurrentMode(@"camera") == SGModeNative) return depth;
        missing = objc_getAssociatedObject(depth, &SGDepthSourceKey);
        if (missing == NSNull.null) {
            missing = SGMissingDepth(kCVPixelFormatType_DepthFloat32);
            // The original object owns its replacement, including any map
            // borrowed by the app before the next rule change.
            objc_setAssociatedObject(depth, &SGDepthSourceKey, missing, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (SGCurrentMode(@"camera") == SGModeNative) return depth;
        }
    }
    return missing;
}

static BOOL SGDepthRedacts(id depth) {
    return objc_getAssociatedObject(depth, &SGDepthMissingKey) ||
        (objc_getAssociatedObject(depth, &SGDepthSourceKey) && SGCurrentMode(@"camera") != SGModeNative);
}

#define SG_DEPTH_GETTER(type, name) \
    static _Atomic(IMP) name##Predecessor; \
    static type name(id depth, SEL selector) { \
        type (*original)(id, SEL) = (void *)atomic_load_explicit(&name##Predecessor, memory_order_acquire); \
        id receiver = SGDepthReceiver(depth); \
        type value = original(receiver, selector); \
        if (receiver == depth && (receiver = SGDepthReceiver(depth)) != depth) return original(receiver, selector); \
        return value; \
    }

SG_DEPTH_GETTER(CVPixelBufferRef, SGDepthMap)
SG_DEPTH_GETTER(OSType, SGDepthFormat)
SG_DEPTH_GETTER(id, SGDepthFormats)
SG_DEPTH_GETTER(AVDepthDataQuality, SGDepthQuality)
SG_DEPTH_GETTER(AVDepthDataAccuracy, SGDepthAccuracy)
SG_DEPTH_GETTER(BOOL, SGDepthFiltered)
SG_DEPTH_GETTER(id, SGDepthCalibration)
SG_DEPTH_GETTER(short, SGDepthVersionMajor)
SG_DEPTH_GETTER(short, SGDepthVersionMinor)
SG_DEPTH_GETTER(float, SGDepthSimulatedAperture)
SG_DEPTH_GETTER(id, SGDepthRenderingParameters)
SG_DEPTH_GETTER(BOOL, SGDepthPortraitScoreIsHigh)
SG_DEPTH_GETTER(float, SGDepthPortraitScore)
SG_DEPTH_GETTER(float, SGDepthPortraitLightingStrength)
SG_DEPTH_GETTER(CFStringRef, SGDepthAuxiliaryType)
SG_DEPTH_GETTER(id, SGDepthDescription)
SG_DEPTH_GETTER(id, SGDepthDebugDescription)
#undef SG_DEPTH_GETTER

static _Atomic(IMP) SGDepthDictionaryPredecessor;
static id SGDepthDictionary(id depth, SEL selector, NSString * __autoreleasing *outType) {
    id (*original)(id, SEL, NSString * __autoreleasing *) =
        (void *)atomic_load_explicit(&SGDepthDictionaryPredecessor, memory_order_acquire);
    if (!objc_getAssociatedObject(depth, &SGDepthSourceKey) && !objc_getAssociatedObject(depth, &SGDepthMissingKey))
        return original(depth, selector, outType);
    if (SGDepthRedacts(depth)) return nil;
    NSString *type;
    id dictionary = original(depth, selector, outType ? &type : NULL);
    if (SGDepthRedacts(depth)) return nil;
    if (outType && dictionary) *outType = type;
    return dictionary;
}

static _Atomic(IMP) SGDepthConvertPredecessor;
static id SGDepthConvert(id depth, SEL selector, OSType format) {
    id (*original)(id, SEL, OSType) =
        (void *)atomic_load_explicit(&SGDepthConvertPredecessor, memory_order_acquire);
    id receiver = SGDepthReceiver(depth);
    if (receiver != depth || objc_getAssociatedObject(depth, &SGDepthMissingKey)) {
        if (!SGDepthTemplates[@(format)]) [NSException raise:NSInvalidArgumentException format:@"Unsupported depth format: %u", (unsigned int)format];
        return SGMissingDepth(format);
    }
    id converted = original(depth, selector, format);
    if (!converted) return nil;
    BOOL hidden = SGDepthRedacts(depth);
    if (!hidden && objc_getAssociatedObject(depth, &SGDepthSourceKey)) {
        // Source registration can wait on a reader holding the derived object.
        SGRememberDepthData(converted);
        hidden = SGDepthRedacts(depth);
    }
    return hidden ? SGMissingDepth(format) : converted;
}

static _Atomic(IMP) SGDepthOrientPredecessor;
static id SGDepthOrient(id depth, SEL selector, CGImagePropertyOrientation orientation) {
    id (*original)(id, SEL, CGImagePropertyOrientation) =
        (void *)atomic_load_explicit(&SGDepthOrientPredecessor, memory_order_acquire);
    OSType (*originalFormat)(id, SEL) =
        (void *)atomic_load_explicit(&SGDepthFormatPredecessor, memory_order_acquire);
    id receiver = SGDepthReceiver(depth);
    if (receiver != depth || objc_getAssociatedObject(depth, &SGDepthMissingKey)) {
        if (orientation < kCGImagePropertyOrientationUp || orientation > kCGImagePropertyOrientationLeft)
            [NSException raise:NSInvalidArgumentException format:@"Unsupported EXIF orientation: %u", (unsigned int)orientation];
        return SGMissingDepth(originalFormat(receiver, @selector(depthDataType)));
    }
    id oriented = original(depth, selector, orientation);
    if (!oriented) return nil;
    receiver = SGDepthReceiver(depth);
    if (receiver == depth && objc_getAssociatedObject(depth, &SGDepthSourceKey)) {
        SGRememberDepthData(oriented);
        receiver = SGDepthReceiver(depth);
    }
    return receiver == depth ? oriented : SGMissingDepth(originalFormat(receiver, @selector(depthDataType)));
}

static _Atomic(IMP) SGDepthReplacePredecessor;
static id SGDepthReplace(id depth, SEL selector, CVPixelBufferRef map, NSError * __autoreleasing *outError) {
    id (*original)(id, SEL, CVPixelBufferRef, NSError * __autoreleasing *) =
        (void *)atomic_load_explicit(&SGDepthReplacePredecessor, memory_order_acquire);
    id receiver = SGDepthReceiver(depth);
    id replaced = original(receiver, selector, map, outError);
    if (!replaced || receiver != depth || !objc_getAssociatedObject(depth, &SGDepthSourceKey)) return replaced;
    receiver = SGDepthReceiver(depth);
    if (receiver == depth) {
        SGRememberDepthData(replaced);
        receiver = SGDepthReceiver(depth);
    }
    // Native replacement also copies flags from its receiver. Keep the App's
    // buffer, but use the protected receiver if the rule changed before delivery.
    return receiver == depth ? replaced : original(receiver, selector, map, outError);
}

static _Atomic(IMP) SGDepthCopyMapPredecessor;
static CVPixelBufferRef SGDepthCopyMap(id depth, SEL selector, OSType format) {
    CVPixelBufferRef (*original)(id, SEL, OSType) =
        (void *)atomic_load_explicit(&SGDepthCopyMapPredecessor, memory_order_acquire);
    if (!SGDepthRedacts(depth)) {
        CVPixelBufferRef map = original(depth, selector, format);
        if (!SGDepthRedacts(depth)) return map;
        if (map) CVPixelBufferRelease(map);
    }
    if (!SGDepthTemplates[@(format)]) return NULL;
    // A copy needs its own writable buffer. The cached maps back borrowed reads.
    return SGCreateMissingDepthMap(format);
}

static _Atomic(IMP) SGDepthCopyMetadataPredecessor;
static CGImageMetadataRef SGDepthCopyMetadata(id depth, SEL selector) {
    CGImageMetadataRef (*original)(id, SEL) =
        (void *)atomic_load_explicit(&SGDepthCopyMetadataPredecessor, memory_order_acquire);
    if (SGDepthRedacts(depth)) return NULL;
    CGImageMetadataRef metadata = original(depth, selector);
    if (!SGDepthRedacts(depth)) return metadata;
    if (metadata) CFRelease(metadata);
    return NULL;
}

static _Atomic(IMP) SGDepthValueForKeyPredecessor;
static id SGDepthValueForKey(id depth, SEL selector, NSString *key) {
    id (*original)(id, SEL, NSString *) =
        (void *)atomic_load_explicit(&SGDepthValueForKeyPredecessor, memory_order_acquire);
    if (![key isEqual:@"internal"] && ![key isEqual:@"_internal"]) return original(depth, selector, key);
    id receiver = SGDepthReceiver(depth);
    id backing = original(receiver, selector, key);
    if (receiver == depth && (receiver = SGDepthReceiver(depth)) != depth)
        return original(receiver, selector, key);
    return backing;
}

static id SGReadSynchronizedDepth(id item, SEL selector) {
    id (*original)(id, SEL) = (void *)atomic_load_explicit(&SGSynchronizedDepthPredecessor, memory_order_acquire);
    id depth = original(item, selector);
    if (!SGSynchronizedDepthDropped(item, @selector(depthDataWasDropped))) SGRememberDepthData(depth);
    return depth;
}

static BOOL SGDepthMethodMatches(Method method, const char *result, const char *first, const char *second) {
    if (!method) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    NSUInteger count = 2 + (first != NULL) + (second != NULL);
    return signature.numberOfArguments == count && !strcmp(signature.methodReturnType, result) &&
        !strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) &&
        !strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL)) &&
        (!first || !strcmp([signature getArgumentTypeAtIndex:2], first)) &&
        (!second || !strcmp([signature getArgumentTypeAtIndex:3], second));
}

static BOOL SGDepthOwnMethodInImage(Class cls, Method method, const void *base) {
    if (method == class_getInstanceMethod(class_getSuperclass(cls), method_getName(method))) return NO;
    const void *implementation = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    implementation = ptrauth_strip(implementation, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    return dladdr(implementation, &image) && image.dli_fbase == base;
}

static const void *SGDepthSystemClassImage(Class cls) {
    const char *path = cls ? class_getImageName(cls) : NULL;
    Dl_info owner = {0};
    return path && SGPhotoCaptureImage(path) &&
        dladdr((__bridge const void *)cls, &owner) && owner.dli_fname && !strcmp(path, owner.dli_fname) ?
        owner.dli_fbase : NULL;
}

static BOOL SGDepthSynchronizedMethodsMatch(Class cls, Method data, Method dropped) {
    if (!SGDepthMethodMatches(data, @encode(id), NULL, NULL) ||
        !SGDepthMethodMatches(dropped, @encode(BOOL), NULL, NULL)) return NO;
    Class base = objc_lookUpClass("AVCaptureSynchronizedData");
    const void *owner = SGDepthSystemClassImage(cls);
    Dl_info parent = {0};
    return base && class_getSuperclass(cls) == base && owner &&
        dladdr((__bridge const void *)base, &parent) && owner == parent.dli_fbase &&
        SGDepthOwnMethodInImage(cls, data, owner) && SGDepthOwnMethodInImage(cls, dropped, owner);
}

static BOOL SGInstallDepthHook(Class cls, Method method, IMP replacement, _Atomic(IMP) *predecessor) {
    IMP current = method_getImplementation(method);
    if (!current || current == replacement) return NO;
    // The backend can publish the replacement before returning its predecessor.
    atomic_store_explicit(predecessor, current, memory_order_release);
    IMP original = NULL;
    if (!SGInstallInstanceHook(cls, method_getName(method), replacement, &original)) return NO;
    atomic_store_explicit(predecessor, original, memory_order_release);
    return YES;
}

static BOOL SGInstallSynchronizedDepthRead(void) {
    Class synchronized = objc_lookUpClass("AVCaptureSynchronizedDepthData");
    if (!synchronized) return NO;
    SEL depth = @selector(depthData);
    Method data = class_getInstanceMethod(synchronized, depth);
    Method dropped = class_getInstanceMethod(synchronized, @selector(depthDataWasDropped));
    if (!SGDepthSynchronizedMethodsMatch(synchronized, data, dropped)) return NO;
    SGSynchronizedDepthDropped = (BOOL (*)(id, SEL))method_getImplementation(dropped);
    return SGInstallDepthHook(synchronized, data, (IMP)SGReadSynchronizedDepth, &SGSynchronizedDepthPredecessor);
}

void SGInstallDepthReadHooks(void) {
    Class depth = NSClassFromString(@"AVDepthData");
    struct {
        const char *selector, *result, *first, *second;
        IMP replacement;
        _Atomic(IMP) *predecessor;
    } methods[] = {
        {"depthDataMap", @encode(CVPixelBufferRef), NULL, NULL, (IMP)SGDepthMap, &SGDepthMapPredecessor},
        {"depthDataType", @encode(OSType), NULL, NULL, (IMP)SGDepthFormat, &SGDepthFormatPredecessor},
        {"availableDepthDataTypes", @encode(id), NULL, NULL, (IMP)SGDepthFormats, &SGDepthFormatsPredecessor},
        {"depthDataQuality", @encode(AVDepthDataQuality), NULL, NULL, (IMP)SGDepthQuality, &SGDepthQualityPredecessor},
        {"depthDataAccuracy", @encode(AVDepthDataAccuracy), NULL, NULL, (IMP)SGDepthAccuracy, &SGDepthAccuracyPredecessor},
        {"isDepthDataFiltered", @encode(BOOL), NULL, NULL, (IMP)SGDepthFiltered, &SGDepthFilteredPredecessor},
        {"cameraCalibrationData", @encode(id), NULL, NULL, (IMP)SGDepthCalibration, &SGDepthCalibrationPredecessor},
        {"dictionaryRepresentationForAuxiliaryDataType:", @encode(id), @encode(NSString * __autoreleasing *), NULL, (IMP)SGDepthDictionary, &SGDepthDictionaryPredecessor},
        {"depthDataByConvertingToDepthDataType:", @encode(id), @encode(OSType), NULL, (IMP)SGDepthConvert, &SGDepthConvertPredecessor},
        {"depthDataByApplyingExifOrientation:", @encode(id), @encode(CGImagePropertyOrientation), NULL, (IMP)SGDepthOrient, &SGDepthOrientPredecessor},
        {"depthDataByReplacingDepthDataMapWithPixelBuffer:error:", @encode(id), @encode(CVPixelBufferRef), @encode(NSError * __autoreleasing *), (IMP)SGDepthReplace, &SGDepthReplacePredecessor},
        {"depthDataVersionMajor", @encode(short), NULL, NULL, (IMP)SGDepthVersionMajor, &SGDepthVersionMajorPredecessor},
        {"depthDataVersionMinor", @encode(short), NULL, NULL, (IMP)SGDepthVersionMinor, &SGDepthVersionMinorPredecessor},
        {"depthBlurEffectSimulatedAperture", @encode(float), NULL, NULL, (IMP)SGDepthSimulatedAperture, &SGDepthSimulatedAperturePredecessor},
        {"depthBlurEffectRenderingParameters", @encode(id), NULL, NULL, (IMP)SGDepthRenderingParameters, &SGDepthRenderingParametersPredecessor},
        {"portraitScoreIsHigh", @encode(BOOL), NULL, NULL, (IMP)SGDepthPortraitScoreIsHigh, &SGDepthPortraitScoreIsHighPredecessor},
        {"portraitScore", @encode(float), NULL, NULL, (IMP)SGDepthPortraitScore, &SGDepthPortraitScorePredecessor},
        {"portraitLightingEffectStrength", @encode(float), NULL, NULL, (IMP)SGDepthPortraitLightingStrength, &SGDepthPortraitLightingStrengthPredecessor},
        {"auxiliaryImageType", @encode(CFStringRef), NULL, NULL, (IMP)SGDepthAuxiliaryType, &SGDepthAuxiliaryTypePredecessor},
        {"description", @encode(id), NULL, NULL, (IMP)SGDepthDescription, &SGDepthDescriptionPredecessor},
        {"debugDescription", @encode(id), NULL, NULL, (IMP)SGDepthDebugDescription, &SGDepthDebugDescriptionPredecessor},
        {"_copyPixelBufferRepresentationWithPixelFormatType:", @encode(CVPixelBufferRef), @encode(OSType), NULL, (IMP)SGDepthCopyMap, &SGDepthCopyMapPredecessor},
        {"copyAuxiliaryMetadata", @encode(CGImageMetadataRef), NULL, NULL, (IMP)SGDepthCopyMetadata, &SGDepthCopyMetadataPredecessor},
    };
    const void *owner = class_getSuperclass(depth) == NSObject.class ? SGDepthSystemClassImage(depth) : NULL;
    Method importer = class_getClassMethod(depth, @selector(depthDataFromDictionaryRepresentation:error:));
    BOOL canImport = owner && SGDepthMethodMatches(importer, @encode(id), @encode(id), @encode(NSError * __autoreleasing *)) &&
        SGDepthOwnMethodInImage(object_getClass(depth), importer, owner);
    Method initializer = class_getInstanceMethod(depth, sel_registerName("initWithPixelBuffer:depthMetadataDictionary:"));
    if (!owner || !SGDepthMethodMatches(initializer, @encode(id), @encode(CVPixelBufferRef), @encode(id)) ||
        !SGDepthOwnMethodInImage(depth, initializer, owner)) {
        SGRegisterModule(@"captureDepthRead", @"unavailable", @[@"Could not verify the native depth initializer"]);
        return;
    }
    SEL auxiliaryType = sel_registerName("auxiliaryImageType");
    Method auxiliaryMethod = class_getInstanceMethod(depth, auxiliaryType);
    // Source tracking requires the complete set. A CF return encoding alone
    // does not establish that a private copy transfers ownership.
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
        SEL selector = sel_registerName(methods[i].selector);
        Method method = selector == auxiliaryType ? auxiliaryMethod : class_getInstanceMethod(depth, selector);
        if (SGDepthMethodMatches(method, methods[i].result, methods[i].first, methods[i].second) &&
            SGDepthOwnMethodInImage(depth, method, owner)) continue;
        SGRegisterModule(@"captureDepthRead", @"unavailable", @[[NSString stringWithFormat:@"Could not verify %s", methods[i].selector]]);
        return;
    }
    SGDepthAuxiliaryTypeReader readAuxiliaryType = (SGDepthAuxiliaryTypeReader)method_getImplementation(auxiliaryMethod);
    NSDictionary<NSNumber *, AVDepthData *> *templates = nil;
    if (!SGDepthConsumersTransferOwnership(depth, owner)) {
        SGRegisterModule(@"captureDepthRead", @"unavailable", @[@"Could not verify depth buffer and metadata ownership"]);
        return;
    }
    SGDepthInit = (SGDepthInitializer)method_getImplementation(initializer);
    if (canImport) {
        SGDepthImport = (SGDepthDictionaryFactory)method_getImplementation(importer);
        templates = SGMakeDepthTemplates(depth, YES, readAuxiliaryType, auxiliaryType);
        if (!templates) SGDepthImport = NULL;
    }
    if (!templates) templates = SGMakeDepthTemplates(depth, NO, readAuxiliaryType, auxiliaryType);
    if (!templates) {
        SGRegisterModule(@"captureDepthRead", @"unavailable", @[@"Could not verify native missing-depth templates"]);
        return;
    }
    SGDepthTemplates = templates;
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
        Method method = class_getInstanceMethod(depth, sel_registerName(methods[i].selector));
        if (!SGInstallDepthHook(depth, method, methods[i].replacement, methods[i].predecessor)) {
            SGRegisterModule(@"captureDepthRead", @"unavailable", @[[NSString stringWithFormat:@"Could not connect %s", methods[i].selector]]);
            return;
        }
    }
    SGDepthClass = depth;
    atomic_store_explicit(&SGDepthReady, true, memory_order_release);
    SEL valueForKey = @selector(valueForKey:), directIvars = @selector(accessInstanceVariablesDirectly);
    Ivar backing = class_getInstanceVariable(depth, "_internal");
    Method valueMethod = class_getInstanceMethod(depth, valueForKey);
    BOOL kvc = backing && ivar_getTypeEncoding(backing)[0] == '@' && valueMethod &&
        valueMethod == class_getInstanceMethod(NSObject.class, valueForKey) &&
        !strcmp(method_getTypeEncoding(valueMethod), "@24@0:8@16") &&
        class_getClassMethod(depth, directIvars) == class_getClassMethod(NSObject.class, directIvars) &&
        SGInstallDepthHook(depth, valueMethod, (IMP)SGDepthValueForKey, &SGDepthValueForKeyPredecessor);
    BOOL sync = SGInstallSynchronizedDepthRead();
    NSMutableArray *entries = [@[@"Saved camera depth reads use a native map with no valid pixels and no calibration",
        @"Transforms of protected data use only missing values; depth dictionary and auxiliary metadata exports are suppressed"] mutableCopy];
    if (kvc) [entries addObject:@"Key-value reads of saved depth return protected backing"];
    if (sync) [entries addObject:@"Saved synchronized depth with a map is tracked"];
    SGRegisterModule(@"captureDepthRead", @"partial", entries);
}
