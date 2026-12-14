#import "SGCapabilities.h"
#import "SGCapabilityProbe.h"
#import <dlfcn.h>
#import <mach-o/loader.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static const char SGAudioToolboxPath[] = "/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox";
static const char SGAudioToolboxCorePath[] = "/System/Library/PrivateFrameworks/AudioToolboxCore.framework/AudioToolboxCore";
static const char SGReplayKitPath[] = "/System/Library/Frameworks/ReplayKit.framework/ReplayKit";

static const char *SGMicrophoneImplementationPath(const void *address) {
    if (!address) return NULL;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info image;
    if (!dladdr(address, &image) || !image.dli_fbase) return NULL;
    const struct mach_header_64 *header = image.dli_fbase;
    return header->magic == MH_MAGIC_64 ? image.dli_fname : NULL;
}

static BOOL SGHasAudioToolboxExport(void *toolbox, const char *symbol) {
    const char *owner = SGMicrophoneImplementationPath(dlsym(toolbox, symbol));
    return owner && (!strcmp(owner, SGAudioToolboxPath) || !strcmp(owner, SGAudioToolboxCorePath));
}

static BOOL SGHasAudioUnitMicrophonePath(void *toolbox) {
    // Required C Audio Unit entry points, also checked by SGInstallAudioHooks.
    // AudioToolbox can re-export their implementations from AudioToolboxCore.
    static const char *const symbols[] = {
        "AudioComponentInstanceNew", "AudioComponentInstanceDispose",
        "AudioUnitSetProperty", "AudioUnitGetProperty", "AudioUnitInitialize",
        "AudioUnitUninitialize", "AudioOutputUnitStart", "AudioOutputUnitStop",
        "AudioUnitRender",
    };
    for (NSUInteger i = 0; i < sizeof(symbols) / sizeof(*symbols); i++) {
        if (!SGHasAudioToolboxExport(toolbox, symbols[i])) return NO;
    }
    return YES;
}

static BOOL SGHasAudioQueueMicrophonePath(void *toolbox) {
    // Both input constructors use the same cleanup and stream-description APIs.
    // The offline backing queue and tap support are checked separately in the App.
    return SGHasAudioToolboxExport(toolbox, "AudioQueueDispose") &&
        SGHasAudioToolboxExport(toolbox, "AudioQueueGetProperty") &&
        (SGHasAudioToolboxExport(toolbox, "AudioQueueNewInput") ||
         SGHasAudioToolboxExport(toolbox, "AudioQueueNewInputWithDispatchQueue"));
}

static BOOL SGHasReplayKitMicrophonePath(void) {
    static void *replayKit;
    if (SGSystemFramework(&replayKit, SGReplayKitPath) != SGCapabilityPresent) return NO;
    Method capture = SGDeclaredMethod(objc_lookUpClass("RPScreenRecorder"),
        sel_registerName("startCaptureWithHandler:completionHandler:"));
    if (!capture) return NO;
    const char *owner = SGMicrophoneImplementationPath((const void *)method_getImplementation(capture));
    const char *blocks[] = {"@?", "@?"};
    return owner && !strcmp(owner, SGReplayKitPath) &&
        SGMethodHasSignature(capture, @encode(void), 2, blocks, NO);
}

SGCapability SGReadMicrophoneCapability(void) {
    static void *toolbox;
    if (SGSystemFramework(&toolbox, SGAudioToolboxPath) == SGCapabilityPresent &&
        (SGHasAudioUnitMicrophonePath(toolbox) || SGHasAudioQueueMicrophonePath(toolbox)))
        return SGCapabilityPresent;
    if (SGHasReplayKitMicrophonePath()) return SGCapabilityPresent;
    // Other recording and delivery paths have independent gates.
    return SGCapabilityUnconfirmed;
}
