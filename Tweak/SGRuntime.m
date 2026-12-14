#import "SGRuntime.h"
#import "SGClipboardCapability.h"
#import "SGFirebaseClipboardReader.h"
#import "SGClipboardPromptClient.h"
#import <UIKit/UIPasteboard.h>
#import "SGLegacyWebContent.h"
#import "SGProcessScope.h"
#import "SGWebMedia.h"
#import <substrate.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <dlfcn.h>
#import <notify.h>
#include <limits.h>
#include <stdatomic.h>
#include <string.h>
#include <unistd.h>

_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "The real-time microphone policy requires lock-free atomics");

static NSObject *SGStateLock;
static NSObject *SGConfigurationReadLock;
static SGClipboardConsentSession *SGClipboardSession;
static BOOL SGClipboardObservesPreferencesOnWorker;
static atomic_bool SGClipboardObservesChangesOnWorker;
static char SGPreferencesObserver;
static NSDictionary *SGConfiguration;
static atomic_uint SGPublishedMicrophoneMode = SGModeNative;
static _Atomic(const SGWebMediaPage *) SGInheritedWebMedia;
static NSString *SGBundleID;
static NSString *SGContainingApplicationID;
static NSString *SGKernelExecutablePath;
static NSString *SGLaunchExecutablePath;
static NSString *SGProcessRulePath;
static BOOL SGApplication;
static BOOL SGDirectApplication;
static BOOL SGURLViewService;
static BOOL SGDirectFileConfiguration;
static int SGProcessScopeError;
static NSMutableDictionary *SGModules;
static NSMutableArray *SGHooks;
static NSMutableDictionary *SGResolvedFunctions;
static NSError *SGConfigurationReadError;
static NSNumber *SGInitialConfigurationReceived;
static NSError *SGInitialConfigurationReadError;
static NSString *SGSensorLoadState;
static NSArray<NSString *> *SGSelectionReasons;
static BOOL SGSensorSupportStarted;
static void SGInstallAutomaticClipboardHookIfNeeded(void);

static NSString * const SGWebContentBundleID = @"com.apple.WebKit.WebContent";
static NSString * const SGWebContentExecutable = @SGWebContentExecutablePath;
static NSString * const SGSafariServiceBundleID = @"com.apple.SafariViewService";
static NSString * const SGSafariServiceExecutable = @"/Applications/SafariViewService.app/SafariViewService";
static NSString * const SGStoreOverlayServiceBundleID = @"com.apple.AppStoreOverlays.ViewService";
static NSString * const SGStoreOverlayServiceExecutable = @"/System/Library/PrivateFrameworks/AppStoreOverlays.framework/PlugIns/AppStoreOverlaysService.appex/AppStoreOverlaysService";

static void SGSetSensorLoadState(NSString *state) {
    @synchronized (SGStateLock) {
        SGSensorLoadState = state;
    }
}

static uint32_t SGWebMediaModes(const SGWebMediaPage *page) {
    uint32_t modes = atomic_load_explicit(&page->modes, memory_order_acquire);
    return modes & SGWebMediaPairedModes ? modes :
        atomic_load_explicit(&page->microphoneMode, memory_order_acquire) & SGWebMediaModeMask;
}

static SGMode SGWebMediaMode(uint32_t mode) {
    return mode == SGModeSpoof || mode == SGModeUnavailable ? (SGMode)mode : SGModeNative;
}

static NSString *SGModeName(SGMode mode) {
    return mode == SGModeSpoof ? @"spoof" : (mode == SGModeUnavailable ? @"unavailable" : @"native");
}

static NSDictionary *SGRuleLocked(NSString *module) {
    // Remote view services select URL rules for each verified host request.
    if (SGURLViewService) return @{@"mode": @"native"};
    const SGWebMediaPage *page = atomic_load_explicit(&SGInheritedWebMedia, memory_order_acquire);
    if (page) {
        uint32_t modes = SGWebMediaModes(page);
        if ([module isEqualToString:@"microphone"])
            return @{@"mode": SGModeName(SGWebMediaMode(modes & SGWebMediaModeMask))};
        if ((modes & SGWebMediaPairedModes) && [module isEqualToString:@"camera"])
            return @{@"mode": SGModeName(SGWebMediaMode((modes >> SGWebMediaCameraShift) & SGWebMediaModeMask))};
    }
    return SGEffectiveRule(SGConfiguration, SGBundleID, SGContainingApplicationID, SGProcessRulePath, SGApplication, module);
}

NSDictionary *SGRule(NSString *module) {
    @synchronized (SGStateLock) { return SGRuleLocked(module); }
}

SGMode SGCurrentMode(NSString *module) { return SGModeForRule(SGRule(module)); }

static SGMode SGLoadPublishedMicrophoneMode(void) {
    const SGWebMediaPage *page = atomic_load_explicit(&SGInheritedWebMedia, memory_order_acquire);
    if (page) return SGWebMediaMode(SGWebMediaModes(page) & SGWebMediaModeMask);
    return (SGMode)atomic_load_explicit(&SGPublishedMicrophoneMode, memory_order_acquire);
}

static void SGPublishCaptureModesLocked(void) {
    SGMode mode = SGModeForRule(SGEffectiveRule(SGConfiguration, SGBundleID, SGContainingApplicationID, SGProcessRulePath, SGApplication, @"microphone"));
    atomic_store_explicit(&SGPublishedMicrophoneMode, (unsigned int)mode, memory_order_release);
    if (SGDirectApplication) {
        NSDictionary *camera = SGEffectiveRule(SGConfiguration, SGWebContentBundleID, SGBundleID,
                                               SGWebContentExecutable, SGApplication, @"camera");
        NSDictionary *microphone = SGEffectiveRule(SGConfiguration, SGWebContentBundleID, SGBundleID,
                                                   SGWebContentExecutable, SGApplication, @"microphone");
        SGPublishWebMediaModes(SGModeForRule(camera), SGModeForRule(microphone));
    }
}

static void SGLoadCaptureModes(SGMode *camera, SGMode *microphone) {
    @synchronized (SGStateLock) {
        const SGWebMediaPage *page = atomic_load_explicit(&SGInheritedWebMedia, memory_order_acquire);
        if (page) {
            uint32_t modes = SGWebMediaModes(page);
            if (modes & SGWebMediaPairedModes) {
                *camera = SGWebMediaMode((modes >> SGWebMediaCameraShift) & SGWebMediaModeMask);
                *microphone = SGWebMediaMode(modes & SGWebMediaModeMask);
                return;
            }
        }
        *camera = SGModeForRule(SGEffectiveRule(SGConfiguration, SGBundleID, SGContainingApplicationID, SGProcessRulePath, SGApplication, @"camera"));
        *microphone = SGLoadPublishedMicrophoneMode();
    }
}

static NSDictionary *SGImageIdentity(const void *address) {
    Dl_info info = {0};
    if (!dladdr(address, &info) || !info.dli_fbase) return @{};
    const struct mach_header *header = (const struct mach_header *)info.dli_fbase;
    size_t headerSize = header->magic == MH_MAGIC_64 ? sizeof(struct mach_header_64) : sizeof(struct mach_header);
    const uint8_t *cursor = (const uint8_t *)header + headerSize;
    uint32_t version = 0;
    NSString *uuid = @"";
    for (uint32_t i = 0; i < header->ncmds; i++) {
        const struct load_command *command = (const struct load_command *)cursor;
        if (command->cmd == LC_ID_DYLIB) version = ((const struct dylib_command *)command)->dylib.current_version;
        if (command->cmd == LC_UUID) {
            NSUUID *value = [[NSUUID alloc] initWithUUIDBytes:((const struct uuid_command *)command)->uuid];
            uuid = value.UUIDString;
        }
        cursor += command->cmdsize;
    }
    return @{@"image": [NSString stringWithUTF8String:info.dli_fname ?: ""].lastPathComponent,
             @"version": [NSString stringWithFormat:@"%u.%u.%u", version >> 16, (version >> 8) & 255, version & 255],
             @"uuid": uuid, @"cpuType": @(header->cputype), @"cpuSubtype": @(header->cpusubtype)};
}

BOOL SGInstallInstanceHook(Class cls, SEL selector, IMP replacement, IMP *original) {
    if (!cls || !original || *original) return NO;
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;
    NSString *key = [NSString stringWithFormat:@"%s %s", class_getName(cls), sel_getName(selector)];
    NSDictionary *image = SGImageIdentity((const void *)method_getImplementation(method));
    MSHookMessageEx(cls, selector, replacement, original);
    if (!*original) return NO;
    @synchronized (SGStateLock) {
        [SGHooks addObject:@{@"entry": key, @"encoding": @(method_getTypeEncoding(method)), @"library": image}];
    }
    return YES;
}

BOOL SGInstallClassHook(Class cls, SEL selector, IMP replacement, IMP *original) {
    return SGInstallInstanceHook(object_getClass(cls), selector, replacement, original);
}

BOOL SGInstallResolvedFunctionHook(const char *symbol, void *address, void *replacement, void **original) {
    if (!address || !original || *original) return NO;
    NSDictionary *image = SGImageIdentity(address);
    NSString *key = [NSString stringWithFormat:@"%@:%s", image[@"uuid"], symbol];
    @synchronized (SGStateLock) {
        NSValue *cached = SGResolvedFunctions[key];
        if (cached && cached.pointerValue == address) address = cached.pointerValue;
        else SGResolvedFunctions[key] = [NSValue valueWithPointer:address];
    }
    MSHookFunction(address, replacement, original);
    if (!*original) return NO;
    @synchronized (SGStateLock) {
        [SGHooks addObject:@{@"entry": @(symbol), @"encoding": @"C", @"library": image}];
    }
    return YES;
}

BOOL SGInstallFunctionHook(const char *symbol, void *replacement, void **original) {
    if (!original || *original) return NO;
    return SGInstallResolvedFunctionHook(symbol, dlsym(RTLD_DEFAULT, symbol), replacement, original);
}

void SGRegisterModule(NSString *name, NSString *state, NSArray<NSString *> *entries) {
    @synchronized (SGStateLock) {
        SGModules[name] = @{@"state": state, @"entries": entries};
    }
}

__attribute__((visibility("default"))) CFDictionaryRef SGCopyStatus(void) {
    if (!SGStateLock) return NULL;
    @synchronized (SGStateLock) {
        NSMutableDictionary *modes = [NSMutableDictionary new];
        NSMutableDictionary *ruleDetails = [NSMutableDictionary new];
        for (NSString *module in SGModuleIdentifiers()) {
            if ([module isEqualToString:@"clipboardAutomatic"] && SGSupportsClipboardConsentPresentation()) {
                // The four clipboard policies do not use the sensor mode enum.
                modes[@"clipboard"] = SGDirectApplication && SGApplication ? SGRuleLocked(@"clipboard")[@"mode"] : @"native";
                continue;
            }
            NSDictionary *rule = SGRuleLocked(module);
            SGMode mode = SGModeForRule(rule);
            if ([module isEqualToString:@"clipboardAutomatic"] &&
                (!SGDirectApplication || !SGApplication || !SGSupportsAutomaticClipboardBlocking())) mode = SGModeNative;
            if ([module isEqualToString:@"photos"] && mode == SGModeUnavailable) mode = SGModeNative;
            modes[module] = SGModeName(mode);
            if (mode != SGModeSpoof) continue;
            if ([module isEqualToString:@"url"]) {
                NSString *defaultAction = rule[@"defaultAction"];
                if ([defaultAction isEqualToString:@"ask"] && ![rule[@"prompt"] boolValue])
                    defaultAction = @"block";
                ruleDetails[module] = @{@"defaultAction": defaultAction ?: @"block",
                                         @"askEveryTime": @([rule[@"askEveryTime"] boolValue]),
                                         @"allowedSchemeCount": @([rule[@"allowedSchemes"] count]),
                                         @"blockedSchemeCount": @([rule[@"blockedSchemes"] count]),
                                         @"probeDefaultAction": rule[@"probeDefaultAction"] ?: @"block",
                                         @"probeAllowedSchemeCount": @([rule[@"probeAllowedSchemes"] count]),
                                         @"probeBlockedSchemeCount": @([rule[@"probeBlockedSchemes"] count])};
            } else if ([module isEqualToString:@"appList"]) {
                ruleDetails[module] = @{@"hiddenBundleIdentifierCount": @([rule[@"hiddenBundleIdentifiers"] count])};
            } else if ([module isEqualToString:@"vpn"]) {
                ruleDetails[module] = @{@"connected": @([rule[@"connected"] boolValue])};
            }
        }
        SGClipboardRuntimeFacts clipboard = SGReadClipboardRuntimeFacts();
        NSString *clipboardCapability = clipboard.capability == SGClipboardCapabilitySystemManaged ? @"systemManaged" :
            clipboard.capability == SGClipboardCapabilityLegacy ? @"legacy" : @"unconfirmed";
        NSDictionary *clipboardRuntime = @{@"capability": clipboardCapability,
            @"systemPasteControl": @(clipboard.systemPasteControl),
            @"confirmationFromSystemVersion": @(clipboard.confirmationFromSystemVersion),
            @"automaticReadBoundary": @(clipboard.automaticReadBoundary),
            @"changeNotifications": @(clipboard.changeNotifications),
            @"presenterProtocolBuilt": @(clipboard.presenterProtocolBuilt)};
        NSMutableDictionary *status = [@{@"loaded": @YES, @"configurationAvailable": @(SGConfiguration != nil),
                                  @"application": @(SGApplication), @"bundleID": SGBundleID ?: @"",
                                  @"containingApplicationID": SGContainingApplicationID ?: @"",
                                  @"sensorLoadState": SGSensorLoadState,
                                  @"selectionReasons": SGSelectionReasons,
                                  @"injectionScope": SGAllProcessesInjectionScope(SGConfiguration) ? @"allProcesses" : @"userApplications",
                                  @"processScopeErrorCode": @(SGProcessScopeError),
                                  @"modules": [SGModules copy], @"hooks": [SGHooks copy],
                                  @"effectiveModes": [modes copy],
                                  @"effectiveRuleDetails": [ruleDetails copy],
                                  @"clipboardRuntime": clipboardRuntime,
                                  @"initialConfigurationReceived": SGInitialConfigurationReceived ?: NSNull.null,
                                  @"initialConfigurationError": SGInitialConfigurationReadError.domain ?: @"",
                                  @"initialConfigurationErrorCode": @(SGInitialConfigurationReadError.code),
                                  @"configurationReceived": @(SGConfiguration != nil && SGConfigurationReadError == nil),
                                  @"configurationError": SGConfigurationReadError.domain ?: @"",
                                  @"configurationErrorCode": @(SGConfigurationReadError.code)} mutableCopy];
        if (SGConfiguration) status[@"enabled"] = @([SGConfiguration[@"enabled"] boolValue]);
        return (__bridge_retained CFDictionaryRef)status;
    }
}

static SGClipboardPolicy SGClipboardPolicyLocked(void) {
    return SGClipboardPolicyForRule(SGRuleLocked(@"clipboard"));
}

static dispatch_block_t SGUpdateClipboardPolicyLocked(void) {
    if (!SGClipboardSession) return nil;
    return [SGClipboardSession updatePolicy:SGClipboardPolicyLocked()];
}

static BOOL SGRefreshConfiguration(BOOL initial, BOOL domainSnapshot, BOOL *changed) {
    dispatch_block_t finish = nil;
    // Serialize reading and publication. A slower in-flight read must not replace
    // a newer effective rule while an original clipboard request is waiting.
    @synchronized (SGConfigurationReadLock) {
        NSError *error = nil;
        NSDictionary *configuration;
        if (SGDirectFileConfiguration) {
            configuration = SGReadConfigurationFile();
        } else {
            configuration = domainSnapshot ? SGReadConfigurationSnapshotWithError(&error) : SGReadConfigurationWithError(&error);
        }
        @synchronized (SGStateLock) {
            if (initial) {
                SGInitialConfigurationReceived = @(configuration != nil);
                SGInitialConfigurationReadError = error;
            }
            SGConfigurationReadError = error;
            // A missing file also withdraws policy from a running standalone process.
            if (SGDirectFileConfiguration && !SGAllProcessesInjectionScope(configuration)) configuration = @{};
            if (!configuration) return NO;
            if (changed) *changed = ![SGConfiguration isEqualToDictionary:configuration];
            SGConfiguration = configuration;
            if (!SGURLViewService) {
                // An explicitly configured launch path keeps its existing precedence.
                SGProcessRulePath = SGLaunchExecutablePath && configuration[@"processes"][SGLaunchExecutablePath] ?
                    SGLaunchExecutablePath : (SGKernelExecutablePath ?: SGLaunchExecutablePath);
                SGPublishCaptureModesLocked();
            }
            finish = SGUpdateClipboardPolicyLocked();
        }
    }
    SGInstallAutomaticClipboardHookIfNeeded();
    if (finish) finish();
    return YES;
}

static void SGPostConfigurationChange(void) {
    [NSNotificationCenter.defaultCenter postNotificationName:@"SGConfigurationDidChange" object:nil];
}

static void SGReload(BOOL identityChanged) {
    if (SGRefreshConfiguration(NO, NO, NULL) || identityChanged) SGPostConfigurationChange();
}

static void SGPreferencesChanged(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    dispatch_async(dispatch_get_main_queue(), ^{ SGReload(NO); });
}

static BOOL SGObservePreferences(void) {
    static dispatch_once_t once;
    __block BOOL registeredNow = NO;
    dispatch_once(&once, ^{
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), &SGPreferencesObserver,
                                         SGPreferencesChanged, (__bridge CFStringRef)SGPreferencesNotification,
                                         NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        registeredNow = YES;
    });
    return registeredNow;
}

// UIKit selects the collection inside the synchronous getter. Capture the local
// epoch before that selection, while keeping nested getters on their own scope.
typedef struct {
    __unsafe_unretained UIPasteboard *board;
    __unsafe_unretained SGClipboardConsentSession *session;
    NSInteger changeCount;
    uint64_t generation;
} SGClipboardGetterScope;
static _Thread_local const SGClipboardGetterScope *SGClipboardScope;

static SGClipboardConsentSession *SGPrepareClipboardConsentSession(UIPasteboard *generalBoard) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SGObservePreferences();
        dispatch_queue_t worker = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
        NSString *name = SGClipboardChangeNotificationName();
        int changeToken = 0, wakeToken = 0;
        BOOL registered = name && notify_register_check(name.UTF8String, &changeToken) == NOTIFY_STATUS_OK;
        BOOL wakes = registered && notify_register_dispatch(name.UTF8String, &wakeToken, worker, ^(int unused) {
            SGClipboardConsentSession *session;
            @synchronized (SGStateLock) { session = SGClipboardSession; }
            // Dispatch only wakes a fresh check. An old queued wake cannot
            // itself advance the epoch or invalidate a newer request.
            [session invalidateChangedCollections];
        }) == NOTIFY_STATUS_OK;
        // Consume the registration's initial check before capturing any read.
        int initial;
        __block BOOL observing = wakes && notify_check(changeToken, &initial) == NOTIFY_STATUS_OK;
        if (!observing) {
            if (registered) notify_cancel(changeToken);
            if (wakes) notify_cancel(wakeToken);
        }
        atomic_store_explicit(&SGClipboardObservesChangesOnWorker, observing, memory_order_release);
        __block uint64_t generation = 1;
        SGClipboardGenerationRefresh refresh = ^BOOL(uint64_t *value) {
            if (!observing) return NO;
            int changed;
            if (notify_check(changeToken, &changed) != NOTIFY_STATUS_OK) {
                observing = NO;
                atomic_store_explicit(&SGClipboardObservesChangesOnWorker, NO, memory_order_release);
                notify_cancel(changeToken);
                notify_cancel(wakeToken);
                // The failed capture may belong to a new getter while older
                // questions wait. Withdraw them after releasing this monitor.
                dispatch_async(worker, ^{
                    SGClipboardConsentSession *session;
                    @synchronized (SGStateLock) { session = SGClipboardSession; }
                    [session invalidateChangedCollections];
                });
                return NO;
            }
            if (changed) ++generation;
            *value = generation;
            return YES;
        };
        @synchronized (SGStateLock) {
            SGClipboardSession = [[SGClipboardConsentSession alloc] initWithPolicy:SGClipboardPolicyLocked()
                                                               refreshGeneration:refresh];
        }
        // A sync getter may occupy the main thread until a policy change releases it.
        // Install this observer only for a process that actually receives a verified read.
        int token;
        SGClipboardObservesPreferencesOnWorker = notify_register_dispatch(SGPreferencesNotification.UTF8String, &token, worker, ^(int unused) {
            if (SGRefreshConfiguration(NO, YES, NULL)) dispatch_async(dispatch_get_main_queue(), ^{ SGPostConfigurationChange(); });
        }) == NOTIFY_STATUS_OK;
        if (SGClipboardObservesPreferencesOnWorker) {
            CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(), &SGPreferencesObserver,
                                               (__bridge CFStringRef)SGPreferencesNotification, NULL);
            BOOL changed = NO;
            if (SGRefreshConfiguration(NO, YES, &changed) && changed)
                dispatch_async(dispatch_get_main_queue(), ^{ SGPostConfigurationChange(); });
        }
        // UIKit batches changes; the worker event also invalidates waits while
        // the main queue is blocked. This observer likewise only wakes checks.
        CFStringRef const *changed = dlsym(RTLD_DEFAULT, "UIPasteboardChangedNotification");
        if (changed && *changed) {
            [NSNotificationCenter.defaultCenter addObserverForName:(__bridge NSString *)*changed object:generalBoard queue:nil
                usingBlock:^(NSNotification *note) {
                    dispatch_async(worker, ^{ [SGClipboardSession invalidateChangedCollections]; });
                }];
        }
    });
    @synchronized (SGStateLock) { return SGClipboardSession; }
}

#if SG_CLIPBOARD_PRESENTER
static BOOL SGClipboardGenerationMatches(SGClipboardConsentSession *session, uint64_t expected) {
    NSNumber *current = [session captureGeneration];
    return current && current.unsignedLongLongValue == expected;
}
#endif

static dispatch_block_t SGRequestClipboardConsent(UIPasteboard *generalBoard, NSUUID *collectionID,
                                                 SGClipboardCollectionCheck stillCurrent, SGClipboardConsentPresenter present,
                                                 SGClipboardConsentReply completion) {
    SGClipboardConsentSession *session = SGPrepareClipboardConsentSession(generalBoard);
    NSNumber *generation = nil;
    if (SGClipboardUsesChangeNotifications()) {
        if (SGClipboardScope && SGClipboardScope->board == generalBoard)
            generation = @(SGClipboardScope->generation);
        else
            generation = [session captureGeneration];
        if (!generation) {
            completion(SGClipboardConsentCancelled);
            return nil;
        }
    }
    dispatch_queue_t worker = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    BOOL needsRefresh;
    @synchronized (SGStateLock) {
        needsRefresh = !SGClipboardObservesPreferencesOnWorker || SGConfigurationReadError != nil;
    }
    if (needsRefresh && !SGRefreshConfiguration(NO, YES, NULL)) {
        completion(SGClipboardConsentCancelled);
        return nil;
    }
    SGClipboardConsentPresenter show = ^dispatch_block_t(SGClipboardPolicy policy, SGClipboardConsentReply answer) {
        // A blocked main thread cannot deliver the remaining settings observer.
        // Let the session reuse a valid decision, but never start an unobservable wait.
        if (!SGClipboardObservesPreferencesOnWorker ||
            !atomic_load_explicit(&SGClipboardObservesChangesOnWorker, memory_order_acquire)) {
            answer(SGClipboardConsentCancelled);
            return nil;
        }
        return present(policy, ^(SGClipboardConsentAnswer choice) {
            // The presenter may cancel because it already sees a new saved rule.
            // Publish that rule before applying any reply to the old question.
            dispatch_async(worker, ^{
                answer(SGRefreshConfiguration(NO, YES, NULL) ? choice : SGClipboardConsentCancelled);
            });
        });
    };
    return [session requestForCollection:collectionID serviceChange:generation
                           stillCurrent:stillCurrent present:show completion:completion];
}

dispatch_block_t SGDecideVerifiedClipboardRead(UIPasteboard *generalBoard, NSUUID *collectionID, SGClipboardCollectionCheck stillCurrent,
                                              dispatch_block_t (^present)(SGClipboardConsentReply), SGClipboardConsentReply completion) {
    return SGRequestClipboardConsent(generalBoard, collectionID, stillCurrent,
        ^dispatch_block_t(SGClipboardPolicy policy, SGClipboardConsentReply answer) { return present(answer); },
        completion);
}

static SGBranchClipboardReader *SGClipboardReader;
static Class SGClipboardBoardClass;
static Class SGClipboardStringBoardClass;
static NSString *(*SGOriginalClipboardString)(UIPasteboard *, SEL);
static NSURL *(*SGOriginalClipboardURL)(UIPasteboard *, SEL);
static UIPasteboard *(*SGOriginalGeneralPasteboard)(id, SEL);
static _Atomic(IMP) SGClipboardStringPredecessor;
static _Atomic(IMP) SGClipboardURLPredecessor;
static _Atomic(IMP) SGGeneralPasteboardPredecessor;

static BOOL SGInstallClipboardHook(Class cls, SEL selector, Method method, IMP replacement, IMP *original,
                                   _Atomic(IMP) *predecessor) {
    IMP current = method_getImplementation(method);
    if (*original || current == replacement) return NO;
    // The backend can publish the replacement before writing back its predecessor.
    atomic_store_explicit(predecessor, current, memory_order_release);
    if (!SGInstallInstanceHook(cls, selector, replacement, original)) return NO;
    atomic_store_explicit(predecessor, *original, memory_order_release);
    return YES;
}

static BOOL SGIsLegacyGeneralClipboard(UIPasteboard *board) {
    static dispatch_once_t once;
    static NSString *generalName;
    dispatch_once(&once, ^{
        if (SGReadClipboardCapability() != SGClipboardCapabilityLegacy) return;
        CFStringRef const *name = dlsym(RTLD_DEFAULT, "UIPasteboardNameGeneral");
        if (name) generalName = (__bridge NSString *)*name;
    });
    return [generalName isEqualToString:board.name];
}

static SGClipboardPolicy SGAutomaticClipboardPolicy(void) {
    if (SGSupportsClipboardConsentPresentation()) {
        SGClipboardPolicy policy = SGClipboardPolicyForRule(SGRule(@"clipboard"));
        return policy == SGClipboardPolicyUnspecified ? SGClipboardPolicyAllow : policy;
    }
    return SGSupportsAutomaticClipboardBlocking() && SGCurrentMode(@"clipboardAutomatic") == SGModeUnavailable
        ? SGClipboardPolicyDeny : SGClipboardPolicyAllow;
}

#if SG_CLIPBOARD_PRESENTER
static SGClipboardRepresentationError SGClipboardItemError;
static SGClipboardRepresentationError SGClipboardItemWithOwnerError;
static SGClipboardRepresentationError SGClipboardItemWithoutAuthenticationError;
static void (*SGOriginalClipboardItem)(id, SEL, id, NSUUID *, id, NSUInteger, NSString *, SGClipboardRepresentationReply);
static void (*SGOriginalClipboardItemWithOwner)(id, SEL, id, NSUUID *, id, NSUInteger, NSString *, NSInteger, SGClipboardRepresentationReply);
static void (*SGOriginalClipboardItemWithoutAuthentication)(id, SEL, id, NSUUID *, NSUInteger, NSString *, SGClipboardRepresentationReply);
static _Atomic(IMP) SGClipboardItemPredecessor;
static _Atomic(IMP) SGClipboardItemWithOwnerPredecessor;
static _Atomic(IMP) SGClipboardItemWithoutAuthenticationPredecessor;

static void SGHandleClipboardItem(id name, NSUUID *collection, NSString *type,
                                  SGClipboardRepresentationError errorForAnswer,
                                  SGClipboardRepresentationLoad load, SGClipboardRepresentationReply reply) {
    const SGClipboardGetterScope *scope = SGClipboardScope;
    UIPasteboard *board = scope ? scope->board : nil;
    BOOL automaticURL = board && SGCurrentClipboardURLReadOriginForBoard(board) == SGClipboardBranchInstallURLGetter &&
        [type isEqual:@"public.url"];
    BOOL automaticString = board && SGCurrentFirebaseClipboardReadForBoard(board);
    if ((!automaticURL && !automaticString) || ![board.name isEqual:name] ||
        ![collection isKindOfClass:NSUUID.class] || !reply) {
        load(reply);
        return;
    }
    NSInteger changeCount = scope->changeCount;
    uint64_t generation = scope->generation;
    SGClipboardConsentSession *session = scope->session;
    SGClipboardCollectionCheck current = ^BOOL(NSUUID *selected) {
        return [collection isEqual:selected] && board.changeCount == changeCount;
    };
    SGRequestAutomaticClipboardRepresentation(YES, collection,
        ^dispatch_block_t(SGClipboardConsentReply complete) {
            if (!SGIsLegacyGeneralClipboard(board)) {
                complete(SGClipboardConsentAllowed);
                return nil;
            }
            return SGRequestClipboardConsent(board, collection, current,
                ^dispatch_block_t(SGClipboardPolicy policy, SGClipboardConsentReply answer) {
                    return SGAskClipboardPresenter(policy, answer);
                }, complete);
        },
        errorForAnswer, ^(SGClipboardRepresentationReply completion) {
            // A settings change can release a suspended getter on another thread.
            // Submit its exact original UUID only while its generation is still current.
            if (current(collection) && (!SGClipboardUsesChangeNotifications() || SGClipboardGenerationMatches(session, generation)))
                load(completion);
            else
                completion(nil, nil, errorForAnswer(SGClipboardConsentCancelled));
        }, reply);
}

static void SGClipboardItem(id receiver, SEL selector, id name, NSUUID *collection, id authentication,
                            NSUInteger index, NSString *type, SGClipboardRepresentationReply reply) {
    __typeof__(SGOriginalClipboardItem) original =
        (__typeof__(SGOriginalClipboardItem))atomic_load_explicit(&SGClipboardItemPredecessor, memory_order_acquire);
    SGHandleClipboardItem(name, collection, type, SGClipboardItemError, ^(SGClipboardRepresentationReply completion) {
        original(receiver, selector, name, collection, authentication, index, type, completion);
    }, reply);
}

static void SGClipboardItemWithOwner(id receiver, SEL selector, id name, NSUUID *collection, id authentication,
                                     NSUInteger index, NSString *type, NSInteger dataOwner, SGClipboardRepresentationReply reply) {
    __typeof__(SGOriginalClipboardItemWithOwner) original =
        (__typeof__(SGOriginalClipboardItemWithOwner))atomic_load_explicit(&SGClipboardItemWithOwnerPredecessor, memory_order_acquire);
    SGHandleClipboardItem(name, collection, type, SGClipboardItemWithOwnerError, ^(SGClipboardRepresentationReply completion) {
        original(receiver, selector, name, collection, authentication, index, type, dataOwner, completion);
    }, reply);
}

static void SGClipboardItemWithoutAuthentication(id receiver, SEL selector, id name, NSUUID *collection,
                                                 NSUInteger index, NSString *type, SGClipboardRepresentationReply reply) {
    __typeof__(SGOriginalClipboardItemWithoutAuthentication) original =
        (__typeof__(SGOriginalClipboardItemWithoutAuthentication))atomic_load_explicit(
            &SGClipboardItemWithoutAuthenticationPredecessor, memory_order_acquire);
    SGHandleClipboardItem(name, collection, type, SGClipboardItemWithoutAuthenticationError,
        ^(SGClipboardRepresentationReply completion) {
            original(receiver, selector, name, collection, index, type, completion);
        }, reply);
}

static BOOL SGPrepareClipboardItemHook(void) {
    // UIKit may load Pasteboard.framework after the first board was obtained.
    @synchronized (SGBranchClipboardReader.class) {
        Class server = objc_lookUpClass("PBServerConnection");
        static const struct {
            const char *name;
            IMP replacement;
            IMP *original;
            _Atomic(IMP) *predecessor;
            SGClipboardRepresentationError __strong *error;
        } forms[] = {
            {"requestItemFromPasteboardWithName:UUID:authenticationMessage:itemIndex:typeIdentifier:completionBlock:",
             (IMP)SGClipboardItem, (IMP *)&SGOriginalClipboardItem, &SGClipboardItemPredecessor, &SGClipboardItemError},
            {"requestItemFromPasteboardWithName:UUID:authenticationMessage:itemIndex:typeIdentifier:dataOwner:completionBlock:",
             (IMP)SGClipboardItemWithOwner, (IMP *)&SGOriginalClipboardItemWithOwner,
             &SGClipboardItemWithOwnerPredecessor, &SGClipboardItemWithOwnerError},
            {"requestItemFromPasteboardWithName:UUID:itemIndex:typeIdentifier:completionBlock:",
             (IMP)SGClipboardItemWithoutAuthentication, (IMP *)&SGOriginalClipboardItemWithoutAuthentication,
             &SGClipboardItemWithoutAuthenticationPredecessor, &SGClipboardItemWithoutAuthenticationError},
        };
        BOOL ready = NO;
        for (size_t i = 0; i < sizeof(forms) / sizeof(forms[0]); i++) {
            if (*forms[i].original) {
                ready = YES;
                continue;
            }
            SEL item = sel_registerName(forms[i].name);
            Method method = class_getInstanceMethod(server, item);
            SGClipboardRepresentationError error = SGClipboardErrorsForRepresentationMethod(method);
            if (!error) continue;
            *forms[i].error = error;
            if (SGInstallClipboardHook(server, item, method, forms[i].replacement,
                                       forms[i].original, forms[i].predecessor)) ready = YES;
        }
        return ready;
    }
}

#endif

#if SG_CLIPBOARD_PRESENTER
static id SGReadClipboardWithConsentScope(UIPasteboard *board, id (^load)(void)) {
    if (!SGPrepareClipboardItemHook()) return nil;
    SGClipboardConsentSession *session = SGPrepareClipboardConsentSession(board);
    SGClipboardGetterScope scope = {.board = board, .session = session};
    if (SGClipboardUsesChangeNotifications()) {
        NSNumber *generation = [session captureGeneration];
        if (!generation) return nil;
        scope.generation = generation.unsignedLongLongValue;
    }
    scope.changeCount = board.changeCount;
    const SGClipboardGetterScope *previous = SGClipboardScope;
    SGClipboardScope = &scope;
    @try {
        return load();
    } @finally {
        SGClipboardScope = previous;
    }
}
#endif

static NSURL *SGClipboardURL(UIPasteboard *board, SEL selector) {
    __typeof__(SGOriginalClipboardURL) original =
        (__typeof__(SGOriginalClipboardURL))atomic_load_explicit(&SGClipboardURLPredecessor, memory_order_acquire);
    const void *caller = __builtin_return_address(0);
    BOOL installRead = [SGClipboardReader isInstallReadFromURLCaller:caller];
    SGClipboardPolicy policy = installRead && SGIsLegacyGeneralClipboard(board)
        ? SGAutomaticClipboardPolicy() : SGClipboardPolicyAllow;
    if (policy == SGClipboardPolicyDeny) return nil;
    return SGReadClipboardURLWithOrigin(board, installRead, ^NSURL *{
#if SG_CLIPBOARD_PRESENTER
        if (policy != SGClipboardPolicyAllow)
            return SGReadClipboardWithConsentScope(board, ^id { return original(board, selector); });
#endif
        return original(board, selector);
    });
}

static NSString *SGClipboardString(UIPasteboard *board, SEL selector) {
    __typeof__(SGOriginalClipboardString) original =
        (__typeof__(SGOriginalClipboardString))atomic_load_explicit(&SGClipboardStringPredecessor, memory_order_acquire);
    BOOL automatic = SGFirebaseClipboardReadIsAutomatic();
    SGClipboardPolicy policy = automatic && SGIsLegacyGeneralClipboard(board)
        ? SGAutomaticClipboardPolicy() : SGClipboardPolicyAllow;
    if (policy == SGClipboardPolicyDeny) return nil;
    return SGReadFirebaseClipboardStringWithOrigin(board, automatic, ^NSString *{
#if SG_CLIPBOARD_PRESENTER
        if (policy != SGClipboardPolicyAllow)
            return SGReadClipboardWithConsentScope(board, ^id { return original(board, selector); });
#endif
        return original(board, selector);
    });
}

static void SGPrepareClipboardStringReader(UIPasteboard *board) {
    if (!SGIsLegacyGeneralClipboard(board)) return;
    @synchronized (SGBranchClipboardReader.class) {
        if (SGClipboardStringBoardClass) return;
        Class concrete = object_getClass(board);
        Method getter = class_getInstanceMethod(concrete, @selector(string));
        if (!getter || strcmp(method_getTypeEncoding(getter), "@16@0:8")) return;
        if (SGInstallClipboardHook(concrete, @selector(string), getter, (IMP)SGClipboardString,
                                   (IMP *)&SGOriginalClipboardString, &SGClipboardStringPredecessor))
            SGClipboardStringBoardClass = concrete;
    }
}

BOOL SGPrepareClipboardURLReader(UIPasteboard *board) {
    if (!SGDirectApplication || !SGApplication || !SGIsLegacyGeneralClipboard(board)) return NO;
    Class concrete = object_getClass(board);
    @synchronized (SGBranchClipboardReader.class) {
        if (SGClipboardBoardClass) return concrete == SGClipboardBoardClass;
        Method getter = class_getInstanceMethod(concrete, @selector(URL));
        if (!getter || strcmp(method_getTypeEncoding(getter), "@16@0:8")) return NO;
        SGClipboardReader = [SGBranchClipboardReader readerForLoadedSDK];
        if (!SGClipboardReader || !SGInstallClipboardHook(concrete, @selector(URL), getter, (IMP)SGClipboardURL,
            (IMP *)&SGOriginalClipboardURL, &SGClipboardURLPredecessor)) return NO;
        SGClipboardBoardClass = concrete;
        return YES;
    }
}

static UIPasteboard *SGGeneralPasteboard(id receiver, SEL selector) {
    __typeof__(SGOriginalGeneralPasteboard) original =
        (__typeof__(SGOriginalGeneralPasteboard))atomic_load_explicit(&SGGeneralPasteboardPredecessor, memory_order_acquire);
    UIPasteboard *board = original(receiver, selector);
    // These SDK releases fetch the general board immediately before reading URL,
    // including when the app loads Branch after launch.
    if (SGAutomaticClipboardPolicy() != SGClipboardPolicyAllow) {
        if (objc_lookUpClass("BNCPasteboard")) SGPrepareClipboardURLReader(board);
        if (SGFirebaseClipboardReadIsAutomatic()) SGPrepareClipboardStringReader(board);
    }
    return board;
}

static void SGInstallAutomaticClipboardHookIfNeeded(void) {
    if (!SGDirectApplication || !SGApplication) return;
    @synchronized (SGStateLock) {
        if (!SGConfigurationAppliesToProcess(SGConfiguration, SGBundleID, SGContainingApplicationID,
                                             SGProcessRulePath, SGApplication)) return;
    }
    BOOL firebase = SGSupportsAutomaticClipboardBlocking() &&
        [SGFirebaseClipboardReader installWithInstanceHook:SGInstallInstanceHook];
    if (SGAutomaticClipboardPolicy() == SGClipboardPolicyAllow && !firebase) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class pasteboard = objc_lookUpClass("UIPasteboard");
        SEL selector = @selector(generalPasteboard);
        Method getter = class_getClassMethod(pasteboard, selector);
        if (getter && !strcmp(method_getTypeEncoding(getter), "@16@0:8"))
            SGInstallClipboardHook(object_getClass(pasteboard), selector, getter, (IMP)SGGeneralPasteboard,
                                   (IMP *)&SGOriginalGeneralPasteboard, &SGGeneralPasteboardPredecessor);
    });
}

dispatch_block_t SGRequestAutomaticClipboardURLWithPolicy(
    UIPasteboard *generalBoard, NSUUID *collectionID, SGClipboardCollectionCheck stillCurrent, SGClipboardConsentPresenter present,
    SGClipboardRepresentationError errorForAnswer, SGClipboardRepresentationLoad load, SGClipboardRepresentationReply reply) {
    return SGRequestAutomaticClipboardURLRepresentation(SGCurrentClipboardURLReadOriginForBoard(generalBoard), collectionID,
        ^dispatch_block_t(SGClipboardConsentReply complete) {
            if (!SGIsLegacyGeneralClipboard(generalBoard)) {
                complete(SGClipboardConsentAllowed);
                return nil;
            }
            return SGRequestClipboardConsent(generalBoard, collectionID, stillCurrent, present, complete);
        }, errorForAnswer, load, reply);
}

dispatch_block_t SGRequestCurrentClipboardURLWithPolicy(
    UIPasteboard *generalBoard, BOOL confirmedOtherLocalWriter,
    NSUUID *collectionID, SGClipboardCollectionCheck stillCurrent, SGClipboardConsentPresenter present,
    SGClipboardRepresentationError errorForAnswer, SGClipboardRepresentationLoad load, SGClipboardRepresentationReply reply) {
    return SGRequestAutomaticClipboardURLWithPolicy(generalBoard, collectionID, stillCurrent, present, errorForAnswer, load, reply);
}

static void *SGOpenSensorSupport(void) {
    Dl_info ownImage = {0};
    if (!dladdr((const void *)SGOpenSensorSupport, &ownImage) || !ownImage.dli_fname) {
        SGSetSensorLoadState(@"pathUnavailable");
        return NULL;
    }
    NSString *directory = [NSString stringWithUTF8String:ownImage.dli_fname].stringByDeletingLastPathComponent;
    SGSetSensorLoadState(@"loadingLibrary");
    void *module = dlopen([[directory stringByAppendingPathComponent:@"ReverieSensors.dylib"] fileSystemRepresentation], RTLD_NOW | RTLD_GLOBAL);
    if (!module) {
        SGSetSensorLoadState(@"libraryUnavailable");
        SGRegisterModule(@"loader", @"unavailable", @[]);
    }
    return module;
}

static NSDictionary *SGURLViewServiceRule(NSString *bundleID, NSString *processPath) {
    if (!bundleID.length || !processPath.isAbsolutePath) return @{@"mode": @"native"};
    // The adapter verifies the host. A system host needs an explicit rule.
    BOOL application = ![bundleID hasPrefix:@"com.apple."];
    @synchronized (SGStateLock) {
        if (!application && !SGAllProcessesInjectionScope(SGConfiguration)) return @{@"mode": @"native"};
        return SGEffectiveRule(SGConfiguration, bundleID, nil, processPath, application, @"url");
    }
}

static void SGLoadURLViewServiceSupport(const char *entry, NSString *moduleName) {
    void *module = SGOpenSensorSupport();
    void (*install)(const SGHostInterface *, SGURLServiceRuleReader) = module ? dlsym(module, entry) : NULL;
    if (!install) {
        if (module) SGSetSensorLoadState(@"entryUnavailable");
        SGRegisterModule(moduleName, @"unavailable", @[]);
        return;
    }
    const SGHostInterface host = {SGRule, SGCurrentMode, SGModeForRule, SGInstallInstanceHook,
                                  SGInstallClassHook, SGInstallFunctionHook, SGRegisterModule};
    SGSetSensorLoadState(@"installing");
    install(&host, SGURLViewServiceRule);
    SGSetSensorLoadState(@"completed");
}

static void SGLoadSensorSupport(SGWebContentSensors scope) {
    @synchronized (SGStateLock) {
        if (SGSensorSupportStarted) return;
        SGSensorSupportStarted = YES;
    }
    if (scope != SGWebContentSensorsMedia && SGObservePreferences()) {
        // Explicit rules and legacy WebContent can select a process after its first read.
        // Catch changes made before the observer was registered, before installing hooks.
        SGRefreshConfiguration(NO, NO, NULL);
    }
    if (scope != SGWebContentSensorsMedia) {
        @synchronized (SGStateLock) {
            if (!SGConfigurationAppliesToProcess(SGConfiguration, SGBundleID, SGContainingApplicationID,
                                                 SGProcessRulePath, SGApplication)) {
                SGSensorLoadState = @"notSelected";
                return;
            }
        }
    }
    void *module = SGOpenSensorSupport();
    if (!module) return;
    const SGHostInterface host = {SGRule, SGCurrentMode, SGModeForRule, SGInstallInstanceHook,
                                  SGInstallClassHook, SGInstallFunctionHook, SGRegisterModule};
    if (scope == SGWebContentSensorsMotion) {
        void (*installWebContent)(const SGHostInterface *) = dlsym(module, "SGInstallWebContentSensorHooks");
        if (!installWebContent) {
            SGSetSensorLoadState(@"entryUnavailable");
            SGRegisterModule(@"loader", @"unavailable", @[]);
            return;
        }
        SGSetSensorLoadState(@"installing");
        installWebContent(&host);
        SGSetSensorLoadState(@"completed");
        return;
    }
    if (scope == SGWebContentSensorsMedia) {
        void (*installWebContentMedia)(const SGHostInterface *, SGRealtimeMicrophoneModeReader, SGCaptureModeReader) =
            dlsym(module, "SGInstallWebContentMediaHooks");
        if (!installWebContentMedia) {
            SGSetSensorLoadState(@"entryUnavailable");
            SGRegisterModule(@"loader", @"unavailable", @[]);
            return;
        }
        SGSetSensorLoadState(@"installing");
        installWebContentMedia(&host, SGLoadPublishedMicrophoneMode, SGLoadCaptureModes);
        SGSetSensorLoadState(@"completed");
        return;
    }
    void (*installWithPolicyV2)(const SGHostInterface *, SGRealtimeMicrophoneModeReader, SGCaptureModeReader,
                                SGResolvedFunctionHook) = dlsym(module, "SGInstallSensorHooksWithPolicyV2");
    void (*installWithPolicy)(const SGHostInterface *, SGRealtimeMicrophoneModeReader, SGCaptureModeReader) =
        !installWithPolicyV2 ? dlsym(module, "SGInstallSensorHooksWithPolicy") : NULL;
    void (*installWithRealtimePolicy)(const SGHostInterface *, SGRealtimeMicrophoneModeReader) =
        !installWithPolicyV2 && !installWithPolicy ? dlsym(module, "SGInstallSensorHooksWithRealtimePolicy") : NULL;
    void (*install)(const SGHostInterface *) = !installWithPolicyV2 && !installWithPolicy && !installWithRealtimePolicy ?
        dlsym(module, "SGInstallSensorHooks") : NULL;
    if (!installWithPolicyV2 && !installWithPolicy && !installWithRealtimePolicy && !install) {
        SGSetSensorLoadState(@"entryUnavailable");
        SGRegisterModule(@"loader", @"unavailable", @[]);
        return;
    }
    SGSetSensorLoadState(@"installing");
    if (installWithPolicyV2) installWithPolicyV2(&host, SGLoadPublishedMicrophoneMode, SGLoadCaptureModes, SGInstallResolvedFunctionHook);
    else if (installWithPolicy) installWithPolicy(&host, SGLoadPublishedMicrophoneMode, SGLoadCaptureModes);
    else if (installWithRealtimePolicy) installWithRealtimePolicy(&host, SGLoadPublishedMicrophoneMode);
    else install(&host);
    SGSetSensorLoadState(@"completed");
}

static NSString *SGWebContentModule(SGWebContentSensors scope) {
    return scope == SGWebContentSensorsMotion ? @"legacyWebContent" : @"webContentMedia";
}

static void SGBindWebContentOwner(NSString *identifier, SGWebContentSensors scope, const SGWebMediaPage *media) {
    NSString *module = SGWebContentModule(scope);
    if (!identifier) {
        SGRegisterModule(module, @"unavailable", @[@"The XPC peer did not establish a direct application owner"]);
        return;
    }
    BOOL webMedia = scope == SGWebContentSensorsMedia;
    if (webMedia && !media) {
        SGRegisterModule(module, @"unavailable", @[@"No camera or microphone settings were shared by the direct application owner"]);
        return;
    }
    dispatch_block_t finish;
    @synchronized (SGStateLock) {
        SGContainingApplicationID = [identifier copy];
        SGApplication = ![identifier hasPrefix:@"com.apple."];
        SGSelectionReasons = [SGSelectionReasons arrayByAddingObject:webMedia ? @"webContentMediaHost" : @"legacyWebContentHost"];
        if (webMedia) atomic_store_explicit(&SGInheritedWebMedia, media, memory_order_release);
        SGPublishCaptureModesLocked();
        finish = SGUpdateClipboardPolicyLocked();
    }
    if (finish) finish();
    if (webMedia) {
        int token;
        uint32_t registration = notify_register_dispatch(SGWebMediaNotification, &token, dispatch_get_main_queue(), ^(int token) {
            [NSNotificationCenter.defaultCenter postNotificationName:@"SGConfigurationDidChange" object:nil];
        });
        SGRegisterModule(module, registration == NOTIFY_STATUS_OK ? @"partial" : @"restartRequired",
                         @[@"The XPC peer provided capture settings for its verified application"]);
        SGLoadSensorSupport(scope);
        // Full support may have been loaded for an explicit process rule.
        [NSNotificationCenter.defaultCenter postNotificationName:@"SGConfigurationDidChange" object:nil];
        return;
    }
    // Re-read after establishing identity; an explicit helper with existing
    // hooks must also receive the change in its inherited rule.
    SGReload(YES);
    BOOL selected;
    @synchronized (SGStateLock) {
        selected = (SGApplication || SGAllProcessesInjectionScope(SGConfiguration)) &&
            SGConfigurationAppliesToProcess(SGConfiguration, SGBundleID, identifier, SGProcessRulePath, SGApplication);
    }
    SGRegisterModule(module, @"partial", @[@"The XPC peer established a direct application owner"]);
    if (selected) SGLoadSensorSupport(scope);
}

static BOOL SGReadKernelExecutablePath(char *path, uint32_t capacity) {
    int (*pidPath)(int, void *, uint32_t) = (int (*)(int, void *, uint32_t))dlsym(RTLD_DEFAULT, "proc_pidpath");
    return pidPath && pidPath(getpid(), path, capacity) > 0 && path[0] == '/';
}

static BOOL SGIsStartupInfrastructure(const char *path) {
    static const char presenter[] = "/usr/libexec/ReverieClipboardPresenter";
    size_t length = strlen(path);
    return !strcmp(path, "/private/etc/rc.d/substitute-launcher") ||
        !strcmp(path, "/etc/rc.d/substitute-launcher") ||
        !strcmp(path, "/usr/libexec/substituted") ||
        !strcmp(path, "/usr/sbin/cfprefsd") ||
        !strcmp(path, "/usr/sbin/notifyd") ||
        !strcmp(path, "/usr/libexec/logd") ||
        !strcmp(path, "/usr/libexec/watchdogd") ||
        (length >= sizeof(presenter) - 1 && !strcmp(path + length - (sizeof(presenter) - 1), presenter));
}

static NSString *SGReadLaunchExecutablePath(void) {
    char path[PATH_MAX];
    uint32_t size = sizeof(path);
    if (_NSGetExecutablePath(path, &size) == 0)
        return [NSFileManager.defaultManager stringWithFileSystemRepresentation:path length:strlen(path)];
    NSMutableData *storage = [NSMutableData dataWithLength:size];
    char *buffer = storage.mutableBytes;
    if (_NSGetExecutablePath(buffer, &size) != 0) return nil;
    return [NSFileManager.defaultManager stringWithFileSystemRepresentation:buffer length:strlen(buffer)];
}

__attribute__((constructor)) static void SGInitialize(void) {
    char kernelPath[4 * PATH_MAX] = {0};
    BOOL hasKernelPath = SGReadKernelExecutablePath(kernelPath, sizeof(kernelPath));
    // Substitute can fork before exec, and the other excluded processes supply
    // runtime infrastructure. Check their paths before using Objective-C.
    if (hasKernelPath) {
        if (SGIsStartupInfrastructure(kernelPath)) return;
    } else {
        // The dyld path is used only to skip initialization, never to grant admission.
        char path[PATH_MAX];
        uint32_t size = sizeof(path);
        if (_NSGetExecutablePath(path, &size) == 0 && SGIsStartupInfrastructure(path)) return;
    }

    @autoreleasepool {
        SGStateLock = [NSObject new];
        SGConfigurationReadLock = [NSObject new];
        @synchronized (SGStateLock) {
            SGSensorLoadState = @"initializing";
            SGSelectionReasons = @[];
        }
        SGModules = [NSMutableDictionary new];
        SGHooks = [NSMutableArray new];
        SGResolvedFunctions = [NSMutableDictionary new];
        NSBundle *bundle = NSBundle.mainBundle;
        SGBundleID = [bundle.bundleIdentifier copy];
        SGContainingApplicationID = [SGContainingApplicationIdentifier(bundle) copy];
        if (hasKernelPath)
            SGKernelExecutablePath = [NSFileManager.defaultManager stringWithFileSystemRepresentation:kernelPath length:strlen(kernelPath)];
        SGLaunchExecutablePath = SGReadLaunchExecutablePath();
        BOOL safariViewService = [SGBundleID isEqualToString:SGSafariServiceBundleID] &&
            [SGKernelExecutablePath isEqualToString:SGSafariServiceExecutable] &&
            [bundle.executablePath isEqualToString:SGSafariServiceExecutable];
        BOOL storeOverlayService = [SGBundleID isEqualToString:SGStoreOverlayServiceBundleID] &&
            [SGLaunchExecutablePath isEqualToString:SGStoreOverlayServiceExecutable] &&
            [bundle.executablePath isEqualToString:SGStoreOverlayServiceExecutable];
        SGURLViewService = safariViewService || storeOverlayService;
        SGDirectApplication = SGIsApplicationBundle(bundle) && SGBundleID.length;
        BOOL appBundle = SGDirectApplication || [bundle.bundlePath.pathExtension isEqual:@"appex"];
        SGApplication = appBundle && SGBundleID.length && ![SGBundleID hasPrefix:@"com.apple."];
        SGWebContentSensors webContent = SGWebContentServiceScope(bundle);
        if (webContent != SGWebContentSensorsNone) {
            // Only establish the transport here. Its verified host selects sensor policy.
            BOOL installed = SGInstallWebContentBootstrap(webContent,
                ^(NSString *owner, SGWebContentSensors scope, const SGWebMediaPage *media) {
                    SGBindWebContentOwner(owner, scope, media);
                });
            SGRegisterModule(SGWebContentModule(webContent), installed ? @"waitingForHost" : @"unavailable", @[]);
            SGSetSensorLoadState(@"notSelected");
            return;
        }
        SGProcessScope scope = SGProcessScopeOther;
        if (!SGApplication && !SGURLViewService) {
            // Read only persisted policy before contacting preference or notification services.
            int scopeError = 0;
            scope = SGReadProcessScope(SGKernelExecutablePath.fileSystemRepresentation, &scopeError);
            if (scope == SGProcessScopeUnavailable) {
                @synchronized (SGStateLock) {
                    SGSensorLoadState = @"identityUnavailable";
                    SGSelectionReasons = @[@"processScopeUnavailable"];
                    SGProcessScopeError = scopeError;
                }
                return;
            }
            if (scope == SGProcessScopeSystemService &&
                [@[@"cfprefsd", @"notifyd", @"logd", @"watchdogd"] containsObject:SGKernelExecutablePath.lastPathComponent]) {
                // These services underpin settings, notifications, logging and the startup watchdog.
                SGSetSensorLoadState(@"notSelected");
                return;
            }
            SGDirectFileConfiguration = YES;
        } else {
            SGObservePreferences();
        }
        SGRefreshConfiguration(YES, NO, NULL);
        if (![SGConfiguration[@"enabled"] boolValue]) {
            SGSetSensorLoadState(@"notSelected");
            return;
        }
        if (SGURLViewService) {
            @synchronized (SGStateLock) {
                SGSelectionReasons = @[safariViewService ? @"safariViewServiceURL" : @"storeOverlayServiceURL"];
            }
            if (safariViewService)
                SGLoadURLViewServiceSupport("SGInstallSafariViewServiceURLHooks", @"urlSafariViewService");
            else
                SGLoadURLViewServiceSupport("SGInstallStoreOverlayURLHooks", @"urlStoreOverlayService");
            return;
        }
        // The substrate filter is broad; policy and actual runtime entry points narrow it here.
        BOOL explicitProcess = SGProcessRulePath && SGConfiguration[@"processes"][SGProcessRulePath] != nil;
        BOOL explicitApplication = SGBundleID && SGConfiguration[@"applications"][SGBundleID] != nil;
        BOOL explicitContainingApplication = SGContainingApplicationID && SGConfiguration[@"applications"][SGContainingApplicationID] != nil;
        NSMutableArray<NSString *> *selectionReasons = [NSMutableArray new];
        if (SGApplication) [selectionReasons addObject:@"thirdPartyApplication"];
        if (explicitContainingApplication) [selectionReasons addObject:@"containingApplicationRule"];
        if (explicitApplication) [selectionReasons addObject:@"applicationRule"];
        if (explicitProcess) [selectionReasons addObject:@"processRule"];
        @synchronized (SGStateLock) {
            SGSelectionReasons = [selectionReasons copy];
        }
        BOOL selected = SGConfigurationAppliesToProcess(SGConfiguration, SGBundleID, SGContainingApplicationID,
                                                        SGProcessRulePath, SGApplication);
        if (SGDirectApplication && (selected ||
            SGConfiguration[@"applications"][SGWebContentBundleID] || SGConfiguration[@"processes"][SGWebContentExecutable])) {
            BOOL installed = SGInstallWebMediaHost();
            // A WebContent-only rule can select this publisher without selecting its Apple host.
            if (installed && SGObservePreferences()) SGRefreshConfiguration(NO, NO, NULL);
            SGRegisterModule(@"webMediaHost", installed ? @"partial" : @"unavailable",
                             installed ? @[@"Scoped WebKit bootstrap support"] : @[]);
        }
        if (!selected) {
            SGSetSensorLoadState(@"notSelected");
            return;
        }
        if (scope == SGProcessScopeSystemService && !appBundle) {
            // Do not install sensor hooks on a system service's constructor stack.
            dispatch_async(dispatch_get_main_queue(), ^{
                SGRefreshConfiguration(NO, NO, NULL);
                if (SGConfigurationAppliesToProcess(SGConfiguration, SGBundleID, SGContainingApplicationID,
                                                     SGProcessRulePath, SGApplication))
                    SGLoadSensorSupport(SGWebContentSensorsNone);
            });
            return;
        }
        SGLoadSensorSupport(SGWebContentSensorsNone);
    }
}
