#import "SGAppListSupport.h"
#import <dlfcn.h>
#import <mach-o/loader.h>
#include <stdlib.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static const char SGAppListCoreServicesPath[] = "/System/Library/Frameworks/CoreServices.framework/CoreServices";

static const struct mach_header_64 *SGAppListMethodImage(IMP implementation) {
    const void *address = (const void *)implementation;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    if (!address || !dladdr(address, &image) || !image.dli_fname ||
        strcmp(image.dli_fname, SGAppListCoreServicesPath)) return NULL;
    return image.dli_fbase;
}

static SEL SGAppListSelector(Method method, const char *encoding, const struct mach_header_64 *image) {
    if (!method || strcmp(method_getTypeEncoding(method), encoding) ||
        SGAppListMethodImage(method_getImplementation(method)) != image) return NULL;
    return method_getName(method);
}

BOOL SGAppListReadOnlyProperty(Class cls, const char *name, const char *type, const char *getter) {
    objc_property_t property = class_getProperty(cls, name);
    if (!property) return NO;
    char *actualType = property_copyAttributeValue(property, "T");
    char *readOnly = property_copyAttributeValue(property, "R");
    char *actualGetter = property_copyAttributeValue(property, "G");
    BOOL matches = actualType && !strcmp(actualType, type) && readOnly &&
        !strcmp(actualGetter ?: name, getter);
    free(actualType);
    free(readOnly);
    free(actualGetter);
    return matches;
}

SGAppListProxyIdentity SGResolveAppListProxyIdentity(void) {
    Class proxy = objc_lookUpClass("LSApplicationProxy");
    SGAppListProxyIdentity result = {.proxy = proxy};
    const char *path = proxy ? class_getImageName(proxy) : NULL;
    if (!path || strcmp(path, SGAppListCoreServicesPath)) return result;

    Method identifier = class_getInstanceMethod(proxy, @selector(bundleIdentifier));
    IMP identifierIMP = identifier ? method_getImplementation(identifier) : NULL;
    const struct mach_header_64 *image = SGAppListMethodImage(identifierIMP);
    if (!image || strcmp(method_getTypeEncoding(identifier), "@16@0:8") ||
        !SGAppListReadOnlyProperty(proxy, "bundleIdentifier", "@\"NSString\"", "bundleIdentifier")) return result;
    result.bundleIdentifier = identifierIMP;

    SEL selector = sel_registerName("isInstalled");
    Method installed = class_getInstanceMethod(proxy, selector);
    if (installed && installed != class_getInstanceMethod(class_getSuperclass(proxy), selector) &&
        !strcmp(method_getTypeEncoding(installed), "B16@0:8") &&
        SGAppListReadOnlyProperty(proxy, "installed", @encode(BOOL), "isInstalled")) {
        IMP implementation = method_getImplementation(installed);
        if (SGAppListMethodImage(implementation) == image) result.isInstalled = implementation;
    }
    return result;
}

SGCapability SGResolveAppListSupport(SGAppListMethods *methods) {
    Class workspace = objc_lookUpClass("LSApplicationWorkspace");
    SGAppListProxyIdentity identity = SGResolveAppListProxyIdentity();
    Class proxy = identity.proxy;
    Method list = class_getInstanceMethod(workspace, sel_registerName("allInstalledApplications"));
    Method typedList = class_getInstanceMethod(workspace, sel_registerName("legacyApplicationProxiesListWithType:"));
    Method enumerate = class_getInstanceMethod(workspace, sel_registerName("enumerateBundlesOfType:legacySPI:block:"));
    Method query = class_getInstanceMethod(workspace, sel_registerName("applicationIsInstalled:"));
    Method installed = class_getInstanceMethod(proxy, sel_registerName("isInstalled"));
    Class state = objc_lookUpClass("_LSApplicationState");
    Method stateInstalled = class_getInstanceMethod(state, sel_registerName("isInstalled"));
    if (!list && !typedList && !enumerate && !query && !installed && !stateInstalled) return SGCapabilityAbsent;

    const struct mach_header_64 *image = SGAppListMethodImage(identity.bundleIdentifier);
    if (!image && query) image = SGAppListMethodImage(method_getImplementation(query));
    if (!image) return SGCapabilityIncompatible;

    SGAppListMethods result = {.workspace = workspace, .proxy = proxy, .bundleIdentifier = identity.bundleIdentifier};
    if (identity.isInstalled) result.proxyIsInstalled = sel_registerName("isInstalled");
    const char *workspacePath = workspace ? class_getImageName(workspace) : NULL;
    BOOL nativeWorkspace = workspacePath && !strcmp(workspacePath, SGAppListCoreServicesPath);
    if (nativeWorkspace &&
        query != class_getInstanceMethod(class_getSuperclass(workspace), sel_registerName("applicationIsInstalled:")))
        result.applicationIsInstalled = SGAppListSelector(query, "B24@0:8@16", image);
    Method appState = class_getInstanceMethod(proxy, sel_registerName("appState"));
    Method stateIdentifier = class_getInstanceMethod(state, @selector(bundleIdentifier));
    const char *statePath = state ? class_getImageName(state) : NULL;
    if (identity.bundleIdentifier && statePath && !strcmp(statePath, SGAppListCoreServicesPath) &&
        appState != class_getInstanceMethod(class_getSuperclass(proxy), sel_registerName("appState")) &&
        stateInstalled != class_getInstanceMethod(class_getSuperclass(state), sel_registerName("isInstalled")) &&
        stateIdentifier != class_getInstanceMethod(class_getSuperclass(state), @selector(bundleIdentifier)) &&
        SGAppListReadOnlyProperty(proxy, "appState", "@\"_LSApplicationState\"", "appState") &&
        SGAppListReadOnlyProperty(state, "installed", @encode(BOOL), "isInstalled") &&
        SGAppListReadOnlyProperty(state, "bundleIdentifier", "@\"NSString\"", "bundleIdentifier") &&
        SGAppListSelector(appState, "@16@0:8", image) && SGAppListSelector(stateIdentifier, "@16@0:8", image)) {
        result.stateIsInstalled = SGAppListSelector(stateInstalled, "B16@0:8", image);
        if (result.stateIsInstalled) {
            result.state = state;
            result.stateBundleIdentifier = method_getImplementation(stateIdentifier);
        }
    }

    if (result.bundleIdentifier && nativeWorkspace) {
        result.legacyListWithType = SGAppListSelector(typedList, "@24@0:8Q16", image);
        result.allInstalledApplications = SGAppListSelector(list, "@16@0:8", image);
    }

    if (result.bundleIdentifier && nativeWorkspace &&
        enumerate != class_getInstanceMethod(class_getSuperclass(workspace), sel_registerName("enumerateBundlesOfType:legacySPI:block:")))
        result.enumerateBundles = SGAppListSelector(enumerate, "v36@0:8Q16B24@?28", image);
    if (!result.applicationIsInstalled && !result.proxyIsInstalled && !result.stateIsInstalled && !result.legacyListWithType &&
        !result.allInstalledApplications && !result.enumerateBundles) return SGCapabilityIncompatible;
    if (methods) *methods = result;
    return SGCapabilityPresent;
}
