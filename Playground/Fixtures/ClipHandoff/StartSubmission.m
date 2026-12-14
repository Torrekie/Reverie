#import "SGFrameworkHooks.h"
#import "SGRuntime.h"
#import "SGScreenCaptureCheck.h"
#import <objc/message.h>
#import <objc/runtime.h>

extern Method SGSubmissionMethod(Class cls, const char *path, const char *name, const char *encoding);

static NSString *L(NSString *key) { return NSLocalizedStringFromTable(key, @"Handoff", nil); }

typedef void (^SGStartReply)(NSError *);
typedef void (*SGStartRequest)(id, SEL, NSString *, NSDictionary *, NSDictionary *, NSString *,
                               NSDictionary *, NSString *, SGStartReply);
typedef BOOL (*SGMicrophoneRead)(id, SEL);
typedef NS_ENUM(unsigned, SGStartFlag) { SGNotObserved, SGOff, SGOn };

typedef struct {
    NSUInteger serializers, reads, submissions;
    BOOL sameConfiguration, sameDictionary;
    SGStartFlag getter, encoded, submitted;
} SGStartReading;

typedef struct {
    __unsafe_unretained id stream;
    __strong id configuration;
    __strong NSDictionary *properties;
    BOOL serializing;
    SGStartReading reading;
} SGStartScope;

static Method SGConfigMethod, SGMicrophoneMethod, SGSerializeMethod, SGRequestMethod;
static SGScreenCaptureStreamConfigIMP SGSerialize;
static SGMicrophoneRead SGMicrophone;
static SGStartRequest SGRequest;
static BOOL SGInstalledStart;
static _Thread_local SGStartScope *SGCurrentStart;
static SGStartReading SGLastStart;

static SGStartFlag SGReadFlag(NSDictionary *properties) {
    if (![properties isKindOfClass:NSDictionary.class]) return SGNotObserved;
    id flag = properties[@"SCStreamPropertiesMicrophoneEnabled"];
    if (![flag isKindOfClass:NSNumber.class]) return SGNotObserved;
    return [flag isEqualToNumber:@YES] ? SGOn : [flag isEqualToNumber:@NO] ? SGOff : SGNotObserved;
}

static BOOL SGObserveMicrophone(id configuration, SEL selector) {
    BOOL enabled = SGMicrophone(configuration, selector);
    SGStartScope *scope = SGCurrentStart;
    if (scope && scope->serializing) {
        scope->reading.reads++;
        scope->reading.sameConfiguration = configuration == scope->configuration;
        scope->reading.getter = enabled ? SGOn : SGOff;
    }
    return enabled;
}

static id SGObserveSerialize(id stream, SEL selector) {
    SGStartScope *scope = SGCurrentStart;
    if (!scope || scope->stream != stream) return SGSerialize(stream, selector);
    scope->reading.serializers++;
    scope->serializing = YES;
    id result = SGSerialize(stream, selector);
    scope->serializing = NO;
    // Keep this exact object alive until the synchronous start returns. Never copy or log it.
    scope->properties = result;
    scope->reading.encoded = SGReadFlag(result);
    return result;
}

static void SGObserveRequest(id proxy, SEL selector, NSString *streamID, NSDictionary *filter,
                             NSDictionary *preserved, NSString *transactionID, NSDictionary *properties,
                             NSString *token, SGStartReply completion) {
    SGStartScope *scope = SGCurrentStart;
    if (scope) {
        scope->reading.submissions++;
        scope->reading.sameDictionary = properties && properties == scope->properties;
        scope->reading.submitted = SGReadFlag(properties);
    }
    SGRequest(proxy, selector, streamID, filter, preserved, transactionID, properties, token, completion);
}

// This entry is called directly by the dedicated check app, only for its own stream.
// A submission on another thread or after start returns supplies no identity evidence.
void SGObserveCaptureStart(id stream, SEL selector, SGStartReply completion) {
    SGScreenCaptureStreamConfigIMP config = (SGScreenCaptureStreamConfigIMP)method_getImplementation(SGConfigMethod);
    SGStartScope scope = {.stream = stream, .configuration = config(stream, method_getName(SGConfigMethod))};
    SGSerialize = (SGScreenCaptureStreamConfigIMP)method_getImplementation(SGSerializeMethod);
    SGMicrophone = (SGMicrophoneRead)method_getImplementation(SGMicrophoneMethod);
    method_setImplementation(SGSerializeMethod, (IMP)SGObserveSerialize);
    method_setImplementation(SGMicrophoneMethod, (IMP)SGObserveMicrophone);
    if (!SGInstalledStart) SGRequest = (SGStartRequest)method_setImplementation(SGRequestMethod, (IMP)SGObserveRequest);
    SGCurrentStart = &scope;
    @try {
        ((void (*)(id, SEL, SGStartReply))objc_msgSend)(stream, selector, completion);
    } @finally {
        SGCurrentStart = NULL;
        if (!SGInstalledStart) method_setImplementation(SGRequestMethod, (IMP)SGRequest);
        method_setImplementation(SGMicrophoneMethod, (IMP)SGMicrophone);
        method_setImplementation(SGSerializeMethod, (IMP)SGSerialize);
        SGLastStart = scope.reading;
    }
}

static SGMode SGMute(NSString *module) {
    return [module isEqualToString:@"microphone"] ? SGModeSpoof : SGModeNative;
}

static BOOL SGInstall(Class cls, SEL selector, IMP replacement, IMP *original) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;
    *original = method_getImplementation(method);
    if (!class_addMethod(cls, selector, replacement, method_getTypeEncoding(method)))
        *original = method_setImplementation(class_getInstanceMethod(cls, selector), replacement);
    // On the protected start, let the product verify the untouched native
    // proxy first. Count only requests that it forwards to that predecessor.
    if (method == SGRequestMethod) {
        SGRequest = (SGStartRequest)*original;
        *original = (IMP)SGObserveRequest;
    }
    if (selector == sel_registerName("startCaptureWithCompletionHandler:")) SGInstalledStart = YES;
    return YES;
}

static void SGRegister(NSString *name, NSString *state, NSArray<NSString *> *entries) {}
SGHostInterface SGHost = {.mode = SGMute, .instanceHook = SGInstall, .registerModule = SGRegister};

NSString *SGPrepareStartCheck(void) {
    if (![SGScreenCaptureCheck isAvailable]) return L(@"ScreenCaptureKit could not be loaded");
    Class stream = objc_lookUpClass("SCStream");
    Class config = objc_lookUpClass("SCStreamConfiguration");
    SGConfigMethod = SGSubmissionMethod(stream, SGScreenCaptureImage, "streamConfig", "@16@0:8");
    SGSerializeMethod = SGSubmissionMethod(stream, SGScreenCaptureImage, "serializeStreamProperties", "@16@0:8");
    SGMicrophoneMethod = SGSubmissionMethod(config, SGScreenCaptureImage, "captureMicrophone", "B16@0:8");
    if (!SGConfigMethod || !SGSerializeMethod || !SGMicrophoneMethod ||
        !SGSubmissionMethod(config, SGScreenCaptureImage, "capturesAudio", "B16@0:8") ||
        !SGSubmissionMethod(config, SGScreenCaptureImage, "setCapturesAudio:", "v20@0:8B16") ||
        !SGSubmissionMethod(stream, SGScreenCaptureImage, "startCaptureWithCompletionHandler:", "v24@0:8@?16"))
        return L(@"Could not verify the stream configuration methods.");
    SGScreenCaptureSupport support;
    SGReadScreenCaptureSupport(&support);
    if (!support.submitStart) return L(@"Could not verify the capture request and its reply.");
    SGRequestMethod = class_getInstanceMethod(support.startProxy, sel_registerName(SGScreenCaptureStartRequestName));
    return nil;
}

BOOL SGBeginStartCheck(BOOL mute) {
    SGLastStart = (SGStartReading){0};
    if (!mute) return YES;
    // Keep the first run free of Reverie's policy. Only install it for the second start.
    SGInstallScreenCaptureKitHooks();
    return SGInstalledStart;
}

static NSString *SGFlagText(SGStartFlag flag) {
    return flag == SGOn ? L(@"On") : flag == SGOff ? L(@"Off") : L(@"Not available");
}

NSString *SGStartCheckResult(BOOL mute, BOOL selected, NSUInteger frames, BOOL *matched) {
    SGStartReading r = SGLastStart;
    BOOL unique = r.serializers == 1 && r.reads == 1 && r.submissions == 1;
    SGStartFlag expected = mute ? SGOff : SGOn;
    *matched = unique && selected && frames && r.sameConfiguration && r.sameDictionary &&
        r.encoded == expected && r.submitted == expected && r.getter == expected;
    return [NSString stringWithFormat:
        L(@"%@\nMicrophone selected %@, %lu frames\nSerializations %lu, reads %lu, requests %lu\nSame configuration %@, same dictionary %@\nGetter %@, encoded %@, submitted %@"),
        *matched ? L(@"Matched") : L(@"Not confirmed"), selected ? L(@"Yes") : L(@"No"), (unsigned long)frames,
        (unsigned long)r.serializers, (unsigned long)r.reads, (unsigned long)r.submissions,
        unique ? (r.sameConfiguration ? L(@"Yes") : L(@"No")) : L(@"Not available"),
        unique ? (r.sameDictionary ? L(@"Yes") : L(@"No")) : L(@"Not available"),
        SGFlagText(r.getter), SGFlagText(r.encoded), SGFlagText(r.submitted)];
}
