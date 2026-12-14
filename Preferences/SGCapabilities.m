#import "SGCapabilities.h"
#import "SGCapabilityProbe.h"
#import "../Shared/SGAbsoluteAltitudeSupport.h"
#import "../Shared/SGDeviceReadingSupport.h"
#import "../Shared/SGDirectPressureSupport.h"
#import "../Shared/SGPhoneMotionSupport.h"
#import "../Shared/SGScreenCaptureSupport.h"
#import <dlfcn.h>
#import <objc/runtime.h>
#include <errno.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static const char SGCoreMotionPath[] = "/System/Library/Frameworks/CoreMotion.framework/CoreMotion";

// Settings calls these on its main thread. Keep successfully loaded images for
// this process, but retry an unresolved lookup the next time the page opens.
SGCapability SGSystemFramework(void **image, const char *path) {
    if (!*image) *image = dlopen(path, RTLD_LAZY | RTLD_LOCAL);
    if (*image) return SGCapabilityPresent;
    bool (*containsPath)(const char *) = dlsym(RTLD_DEFAULT, "_dyld_shared_cache_contains_path");
    struct stat info;
    if (containsPath && !containsPath(path) && stat(path, &info) == -1 && errno == ENOENT)
        return SGCapabilityAbsent;
    return SGCapabilityUnconfirmed;
}

static SGCapability SGLoadCoreMotion(void) {
    static void *image;
    return SGSystemFramework(&image, SGCoreMotionPath);
}

Method SGDeclaredMethod(Class cls, SEL selector) {
    // Inspect metadata without sending a message or triggering dynamic method
    // resolution for an absent selector.
    for (; cls; cls = class_getSuperclass(cls)) {
        unsigned int count;
        Method *methods = class_copyMethodList(cls, &count);
        Method method = NULL;
        for (unsigned int i = 0; i < count; i++) {
            if (method_getName(methods[i]) == selector) {
                method = methods[i];
                break;
            }
        }
        free(methods);
        if (method) return method;
    }
    return NULL;
}

const char *SGMethodImagePath(Method method) {
    if (!method) return NULL;
    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image;
    return dladdr(address, &image) ? image.dli_fname : NULL;
}

static BOOL SGMethodFromFramework(Method method, const char *path) {
    const char *owner = SGMethodImagePath(method);
    return owner && !strcmp(owner, path);
}

BOOL SGMethodHasSignature(Method method, const char *result, NSUInteger count,
                                 const char *const *arguments, BOOL allowTypedObjects) {
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (signature.numberOfArguments != count + 2 || strcmp(signature.methodReturnType, result) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    for (NSUInteger i = 0; i < count; i++) {
        const char *actual = [signature getArgumentTypeAtIndex:i + 2];
        if (allowTypedObjects && !strcmp(arguments[i], @encode(id)) && actual[0] == '@' && actual[1] != '?') continue;
        if (strcmp(actual, arguments[i])) return NO;
    }
    return YES;
}

SGCapability SGSystemMethodCapability(Class cls, const char *path, const char *name,
                                             const char *result, NSUInteger count, const char *const *arguments) {
    Method method = SGDeclaredMethod(cls, sel_registerName(name));
    if (!method) return SGCapabilityAbsent;
    // Another plugin may have replaced this IMP in Settings only.
    if (!SGMethodFromFramework(method, path)) return SGCapabilityUnconfirmed;
    return SGMethodHasSignature(method, result, count, arguments, YES) ? SGCapabilityPresent : SGCapabilityIncompatible;
}

SGCapability SGReadStoreRecommendationCapability(void) {
    static void *image;
    const char *path = "/System/Library/Frameworks/StoreKit.framework/StoreKit";
    SGCapability framework = SGSystemFramework(&image, path);
    if (framework != SGCapabilityPresent) return framework;
    Class overlay = objc_lookUpClass("SKOverlay");
    if (!overlay) return SGCapabilityAbsent;
    const char *owner = class_getImageName(overlay);
    if (!owner || strcmp(owner, path)) return SGCapabilityUnconfirmed;
    const char *object[] = {@encode(id)};
    // The system service that handles card taps runs outside Settings.
    return MIN(SGSystemMethodCapability(overlay, path, "initWithConfiguration:", @encode(id), 1, object),
               SGSystemMethodCapability(overlay, path, "presentInScene:", @encode(void), 1, object));
}

SGCapability SGReadLimitedPhotosCapability(void) {
    static void *image;
    const char *path = "/System/Library/Frameworks/Photos.framework/Photos";
    SGCapability framework = SGSystemFramework(&image, path);
    if (framework != SGCapabilityPresent) return framework;
    Class library = objc_lookUpClass("PHPhotoLibrary");
    if (!library) return SGCapabilityAbsent;
    const char *owner = class_getImageName(library);
    if (!owner || strcmp(owner, path)) return SGCapabilityUnconfirmed;
    Class metaclass = object_getClass(library);
    const char *status[] = {@encode(NSInteger)};
    const char *request[] = {@encode(NSInteger), "@?"};
    return MIN(SGSystemMethodCapability(metaclass, path, "authorizationStatusForAccessLevel:", @encode(NSInteger), 1, status),
               SGSystemMethodCapability(metaclass, path, "requestAuthorizationForAccessLevel:handler:", @encode(void), 2, request));
}

SGScreenCaptureMicrophoneCapabilities SGReadScreenCaptureMicrophoneCapabilities(void) {
    static void *image;
    const char *path = SGScreenCaptureImage;
    SGCapability framework = SGSystemFramework(&image, path);
    if (framework != SGCapabilityPresent)
        return (SGScreenCaptureMicrophoneCapabilities){framework, framework, framework, NO};
    Class configuration = objc_lookUpClass("SCStreamConfiguration");
    Class stream = objc_lookUpClass("SCStream");
    Class filter = objc_lookUpClass("SCContentFilter");
    const char *configurationOwner = configuration ? class_getImageName(configuration) : NULL;
    const char *streamOwner = stream ? class_getImageName(stream) : NULL;
    const char *filterOwner = filter ? class_getImageName(filter) : NULL;
    const char *setting[] = {@encode(BOOL)};
    const char *add[] = {@encode(id), @encode(NSInteger), @encode(dispatch_queue_t), "^@"};
    const char *remove[] = {@encode(id), @encode(NSInteger), "^@"};
    const char *update[] = {@encode(id), "@?"};
    SGCapability config = MIN(SGSystemMethodCapability(configuration, path, "captureMicrophone", @encode(BOOL), 0, NULL),
                              SGSystemMethodCapability(configuration, path, "setCaptureMicrophone:", @encode(void), 1, setting));
    SGCapability output = MIN(SGSystemMethodCapability(stream, path, "addStreamOutput:type:sampleHandlerQueue:error:", @encode(BOOL), 4, add),
                              SGSystemMethodCapability(stream, path, "removeStreamOutput:type:error:", @encode(BOOL), 3, remove));
    SGCapability updates = MIN(config, SGSystemMethodCapability(stream, path, "updateConfiguration:completionHandler:", @encode(void), 2, update));
    if (configuration && (!configurationOwner || strcmp(configurationOwner, path))) config = updates = SGCapabilityUnconfirmed;
    if (stream && (!streamOwner || strcmp(streamOwner, path))) output = updates = SGCapabilityUnconfirmed;
    SGCapability pickerMicrophone = filter && (!filterOwner || strcmp(filterOwner, path)) ? SGCapabilityUnconfirmed :
        SGSystemMethodCapability(filter, path, "isMicrophoneEnabled", @encode(BOOL), 0, NULL);
    output = MIN(output, MAX(config, pickerMicrophone));
    SGScreenCaptureSupport support;
    SGReadScreenCaptureSupport(&support);
    return (SGScreenCaptureMicrophoneCapabilities){config, output, updates, support.fileOutputs};
}

static SGCapability SGUIKitReadingMethod(Class cls, SEL selector, const char *result, NSUInteger count,
                                          const char *const *arguments) {
    if (!cls) return SGCapabilityUnconfirmed;
    Method method = SGDeclaredMethod(cls, selector);
    if (!method) return SGCapabilityAbsent;
    const char *owner = SGMethodImagePath(method);
    if (!owner || (strcmp(owner, "/System/Library/Frameworks/UIKit.framework/UIKit") &&
        strcmp(owner, "/System/Library/PrivateFrameworks/UIKitCore.framework/UIKitCore"))) return SGCapabilityUnconfirmed;
    return SGMethodHasSignature(method, result, count, arguments, NO) ? SGCapabilityPresent : SGCapabilityIncompatible;
}

static SGCapability SGProcessInfoReadingMethod(Class cls, SEL selector, const char *result, NSUInteger count,
                                                const char *const *arguments) {
    if (!cls) return SGCapabilityUnconfirmed;
    Method method = SGDeclaredMethod(cls, selector);
    if (!method) return SGCapabilityAbsent;
    if (!SGMethodFromFramework(method, "/System/Library/Frameworks/Foundation.framework/Foundation"))
        return SGCapabilityUnconfirmed;
    return SGMethodHasSignature(method, result, count, arguments, NO) ? SGCapabilityPresent : SGCapabilityIncompatible;
}

NSDictionary<NSString *, NSNumber *> *SGReadDeviceCapabilities(void) {
    Class device = objc_lookUpClass("UIDevice");
    Class process = object_getClass(NSProcessInfo.processInfo);
    SGCapability thermal = SGDeviceReadingCapability(process, SGDeviceReadingThermal, SGProcessInfoReadingMethod);
    // Some camera pressure readings also use the heat setting. The process
    // getter alone cannot decide whether to disable it.
    if (thermal != SGCapabilityPresent) thermal = SGCapabilityUnconfirmed;
    return @{
        @"battery": @(SGDeviceReadingCapability(device, SGDeviceReadingBattery, SGUIKitReadingMethod)),
        @"brightness": @(SGDeviceReadingCapability(objc_lookUpClass("UIScreen"), SGDeviceReadingBrightness, SGUIKitReadingMethod)),
        @"proximity": @(SGDeviceReadingCapability(device, SGDeviceReadingProximity, SGUIKitReadingMethod)),
        @"orientation": @(SGDeviceReadingCapability(device, SGDeviceReadingOrientation, SGUIKitReadingMethod)),
        @"thermal": @(thermal),
        @"lowPower": @(SGDeviceReadingCapability(process, SGDeviceReadingLowPower, SGProcessInfoReadingMethod))
    };
}

SGCapability SGResearchCapability(void) {
    static const char path[] = "/System/Library/Frameworks/SensorKit.framework/SensorKit";
    static void *image;
    SGCapability framework = SGSystemFramework(&image, path);
    if (framework != SGCapabilityPresent) return framework;
    Class reader = objc_lookUpClass("SRSensorReader");
    // A framework that loads without this ObjC class might expose a separate
    // interface. Leave that case distinct from an absent framework.
    if (!reader) return SGCapabilityUnconfirmed;
    // The check app and the research hook use the public ambient-light sensor
    // identifier. A reader class by itself is insufficient to make that
    // setting usable on a framework that exposes other SensorKit readers only.
    const CFStringRef *ambientSensor = dlsym(image, "SRSensorAmbientLightSensor");
    if (!ambientSensor || !*ambientSensor) return SGCapabilityAbsent;
    if (CFGetTypeID(*ambientSensor) != CFStringGetTypeID()) return SGCapabilityIncompatible;
    const char *request[] = {@encode(id)};
    SGCapability methods[] = {
        SGSystemMethodCapability(reader, path, "fetch:", @encode(void), 1, request),
        SGSystemMethodCapability(reader, path, "startRecording", @encode(void), 0, NULL),
        SGSystemMethodCapability(reader, path, "fetchDevices", @encode(void), 0, NULL),
    };
    SGCapability outcome = SGCapabilityAbsent;
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(*methods); i++)
        outcome = MAX(outcome, methods[i]);
    return outcome;
}

static SGCapability SGAltitudeStreamCapability(Class altimeter, const char *startName, const char *stopName) {
    const char *handler[] = {@encode(id), "@?"};
    SGCapability start = SGSystemMethodCapability(altimeter, SGCoreMotionPath, startName, @encode(void), 2, handler);
    if (start != SGCapabilityPresent) return start;
    SGCapability stop = SGSystemMethodCapability(altimeter, SGCoreMotionPath, stopName, @encode(void), 0, NULL);
    return MAX(stop, SGCapabilityIncompatible);
}

static SGCapability SGRelativeAltitudeCapability(Class altimeter) {
    SGCapability stream = SGAltitudeStreamCapability(altimeter, "startRelativeAltitudeUpdatesToQueue:withHandler:",
        "stopRelativeAltitudeUpdates");
    if (stream != SGCapabilityPresent) return stream;
    Class sample = objc_lookUpClass("CMAltitudeData");
    SGCapability altitude = SGSystemMethodCapability(sample, SGCoreMotionPath, "relativeAltitude", @encode(id), 0, NULL);
    SGCapability pressure = SGSystemMethodCapability(sample, SGCoreMotionPath, "pressure", @encode(id), 0, NULL);
    SGCapability timestamp = SGSystemMethodCapability(sample, SGCoreMotionPath, "timestamp", @encode(NSTimeInterval), 0, NULL);
    return MAX(MIN(altitude, MIN(pressure, timestamp)), SGCapabilityIncompatible);
}

static SGCapability SGAbsoluteAltitudeCapability(Class altimeter) {
    SGCapability stream = SGAltitudeStreamCapability(altimeter, "startAbsoluteAltitudeUpdatesToQueue:withHandler:",
        "stopAbsoluteAltitudeUpdates");
    if (stream != SGCapabilityPresent) return stream;
    return SGAbsoluteAltitudeSampleCapability(objc_lookUpClass("CMAbsoluteAltitudeData"),
        objc_lookUpClass("CMLogItem"), SGDeclaredMethod, NULL);
}

SGAltitudeCapabilities SGReadAltitudeCapabilities(void) {
    SGCapability framework = SGLoadCoreMotion();
    if (framework != SGCapabilityPresent)
        return (SGAltitudeCapabilities){framework, framework, framework, framework};
    Class altimeter = objc_lookUpClass("CMAltimeter");
    SGCapability relative = SGRelativeAltitudeCapability(altimeter);
    SGCapability direct = SGDirectPressureCapability(SGDeclaredMethod);
    return (SGAltitudeCapabilities){relative, MAX(relative, direct), direct, SGAbsoluteAltitudeCapability(altimeter)};
}

SGRecorderHistoryCapabilities SGReadRecorderHistoryCapabilities(void) {
    SGCapability framework = SGLoadCoreMotion();
    if (framework != SGCapabilityPresent)
        return (SGRecorderHistoryCapabilities){.record = framework, .query = framework, .list = framework, .factory = framework};
    return SGInspectRecorderHistory(objc_lookUpClass("CMSensorRecorder"), SGDeclaredMethod, NULL);
}

static BOOL SGCoreMotionMethodMatches(Class cls, SEL selector, const char *result, NSUInteger count,
                                      const char *const *arguments) {
    Method method = SGDeclaredMethod(cls, selector);
    return SGMethodFromFramework(method, SGCoreMotionPath) && SGMethodHasSignature(method, result, count, arguments, NO);
}

SGCapability SGReadMotionCapability(void) {
    if (SGLoadCoreMotion() == SGCapabilityPresent) {
        Class manager = objc_lookUpClass("CMMotionManager");
        // These direct readers use the configured orientation. Fixed rotation
        // rate is zero regardless of the angles selected here.
        if (SGPhoneMotionLifecycleMatches(manager, SGPhoneMotionFusion, SGCoreMotionMethodMatches) ||
            SGPhoneMotionLifecycleMatches(manager, SGPhoneMotionAcceleration, SGCoreMotionMethodMatches) ||
            SGPhoneMotionLifecycleMatches(manager, SGPhoneMotionMagnetometer, SGCoreMotionMethodMatches)) return SGCapabilityPresent;
    }
    // Legacy UIKit motion, web content and AR camera pose are independent.
    return SGCapabilityUnconfirmed;
}
