#pragma once

#import "SGCapability.h"
#import <objc/runtime.h>

typedef struct {
    Class __unsafe_unretained proxy;
    IMP bundleIdentifier;
    // Available only when both identity getters meet their property contracts.
    IMP isInstalled;
} SGAppListProxyIdentity;

FOUNDATION_EXPORT SGAppListProxyIdentity SGResolveAppListProxyIdentity(void);
FOUNDATION_EXPORT BOOL SGAppListReadOnlyProperty(Class cls, const char *name, const char *type, const char *getter);

typedef struct {
    Class __unsafe_unretained workspace;
    Class __unsafe_unretained proxy;
    IMP bundleIdentifier;
    SEL legacyListWithType;
    SEL allInstalledApplications;
    // The App or the workspace's native collector must establish the callback ABI.
    SEL enumerateBundles;
    SEL applicationIsInstalled;
    SEL proxyIsInstalled;
    Class __unsafe_unretained state;
    IMP stateBundleIdentifier;
    SEL stateIsInstalled;
} SGAppListMethods;

FOUNDATION_EXPORT SGCapability SGResolveAppListSupport(SGAppListMethods *methods);
