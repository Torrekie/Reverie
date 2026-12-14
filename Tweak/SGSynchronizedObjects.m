#import "SGSynchronizedObjects.h"
#import "../Shared/SGSystemImagePath.h"
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

typedef id (*SGSynchronizedObjectInitializer)(id __attribute__((ns_consumed)), SEL, id) __attribute__((ns_returns_retained));
typedef id (*SGSynchronizedSampleInitializer)(id __attribute__((ns_consumed)), SEL, CMSampleBufferRef, BOOL) __attribute__((ns_returns_retained));
typedef id (*SGCalibrationInitializer)(id __attribute__((ns_consumed)), SEL, id, CMTime, BOOL, NSInteger) __attribute__((ns_returns_retained));
typedef id (*SGSynchronizedEmptyInitializer)(id __attribute__((ns_consumed)), SEL) __attribute__((ns_returns_retained));

static Class SGSynchronizedCollectionClass, SGSynchronizedSampleClass, SGSynchronizedMetadataClass;
static SGSynchronizedObjectInitializer SGSynchronizedCollectionInit, SGSynchronizedMetadataInit;
static SGSynchronizedSampleInitializer SGSynchronizedSampleInit;
static Class SGCalibrationClass;
static SEL SGCalibrationSelector;
static SGCalibrationInitializer SGCalibrationInit;
static void (*SGSynchronizedSetData)(id, SEL, id, id);
static void (*SGSynchronizedSetAdjustedTimestamp)(id, SEL, CMTime);
static const void *SGSynchronizedCollectionImage;
static BOOL SGSynchronizedObjectsReady;
static Class SGInputlessSynchronizerClass;
static SGSynchronizedEmptyInitializer SGInputlessSynchronizerInit;
static Ivar SGInputlessSynchronizerBacking;
static const char SGSynchronizedCapturePath[] = "/System/Library/PrivateFrameworks/AVFCapture.framework/AVFCapture";

static BOOL SGSynchronizedMethodImage(Method method, Dl_info *image) {
    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    return dladdr(address, image) && image->dli_fname && image->dli_fbase;
}

static Method SGSynchronizedTypedMethod(Class cls, NSString *name, const char *result,
    NSUInteger count, const char **arguments, NSString **failure) {
    Method method = class_getInstanceMethod(cls, NSSelectorFromString(name));
    NSMethodSignature *signature = method ? [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)] : nil;
    BOOL matches = signature && signature.numberOfArguments == count + 2 &&
        !strcmp(signature.methodReturnType, result) &&
        !strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) &&
        !strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL));
    for (NSUInteger i = 0; matches && i < count; i++)
        matches = !strcmp([signature getArgumentTypeAtIndex:i + 2], arguments[i]);
    if (!matches) {
        if (failure) *failure = [NSString stringWithFormat:@"%@ -%@ is missing or has an unrecognized ABI", NSStringFromClass(cls), name];
        return NULL;
    }
    return method;
}

static BOOL SGSynchronizedMethodOwnerMatches(Class cls, Method method, const char *path) {
    if (!strcmp(path, SGSynchronizedCapturePath)) return YES;
    if (!SGSystemImagePathMatches(path, "/System/Library/Frameworks/AVFoundation.framework/AVFoundation")) return NO;

    Class parent = class_getSuperclass(cls);
    if (method == class_getInstanceMethod(parent, method_getName(method))) return NO;
    if (cls == objc_lookUpClass("AVCaptureDataOutputSynchronizer"))
        return parent == NSObject.class && method_getName(method) == sel_registerName("dealloc");
    Class data = objc_lookUpClass("AVCaptureSynchronizedData");
    if (cls == objc_lookUpClass("AVCaptureSynchronizedDataCollection") || cls == data)
        return parent == NSObject.class;
    return parent == data && (cls == objc_lookUpClass("AVCaptureSynchronizedSampleBufferData") ||
        cls == objc_lookUpClass("AVCaptureSynchronizedMetadataObjectData"));
}

static Method SGSynchronizedNativeMethod(Class cls, NSString *name, const char *result,
    NSUInteger count, const char **arguments, const void **nativeImage, NSString **failure) {
    Method method = SGSynchronizedTypedMethod(cls, name, result, count, arguments, failure);
    if (!method) return NULL;
    const char *path = class_getImageName(cls);
    Dl_info image = {0};
    if (!path || !SGSynchronizedMethodOwnerMatches(cls, method, path) ||
        !SGSynchronizedMethodImage(method, &image) || strcmp(image.dli_fname, path) ||
        (*nativeImage && *nativeImage != image.dli_fbase)) {
        if (failure) *failure = [NSString stringWithFormat:@"%@ -%@ has an unrecognized system capture owner", NSStringFromClass(cls), name];
        return NULL;
    }
    *nativeImage = image.dli_fbase;
    return method;
}

static Method SGSynchronizedMethodInImage(Class cls, NSString *name, const char *result,
    NSUInteger count, const char **arguments, const void *nativeImage, NSString **failure) {
    Method method = SGSynchronizedTypedMethod(cls, name, result, count, arguments, failure);
    if (!method) return NULL;
    Dl_info image = {0};
    const char *path = class_getImageName(cls);
    if (!SGSynchronizedMethodImage(method, &image) || image.dli_fbase != nativeImage ||
        (strcmp(image.dli_fname, SGSynchronizedCapturePath) &&
         (!path || strcmp(path, image.dli_fname) || class_getSuperclass(cls) != NSObject.class ||
          method == class_getInstanceMethod(NSObject.class, method_getName(method))))) {
        if (failure) *failure = [NSString stringWithFormat:@"%@ -%@ does not share the synchronizer implementation image",
            NSStringFromClass(cls), name];
        return NULL;
    }
    return method;
}

BOOL SGPrepareSynchronizedCollection(NSString **failure) {
    static dispatch_once_t once;
    static NSString *firstFailure;
    dispatch_once(&once, ^{
        Class collection = NSClassFromString(@"AVCaptureSynchronizedDataCollection");
        if (!collection) {
            firstFailure = @"The synchronized capture data collection class is missing";
            return;
        }
        const char *object[] = {@encode(id)}, *pair[] = {@encode(id), @encode(id)};
        const void *nativeImage = NULL;
        NSString *reason;
        Method collectionInit = SGSynchronizedNativeMethod(collection, @"_initWithPossibleDataOutputs:",
            @encode(id), 1, object, &nativeImage, &reason);
        Method setData = collectionInit ? SGSynchronizedNativeMethod(collection, @"_setSynchronizedData:forCaptureOutput:",
            @encode(void), 2, pair, &nativeImage, &reason) : NULL;
        if (!setData || !SGSynchronizedNativeMethod(collection, @"dealloc", @encode(void), 0, NULL, &nativeImage, &reason)) {
            firstFailure = reason;
            return;
        }
        SGSynchronizedCollectionClass = collection;
        SGSynchronizedCollectionInit = (SGSynchronizedObjectInitializer)method_getImplementation(collectionInit);
        SGSynchronizedSetData = (void (*)(id, SEL, id, id))method_getImplementation(setData);
        SGSynchronizedCollectionImage = nativeImage;
    });
    if (failure) *failure = firstFailure;
    return SGSynchronizedCollectionImage != NULL;
}

BOOL SGPrepareSynchronizedObjects(NSString **failure) {
    if (!SGPrepareSynchronizedCollection(failure)) return NO;
    static dispatch_once_t once;
    static NSString *firstFailure;
    dispatch_once(&once, ^{
        Class sample = NSClassFromString(@"AVCaptureSynchronizedSampleBufferData");
        Class metadata = NSClassFromString(@"AVCaptureSynchronizedMetadataObjectData");
        Class data = NSClassFromString(@"AVCaptureSynchronizedData");
        if (!sample || !metadata || !data) {
            firstFailure = @"Required synchronized capture data classes are missing";
            return;
        }
        const char *object[] = {@encode(id)};
        const char *sampleArguments[] = {@encode(CMSampleBufferRef), @encode(BOOL)};
        const char *time[] = {@encode(CMTime)};
        NSString *reason;
        const void *nativeImage = SGSynchronizedCollectionImage;
        Method sampleInit, metadataInit, setTime;
        if (!(sampleInit = SGSynchronizedNativeMethod(sample, @"_initWithSampleBuffer:sampleBufferWasDropped:", @encode(id), 2, sampleArguments, &nativeImage, &reason)) ||
            !(metadataInit = SGSynchronizedNativeMethod(metadata, @"_initWithMetadataObjects:", @encode(id), 1, object, &nativeImage, &reason)) ||
            !SGSynchronizedNativeMethod(data, @"_initWithTimestamp:", @encode(id), 1, time, &nativeImage, &reason) ||
            !(setTime = SGSynchronizedNativeMethod(data, @"setAdjustedTimestamp:", @encode(void), 1, time, &nativeImage, &reason)) ||
            !SGSynchronizedNativeMethod(data, @"timestamp", @encode(CMTime), 0, NULL, &nativeImage, &reason) ||
            !SGSynchronizedNativeMethod(sample, @"dealloc", @encode(void), 0, NULL, &nativeImage, &reason) ||
            !SGSynchronizedNativeMethod(metadata, @"dealloc", @encode(void), 0, NULL, &nativeImage, &reason)) {
            firstFailure = reason;
            return;
        }
        SGSynchronizedSampleClass = sample;
        SGSynchronizedMetadataClass = metadata;
        SGSynchronizedMetadataInit = (SGSynchronizedObjectInitializer)method_getImplementation(metadataInit);
        SGSynchronizedSampleInit = (SGSynchronizedSampleInitializer)method_getImplementation(sampleInit);
        SGSynchronizedSetAdjustedTimestamp = (void (*)(id, SEL, CMTime))method_getImplementation(setTime);
        SGSynchronizedObjectsReady = YES;
    });
    if (failure) *failure = firstFailure;
    return SGSynchronizedObjectsReady;
}

BOOL SGPrepareDroppedCalibration(void) {
    if (!SGSynchronizedObjectsReady) return NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = NSClassFromString(@"AVCaptureSynchronizedCameraCalibrationData");
        if (!cls || class_getSuperclass(cls) != AVCaptureSynchronizedData.class) return;
        const void *image = SGSynchronizedCollectionImage;
        const char *args[] = {@encode(id), @encode(CMTime), @encode(BOOL), @encode(NSInteger)};
        Method initializer = SGSynchronizedNativeMethod(cls,
            @"_initWithCameraCalibrationData:timestamp:cameraCalibrationDataWasDropped:droppedReason:",
            @encode(id), 4, args, &image, NULL);
        if (!initializer || class_getInstanceMethod(class_getSuperclass(cls), method_getName(initializer)) == initializer ||
            !SGSynchronizedNativeMethod(cls, @"cameraCalibrationData", @encode(id), 0, NULL, &image, NULL) ||
            !SGSynchronizedNativeMethod(cls, @"cameraCalibrationDataWasDropped", @encode(BOOL), 0, NULL, &image, NULL)) return;
        SGCalibrationClass = cls;
        SGCalibrationSelector = method_getName(initializer);
        SGCalibrationInit = (SGCalibrationInitializer)method_getImplementation(initializer);
    });
    return SGCalibrationInit != NULL;
}

static Ivar SGInputlessBacking(Class cls) {
    Class base = NSObject.class;
    if (class_getSuperclass(cls) != base ||
        class_getIvarLayout(cls) || class_getWeakIvarLayout(cls) ||
        class_getInstanceMethod(cls, sel_registerName(".cxx_construct")) ||
        class_getInstanceMethod(cls, sel_registerName(".cxx_destruct"))) return NULL;
    for (NSString *name in @[@"init", @"retain", @"release", @"autorelease", @"retainCount",
                              @"_tryRetain", @"_isDeallocating", @"allowsWeakReference", @"retainWeakReference"]) {
        SEL selector = NSSelectorFromString(name);
        if (class_getInstanceMethod(cls, selector) != class_getInstanceMethod(base, selector)) return NULL;
    }
    if (class_getClassMethod(cls, @selector(alloc)) != class_getClassMethod(base, @selector(alloc)) ||
        class_getClassMethod(cls, @selector(allocWithZone:)) != class_getClassMethod(base, @selector(allocWithZone:)))
        return NULL;
    unsigned count = 0;
    Ivar *ivars = class_copyIvarList(cls, &count);
    Ivar backing = count == 1 ? ivars[0] : NULL;
    free(ivars);
    if (!backing || strcmp(ivar_getName(backing), "_internal") ||
        strcmp(ivar_getTypeEncoding(backing), "@\"AVCaptureDataOutputSynchronizerInternal\"")) return NULL;
    return backing;
}

static void SGInputlessDealloc(__unsafe_unretained id receiver, SEL selector) {
    // This subclass initializes only associated state. The native helper was never created.
    struct objc_super context = { receiver, NSObject.class };
    ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&context, selector);
}

BOOL SGPrepareInputlessSynchronizer(Class methodsProvider, SGSynchronizerConnectionsGetter *sessionConnections,
                                    NSString **failure) {
    static dispatch_once_t once;
    static SGSynchronizerConnectionsGetter connections;
    static NSString *firstFailure;
    dispatch_once(&once, ^{
        Class cls = NSClassFromString(@"AVCaptureDataOutputSynchronizer");
        Ivar backing = cls ? SGInputlessBacking(cls) : NULL;
        if (!backing) {
            firstFailure = @"The synchronizer does not have the expected object layout and lifetime methods";
            return;
        }
        const char *object[] = {@encode(id)}, *delegate[] = {@encode(id), @encode(dispatch_queue_t)};
        NSString *reason;
        Method objectInit = SGSynchronizedTypedMethod(NSObject.class, @"init", @encode(id), 0, NULL, &reason);
        Method objectDealloc = objectInit ?
            SGSynchronizedTypedMethod(NSObject.class, @"dealloc", @encode(void), 0, NULL, &reason) : NULL;
        const void *nativeImage = NULL;
        if (!objectDealloc || !SGSynchronizedNativeMethod(cls, @"dealloc", @encode(void), 0, NULL, &nativeImage, &reason)) {
            firstFailure = reason;
            return;
        }
        if (!SGSynchronizedMethodInImage(cls, @"initWithDataOutputs:", @encode(id), 1, object, nativeImage, &reason) ||
            !SGSynchronizedMethodInImage(NSClassFromString(@"AVCaptureOutput"), @"connections", @encode(id), 0, NULL, nativeImage, &reason)) {
            firstFailure = reason;
            return;
        }
        NSArray<NSString *> *names = @[@"dataOutputs", @"setDelegate:queue:", @"delegate", @"delegateCallbackQueue"];
        for (NSString *name in names) {
            BOOL setter = [name isEqual:@"setDelegate:queue:"];
            const char *result = setter ? @encode(void) : ([name isEqual:@"delegateCallbackQueue"] ? @encode(dispatch_queue_t) : @encode(id));
            Method actual = SGSynchronizedMethodInImage(cls, name, result, setter ? 2 : 0, setter ? delegate : NULL, nativeImage, &reason);
            Method provider = class_getInstanceMethod(methodsProvider, NSSelectorFromString(name));
            NSMethodSignature *nativeSignature = actual ? [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(actual)] : nil;
            NSMethodSignature *providerSignature = provider ? [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(provider)] : nil;
            BOOL matches = nativeSignature && providerSignature && nativeSignature.numberOfArguments == providerSignature.numberOfArguments;
            if (matches) {
                const char *left = nativeSignature.methodReturnType, *right = providerSignature.methodReturnType;
                matches = !strcmp(left, right) || (left[0] == '@' && left[1] != '?' && right[0] == '@' && right[1] != '?');
            }
            for (NSUInteger i = 0; matches && i < nativeSignature.numberOfArguments; i++) {
                const char *left = [nativeSignature getArgumentTypeAtIndex:i], *right = [providerSignature getArgumentTypeAtIndex:i];
                if (left[0] == '@' && left[1] != '?' && right[0] == '@' && right[1] != '?') continue;
                matches = !strcmp(left, right);
            }
            if (!matches) {
                firstFailure = reason ?: [NSString stringWithFormat:@"The input-less synchronizer provider does not match -%@", name];
                return;
            }
        }
        Class subclass = objc_allocateClassPair(cls, "SGInputlessCaptureSynchronizer", 0);
        if (!subclass) {
            firstFailure = @"The input-less synchronizer class could not be created";
            return;
        }
        for (NSString *name in names) {
            SEL selector = NSSelectorFromString(name);
            Method provider = class_getInstanceMethod(methodsProvider, selector);
            if (!class_addMethod(subclass, selector, method_getImplementation(provider), method_getTypeEncoding(provider))) {
                objc_disposeClassPair(subclass);
                firstFailure = @"An input-less synchronizer method could not be installed";
                return;
            }
        }
        if (!class_addMethod(subclass, sel_registerName("dealloc"), (IMP)SGInputlessDealloc, method_getTypeEncoding(objectDealloc))) {
            objc_disposeClassPair(subclass);
            firstFailure = @"The input-less synchronizer destructor could not be installed";
            return;
        }
        objc_registerClassPair(subclass);
        SGInputlessSynchronizerClass = subclass;
        SGInputlessSynchronizerInit = (SGSynchronizedEmptyInitializer)method_getImplementation(objectInit);
        SGInputlessSynchronizerBacking = backing;

        // Some graphs expose connections only on outputs. Their snapshots alone
        // cannot establish membership in the committed session during handoff.
        Class session = objc_lookUpClass("AVCaptureSession");
        const char *path = session ? class_getImageName(session) : NULL;
        Method method = path && !strcmp(path, class_getImageName(cls)) ?
            SGSynchronizedMethodInImage(session, @"connections", @encode(id), 0, NULL, nativeImage, NULL) : NULL;
        if (method && method != class_getInstanceMethod(class_getSuperclass(session), method_getName(method)) &&
            !strcmp(method_getTypeEncoding(method), "@16@0:8"))
            connections = (SGSynchronizerConnectionsGetter)method_getImplementation(method);
    });
    *sessionConnections = connections;
    if (failure) *failure = firstFailure;
    return SGInputlessSynchronizerClass != Nil;
}

AVCaptureDataOutputSynchronizer *SGCreateInputlessSynchronizer(AVCaptureDataOutputSynchronizer *receiver) {
    if (!SGInputlessSynchronizerClass || object_getIvar(receiver, SGInputlessSynchronizerBacking)) return nil;
    return SGInputlessSynchronizerInit([SGInputlessSynchronizerClass alloc], @selector(init));
}

AVCaptureSynchronizedSampleBufferData *SGCreateSynchronizedSample(CMSampleBufferRef sample) {
    if (!SGSynchronizedObjectsReady || !sample) return nil;
    // Only pass a fresh buffer. The initializer takes its PTS and retains
    // the buffer, and can remove synchronization attachments.
    return SGSynchronizedSampleInit([SGSynchronizedSampleClass alloc],
        NSSelectorFromString(@"_initWithSampleBuffer:sampleBufferWasDropped:"), sample, NO);
}

AVCaptureSynchronizedMetadataObjectData *SGCreateSynchronizedMetadata(CMTime timestamp) {
    if (!SGSynchronizedObjectsReady) return nil;
    // Empty metadata starts with an invalid time. The public getter then
    // reads the adjusted timestamp supplied by the caller.
    id metadata = SGSynchronizedMetadataInit([SGSynchronizedMetadataClass alloc], NSSelectorFromString(@"_initWithMetadataObjects:"), @[]);
    if (metadata) SGSynchronizedSetAdjustedTimestamp(metadata, NSSelectorFromString(@"setAdjustedTimestamp:"), timestamp);
    return metadata;
}

AVCaptureSynchronizedData *SGCreateDroppedCalibration(CMTime timestamp) {
    // ARKit requires the calibration entry when the output exists, even for a missing measurement.
    return SGCalibrationInit ? SGCalibrationInit([SGCalibrationClass alloc], SGCalibrationSelector, nil, timestamp, YES, 0) : nil;
}

AVCaptureSynchronizedDataCollection *SGCreateSynchronizedCollection(NSArray<AVCaptureOutput *> *possibleOutputs,
    NSArray<AVCaptureOutput *> *outputs, NSArray<AVCaptureSynchronizedData *> *data) {
    if (!SGSynchronizedCollectionImage || outputs.count != data.count || outputs.count > 4) return nil;
    // The native initializer creates the backing; its setter retains each pair
    // and matches outputs by identity.
    id collection = SGSynchronizedCollectionInit([SGSynchronizedCollectionClass alloc], NSSelectorFromString(@"_initWithPossibleDataOutputs:"), possibleOutputs);
    if (!collection) return nil;
    for (NSUInteger i = 0; i < outputs.count; i++)
        SGSynchronizedSetData(collection, NSSelectorFromString(@"_setSynchronizedData:forCaptureOutput:"), data[i], outputs[i]);
    return collection;
}
