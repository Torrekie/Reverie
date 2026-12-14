#import "SGRuntime.h"
#import "SGFrameworkHooks.h"
#import <objc/runtime.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

// Values from PHPhotoLibrary.h. The access-level selectors are resolved at runtime.
static const NSInteger SGPhotosAuthorized = 3;
static const NSInteger SGPhotosLimited = 4;
static const NSInteger SGPhotosReadWrite = 2;

typedef void (^SGPhotosAuthorizationHandler)(NSInteger);
typedef NSInteger (*SGPhotosAuthorizationStatusIMP)(id, SEL, NSInteger);
typedef void (*SGPhotosRequestAuthorizationIMP)(id, SEL, NSInteger, SGPhotosAuthorizationHandler);

static SGPhotosAuthorizationStatusIMP SGPhotosOriginalAuthorizationStatus;
static SGPhotosRequestAuthorizationIMP SGPhotosOriginalRequestAuthorization;
static atomic_bool SGPhotosReady;

static BOOL SGPhotosMethodMatches(Class cls, SEL selector, const char *encoding) {
    Method method = class_getClassMethod(cls, selector);
    if (!method || strcmp(method_getTypeEncoding(method), encoding)) return NO;
    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info info = {0};
    return dladdr(address, &info) && info.dli_fname && !strcmp(info.dli_fname, SGPhotosImage);
}

static NSInteger SGPhotosReportedStatus(NSInteger status, NSInteger accessLevel) {
    if (status == SGPhotosLimited && accessLevel == SGPhotosReadWrite &&
        atomic_load_explicit(&SGPhotosReady, memory_order_acquire) && SGCurrentMode(@"photos") == SGModeSpoof)
        return SGPhotosAuthorized;
    return status;
}

static NSInteger SGPhotosAuthorizationStatus(id self, SEL selector, NSInteger accessLevel) {
    NSInteger status = SGPhotosOriginalAuthorizationStatus(self, selector, accessLevel);
    return SGPhotosReportedStatus(status, accessLevel);
}

static void SGPhotosRequestAuthorization(id self, SEL selector, NSInteger accessLevel, SGPhotosAuthorizationHandler handler) {
    if (!handler || accessLevel != SGPhotosReadWrite) {
        SGPhotosOriginalRequestAuthorization(self, selector, accessLevel, handler);
        return;
    }
    SGPhotosOriginalRequestAuthorization(self, selector, accessLevel, ^(NSInteger status) {
        handler(SGPhotosReportedStatus(status, accessLevel));
    });
}

void SGInstallPhotosHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class photoLibrary = objc_lookUpClass("PHPhotoLibrary");
        SEL status = sel_registerName("authorizationStatusForAccessLevel:");
        SEL request = sel_registerName("requestAuthorizationForAccessLevel:handler:");
        const char *classImage = photoLibrary ? class_getImageName(photoLibrary) : NULL;
        if (classImage && !strcmp(classImage, SGPhotosImage) &&
            SGPhotosMethodMatches(photoLibrary, status, "q24@0:8q16") &&
            SGPhotosMethodMatches(photoLibrary, request, "v32@0:8q16@?24") &&
            SGInstallClassHook(photoLibrary, status, (IMP)SGPhotosAuthorizationStatus, (IMP *)&SGPhotosOriginalAuthorizationStatus) &&
            SGInstallClassHook(photoLibrary, request, (IMP)SGPhotosRequestAuthorization, (IMP *)&SGPhotosOriginalRequestAuthorization)) {
            // The legacy API already reports Authorized for Limited access.
            atomic_store_explicit(&SGPhotosReady, true, memory_order_release);
            SGRegisterModule(@"photos", @"installed", @[@"PHPhotoLibrary authorizationStatusForAccessLevel:",
                                                        @"PHPhotoLibrary requestAuthorizationForAccessLevel:handler:"]);
        } else {
            SGRegisterModule(@"photos", @"unavailable", @[]);
        }
    });
}
