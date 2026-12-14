#import "SGNetworkCapability.h"
#import "SGCapabilityProbe.h"
#import "../Shared/SGNetworkReadingImage.h"
#import <dlfcn.h>
#import <mach-o/loader.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static const char SGNetworkTelephonyPath[] = "/System/Library/Frameworks/CoreTelephony.framework/CoreTelephony";
static const char SGNetworkFoundationPath[] = "/System/Library/Frameworks/Foundation.framework/Foundation";

static const struct mach_header_64 *SGNetworkOwnedImage(const void *address, const char *path) {
    Dl_info image;
    if (!address || !dladdr(address, &image) || !image.dli_fbase ||
        !image.dli_fname || strcmp(image.dli_fname, path)) return NULL;
    const struct mach_header_64 *header = image.dli_fbase;
    return header->magic == MH_MAGIC_64 ? header : NULL;
}

static const struct mach_header_64 *SGNetworkCodeImage(const void *address, const char *path) {
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    return SGNetworkOwnedImage(address, path);
}

static SGCapability SGNetworkCodeExport(void *framework, const char *name, const char *path) {
    const void *address = dlsym(framework, name);
    if (!address) return SGCapabilityAbsent;
    return SGNetworkCodeImage(address, path) ? SGCapabilityPresent : SGCapabilityUnconfirmed;
}

static SGCapability SGNetworkStringExport(void *framework, const char *name, const char *path) {
    const CFStringRef *value = dlsym(framework, name);
    if (!value) return SGCapabilityAbsent;
    if (!SGNetworkOwnedImage(value, path)) return SGCapabilityUnconfirmed;
    return *value && CFGetTypeID(*value) == CFStringGetTypeID() ? SGCapabilityPresent : SGCapabilityIncompatible;
}

static SGCapability SGNetworkMethod(Method method, const char *path, const char *result, NSUInteger count,
                                   const char *const *arguments) {
    if (!method) return SGCapabilityAbsent;
    const char *owner = SGMethodImagePath(method);
    if (!owner || strcmp(owner, path)) return SGCapabilityUnconfirmed;
    return SGMethodHasSignature(method, result, count, arguments, NO) ? SGCapabilityPresent : SGCapabilityIncompatible;
}

SGCapability SGReadVPNCapability(void) {
    static void *image;
    const char *path = SGNetworkExtensionPath;
    SGCapability framework = SGSystemFramework(&image, path);
    if (framework != SGCapabilityPresent) return framework;
    Class connection = objc_lookUpClass("NEVPNConnection");
    if (!connection) return SGCapabilityAbsent;
    const char *owner = class_getImageName(connection);
    if (!owner || strcmp(owner, path)) return SGCapabilityUnconfirmed;
    return MIN(SGSystemMethodCapability(connection, path, "status", @encode(NSInteger), 0, NULL),
               SGSystemMethodCapability(connection, path, "connectedDate", @encode(id), 0, NULL));
}

static SGCaptiveNetworkCapabilities SGReadCaptiveNetworkCapabilities(void) {
    static void *framework;
    const char *path = SGNetworkConfigurationPath;
    SGCapability image = SGSystemFramework(&framework, path);
    if (image == SGCapabilityPresent) return SGResolveCaptiveNetwork(framework, NULL);
    return (SGCaptiveNetworkCapabilities){image, image};
}

SGWiFiCapabilities SGReadWiFiCapabilities(void) {
    SGCaptiveNetworkCapabilities captive = SGReadCaptiveNetworkCapabilities();
    if (captive.fixedInfo == SGCapabilityPresent) return (SGWiFiCapabilities){captive.fixedInfo, captive.currentInfo};

    static void *framework;
    SGCapability fetch = SGSystemFramework(&framework, SGNetworkExtensionPath);
    SGCapability fixed = fetch;
    if (fetch == SGCapabilityPresent) {
        Class network = objc_lookUpClass("NEHotspotNetwork");
        fetch = SGNetworkHotspotFetchCapability(network, NULL);
        fixed = fetch == SGCapabilityPresent ? SGResolveHotspotNetworkMethods(network, NULL) : fetch;
    }
    return (SGWiFiCapabilities){MAX(captive.fixedInfo, fixed), MAX(captive.currentInfo, fetch)};
}

static SGCapability SGCellularChangeCapability(void *framework) {
    SGCapability notification = MAX(
        SGNetworkStringExport(framework, "CTServiceRadioAccessTechnologyDidChangeNotification", SGNetworkTelephonyPath),
        SGNetworkStringExport(framework, "CTRadioAccessTechnologyDidChangeNotification", SGNetworkTelephonyPath));
    if (notification != SGCapabilityPresent) return notification;

    Class center = object_getClass(NSNotificationCenter.defaultCenter);
    const char *objects[] = {@encode(id), @encode(id), @encode(id)};
    return MAX(SGCapabilityIncompatible, MAX(
        SGNetworkMethod(SGDeclaredMethod(center, @selector(postNotification:)), SGNetworkFoundationPath, @encode(void), 1, objects),
        MAX(
            SGNetworkMethod(SGDeclaredMethod(center, @selector(postNotificationName:object:)), SGNetworkFoundationPath, @encode(void), 2, objects),
            SGNetworkMethod(SGDeclaredMethod(center, @selector(postNotificationName:object:userInfo:)), SGNetworkFoundationPath, @encode(void), 3, objects))));
}

SGCapability SGReadCellularCapability(void) {
    static void *framework;
    const char *path = SGNetworkTelephonyPath;
    SGCapability image = SGSystemFramework(&framework, path);
    if (image != SGCapabilityPresent) return image;

    Class carrier = objc_lookUpClass("CTCarrier");
    static const char *const strings[] = {"carrierName", "mobileCountryCode", "mobileNetworkCode", "isoCountryCode", "description"};
    SGCapability carrierReads = SGNetworkMethod(SGDeclaredMethod(carrier, sel_registerName("allowsVOIP")), path,
        @encode(BOOL), 0, NULL);
    for (NSUInteger i = 0; i < sizeof(strings) / sizeof(*strings); i++)
        carrierReads = MAX(carrierReads, SGNetworkMethod(SGDeclaredMethod(carrier, sel_registerName(strings[i])), path, @encode(id), 0, NULL));
    if (carrierReads == SGCapabilityPresent) return carrierReads;

    Class network = objc_lookUpClass("CTTelephonyNetworkInfo");
    SGCapability reads = SGCapabilityAbsent;
    const char *block[] = {"@?"};
    const char *object[] = {@encode(id)};
    const struct { const char *name; const char *result; const char *const *arguments; } readings[] = {
        {"subscriberCellularProvider", @encode(id), NULL},
        {"serviceSubscriberCellularProviders", @encode(id), NULL},
        {"currentRadioAccessTechnology", @encode(id), NULL},
        {"serviceCurrentRadioAccessTechnology", @encode(id), NULL},
        {"dataServiceIdentifier", @encode(id), NULL},
        {"setSubscriberCellularProviderDidUpdateNotifier:", @encode(void), block},
        {"setServiceSubscriberCellularProvidersDidUpdateNotifier:", @encode(void), block},
        {"setServiceSubscriberCellularProviderDidUpdateNotifier:", @encode(void), block},
        {"setDelegate:", @encode(void), object},
    };
    for (NSUInteger i = 0; i < sizeof(readings) / sizeof(*readings); i++)
        reads = MAX(reads, SGNetworkMethod(SGDeclaredMethod(network, sel_registerName(readings[i].name)), path,
            readings[i].result, readings[i].arguments ? 1 : 0, readings[i].arguments));
    if (reads == SGCapabilityPresent) {
        // The installation of network-info hooks requires a compatible init.
        Method init = SGDeclaredMethod(network, @selector(init));
        Method baseInit = SGDeclaredMethod(NSObject.class, @selector(init));
        SGCapability initializer = init && init == baseInit && SGMethodHasSignature(init, @encode(id), 0, NULL, NO) ?
            SGCapabilityPresent : SGNetworkMethod(init, path, @encode(id), 0, NULL);
        reads = MAX(initializer, SGCapabilityIncompatible);
    }
    SGCapability result = MAX(reads, carrierReads);
    return result == SGCapabilityPresent ? result : MAX(result, SGCellularChangeCapability(framework));
}

SGCapability SGReadNetworkPathCapability(void) {
    const char *interfaceListPath = SGNetworkInterfaceListImagePath;
    const char *pairs[][2] = {{"getifaddrs", "freeifaddrs"}, {"if_nameindex", "if_freenameindex"}};
    SGCapability lists = SGCapabilityAbsent;
    for (NSUInteger i = 0; i < sizeof(pairs) / sizeof(*pairs); i++) {
        const struct mach_header_64 *list = SGNetworkCodeImage(dlsym(RTLD_DEFAULT, pairs[i][0]), interfaceListPath);
        const struct mach_header_64 *dispose = SGNetworkCodeImage(dlsym(RTLD_DEFAULT, pairs[i][1]), interfaceListPath);
        if (list && list == dispose) {
            lists = MAX(SGCapabilityIncompatible, SGNetworkCodeExport(RTLD_DEFAULT, "sysctl", SGNetworkRouteImagePath));
            break;
        }
    }
    if (lists == SGCapabilityPresent) return lists;

    static void *library;
    const char *path = SGNetworkLibraryPath;
    SGCapability image = SGSystemFramework(&library, path);
    if (image != SGCapabilityPresent) return MAX(lists, image);

    SGCapability queries = MAX(SGNetworkCodeExport(library, "nw_path_uses_interface_type", path),
        SGNetworkCodeExport(library, "nw_path_enumerate_interfaces", path));
    if (queries == SGCapabilityPresent) return queries;

    const void *status = dlsym(library, "nw_path_get_status");
    return MAX(MAX(lists, queries), SGNetworkPathObjectDescriptionCapability(status, NULL, NULL));
}
