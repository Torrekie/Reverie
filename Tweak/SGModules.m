#import "SGRuntime.h"
#import "SGFrameworkHooks.h"
#import "SGMotionAccess.h"
#import "SGFusionAccess.h"

SGHostInterface SGHost;
SGRealtimeMicrophoneModeReader SGReadRealtimeMicrophoneMode;
SGCaptureModeReader SGReadCaptureModes;

__attribute__((visibility("default"))) void SGInstallWebContentSensorHooks(const SGHostInterface *host) {
    SGHost = *host;
    SGInstallMotionHooks();
    SGInstallMotionReadHooks();
    SGInstallFusionReadHooks();
    SGInstallWebContentHeadingHooks();
}

__attribute__((visibility("default"))) void SGInstallWebContentAudioHooks(
    const SGHostInterface *host, SGRealtimeMicrophoneModeReader readMicrophoneMode) {
    SGHost = *host;
    SGReadRealtimeMicrophoneMode = readMicrophoneMode;
    SGInstallAudioHooks();
}

__attribute__((visibility("default"))) void SGInstallWebContentMediaHooks(
    const SGHostInterface *host, SGRealtimeMicrophoneModeReader readMicrophoneMode, SGCaptureModeReader readCaptureModes) {
    SGReadCaptureModes = readCaptureModes;
    SGInstallWebContentAudioHooks(host, readMicrophoneMode);
    SGInstallCaptureHooks(YES);
}

__attribute__((visibility("default"))) void SGInstallSensorHooksWithPolicyV2(
    const SGHostInterface *host, SGRealtimeMicrophoneModeReader readMicrophoneMode, SGCaptureModeReader readCaptureModes,
    SGResolvedFunctionHook installResolvedHook) {
    SGHost = *host;
    SGReadRealtimeMicrophoneMode = readMicrophoneMode;
    SGReadCaptureModes = readCaptureModes;
    SGInstallDeviceHooks();
    SGInstallMotionHooksWithResolvedInstaller(installResolvedHook);
    SGInstallLegacyAccelerationHooks();
    SGInstallDerivedMotionHooks();
    SGInstallSensorHistoryHooks();
    SGInstallMotionReadHooks();
    SGInstallFusionReadHooks();
    SGInstallLocationHooks();
    SGInstallMapLocationHooks();
    SGInstallCaptureHooks(NO);
    SGInstallDocumentCameraHooks();
    SGInstallSystemCameraPickerHooks();
    SGInstallARHooksWithResolvedInstaller(installResolvedHook);
    SGInstallAudioHooks();
    SGInstallAudioQueueHooks();
    SGInstallRecorderHooks();
    SGInstallEngineHooks();
    SGInstallSpeechActivityHooks();
    SGInstallReplayKitHooks();
    SGInstallOptionalFrameworkHooks();
    SGInstallURLHooks();
    SGInstallAppListHooks();
    SGInstallIdentityHooks();
    SGInstallWiFiHooks(installResolvedHook);
    SGInstallCellularHooks();
    SGInstallNetworkPathHooks(installResolvedHook);
    SGInstallResearchHooks();
}

__attribute__((visibility("default"))) void SGInstallSensorHooksWithPolicy(
    const SGHostInterface *host, SGRealtimeMicrophoneModeReader readMicrophoneMode, SGCaptureModeReader readCaptureModes) {
    SGInstallSensorHooksWithPolicyV2(host, readMicrophoneMode, readCaptureModes, NULL);
}

__attribute__((visibility("default"))) void SGInstallSensorHooksWithRealtimePolicy(
    const SGHostInterface *host, SGRealtimeMicrophoneModeReader readMicrophoneMode) {
    SGInstallSensorHooksWithPolicy(host, readMicrophoneMode, NULL);
}

__attribute__((visibility("default"))) void SGInstallSensorHooks(const SGHostInterface *host) {
    SGInstallSensorHooksWithRealtimePolicy(host, NULL);
}
