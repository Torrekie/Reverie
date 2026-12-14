#import "SGCapability.h"
#import <dlfcn.h>
#import <mach-o/loader.h>
#import <objc/runtime.h>
#include <stddef.h>

// Each fixed-pose hook is also required by the read-only capability check.
// Public ARKit declarations supply vector element types omitted from the encodings.
#define SG_AR_POSE_HOOKS(M) \
    M(camera, "transform", "{?=[4]}16@0:8", SGARCameraTransform) \
    M(camera, "eulerAngles", "16@0:8", SGARCameraEuler) \
    M(camera, "viewMatrixForOrientation:", "{?=[4]}24@0:8q16", SGARCameraView) \
    M(camera, "projectPoint:orientation:viewportSize:", "{CGPoint=dd}56@0:816q32{CGSize=dd}40", SGARCameraProject) \
    M(camera, "unprojectPoint:ontoPlaneWithTransform:orientation:viewportSize:", \
      "120@0:8{CGPoint=dd}16{?=[4]}32q96{CGSize=dd}104", SGARCameraUnproject) \
    M(camera, "copyWithZone:", "@24@0:8^{_NSZone=}16", SGARCameraCopy) \
    M(camera, "encodeWithCoder:", "v24@0:8@16", SGARCameraEncode) \
    M(camera, "_description:", "@20@0:8B16", SGARCameraDescribe)

BOOL SGARMethodMatches(Method method, const char *result, NSUInteger count, const char **arguments);
BOOL SGARMethodImage(Method method, Dl_info *info);
BOOL SGARSystemImagePath(const char *path);
const void *SGARSystemMethodImage(Method method);

typedef Method (*SGARMethodLookup)(Class, SEL);
typedef struct {
    ptrdiff_t transform, exposureDuration, exposureOffset;
} SGARCameraCopyLayout;

typedef struct {
    const void *image;
    SGARCameraCopyLayout copyLayout;
    Method transformSetter;
} SGARFixedPoseMethods;

typedef struct SGARCaptureMethods {
    Class receiverClass;
    Ivar ownerSession, receiverSession, sensors;
    Ivar device, video, calibration, synchronizer;
    id (*ownerCaptureSession)(id, SEL);
    id (*receiverCaptureSession)(id, SEL);
    NSArray *(*receiverOutputs)(id, SEL);
} SGARCaptureMethods;

SGARCameraCopyLayout SGARReadCameraCopyLayout(Class camera, SGARMethodLookup lookup);
SGCapability SGARFixedPoseCapability(Class frame, Class camera, SGARMethodLookup lookup, SGARFixedPoseMethods *methods);
SGCapability SGARCaptureSessionCapability(Class owner, Class receiver, SGARMethodLookup lookup, SGARCaptureMethods *resolved);
SGCapability SGARFrameImageCapability(Class frame, SGARMethodLookup lookup);
