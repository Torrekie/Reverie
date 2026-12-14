#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, SGMode) {
    SGModeNative = 0,
    SGModeUnavailable = 1,
    SGModeSpoof = 2,
};

typedef NS_ENUM(NSInteger, SGClipboardPolicy) {
    SGClipboardPolicyUnspecified,
    SGClipboardPolicyAllow,
    // Reuse the answer only during the current reader process's lifetime.
    SGClipboardPolicyAskOnFirstUse,
    SGClipboardPolicyAskEveryTime,
    SGClipboardPolicyDeny,
};

static inline BOOL SGIsApplicationBundle(NSBundle *bundle) {
    id type = bundle.infoDictionary[@"CFBundlePackageType"];
    return type ? [type isEqual:@"APPL"] : [bundle.bundleURL.pathExtension isEqual:@"app"];
}

FOUNDATION_EXPORT NSString *SGContainingApplicationIdentifier(NSBundle *bundle);
FOUNDATION_EXPORT NSString * const SGPreferencesIdentifier;
FOUNDATION_EXPORT NSString * const SGConfigurationKey;
FOUNDATION_EXPORT NSString * const SGPreferencesNotification;
FOUNDATION_EXPORT NSString * const SGConfigurationErrorDomain;
FOUNDATION_EXPORT NSArray<NSString *> *SGModuleIdentifiers(void);
FOUNDATION_EXPORT NSDictionary *SGDefaultConfiguration(void);
FOUNDATION_EXPORT BOOL SGAllProcessesInjectionScope(NSDictionary *configuration);
// This read uses the installed settings file and does not start a preferences client.
FOUNDATION_EXPORT NSDictionary *SGReadConfigurationFile(void);
FOUNDATION_EXPORT BOOL SGValidWiFiSSID(NSString *value);
FOUNDATION_EXPORT BOOL SGValidWiFiBSSID(NSString *value);
FOUNDATION_EXPORT BOOL SGValidURLScheme(NSString *value);
FOUNDATION_EXPORT NSDictionary *SGReadConfiguration(void);
FOUNDATION_EXPORT NSDictionary *SGReadConfigurationWithError(NSError **error);
// Settings can start with no overrides when it can read the installed settings domain.
FOUNDATION_EXPORT NSDictionary *SGReadConfigurationForSettings(void);
// Read the same saved configuration without mutating Cephei's main-thread observer state.
FOUNDATION_EXPORT NSDictionary *SGReadConfigurationSnapshotWithError(NSError **error);
// Success means the validated snapshot was submitted to Cephei, not an IPC or disk acknowledgement.
FOUNDATION_EXPORT BOOL SGWriteConfiguration(NSDictionary *configuration, NSError **error);
FOUNDATION_EXPORT BOOL SGConfigurationAppliesToProcess(NSDictionary *configuration, NSString *bundleID,
    NSString *containingApplicationID, NSString *executablePath, BOOL application);
// Effective policy retains the system's original authorization state.
FOUNDATION_EXPORT NSDictionary *SGEffectiveRule(NSDictionary *configuration, NSString *bundleID, NSString *containingApplicationID,
                                               NSString *executablePath, BOOL application,
                                               NSString *module);
FOUNDATION_EXPORT SGMode SGModeForRule(NSDictionary *rule);
// Unspecified leaves the native read alone when no policy applies.
FOUNDATION_EXPORT SGClipboardPolicy SGClipboardPolicyForRule(NSDictionary *rule);
