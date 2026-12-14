#import "SGCapability.h"
#import "SGFunctionRange.h"
#import <mach-o/loader.h>
#import <objc/runtime.h>

typedef struct {
    const struct mach_header_64 *image;
    Method childInitializer;
    Method delegate;
    Method defaultFactory;
    Method uiKitInitializer;
    SGFunctionRange initializerRange;
} SGDocumentCameraCancellationMethods;

FOUNDATION_EXPORT SGCapability SGDocumentCameraCancellationCapability(Class cls, Class viewController,
    Method (*lookup)(Class, SEL), SGDocumentCameraCancellationMethods *methods);
FOUNDATION_EXPORT SGCapability SGDocumentCameraPageCapability(Class cls, Method (*lookup)(Class, SEL),
    const struct mach_header_64 **image);
FOUNDATION_EXPORT SGCapability SGDocumentCameraSaveCapability(Class cls, Method (*lookup)(Class, SEL));
FOUNDATION_EXPORT Method SGDocumentCameraInFlightDelegate(Class cls, const struct mach_header_64 **image);
FOUNDATION_EXPORT BOOL SGDocumentEmptyServiceUsesUIKit(Class service, const struct mach_header_64 *image,
                                                       SGFunctionRange range, Class extension);

FOUNDATION_EXPORT const struct mach_header_64 *SGDocumentImplementationImage(IMP implementation);
FOUNDATION_EXPORT BOOL SGDocumentClassFromProvider(Class cls, const char *provider);
FOUNDATION_EXPORT const struct mach_header_64 *SGDocumentUIKitLifecycleImage(Method method,
    Method (*lookup)(Class, SEL), IMP *implementation);
FOUNDATION_EXPORT SGCapability SGDocumentMethodCapability(Class cls, SEL selector, const char *encoding,
    const struct mach_header_64 *image, Method (*lookup)(Class, SEL), Method *resolved);
