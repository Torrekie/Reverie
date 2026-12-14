#import "SGCapability.h"
#import <objc/runtime.h>
#include <stddef.h>

struct mach_header_64;

FOUNDATION_EXPORT const char SGNetworkLibraryPath[];
FOUNDATION_EXPORT const char SGNetworkInterfaceListImagePath[];
FOUNDATION_EXPORT const char SGNetworkRouteImagePath[];
FOUNDATION_EXPORT const char SGNetworkConfigurationPath[];
FOUNDATION_EXPORT const char SGNetworkExtensionPath[];

typedef struct {
    void *copyCurrentNetworkInfo;
    CFArrayRef (*copySupportedInterfaces)(void);
    CFStringRef ssidKey;
    CFStringRef ssidDataKey;
    CFStringRef bssidKey;
} SGCaptiveNetworkAPI;

typedef struct {
    SGCapability currentInfo;
    SGCapability fixedInfo;
} SGCaptiveNetworkCapabilities;

FOUNDATION_EXPORT SGCaptiveNetworkCapabilities SGResolveCaptiveNetwork(void *scope, SGCaptiveNetworkAPI *api);
FOUNDATION_EXPORT SGCapability SGNetworkPathObjectDescriptionCapability(const void *statusFunction,
    Class *pathClass, const struct mach_header_64 **image);
FOUNDATION_EXPORT SGCapability SGNetworkHotspotFetchCapability(Class network, IMP *implementation);

typedef NS_ENUM(NSUInteger, SGHotspotNetworkMethod) {
    SGHotspotSSID, SGHotspotBSSID, SGHotspotSignalStrength, SGHotspotSecure,
    SGHotspotDidAutoJoin, SGHotspotDidJustJoin, SGHotspotChosenHelper, SGHotspotDescription,
    SGHotspotSecurityType, SGHotspotInterfaceName, SGHotspotSetConfidence, SGHotspotSetPassword,
    SGHotspotDealloc, SGHotspotGetNetwork, SGHotspotSetNetwork, SGHotspotInitNetwork,
    SGHotspotInitNetworkSecurity, SGHotspotSetSecurityType, SGHotspotMethodCount,
};

typedef struct {
    Method methods[SGHotspotMethodCount];
    ptrdiff_t networkOffset;
} SGHotspotNetworkMethods;

FOUNDATION_EXPORT SGCapability SGResolveHotspotNetworkMethods(Class network, SGHotspotNetworkMethods *resolved);
