#import "SGRuntime.h"
#import <dlfcn.h>
#import <objc/runtime.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

// The public AVAudio voice-processing event enum has NSInteger storage.
typedef void (^SGSpeechActivityListener)(NSInteger);
static BOOL (*SGSpeechActivitySetOriginal)(id, SEL, SGSpeechActivityListener);

static BOOL SGSpeechActivitySet(id node, SEL selector, SGSpeechActivityListener listener) {
    if (!listener) return SGSpeechActivitySetOriginal(node, selector, nil);

    SGRealtimeMicrophoneModeReader readMode = SGReadRealtimeMicrophoneMode;
    return SGSpeechActivitySetOriginal(node, selector, ^(NSInteger event) {
        if (readMode() == SGModeNative) listener(event);
    });
}

static BOOL SGSpeechActivityMethodMatches(Class input, Method method) {
    if (!method || method == class_getInstanceMethod(class_getSuperclass(input), method_getName(method))) return NO;
    const char *image = class_getImageName(input);
    if (!image ||
        (strcmp(image, "/System/Library/Frameworks/AVFAudio.framework/AVFAudio") &&
         strcmp(image, "/System/Library/Frameworks/AVFoundation.framework/Frameworks/AVFAudio.framework/AVFAudio"))) return NO;

    const void *address = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    Dl_info owner = {0};
    if (!dladdr(address, &owner) || !owner.dli_fname || strcmp(owner.dli_fname, image)) return NO;

    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    return signature.numberOfArguments == 3 && !strcmp(signature.methodReturnType, @encode(BOOL)) &&
        !strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) &&
        !strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL)) &&
        !strcmp([signature getArgumentTypeAtIndex:2], "@?");
}

void SGInstallSpeechActivityHooks(void) {
    Class input = NSClassFromString(@"AVAudioInputNode");
    SEL selector = sel_registerName("setMutedSpeechActivityEventListener:");
    Method method = class_getInstanceMethod(input, selector);
    BOOL hooked = SGReadRealtimeMicrophoneMode && SGSpeechActivityMethodMatches(input, method) &&
        SGInstallInstanceHook(input, selector, (IMP)SGSpeechActivitySet, (IMP *)&SGSpeechActivitySetOriginal);
    SGRegisterModule(@"microphoneSpeechActivity", hooked ? @"partial" : @"unavailable", hooked ?
        @[@"Voice-processing speech activity from the audio engine is withheld during microphone protection."] : @[]);
}
