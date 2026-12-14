#import <Foundation/Foundation.h>
#import "../Shared/SGConfiguration.h"
#import "../Shared/SGClipboardRepresentation.h"

FOUNDATION_EXPORT NSDictionary *SGRule(NSString *module);
FOUNDATION_EXPORT SGMode SGCurrentMode(NSString *module);
@class UIPasteboard;
// Pass the selected general pasteboard after verifying an automatic content read.
// If still pending, the returned block cancels this read when its collection becomes invalid.
FOUNDATION_EXPORT dispatch_block_t SGDecideVerifiedClipboardRead(UIPasteboard *generalBoard, NSUUID *collectionID,
                                                                 SGClipboardCollectionCheck stillCurrent,
                                                                 dispatch_block_t (^present)(SGClipboardConsentReply),
                                                                 SGClipboardConsentReply completion);
// Called by a representation consumer once its SDK and actual general board are available.
// No SDK is loaded and no clipboard representation is requested during preparation.
FOUNDATION_EXPORT BOOL SGPrepareClipboardURLReader(UIPasteboard *generalBoard);
// Called synchronously inside the selected public.url request. The loader establishes
// the getter's origin for this board. Pass the UUID from the original representation request.
FOUNDATION_EXPORT dispatch_block_t SGRequestAutomaticClipboardURLWithPolicy(
    UIPasteboard *generalBoard, NSUUID *collectionID, SGClipboardCollectionCheck stillCurrent,
    SGClipboardConsentPresenter present, SGClipboardRepresentationError errorForAnswer,
    SGClipboardRepresentationLoad load, SGClipboardRepresentationReply reply);
// Retained for existing binaries. The former writer classification is ignored.
FOUNDATION_EXPORT dispatch_block_t SGRequestCurrentClipboardURLWithPolicy(
    UIPasteboard *generalBoard, BOOL confirmedOtherLocalWriter,
    NSUUID *collectionID, SGClipboardCollectionCheck stillCurrent, SGClipboardConsentPresenter present,
    SGClipboardRepresentationError errorForAnswer, SGClipboardRepresentationLoad load, SGClipboardRepresentationReply reply);
FOUNDATION_EXPORT BOOL SGInstallInstanceHook(Class cls, SEL selector, IMP replacement, IMP *original);
FOUNDATION_EXPORT BOOL SGInstallClassHook(Class cls, SEL selector, IMP replacement, IMP *original);
FOUNDATION_EXPORT BOOL SGInstallFunctionHook(const char *symbol, void *replacement, void **original);
typedef BOOL (*SGResolvedFunctionHook)(const char *symbol, void *address, void *replacement, void **original);
#if !defined(REVERIE_SENSOR_MODULE)
__attribute__((visibility("hidden")))
BOOL SGInstallResolvedFunctionHook(const char *symbol, void *address, void *replacement, void **original);
#endif
FOUNDATION_EXPORT void SGRegisterModule(NSString *name, NSString *state, NSArray<NSString *> *entries);
FOUNDATION_EXPORT void SGInstallMotionHooks(void);
__attribute__((visibility("hidden")))
void SGInstallMotionHooksWithResolvedInstaller(SGResolvedFunctionHook installResolvedHook);
FOUNDATION_EXPORT void SGInstallLegacyAccelerationHooks(void);
FOUNDATION_EXPORT void SGInstallHeadphoneHooks(void);
FOUNDATION_EXPORT void SGInstallDerivedMotionHooks(void);
FOUNDATION_EXPORT void SGInstallSensorHistoryHooks(void);
FOUNDATION_EXPORT void SGInstallLocationHooks(void);
FOUNDATION_EXPORT void SGInstallWebContentHeadingHooks(void);
FOUNDATION_EXPORT void SGInstallMapLocationHooks(void);
FOUNDATION_EXPORT void SGInstallDeviceHooks(void);
FOUNDATION_EXPORT void SGInstallCaptureHooks(BOOL notifyVirtualRunningKVO);
@class AVCaptureSession;
struct SGARCaptureMethods;
FOUNDATION_EXPORT BOOL SGCaptureSupportsARFrames(void);
FOUNDATION_EXPORT void SGConfigureARCapture(AVCaptureSession *session, id owner, const struct SGARCaptureMethods *methods,
    SEL start, void (*original)(id, SEL));
FOUNDATION_EXPORT void SGInstallDocumentCameraHooks(void);
FOUNDATION_EXPORT void SGInstallSystemCameraPickerHooks(void);
FOUNDATION_EXPORT NSDictionary *SGCapturePressureInterruptionInfo(NSString *name, id object, NSDictionary *info, const void *caller);
FOUNDATION_EXPORT void SGInstallPhotoReadHooks(void);
FOUNDATION_EXPORT void SGInstallARHooks(void);
void SGInstallARHooksWithResolvedInstaller(SGResolvedFunctionHook install);
FOUNDATION_EXPORT void SGInstallAudioHooks(void);
FOUNDATION_EXPORT void SGInstallAudioQueueHooks(void);
FOUNDATION_EXPORT void SGInstallRecorderHooks(void);
FOUNDATION_EXPORT void SGInstallEngineHooks(void);
FOUNDATION_EXPORT void SGInstallSpeechActivityHooks(void);
FOUNDATION_EXPORT void SGInstallReplayKitHooks(void);
FOUNDATION_EXPORT void SGInstallWiFiHooks(SGResolvedFunctionHook installResolvedHook);
FOUNDATION_EXPORT void SGInstallCellularHooks(void);
FOUNDATION_EXPORT void SGInstallNetworkPathHooks(SGResolvedFunctionHook installResolvedHook);
FOUNDATION_EXPORT void SGInstallResearchHooks(void);
FOUNDATION_EXPORT void SGInstallScreenCaptureKitHooks(void);
FOUNDATION_EXPORT void SGInstallPhotosHooks(void);
FOUNDATION_EXPORT void SGInstallIdentityHooks(void);
FOUNDATION_EXPORT void SGInstallVPNHooks(void);
FOUNDATION_EXPORT void SGInstallURLHooks(void);
FOUNDATION_EXPORT void SGInstallAppListHooks(void);

// The loader passes this C boundary explicitly; it does not depend on Substrate
// opening the loader's exports with RTLD_GLOBAL.
typedef struct {
    NSDictionary *(*rule)(NSString *module);
    SGMode (*mode)(NSString *module);
    SGMode (*modeForRule)(NSDictionary *rule);
    BOOL (*instanceHook)(Class cls, SEL selector, IMP replacement, IMP *original);
    BOOL (*classHook)(Class cls, SEL selector, IMP replacement, IMP *original);
    BOOL (*functionHook)(const char *symbol, void *replacement, void **original);
    void (*registerModule)(NSString *name, NSString *state, NSArray<NSString *> *entries);
} SGHostInterface;

// The extended installer passes the reader separately to keep the original host ABI.
typedef SGMode (*SGRealtimeMicrophoneModeReader)(void);
typedef void (*SGCaptureModeReader)(SGMode *camera, SGMode *microphone);
typedef NSDictionary *(*SGURLServiceRuleReader)(NSString *bundleID, NSString *processPath);

#if defined(REVERIE_SENSOR_MODULE)
extern SGHostInterface SGHost;
extern SGRealtimeMicrophoneModeReader SGReadRealtimeMicrophoneMode;
extern SGCaptureModeReader SGReadCaptureModes;
#define SGRule(module) SGHost.rule(module)
#define SGCurrentMode(module) SGHost.mode(module)
#define SGModeForRule(rule) SGHost.modeForRule(rule)
#define SGInstallInstanceHook(cls, sel, replacement, original) SGHost.instanceHook(cls, sel, replacement, original)
#define SGInstallClassHook(cls, sel, replacement, original) SGHost.classHook(cls, sel, replacement, original)
#define SGInstallFunctionHook(symbol, replacement, original) SGHost.functionHook(symbol, replacement, original)
#define SGRegisterModule(...) SGHost.registerModule(__VA_ARGS__)
#endif
