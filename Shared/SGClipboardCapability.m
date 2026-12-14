#import "SGClipboardCapability.h"
#import <CoreFoundation/CoreFoundation.h>
#import <TargetConditionals.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static const char SGClipboardFrameworkPath[] = "/System/Library/PrivateFrameworks/Pasteboard.framework/Pasteboard";
BOOL SGClipboardSystemImagePath(const char *path, const char *installName) {
    if (!path) return NO;
    if (!strcmp(path, installName)) return YES;
#if TARGET_OS_SIMULATOR
    // A registered simulator profile may share its RuntimeRoot by symlink;
    // dyld can report the resolved library path rather than the profile path.
    NSString *root = NSProcessInfo.processInfo.environment[@"SIMULATOR_ROOT"];
    if (!root.isAbsolutePath) return NO;
    NSString *expected = [root stringByAppendingPathComponent:@(installName)];
    return [expected.stringByResolvingSymlinksInPath isEqualToString:@(path).stringByResolvingSymlinksInPath];
#else
    return NO;
#endif
}

static atomic_bool SGClipboardReadBoundaryConfirmed;
static const struct {
    const char *selectorName;
    const char *encoding;
    const char *extendedEncoding;
    SGClipboardRepresentationForm form;
} SGClipboardRepresentationMethods[] = {
    {
        "requestItemFromPasteboardWithName:UUID:authenticationMessage:itemIndex:typeIdentifier:completionBlock:",
        "v64@0:8@16@24@32Q40@48@?56",
        "v64@0:8@\"NSString\"16@\"NSUUID\"24@\"BKSHIDEventAuthenticationMessage\"32Q40@\"NSString\"48"
            "@?<v@?@\"NSData\"@\"PBSecurityScopedURLWrapper\"@\"NSError\">56",
        SGClipboardRepresentationWithoutDataOwner
    },
    {
        "requestItemFromPasteboardWithName:UUID:authenticationMessage:itemIndex:typeIdentifier:dataOwner:completionBlock:",
        "v72@0:8@16@24@32Q40@48q56@?64",
        "v72@0:8@\"NSString\"16@\"NSUUID\"24@\"BKSHIDEventAuthenticationMessage\"32Q40@\"NSString\"48q56"
            "@?<v@?@\"NSData\"@\"PBSecurityScopedURLWrapper\"@\"NSError\">64",
        SGClipboardRepresentationWithDataOwner
    },
    {
        "requestItemFromPasteboardWithName:UUID:itemIndex:typeIdentifier:completionBlock:",
        "v56@0:8@16@24Q32@40@?48",
        "v56@0:8@\"NSString\"16@\"NSUUID\"24Q32@\"NSString\"40"
            "@?<v@?@\"NSData\"@\"PBSecurityScopedURLWrapper\"@\"NSError\">48",
        SGClipboardRepresentationWithoutAuthentication
    },
};

SGClipboardRepresentationForm SGClipboardRepresentationFormForMethod(Method method) {
    if (!method) return SGClipboardRepresentationUnsupported;
    Class server = objc_lookUpClass("PBServerConnection");
    const char *owner = server ? class_getImageName(server) : NULL;
    if (!SGClipboardSystemImagePath(owner, SGClipboardFrameworkPath)) return SGClipboardRepresentationUnsupported;
    SEL selector = method_getName(method);
    if (method != class_getInstanceMethod(server, selector) ||
        method == class_getInstanceMethod(class_getSuperclass(server), selector)) return SGClipboardRepresentationUnsupported;
    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info info = {0};
    if (!dladdr(address, &info) || !info.dli_fname || strcmp(info.dli_fname, owner))
        return SGClipboardRepresentationUnsupported;

    // Apple's objc4 SPI exposes the complete XPC block type without reading
    // protocol storage. The method's basic @? encoding cannot establish it.
    typedef const char *(*ExtendedTypes)(Protocol *, SEL, BOOL, BOOL);
    ExtendedTypes extendedTypes = (ExtendedTypes)dlsym(RTLD_DEFAULT, "_protocol_getMethodTypeEncoding");
    const void *runtimeAddress = (const void *)extendedTypes;
#if __has_feature(ptrauth_calls)
    runtimeAddress = ptrauth_strip(runtimeAddress, ptrauth_key_function_pointer);
#endif
    Dl_info runtime = {0};
    if (!runtimeAddress || !dladdr(runtimeAddress, &runtime) ||
        !SGClipboardSystemImagePath(runtime.dli_fname, "/usr/lib/libobjc.A.dylib"))
        return SGClipboardRepresentationUnsupported;
    Protocol *protocol = objc_getProtocol("PBClientToServerProtocol");
    if (!protocol) return SGClipboardRepresentationUnsupported;
    for (size_t i = 0; i < sizeof(SGClipboardRepresentationMethods) / sizeof(SGClipboardRepresentationMethods[0]); i++) {
        if (selector != sel_registerName(SGClipboardRepresentationMethods[i].selectorName) ||
            strcmp(method_getTypeEncoding(method), SGClipboardRepresentationMethods[i].encoding)) continue;
        const char *extended = extendedTypes(protocol, selector, YES, YES);
        if (!extended || strcmp(extended, SGClipboardRepresentationMethods[i].extendedEncoding))
            return SGClipboardRepresentationUnsupported;
        // Preserve the original-method evidence after Reverie replaces its IMP.
        atomic_store(&SGClipboardReadBoundaryConfirmed, YES);
        return SGClipboardRepresentationMethods[i].form;
    }
    return SGClipboardRepresentationUnsupported;
}

static BOOL SGClipboardHasAutomaticReadBoundary(void) {
    if (atomic_load(&SGClipboardReadBoundaryConfirmed)) return YES;
    Class server = objc_lookUpClass("PBServerConnection");
    if (!server) {
        static dispatch_once_t once;
        // Settings inspect this metadata before any pasteboard has been read.
        dispatch_once(&once, ^{ dlopen(SGClipboardFrameworkPath, RTLD_LAZY | RTLD_LOCAL); });
        server = objc_lookUpClass("PBServerConnection");
    }
    for (size_t i = 0; i < sizeof(SGClipboardRepresentationMethods) / sizeof(SGClipboardRepresentationMethods[0]); i++) {
        Method method = class_getInstanceMethod(server, sel_registerName(SGClipboardRepresentationMethods[i].selectorName));
        if (SGClipboardRepresentationFormForMethod(method) != SGClipboardRepresentationUnsupported) return YES;
    }
    return NO;
}

static BOOL SGClipboardUIKitPath(const char *path) {
    return SGClipboardSystemImagePath(path, "/System/Library/Frameworks/UIKit.framework/UIKit") ||
        SGClipboardSystemImagePath(path, "/System/Library/PrivateFrameworks/UIKitCore.framework/UIKitCore");
}

static const void *SGClipboardPasteControlMethod(Class cls, const char *name, const char *encoding) {
    SEL selector = sel_registerName(name);
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method == class_getInstanceMethod(class_getSuperclass(cls), selector) ||
        strcmp(method_getTypeEncoding(method), encoding)) return NULL;
    const void *implementation = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    implementation = ptrauth_strip(implementation, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    return dladdr(implementation, &image) && SGClipboardUIKitPath(image.dli_fname) ? image.dli_fbase : NULL;
}

static BOOL SGClipboardHasSystemPasteControl(void) {
    Class control = objc_lookUpClass("UIPasteControl"), parent = objc_lookUpClass("UIControl");
    Class configuration = objc_lookUpClass("UIPasteControlConfiguration");
    if (!control || !parent || !configuration || class_getSuperclass(control) != parent ||
        !SGClipboardUIKitPath(class_getImageName(control)) ||
        !SGClipboardUIKitPath(class_getImageName(parent)) ||
        !SGClipboardUIKitPath(class_getImageName(configuration))) return NO;

    const struct { const char *name, *encoding; } methods[] = {
        {"initWithConfiguration:", "@24@0:8@16"},
        {"configuration", "@16@0:8"},
        {"target", "@16@0:8"},
        {"setTarget:", "v24@0:8@16"},
    };
    const void *image = NULL;
    for (size_t i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
        const void *owner = SGClipboardPasteControlMethod(control, methods[i].name, methods[i].encoding);
        if (!owner || (image && owner != image)) return NO;
        image = owner;
    }
    return YES;
}

NSString *SGClipboardChangeNotificationName(void) {
    if (!SGClipboardHasAutomaticReadBoundary()) return nil;
    static dispatch_once_t once;
    static NSString *name;
    dispatch_once(&once, ^{
        void *framework = dlopen(SGClipboardFrameworkPath, RTLD_LAZY | RTLD_LOCAL);
        CFStringRef const *exported = framework ? dlsym(framework, "PBPasteboardChangedNotifyNotification") : NULL;
        Dl_info symbol = {0}, constant = {0};
        if (!exported || !dladdr(exported, &symbol) ||
            !SGClipboardSystemImagePath(symbol.dli_fname, SGClipboardFrameworkPath)) return;
        // The native export is an NSString/CFConstantString reference. Confirm
        // the Darwin event itself before registering any observer.
        CFStringRef value = *exported;
        if (!value || !dladdr(value, &constant) || constant.dli_fbase != symbol.dli_fbase ||
            CFGetTypeID(value) != CFStringGetTypeID() ||
            !CFEqual(value, CFSTR("com.apple.pasteboard.notify.changed"))) return;
        name = [(__bridge NSString *)value copy];
    });
    return name;
}

SGClipboardRuntimeFacts SGReadClipboardRuntimeFacts(void) {
    SGClipboardRuntimeFacts facts = {.changeNotifications = SGClipboardChangeNotificationName() != nil,
        .automaticReadBoundary = SGClipboardHasAutomaticReadBoundary()};
#if SG_CLIPBOARD_PRESENTER
    facts.presenterProtocolBuilt = YES;
#endif
    // Recheck loaded UIKit so its full contract can supersede version inference.
    facts.systemPasteControl = SGClipboardHasSystemPasteControl();
    facts.confirmationFromSystemVersion = !facts.systemPasteControl;
    if (facts.systemPasteControl) {
        facts.capability = SGClipboardCapabilitySystemManaged;
    } else {
        // Apple introduced programmatic paste permission in iOS 16 (WWDC22
        // session 10068). This inference covers native confirmation only.
        NSOperatingSystemVersion version = NSProcessInfo.processInfo.operatingSystemVersion;
        facts.capability = version.majorVersion >= 16 ? SGClipboardCapabilitySystemManaged : SGClipboardCapabilityLegacy;
    }
    return facts;
}

SGClipboardCapability SGReadClipboardCapability(void) {
    return SGReadClipboardRuntimeFacts().capability;
}

BOOL SGSupportsAutomaticClipboardBlocking(void) {
    SGClipboardRuntimeFacts facts = SGReadClipboardRuntimeFacts();
    return facts.capability == SGClipboardCapabilityLegacy && facts.automaticReadBoundary;
}

BOOL SGSupportsClipboardConsentPresentation(void) {
    SGClipboardRuntimeFacts facts = SGReadClipboardRuntimeFacts();
    return facts.capability == SGClipboardCapabilityLegacy && facts.automaticReadBoundary &&
        facts.changeNotifications && facts.presenterProtocolBuilt;
}

BOOL SGClipboardUsesChangeNotifications(void) {
    return SGReadClipboardRuntimeFacts().changeNotifications;
}
