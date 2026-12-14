#import "SGCapabilities.h"
#import "SGCapabilityProbe.h"
#import "../Shared/SGARWorldTrackingSupport.h"
#import "../Shared/SGCaptureGraphSupport.h"
#import "../Shared/SGDocumentCameraSupport.h"
#import "../Shared/SGSystemCameraPickerSupport.h"
#include <string.h>

static const char SGCameraAVFoundationPath[] = "/System/Library/Frameworks/AVFoundation.framework/AVFoundation";
static const char SGCameraAVFCapturePath[] = "/System/Library/PrivateFrameworks/AVFCapture.framework/AVFCapture";

static Method SGCameraInterfaceMethod(Class cls, SEL selector) {
    // An absent selector should still be inspected without asking the class to resolve it.
    return SGDeclaredMethod(cls, selector) ? class_getInstanceMethod(cls, selector) : NULL;
}

static BOOL SGCameraMethodMatches(Class cls, const char *name, const char *result, NSUInteger count,
                                  const char *const *arguments) {
    Method method = SGDeclaredMethod(cls, sel_registerName(name));
    const char *owner = SGMethodImagePath(method);
    if (!owner || (strcmp(owner, SGCameraAVFoundationPath) && strcmp(owner, SGCameraAVFCapturePath))) return NO;
    return SGMethodHasSignature(method, result, count, arguments, YES);
}

static SGCapability SGLoadCameraFramework(void) {
    static void *framework;
    return SGSystemFramework(&framework, SGCameraAVFoundationPath);
}

SGCapability SGReadCameraCapability(void) {
    SGLoadCameraFramework();

    // Modern photo requests can be refused without a capture graph or a
    // matching factory for synthesized photos. Retained reads also stand alone.
    const char *requestArguments[] = {@encode(id), @encode(id)};
    Class output = objc_lookUpClass("AVCapturePhotoOutput");
    if (SGCameraMethodMatches(output, "capturePhotoWithSettings:delegate:", @encode(void), 2, requestArguments))
        return SGCapabilityPresent;

    Class photo = objc_lookUpClass("AVCapturePhoto");
    if (SGCameraMethodMatches(photo, "fileDataRepresentation", @encode(id), 0, NULL) ||
        SGCameraMethodMatches(photo, "metadata", @encode(id), 0, NULL)) return SGCapabilityPresent;

    // The capture graph, system camera UI, AR and web capture have independent
    // gates. A miss here does not establish that the setting has no effect.
    return SGCapabilityUnconfirmed;
}

SGCapability SGReadCaptureGraphCapability(void) {
    SGCapability framework = SGLoadCameraFramework();
    return framework == SGCapabilityPresent ? SGCaptureGraphCapability(SGDeclaredMethod, NULL) : framework;
}

SGCapability SGReadARWorldTrackingCapability(void) {
    static void *arKit;
    SGCapability capability = SGSystemFramework(&arKit, "/System/Library/Frameworks/ARKit.framework/ARKit");
    if (capability != SGCapabilityPresent) return capability;
    if (!objc_lookUpClass("ARWorldTrackingConfiguration")) return SGCapabilityAbsent;
    Class frame = objc_lookUpClass("ARFrame");
    capability = SGARFrameImageCapability(frame, SGDeclaredMethod);
    if (capability != SGCapabilityPresent) return capability;
    capability = SGARFixedPoseCapability(frame, objc_lookUpClass("ARCamera"), SGDeclaredMethod, NULL);
    if (capability != SGCapabilityPresent) return capability;
    return SGARCaptureSessionCapability(objc_lookUpClass("ARParentImageSensor"), objc_lookUpClass("ARImageSensor"),
        SGDeclaredMethod, NULL);
}

SGCameraInterfaceCapabilities SGReadCameraInterfaceCapabilities(void) {
    SGSystemCameraPickerConstruction construction = {.emptyChild = NO};
    SGCapability picker = SGSystemCameraPickerCancellationCapability(objc_lookUpClass("UIImagePickerController"),
        objc_lookUpClass("UINavigationController"), SGCameraInterfaceMethod, NULL, &construction);
    // The other path qualifies the actual completion and allocation in the App's picker.
    if (picker == SGCapabilityPresent && !construction.emptyChild) picker = SGCapabilityUnconfirmed;

    Class scanner = objc_lookUpClass("VNDocumentCameraViewController");
    SGCapability document = SGCapabilityPresent;
    if (!scanner) {
        static void *visionKit;
        document = SGSystemFramework(&visionKit, "/System/Library/Frameworks/VisionKit.framework/VisionKit");
        if (document == SGCapabilityPresent) scanner = objc_lookUpClass("VNDocumentCameraViewController");
    }
    SGDocumentCameraCancellationMethods methods = {0};
    if (document == SGCapabilityPresent)
        document = SGDocumentCameraCancellationCapability(scanner, objc_lookUpClass("UIViewController"),
            SGCameraInterfaceMethod, &methods);
    return (SGCameraInterfaceCapabilities){picker, document, document == SGCapabilityPresent && methods.defaultFactory};
}
