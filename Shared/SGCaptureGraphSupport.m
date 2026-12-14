#import "SGCaptureGraphSupport.h"
#import "SGSystemImagePath.h"
#import <CoreMedia/CMSampleBuffer.h>
#import <dlfcn.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static BOOL SGCaptureGraphImage(IMP implementation, Dl_info *info) {
    const void *address = (const void *)implementation;
#if __has_feature(ptrauth_calls)
    address = ptrauth_strip(address, ptrauth_key_function_pointer);
#endif
    return address && dladdr(address, info) && info->dli_fname;
}

static BOOL SGCaptureGraphStockImplementation(IMP implementation) {
    Dl_info info = {0};
    if (!SGCaptureGraphImage(implementation, &info)) return NO;
    return SGSystemImagePathMatches(info.dli_fname, "/System/Library/Frameworks/AVFoundation.framework/AVFoundation") ||
        SGSystemImagePathMatches(info.dli_fname, "/System/Library/PrivateFrameworks/AVFCapture.framework/AVFCapture");
}

static BOOL SGCaptureGraphTypeMatches(const char *actual, const char *expected) {
    return !strcmp(actual, expected) || (!strcmp(expected, @encode(id)) && actual[0] == '@' && actual[1] == '"');
}

static BOOL SGCaptureGraphSignatureMatches(const char *encoding, const char *result,
                                          NSUInteger count, const char *const *arguments) {
    if (!encoding) return NO;
    NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:encoding];
    if (signature.numberOfArguments != count + 2) return NO;
    const char *actualResult = signature.methodReturnType;
    // AVFCapture can mark its borrowed format description pointer const in the runtime encoding.
    if (result[0] == '^' && actualResult[0] == 'r') actualResult++;
    if (!SGCaptureGraphTypeMatches(actualResult, result) ||
        strcmp([signature getArgumentTypeAtIndex:0], @encode(id)) ||
        strcmp([signature getArgumentTypeAtIndex:1], @encode(SEL))) return NO;
    for (NSUInteger i = 0; i < count; i++) {
        if (!SGCaptureGraphTypeMatches([signature getArgumentTypeAtIndex:i + 2], arguments[i])) return NO;
    }
    return YES;
}

// CameraFallback may already route the two session actions. Verify the pair,
// then let the hook backend chain through the wrappers, never around them.
static BOOL SGCaptureGraphCameraFallback(Class session, Method method, Method (*lookup)(Class, SEL)) {
    SEL actions[] = {sel_registerName("startRunning"), sel_registerName("commitConfiguration")};
    SEL selector = method_getName(method);
    if (session != objc_lookUpClass("AVCaptureSession") || (selector != actions[0] && selector != actions[1])) return NO;
    Class bridge = objc_lookUpClass("TKCameraFallbackSessionBridgeV1");
    if (!bridge || class_getSuperclass(bridge) != objc_lookUpClass("NSObject")) return NO;
    SEL report = sel_registerName("predecessorForSessionClass:selector:replacement:");
    Method reporter = lookup(object_getClass(bridge), report);
    const char *arguments[] = {@encode(Class), @encode(SEL), @encode(IMP)};
    if (!reporter || !SGCaptureGraphSignatureMatches(method_getTypeEncoding(reporter), @encode(IMP), 3, arguments))
        return NO;
    IMP implementation = method_getImplementation(reporter);
    Dl_info owner, code;
    if (!dladdr((__bridge const void *)bridge, &owner) || !SGCaptureGraphImage(implementation, &code) ||
        owner.dli_fbase != code.dli_fbase) return NO;
    IMP (*previous)(Class, SEL, Class, SEL, IMP) = (void *)implementation;
    for (unsigned i = 0; i < 2; i++) {
        Method action = actions[i] == selector ? method : lookup(session, actions[i]);
        if (!action || !SGCaptureGraphSignatureMatches(method_getTypeEncoding(action), @encode(void), 0, NULL)) return NO;
        IMP wrapper = method_getImplementation(action);
        Dl_info source;
        if (!SGCaptureGraphImage(wrapper, &source) || source.dli_fbase != owner.dli_fbase ||
            !SGCaptureGraphStockImplementation(previous(bridge, report, session, actions[i], wrapper))) return NO;
    }
    return YES;
}

SGCapability SGCaptureGraphCapability(Method (*lookup)(Class, SEL), NSString **blockedEntry) {
    static const struct {
        const char *className;
        const char *selector;
        const char *result;
        NSUInteger argumentCount;
        const char *arguments[2];
        BOOL classMethod;
    } methods[] = {
        {"AVCaptureSession", "startRunning", @encode(void)},
        {"AVCaptureSession", "stopRunning", @encode(void)},
        {"AVCaptureSession", "isRunning", @encode(BOOL)},
        {"AVCaptureSession", "inputs", @encode(id)},
        {"AVCaptureSession", "outputs", @encode(id)},
        {"AVCaptureSession", "beginConfiguration", @encode(void)},
        {"AVCaptureSession", "commitConfiguration", @encode(void)},
        {"AVCaptureSession", "canAddInput:", @encode(BOOL), 1, {@encode(id)}},
        {"AVCaptureSession", "addInput:", @encode(void), 1, {@encode(id)}},
        {"AVCaptureSession", "addInputWithNoConnections:", @encode(void), 1, {@encode(id)}},
        {"AVCaptureSession", "removeInput:", @encode(void), 1, {@encode(id)}},
        {"AVCaptureSession", "addOutput:", @encode(void), 1, {@encode(id)}},
        {"AVCaptureSession", "addOutputWithNoConnections:", @encode(void), 1, {@encode(id)}},
        {"AVCaptureSession", "removeOutput:", @encode(void), 1, {@encode(id)}},
        {"AVCaptureSession", "canAddConnection:", @encode(BOOL), 1, {@encode(id)}},
        {"AVCaptureSession", "addConnection:", @encode(void), 1, {@encode(id)}},
        {"AVCaptureSession", "removeConnection:", @encode(void), 1, {@encode(id)}},
        {"AVCaptureOutput", "connectionWithMediaType:", @encode(id), 1, {@encode(id)}},
        {"AVCaptureVideoDataOutput", "setSampleBufferDelegate:queue:", @encode(void), 2, {@encode(id), @encode(dispatch_queue_t)}},
        {"AVCaptureVideoDataOutput", "sampleBufferDelegate", @encode(id)},
        {"AVCaptureVideoDataOutput", "sampleBufferCallbackQueue", @encode(dispatch_queue_t)},
        {"AVCaptureVideoDataOutput", "videoSettings", @encode(id)},
        {"AVCaptureAudioDataOutput", "setSampleBufferDelegate:queue:", @encode(void), 2, {@encode(id), @encode(dispatch_queue_t)}},
        {"AVCaptureAudioDataOutput", "sampleBufferDelegate", @encode(id)},
        {"AVCaptureAudioDataOutput", "sampleBufferCallbackQueue", @encode(dispatch_queue_t)},
        {"AVCaptureConnection", "connectionWithInputPorts:output:", @encode(id), 2, {@encode(id), @encode(id)}, YES},
        {"AVCaptureConnection", "inputPorts", @encode(id)},
        {"AVCaptureConnection", "output", @encode(id)},
        {"AVCaptureConnection", "isEnabled", @encode(BOOL)},
        {"AVCaptureInput", "ports", @encode(id)},
        {"AVCaptureDeviceInput", "device", @encode(id)},
        {"AVCaptureDevice", "hasMediaType:", @encode(BOOL), 1, {@encode(id)}},
        {"AVCaptureInputPort", "mediaType", @encode(id)},
        {"AVCaptureInputPort", "formatDescription", @encode(CMFormatDescriptionRef)},
    };
    for (NSUInteger i = 0; i < sizeof(methods) / sizeof(*methods); i++) {
        Class cls = objc_lookUpClass(methods[i].className);
        if (methods[i].classMethod) cls = object_getClass(cls);
        Method method = lookup(cls, sel_registerName(methods[i].selector));
        SGCapability capability = SGCapabilityPresent;
        if (!method) capability = SGCapabilityAbsent;
        // Settings can see a process-local replacement that does not exist in the target app.
        else if (!SGCaptureGraphStockImplementation(method_getImplementation(method)) &&
            !SGCaptureGraphCameraFallback(cls, method, lookup)) capability = SGCapabilityUnconfirmed;
        else if (!SGCaptureGraphSignatureMatches(method_getTypeEncoding(method), methods[i].result,
            methods[i].argumentCount, methods[i].arguments)) capability = SGCapabilityIncompatible;
        if (capability == SGCapabilityPresent) continue;
        if (blockedEntry) *blockedEntry = [NSString stringWithFormat:@"%s %c%s", methods[i].className,
            methods[i].classMethod ? '+' : '-', methods[i].selector];
        return capability;
    }

    static const struct { const char *protocol; const char *selector; } callbacks[] = {
        {"AVCaptureVideoDataOutputSampleBufferDelegate", "captureOutput:didOutputSampleBuffer:fromConnection:"},
        {"AVCaptureVideoDataOutputSampleBufferDelegate", "captureOutput:didDropSampleBuffer:fromConnection:"},
        {"AVCaptureAudioDataOutputSampleBufferDelegate", "captureOutput:didOutputSampleBuffer:fromConnection:"},
    };
    const char *arguments[] = {@encode(id), @encode(CMSampleBufferRef), @encode(id)};
    for (NSUInteger i = 0; i < sizeof(callbacks) / sizeof(*callbacks); i++) {
        Protocol *protocol = objc_getProtocol(callbacks[i].protocol);
        SEL selector = sel_registerName(callbacks[i].selector);
        struct objc_method_description description = protocol_getMethodDescription(protocol, selector, NO, YES);
        if (!description.types) description = protocol_getMethodDescription(protocol, selector, YES, YES);
        if (SGCaptureGraphSignatureMatches(description.types, @encode(void), 3, arguments)) continue;
        if (blockedEntry) *blockedEntry = [NSString stringWithFormat:@"%s -%s", callbacks[i].protocol, callbacks[i].selector];
        return description.types ? SGCapabilityIncompatible : SGCapabilityAbsent;
    }
    return SGCapabilityPresent;
}
