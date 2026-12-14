#import <Foundation/Foundation.h>
#import <objc/runtime.h>

typedef NS_ENUM(NSUInteger, SGClipboardCapability) {
    SGClipboardCapabilityUnconfirmed,
    SGClipboardCapabilityLegacy,
    SGClipboardCapabilitySystemManaged,
};

typedef NS_ENUM(NSUInteger, SGClipboardRepresentationForm) {
    SGClipboardRepresentationUnsupported,
    SGClipboardRepresentationWithoutDataOwner,
    SGClipboardRepresentationWithDataOwner,
    SGClipboardRepresentationWithoutAuthentication,
};

// Compare against a system install name, allowing the simulator's RuntimeRoot.
BOOL SGClipboardSystemImagePath(const char * _Nullable path, const char * _Nonnull installName);

// Confirms the original system method and its complete typed protocol reply.
// This establishes the client ABI, not service behavior or native error codes.
SGClipboardRepresentationForm SGClipboardRepresentationFormForMethod(Method _Nullable method);

typedef struct {
    SGClipboardCapability capability;
    // Positive evidence from UIKit already loaded in the current process.
    BOOL systemPasteControl;
    // Native confirmation inferred from the running system version when the
    // complete loaded UIKit contract has not been confirmed.
    BOOL confirmationFromSystemVersion;
    // Confirmed original client representation ABI. Read origin is checked separately.
    BOOL automaticReadBoundary;
    // The loaded Pasteboard framework exports the confirmed change event name.
    // Actual observer registration and availability are separate runtime facts.
    BOOL changeNotifications;
    // Build support only, not helper installation, reachability or presentation.
    BOOL presenterProtocolBuilt;
} SGClipboardRuntimeFacts;

SGClipboardRuntimeFacts SGReadClipboardRuntimeFacts(void);
// Describes native confirmation, independently of Reverie's protection.
// The facts distinguish a loaded UIKit contract from system-version inference.
SGClipboardCapability SGReadClipboardCapability(void);
// The client representation ABI supports the app-side automatic-read boundary.
BOOL SGSupportsAutomaticClipboardBlocking(void);
// The client boundary, confirmed change tracking and this build support questions.
// Does not establish service reachability, peer authentication or presentation.
BOOL SGSupportsClipboardConsentPresentation(void);
// Resolves the native event name without obtaining a pasteboard or its contents.
NSString * _Nullable SGClipboardChangeNotificationName(void);
BOOL SGClipboardUsesChangeNotifications(void);
