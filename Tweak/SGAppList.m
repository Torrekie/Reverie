#import "SGRuntime.h"
#import "SGAppCaller.h"
#import "../Shared/SGAppListSupport.h"
#import "SGAppListCollector.h"
#include <dlfcn.h>
#include <stdatomic.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

typedef void (^SGAppProxyHandler)(id proxy, BOOL *stop);

static _Atomic(IMP) SGAllInstalledApplicationsPredecessor, SGLegacyApplicationProxiesPredecessor;
static _Atomic(IMP) SGEnumerateBundlesPredecessor, SGApplicationIsInstalledPredecessor;
static _Atomic(IMP) SGProxyIsInstalledPredecessor, SGStateIsInstalledPredecessor;
static SGAppListMethods SGAppList;
static SGFunctionRange SGAppListAllRange, SGAppListAllCallRange, SGAppListTypedRange;
static char SGAppListCollectorSignatureKey;

typedef struct {
    __unsafe_unretained id workspace;
    const SGFunctionRange *nativeRange;
} SGAppListArrayRead;

static _Thread_local const SGAppListArrayRead *SGAppListCurrentArray;

static BOOL SGAppListCallInRange(const void *returnAddress, const SGFunctionRange *range) {
#if __has_feature(ptrauth_calls)
    returnAddress = ptrauth_strip(returnAddress, ptrauth_key_return_address);
#endif
    uintptr_t returnPC = (uintptr_t)returnAddress;
    return range->begin && returnPC > range->begin && returnPC <= range->end;
}

static void SGAppListResolveRange(const void *implementation, SGFunctionRange *range) {
#if __has_feature(ptrauth_calls)
    implementation = ptrauth_strip(implementation, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    SGFunctionRange resolved;
    if (dladdr(implementation, &image) && SGResolveFunctionRanges(image.dli_fbase, &implementation, &resolved, 1))
        *range = resolved;
}

static BOOL SGInstallAppListHook(Class cls, SEL selector, IMP replacement, _Atomic(IMP) *predecessor) {
    IMP current = method_getImplementation(class_getInstanceMethod(cls, selector));
    if (!current || current == replacement) return NO;
    // The backend can publish the replacement before returning its predecessor.
    atomic_store_explicit(predecessor, current, memory_order_release);
    IMP original = NULL;
    if (!SGInstallInstanceHook(cls, selector, replacement, &original)) return NO;
    atomic_store_explicit(predecessor, original, memory_order_release);
    return YES;
}

static BOOL SGAppListCollectorSignatureMatches(id workspace) {
    if (object_getClass(workspace) != SGAppList.workspace) return NO;
    if (objc_getAssociatedObject(workspace, &SGAppListCollectorSignatureKey)) return YES;
    // Use the range saved before installation. Never issue an extra list query.
    static dispatch_once_t once;
    static BOOL declared;
    dispatch_once(&once, ^{
        declared = SGAppListCollectorDeclaresEnumeration(SGAppListTypedRange, SGAppList.enumerateBundles);
    });
    return declared;
}

static BOOL SGAppListHandlerSignatureMatches(SGAppProxyHandler handler) {
    const char *encoding = SGAppBlockTypeEncoding(handler);
    if (!encoding) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:encoding];
    if (signature.numberOfArguments != 3 || strcmp(signature.methodReturnType, @encode(void)) ||
        strcmp([signature getArgumentTypeAtIndex:0], "@?") ||
        strcmp([signature getArgumentTypeAtIndex:2], @encode(BOOL *))) return NO;
    const char *object = [signature getArgumentTypeAtIndex:1];
    if (!strcmp(object, @encode(id))) return YES;
    if (object[0] != '@' || object[1] != '"') return NO;
    const char *end = strchr(object + 2, '"');
    return end && end != object + 2 && !end[1];
}

static NSString *SGApplicationObjectIdentifier(id entry, Class expectedClass, IMP identifierImplementation) {
    SEL identifier = @selector(bundleIdentifier);
    if (![entry isKindOfClass:expectedClass] ||
        class_getMethodImplementation(object_getClass(entry), identifier) != identifierImplementation) return nil;
    NSString *(*readIdentifier)(id, SEL) = (void *)identifierImplementation;
    return readIdentifier(entry, identifier);
}

static BOOL SGApplicationObjectVisible(id entry, Class expectedClass, IMP identifierImplementation) {
    NSDictionary *rule = SGRule(@"appList");
    SGMode mode = SGModeForRule(rule);
    if (mode == SGModeUnavailable) return NO;
    if (mode != SGModeSpoof || ![rule[@"hiddenBundleIdentifiers"] count]) return YES;
    NSString *bundleIdentifier = SGApplicationObjectIdentifier(entry, expectedClass, identifierImplementation);
    // Configuration can be published while the native identifier lookup runs.
    rule = SGRule(@"appList");
    mode = SGModeForRule(rule);
    return mode != SGModeUnavailable && (mode != SGModeSpoof || !bundleIdentifier ||
        ![rule[@"hiddenBundleIdentifiers"] containsObject:bundleIdentifier]);
}

// System code may read the same flags while opening an app. Link policy handles those requests.
static BOOL SGApplicationIsInstalled(id workspace, SEL selector, NSString *identifier) {
    IMP predecessor = atomic_load_explicit(&SGApplicationIsInstalledPredecessor, memory_order_acquire);
    BOOL (*original)(id, SEL, NSString *) = (BOOL (*)(id, SEL, NSString *))predecessor;
    BOOL installed = original(workspace, selector, identifier);
    if (!installed || !SGIsDirectAppCaller(__builtin_return_address(0)) ||
        ![identifier isKindOfClass:NSString.class] || !identifier.length) return installed;
    NSDictionary *rule = SGRule(@"appList");
    SGMode mode = SGModeForRule(rule);
    if (mode == SGModeUnavailable) return NO;
    return mode != SGModeSpoof || ![rule[@"hiddenBundleIdentifiers"] containsObject:identifier];
}

static BOOL SGProxyIsInstalled(id proxy, SEL selector) {
    IMP predecessor = atomic_load_explicit(&SGProxyIsInstalledPredecessor, memory_order_acquire);
    BOOL (*original)(id, SEL) = (BOOL (*)(id, SEL))predecessor;
    BOOL installed = original(proxy, selector);
    if (!installed || !SGIsDirectAppCaller(__builtin_return_address(0))) return installed;
    return SGApplicationObjectVisible(proxy, SGAppList.proxy, SGAppList.bundleIdentifier);
}

static BOOL SGStateIsInstalled(id state, SEL selector) {
    IMP predecessor = atomic_load_explicit(&SGStateIsInstalledPredecessor, memory_order_acquire);
    BOOL (*original)(id, SEL) = (BOOL (*)(id, SEL))predecessor;
    BOOL installed = original(state, selector);
    if (!installed || !SGIsDirectAppCaller(__builtin_return_address(0))) return installed;
    return SGApplicationObjectVisible(state, SGAppList.state, SGAppList.stateBundleIdentifier);
}

static NSArray *SGFilterApplicationProxies(NSArray *installed) {
    if (![installed isKindOfClass:NSArray.class] || !installed.count) return installed;

    NSDictionary *rule = SGRule(@"appList");
    SGMode mode = SGModeForRule(rule);
    if (mode == SGModeUnavailable) return @[];
    if (mode != SGModeSpoof) return installed;
    if (![rule[@"hiddenBundleIdentifiers"] count]) return installed;

    NSMutableArray *identifiers = [NSMutableArray arrayWithCapacity:installed.count];
    for (id entry in installed) {
        NSString *identifier = SGApplicationObjectIdentifier(entry, SGAppList.proxy, SGAppList.bundleIdentifier);
        [identifiers addObject:identifier ?: (id)NSNull.null];
    }
    // Native identifier lookups can overlap a rule update. Filter the whole
    // array with one rule read after the last lookup.
    rule = SGRule(@"appList");
    mode = SGModeForRule(rule);
    if (mode == SGModeUnavailable) return @[];
    if (mode != SGModeSpoof) return installed;
    NSArray<NSString *> *hidden = rule[@"hiddenBundleIdentifiers"];
    if (!hidden.count) return installed;
    NSMutableArray *filtered = nil;
    NSUInteger index = 0;
    for (id entry in installed) {
        if ([hidden containsObject:identifiers[index]]) {
            if (!filtered)
                filtered = [[installed subarrayWithRange:NSMakeRange(0, index)] mutableCopy];
        } else {
            [filtered addObject:entry];
        }
        index++;
    }
    return filtered ? [filtered copy] : installed;
}

static void SGEnumerateBundles(id workspace, SEL selector, uint64_t type, BOOL legacy, SGAppProxyHandler handler) {
    IMP predecessor = atomic_load_explicit(&SGEnumerateBundlesPredecessor, memory_order_acquire);
    void (*original)(id, SEL, uint64_t, BOOL, SGAppProxyHandler) =
        (void (*)(id, SEL, uint64_t, BOOL, SGAppProxyHandler))predecessor;
    if (type == 1 && legacy && handler) {
        const SGAppListArrayRead *array = SGAppListCurrentArray;
        if (array && array->workspace == workspace && array->nativeRange == &SGAppListTypedRange &&
            SGAppListCallInRange(__builtin_return_address(0), &SGAppListTypedRange)) {
            const char *encoding = SGAppBlockTypeEncoding(handler);
            if (encoding && !strcmp(encoding, SGAppListCollectorSignature)) {
                original(workspace, selector, type, legacy, handler);
                // Remember only the contract of this workspace's completed
                // native call. Never retain the collector, its results or stop.
                if (object_getClass(workspace) == SGAppList.workspace &&
                    !objc_getAssociatedObject(workspace, &SGAppListCollectorSignatureKey))
                    objc_setAssociatedObject(workspace, &SGAppListCollectorSignatureKey, @YES, OBJC_ASSOCIATION_RETAIN);
                return;
            }
        }
        // A missing or conflicting block declaration does not change the ABI used
        // by a verified native collector. Preserve its object and stop pointer.
        if (SGAppListHandlerSignatureMatches(handler) || SGAppListCollectorSignatureMatches(workspace)) {
            original(workspace, selector, type, legacy, ^(id entry, BOOL *stop) {
                if (SGApplicationObjectVisible(entry, SGAppList.proxy, SGAppList.bundleIdentifier))
                    handler(entry, stop);
            });
            return;
        }
    }
    original(workspace, selector, type, legacy, handler);
}

static NSArray *SGLegacyApplicationProxies(id workspace, SEL selector, uint64_t type) {
    IMP predecessor = atomic_load_explicit(&SGLegacyApplicationProxiesPredecessor, memory_order_acquire);
    NSArray *(*original)(id, SEL, uint64_t) = (NSArray *(*)(id, SEL, uint64_t))predecessor;
    const SGAppListArrayRead *previous = SGAppListCurrentArray;
    const void *caller = __builtin_return_address(0);
    BOOL nested = type == 1 && previous && previous->workspace == workspace &&
        previous->nativeRange == &SGAppListAllRange &&
        (SGAppListCallInRange(caller, &SGAppListAllRange) || SGAppListCallInRange(caller, &SGAppListAllCallRange));
    const SGAppListArrayRead array = {workspace, &SGAppListTypedRange};
    SGAppListCurrentArray = type == 1 ? &array : NULL;
    NSArray *installed;
    @try {
        installed = original(workspace, selector, type);
    } @finally {
        SGAppListCurrentArray = previous;
    }
    return nested ? installed : SGFilterApplicationProxies(installed);
}

// A tail call by the native upper collector returns directly to this helper.
__attribute__((noinline, disable_tail_calls))
static NSArray *SGCallAllInstalledApplications(id workspace, SEL selector) {
    IMP predecessor = atomic_load_explicit(&SGAllInstalledApplicationsPredecessor, memory_order_acquire);
    NSArray *(*original)(id, SEL) = (NSArray *(*)(id, SEL))predecessor;
    return original(workspace, selector);
}

static NSArray *SGAllInstalledApplications(id workspace, SEL selector) {
    const SGAppListArrayRead *previous = SGAppListCurrentArray;
    const SGAppListArrayRead array = {workspace, &SGAppListAllRange};
    SGAppListCurrentArray = &array;
    NSArray *installed;
    @try {
        installed = SGCallAllInstalledApplications(workspace, selector);
    } @finally {
        SGAppListCurrentArray = previous;
    }
    return SGFilterApplicationProxies(installed);
}

void SGInstallAppListHooks(void) {
    if (!SGIsApplicationBundle(NSBundle.mainBundle) || !NSBundle.mainBundle.bundleIdentifier.length) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray *entries = [NSMutableArray array];
        if (SGResolveAppListSupport(&SGAppList) == SGCapabilityPresent) {
            if (SGAppList.legacyListWithType && SGAppList.enumerateBundles)
                SGAppListResolveRange((const void *)class_getMethodImplementation(SGAppList.workspace, SGAppList.legacyListWithType),
                    &SGAppListTypedRange);
            if (SGAppList.allInstalledApplications && SGAppList.legacyListWithType) {
                SGAppListResolveRange((const void *)class_getMethodImplementation(SGAppList.workspace, SGAppList.allInstalledApplications),
                    &SGAppListAllRange);
                SGAppListResolveRange((const void *)&SGCallAllInstalledApplications, &SGAppListAllCallRange);
            }
            if (SGAppList.applicationIsInstalled &&
                SGInstallAppListHook(SGAppList.workspace, SGAppList.applicationIsInstalled,
                                     (IMP)SGApplicationIsInstalled, &SGApplicationIsInstalledPredecessor))
                [entries addObject:@"Direct application calls to LSApplicationWorkspace applicationIsInstalled:"];
            if (SGAppList.proxyIsInstalled &&
                SGInstallAppListHook(SGAppList.proxy, SGAppList.proxyIsInstalled,
                                     (IMP)SGProxyIsInstalled, &SGProxyIsInstalledPredecessor))
                [entries addObject:@"Direct application calls to LSApplicationProxy isInstalled"];
            if (SGAppList.stateIsInstalled &&
                SGInstallAppListHook(SGAppList.state, SGAppList.stateIsInstalled,
                                     (IMP)SGStateIsInstalled, &SGStateIsInstalledPredecessor))
                [entries addObject:@"Direct application calls to _LSApplicationState isInstalled"];
            if (SGAppList.enumerateBundles &&
                SGInstallAppListHook(SGAppList.workspace, SGAppList.enumerateBundles,
                                     (IMP)SGEnumerateBundles, &SGEnumerateBundlesPredecessor))
                [entries addObject:@"Conditional LSApplicationWorkspace enumerateBundlesOfType:legacySPI:block:"];
            if (SGAppList.legacyListWithType &&
                SGInstallAppListHook(SGAppList.workspace, SGAppList.legacyListWithType,
                                     (IMP)SGLegacyApplicationProxies, &SGLegacyApplicationProxiesPredecessor))
                [entries addObject:@"LSApplicationWorkspace legacyApplicationProxiesListWithType:"];
            if (SGAppList.allInstalledApplications &&
                SGInstallAppListHook(SGAppList.workspace, SGAppList.allInstalledApplications,
                                     (IMP)SGAllInstalledApplications, &SGAllInstalledApplicationsPredecessor))
                [entries addObject:@"LSApplicationWorkspace allInstalledApplications"];
        }
        SGRegisterModule(@"appList", entries.count ? @"partial" : @"unavailable", entries);
    });
}
