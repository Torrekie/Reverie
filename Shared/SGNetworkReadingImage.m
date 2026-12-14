#import "SGNetworkReadingImage.h"
#import <dlfcn.h>
#import <mach-o/loader.h>
#import <objc/runtime.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

const char SGNetworkLibraryPath[] = "/usr/lib/libnetwork.dylib";
const char SGNetworkInterfaceListImagePath[] = "/usr/lib/system/libsystem_info.dylib";
const char SGNetworkRouteImagePath[] = "/usr/lib/system/libsystem_c.dylib";
const char SGNetworkConfigurationPath[] = "/System/Library/Frameworks/SystemConfiguration.framework/SystemConfiguration";
const char SGNetworkExtensionPath[] = "/System/Library/Frameworks/NetworkExtension.framework/NetworkExtension";

static const struct mach_header_64 *SGNetworkOwnedImage(const void *address, const char *path) {
    Dl_info info = {0};
    if (!address || !dladdr(address, &info) || !info.dli_fname || strcmp(info.dli_fname, path)) return NULL;
    const struct mach_header_64 *image = info.dli_fbase;
    return image && image->magic == MH_MAGIC_64 ? image : NULL;
}

static const struct mach_header_64 *SGNetworkCodeImage(const void *function, const char *path) {
#if __has_feature(ptrauth_calls)
    function = ptrauth_strip(function, ptrauth_key_function_pointer);
#endif
    return SGNetworkOwnedImage(function, path);
}

static SGCapability SGResolveCaptiveNetworkFixedInfo(void *scope, const struct mach_header_64 *image,
                                                      SGCaptiveNetworkAPI *api) {
    const char *path = SGNetworkConfigurationPath;
    void *interfaces = dlsym(scope, "CNCopySupportedInterfaces");
    if (!interfaces) return SGCapabilityIncompatible;
    SGCapability capability = SGNetworkCodeImage(interfaces, path) == image ?
        SGCapabilityPresent : SGCapabilityUnconfirmed;

    const char *names[] = {"kCNNetworkInfoKeySSID", "kCNNetworkInfoKeySSIDData", "kCNNetworkInfoKeyBSSID"};
    CFStringRef keys[3] = {0};
    for (NSUInteger i = 0; i < sizeof(names) / sizeof(*names); i++) {
        const CFStringRef *slot = dlsym(scope, names[i]);
        if (!slot) return SGCapabilityIncompatible;
        if (SGNetworkOwnedImage(slot, path) != image) {
            capability = SGCapabilityUnconfirmed;
            continue;
        }
        if (!*slot || CFGetTypeID(*slot) != CFStringGetTypeID()) return SGCapabilityIncompatible;
        keys[i] = *slot;
    }
    if (capability == SGCapabilityPresent && api) {
        api->copySupportedInterfaces = (CFArrayRef (*)(void))interfaces;
        api->ssidKey = keys[0];
        api->ssidDataKey = keys[1];
        api->bssidKey = keys[2];
    }
    return capability;
}

SGCaptiveNetworkCapabilities SGResolveCaptiveNetwork(void *scope, SGCaptiveNetworkAPI *api) {
    if (api) *api = (SGCaptiveNetworkAPI){0};
    // The public entry belongs to SystemConfiguration even when its wrapper calls CaptiveNetwork.
    void *current = dlsym(scope, "CNCopyCurrentNetworkInfo");
    if (!current) return (SGCaptiveNetworkCapabilities){SGCapabilityAbsent, SGCapabilityAbsent};
    const struct mach_header_64 *image = SGNetworkCodeImage(current, SGNetworkConfigurationPath);
    if (!image) return (SGCaptiveNetworkCapabilities){SGCapabilityUnconfirmed, SGCapabilityUnconfirmed};
    if (api) api->copyCurrentNetworkInfo = current;
    return (SGCaptiveNetworkCapabilities){SGCapabilityPresent, SGResolveCaptiveNetworkFixedInfo(scope, image, api)};
}

SGCapability SGNetworkPathObjectDescriptionCapability(const void *statusFunction,
    Class *pathClass, const struct mach_header_64 **image) {
    Class cls = objc_lookUpClass("NWConcrete_nw_path");
    if (!cls || !statusFunction) return SGCapabilityAbsent;
    const char *classPath = class_getImageName(cls);
    if (!classPath || strcmp(classPath, SGNetworkLibraryPath)) return SGCapabilityUnconfirmed;

    SEL selector = @selector(description);
    Method description = class_getInstanceMethod(cls, selector);
    if (!description || description == class_getInstanceMethod(class_getSuperclass(cls), selector) ||
        strcmp(method_getTypeEncoding(description), "@16@0:8")) return SGCapabilityIncompatible;

    const struct mach_header_64 *methodImage = SGNetworkCodeImage((const void *)method_getImplementation(description), SGNetworkLibraryPath);
    const struct mach_header_64 *statusImage = SGNetworkCodeImage(statusFunction, SGNetworkLibraryPath);
    if (!methodImage || !statusImage) return SGCapabilityUnconfirmed;
    if (methodImage != statusImage) return SGCapabilityIncompatible;
    if (pathClass) *pathClass = cls;
    if (image) *image = methodImage;
    return SGCapabilityPresent;
}

static BOOL SGNetworkHotspotSignature(Method method, const char *result, const char *first, const char *second) {
    if (!method) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    return signature.numberOfArguments == (second ? 4 : first ? 3 : 2) && !strcmp(signature.methodReturnType, result) &&
        !strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) &&
        !strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL)) &&
        (!first || !strcmp([signature getArgumentTypeAtIndex:2], first)) &&
        (!second || !strcmp([signature getArgumentTypeAtIndex:3], second));
}

SGCapability SGNetworkHotspotFetchCapability(Class network, IMP *implementation) {
    if (implementation) *implementation = NULL;
    if (!network) return SGCapabilityAbsent;
    const char *path = class_getImageName(network);
    if (!path || strcmp(path, SGNetworkExtensionPath)) return SGCapabilityUnconfirmed;

    SEL selector = sel_registerName("fetchCurrentWithCompletionHandler:");
    // Establish a declaration before looking up the method that dispatch will use.
    Class metaclass = object_getClass(network);
    BOOL declared = NO;
    for (Class cls = metaclass; cls && !declared; cls = class_getSuperclass(cls)) {
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            if (method_getName(methods[i]) == selector) {
                declared = YES;
                break;
            }
        }
        free(methods);
    }
    if (!declared) return SGCapabilityAbsent;
    Method fetch = class_getInstanceMethod(metaclass, selector);
    IMP current = fetch ? method_getImplementation(fetch) : NULL;
    if (!SGNetworkCodeImage((const void *)current, SGNetworkExtensionPath))
        return SGCapabilityUnconfirmed;

    // Runtime metadata describes the outer block pointer. The public SDK supplies the nullable network result.
    if (!SGNetworkHotspotSignature(fetch, @encode(void), "@?", NULL)) return SGCapabilityIncompatible;
    if (implementation) *implementation = current;
    return SGCapabilityPresent;
}

static Ivar SGNetworkHotspotBacking(Class network, size_t baseSize) {
    if (class_getIvarLayout(network) || class_getWeakIvarLayout(network)) return NULL;
    unsigned int count = 0;
    Ivar *ivars = class_copyIvarList(network, &count);
    Ivar backing = NULL, security = NULL;
    for (unsigned int i = 0; i < count; i++) {
        const char *name = ivar_getName(ivars[i]);
        if (!strcmp(name, "_network")) backing = ivars[i];
        if (!strcmp(name, "_securityType")) security = ivars[i];
    }
    free(ivars);
    if (!backing || count != (security ? 2 : 1) ||
        strcmp(ivar_getTypeEncoding(backing), "^{__CNNetwork=}") ||
        ivar_getOffset(backing) != (ptrdiff_t)baseSize) return NULL;
    size_t size = baseSize + sizeof(void *);
    if (security) {
        if (strcmp(ivar_getTypeEncoding(security), @encode(NSInteger)) ||
            ivar_getOffset(security) != (ptrdiff_t)size) return NULL;
        size += sizeof(NSInteger);
    }
    return class_getInstanceSize(network) == size ? backing : NULL;
}

SGCapability SGResolveHotspotNetworkMethods(Class network, SGHotspotNetworkMethods *resolved) {
    if (!network) return SGCapabilityAbsent;
    const char *path = class_getImageName(network);
    if (!path || strcmp(path, SGNetworkExtensionPath)) return SGCapabilityUnconfirmed;
    Class base = NSObject.class;
    if (class_getSuperclass(network) != base) return SGCapabilityIncompatible;
    Ivar backing = SGNetworkHotspotBacking(network, class_getInstanceSize(base));
    if (!backing) return SGCapabilityIncompatible;

    const char *lifetime[] = {"init", "retain", "release", "autorelease", "retainCount", "_tryRetain",
                              "_isDeallocating", "allowsWeakReference", "retainWeakReference"};
    for (NSUInteger i = 0; i < sizeof(lifetime) / sizeof(*lifetime); i++) {
        SEL selector = sel_registerName(lifetime[i]);
        if (class_getInstanceMethod(network, selector) != class_getInstanceMethod(base, selector))
            return SGCapabilityIncompatible;
    }
    if (!SGNetworkHotspotSignature(class_getInstanceMethod(base, @selector(init)), @encode(id), NULL, NULL) ||
        !SGNetworkHotspotSignature(class_getInstanceMethod(base, sel_registerName("dealloc")), @encode(void), NULL, NULL))
        return SGCapabilityIncompatible;

    unsigned int count = 0;
    Method *methods = class_copyMethodList(object_getClass(network), &count);
    SEL fetch = sel_registerName("fetchCurrentWithCompletionHandler:");
    BOOL hasExtraClassMethod = NO;
    for (unsigned int i = 0; i < count; i++)
        if (method_getName(methods[i]) != fetch) { hasExtraClassMethod = YES; break; }
    free(methods);
    if (hasExtraClassMethod) return SGCapabilityIncompatible;

    static const struct {
        const char *name;
        const char *result;
        const char *first;
        const char *second;
        BOOL required;
    } overrides[SGHotspotMethodCount] = {
        [SGHotspotSSID] = {"SSID", @encode(id), NULL, NULL, YES},
        [SGHotspotBSSID] = {"BSSID", @encode(id), NULL, NULL, YES},
        [SGHotspotSignalStrength] = {"signalStrength", @encode(double)},
        [SGHotspotSecure] = {"isSecure", @encode(BOOL)},
        [SGHotspotDidAutoJoin] = {"didAutoJoin", @encode(BOOL)},
        [SGHotspotDidJustJoin] = {"didJustJoin", @encode(BOOL)},
        [SGHotspotChosenHelper] = {"isChosenHelper", @encode(BOOL)},
        [SGHotspotDescription] = {"description", @encode(id), NULL, NULL, YES},
        [SGHotspotSecurityType] = {"securityType", @encode(NSInteger)},
        [SGHotspotInterfaceName] = {"interfaceName", @encode(id)},
        [SGHotspotSetConfidence] = {"setConfidence:", @encode(void), @encode(NSInteger)},
        [SGHotspotSetPassword] = {"setPassword:", @encode(void), @encode(id)},
        [SGHotspotDealloc] = {"dealloc", @encode(void), NULL, NULL, YES},
        [SGHotspotGetNetwork] = {"network", "^{__CNNetwork=}", NULL, NULL, YES},
        [SGHotspotSetNetwork] = {"setNetwork:", @encode(void), "^{__CNNetwork=}", NULL, YES},
        [SGHotspotInitNetwork] = {"initWithNetwork:", @encode(id), "^{__CNNetwork=}", NULL, YES},
        [SGHotspotInitNetworkSecurity] = {"initWithNetwork:securityType:", @encode(id), "^{__CNNetwork=}", @encode(id)},
        [SGHotspotSetSecurityType] = {"setSecurityType:", @encode(void), @encode(NSInteger)},
    };
    SEL declared[SGHotspotMethodCount] = {0};
    methods = class_copyMethodList(network, &count);
    BOOL hasUnhandledMethod = NO;
    for (unsigned int i = 0; i < count; i++) {
        SEL selector = method_getName(methods[i]);
        const char *name = sel_getName(selector);
        NSUInteger index = 0;
        while (index < SGHotspotMethodCount && strcmp(overrides[index].name, name)) index++;
        if (index == SGHotspotMethodCount) { hasUnhandledMethod = YES; break; }
        declared[index] = selector;
    }
    free(methods);
    // A method that can reach native backing needs a verified override.
    if (hasUnhandledMethod) return SGCapabilityIncompatible;

    SGHotspotNetworkMethods result = { .networkOffset = ivar_getOffset(backing) };
    const struct mach_header_64 *image = NULL;
    for (NSUInteger i = 0; i < SGHotspotMethodCount; i++) {
        if (!declared[i]) {
            if (overrides[i].required) return SGCapabilityIncompatible;
            continue;
        }
        Method method = class_getInstanceMethod(network, declared[i]);
        const struct mach_header_64 *owner = method ?
            SGNetworkCodeImage((const void *)method_getImplementation(method), path) : NULL;
        if (!owner || (image && owner != image)) return SGCapabilityUnconfirmed;
        if (!SGNetworkHotspotSignature(method, overrides[i].result, overrides[i].first, overrides[i].second))
            return SGCapabilityIncompatible;
        image = owner;
        result.methods[i] = method;
    }
    if (resolved) *resolved = result;
    return SGCapabilityPresent;
}
