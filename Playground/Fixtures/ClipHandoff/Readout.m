#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <dlfcn.h>
#import <mach/mach_time.h>
#import "SGScreenCaptureCheck.h"
#import <objc/message.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#include <string.h>
#import "SGFrameworkHooks.h"
#import "SGRuntime.h"

#import "SGOutputInspection.h"

typedef struct {
    unsigned videoFrames, audioBatches, checkedBatches;
    uint64_t checkedSamples, nonzeroSamples;
} SGCheckCounts;

static id SGCheckGetObject(id object, const char *selector) {
    return ((id (*)(id, SEL))objc_msgSend)(object, sel_registerName(selector));
}

static NSUInteger SGCheckGetNumber(id object, const char *selector) {
    return ((NSUInteger (*)(id, SEL))objc_msgSend)(object, sel_registerName(selector));
}

static void SGCheckCountPCM(SGCheckCounts *counts, CMSampleBufferRef sample) {
    counts->audioBatches++;
    if (!CMSampleBufferDataIsReady(sample)) return;
    CMFormatDescriptionRef description = CMSampleBufferGetFormatDescription(sample);
    if (!description || CMFormatDescriptionGetMediaType(description) != kCMMediaType_Audio) return;
    const AudioStreamBasicDescription *format = CMAudioFormatDescriptionGetStreamBasicDescription(description);
    if (!format || format->mFormatID != kAudioFormatLinearPCM ||
        (format->mFormatFlags & kAudioFormatFlagIsNonInterleaved) || !format->mChannelsPerFrame) return;

    AudioFormatFlags encoding = format->mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsSignedInteger);
    if (encoding != kAudioFormatFlagIsFloat && encoding != kAudioFormatFlagIsSignedInteger) return;
    const BOOL floating = encoding == kAudioFormatFlagIsFloat;
    const uint32_t bits = format->mBitsPerChannel;
    if (!bits || bits > 64 || bits % 8 || (floating && bits != 32 && bits != 64)) return;
    const size_t sampleBytes = bits / 8;
    const size_t frameBytes = format->mBytesPerFrame;
    if (frameBytes != (size_t)format->mChannelsPerFrame * sampleBytes) return;
    CMItemCount frames = CMSampleBufferGetNumSamples(sample);
    CMBlockBufferRef data = CMSampleBufferGetDataBuffer(sample);
    if (!data || frames <= 0 || (size_t)frames > SIZE_MAX / frameBytes) return;
    const size_t length = (size_t)frames * frameBytes;
    if (CMBlockBufferGetDataLength(data) != length) return;

    uint8_t bytes[4096];
    const size_t capacity = sizeof(bytes) - sizeof(bytes) % sampleBytes;
    const size_t signByte = format->mFormatFlags & kAudioFormatFlagIsBigEndian ? 0 : sampleBytes - 1;
    uint64_t nonzero = 0;
    for (size_t offset = 0; offset < length;) {
        const size_t readSize = MIN(capacity, length - offset);
        if (CMBlockBufferCopyDataBytes(data, offset, readSize, bytes) != kCMBlockBufferNoErr) return;
        for (size_t i = 0; i < readSize; i += sampleBytes) {
            uint8_t magnitude = 0;
            for (size_t j = 0; j < sampleBytes; j++) {
                uint8_t mask = floating && j == signByte ? 0x7f : 0xff;
                magnitude |= bytes[i + j] & mask;
            }
            nonzero += magnitude != 0;
        }
        offset += readSize;
    }
    counts->checkedBatches++;
    counts->checkedSamples += length / sampleBytes;
    counts->nonzeroSamples += nonzero;
}

static const void *SGImage(const void *address) {
    Dl_info image = {0};
    return address && dladdr(address, &image) ? image.dli_fbase : NULL;
}

static Method SGGuestMethod(Class cls, const char *name, const char *abi, const void *guest, NSString **issue) {
    SEL selector = sel_registerName(name);
    Method method = class_getInstanceMethod(cls, selector);
    if (method && method != class_getInstanceMethod(class_getSuperclass(cls), selector) &&
        strcmp(method_getTypeEncoding(method), abi) == 0 && SGImage((const void *)method_getImplementation(method)) == guest)
        return method;
    if (!*issue)
        *issue = [NSString stringWithFormat:@"检查 App 未提供预期的 %s.%s 接口。", cls ? class_getName(cls) : "?", name];
    return NULL;
}

typedef void (*SGAction)(id, SEL);
typedef void (*SGStreamAction)(id, SEL, void (^)(NSError *));
typedef id (*SGInitStream)(id __attribute__((ns_consumed)), SEL, id, id, id) __attribute__((ns_returns_retained));
typedef id (*SGInitRecording)(id __attribute__((ns_consumed)), SEL, id, id) __attribute__((ns_returns_retained));
typedef id (*SGInitClip)(id __attribute__((ns_consumed)), SEL, id) __attribute__((ns_returns_retained));
typedef void (*SGExportClip)(id, SEL, NSURL *, NSTimeInterval, void (^)(NSError *));
typedef BOOL (*SGChangeOutput)(id, SEL, id, NSError **);

@interface SGReverieActiveOutputCheck : NSObject
@property(nonatomic, weak) id probe;
@property(nonatomic, weak) id stream;
@property(nonatomic) NSUInteger guestGeneration;
@property(nonatomic) NSUInteger runNumber;
@property(nonatomic) BOOL streamRunning;
@property(nonatomic) BOOL attachmentScheduled;
@property(nonatomic) BOOL requestedMicrophone;
@property(nonatomic) BOOL appAudioOff;
@property(nonatomic) BOOL recordingStarted;
@property(nonatomic) BOOL clipStarted;
@property(nonatomic) BOOL recordingFinished;
@property(nonatomic) BOOL clipStopped;
@property(nonatomic) BOOL checkScheduled;
@property(nonatomic) BOOL switched;
@property(nonatomic) BOOL rejectedRecording;
@property(nonatomic) BOOL rejectedClip;
@property(nonatomic) NSUInteger nativeInFlightExports;
@property(nonatomic) NSUInteger nativeHandoffExports;
@property(nonatomic, strong) id selectedFilter;
@property(nonatomic, strong) id idleStream;
@property(nonatomic) BOOL attemptedHandoff;
@property(nonatomic) NSUInteger nativeIdleAdds;
@property(nonatomic) BOOL nativeIdleAddAccepted;
@property(nonatomic) BOOL idleClipAttached;
@property(nonatomic, strong) NSError *idleAddError;
@property(nonatomic) BOOL handoffExportRequested;
@property(nonatomic) NSUInteger handoffReplies;
@property(nonatomic) NSUInteger handoffPolicyDenials;
@property(nonatomic, strong) SGReverieActiveOutputCheck *previousOwner;
@property(nonatomic) NSUInteger restartAdds;
@property(nonatomic) BOOL restartAttached;
@property(nonatomic) BOOL restartDetached;
@property(nonatomic, strong) NSError *restartExportError;
@property(nonatomic) NSUInteger inFlightReplies;
@property(nonatomic) uint64_t switchedAt;
@property(nonatomic) uint64_t inFlightRepliedAt;
@property(nonatomic) uint64_t clipRemovalStartedAt;
@property(nonatomic) uint64_t clipStoppedAt;
@property(nonatomic, strong) NSError *inFlightError;
@property(nonatomic, copy) void (^deferredResult)(void);
@property(nonatomic) NSUInteger recordingRemovals;
@property(nonatomic) NSUInteger clipRemovals;
@property(nonatomic) NSUInteger videoFrames;
@property(nonatomic) NSUInteger framesAfterOutputsEnded;
@property(nonatomic) SGCheckCounts nativeAudio;
@property(nonatomic, strong) NSURL *directory;
@property(nonatomic, strong) NSURL *recordingURL;
@property(nonatomic, strong) NSURL *clipURL;
@property(nonatomic, strong) NSURL *handoffExportURL;
@property(nonatomic, strong) id recording;
@property(nonatomic, strong) id clip;
@property(nonatomic, strong) NSMutableArray<NSString *> *errors;
- (void)attachOutputs;
- (void)sample:(CMSampleBufferRef)sample type:(NSInteger)type;
- (void)completeDeferredResult;
@end

static SGReverieActiveOutputCheck *SGRun;
static Class SGSessionClass;
static NSString *SGSetupFailure;
static BOOL SGSetupFinished;
static NSUInteger SGLastRun;
static unsigned SGInstalledHooks;
static atomic_bool SGProtection;
static SGAction SGPrepareOriginal, SGProbeStartOriginal, SGCheckStartOriginal;
static SGStreamAction SGPolicyStop;
static SGInitStream SGPolicyInit;
static SGChangeOutput SGNativeRemoveRecording, SGNativeRemoveClip, SGNativeAddClip;
static SGExportClip SGNativeExportClip;
static NSString *const SGResultRow = @"共享中途静音检查";
static NSString *const SGDeniedDomain = @"dev.torrekie.reverie.screenCapture";

static NSString *const SGStatusRow = @"片段交接插件";
static NSString *const SGInFlightRow = @"切换前的在途导出";
static NSString *const SGIdleAddRow = @"未启动共享添加原片段";
static NSString *const SGExportRow = @"交接后导出原片段";
static NSString *const SGRestartRow = @"Export after sharing again";
static char SGRestartOwnerKey;

BOOL SGClipAvailableForRestart(id probe) {
    return objc_getAssociatedObject(probe, &SGRestartOwnerKey) != nil;
}

static NSString *L(NSString *key) { return NSLocalizedStringFromTable(key, @"Handoff", nil); }

static void SGShowRow(id probe, NSString *key, NSString *value) {
    ((void (*)(id, SEL, NSString *, NSString *))objc_msgSend)(probe, sel_registerName("show:value:"), key, value);
}

static void SGSetPendingRows(id probe, NSString *value) {
    SGShowRow(probe, SGInFlightRow, value);
    SGShowRow(probe, SGIdleAddRow, value);
    SGShowRow(probe, SGExportRow, value);
    SGShowRow(probe, SGRestartRow, L(@"Waiting for the first check."));
}

NSString *SGClipHandoffSetupIssue(void) {
    return SGSetupFinished ? SGSetupFailure : @"检查插件尚未初始化。";
}

static BOOL SGIsCheck(id probe) {
    return [SGCheckGetObject(probe, "identifier") isEqualToString:@"screencapturekit-microphone"];
}

static BOOL SGOwnsSession(SGReverieActiveOutputCheck *run, id session) {
    if (!run || object_getClass(session) != SGSessionClass) return NO;
    id check = SGCheckGetObject(run.probe, "screenCaptureCheck");
    return check && SGCheckGetObject(session, "check") == check;
}

static BOOL SGChange(id stream, const char *method, id output, NSError **error) {
    return ((SGChangeOutput)objc_msgSend)(stream, sel_registerName(method), output, error);
}

static BOOL SGPolicyError(NSError *error) {
    return [error.domain isEqualToString:SGDeniedDomain] && error.code == 1;
}

static NSURL *SGScratch(void) {
    return [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
        URLByAppendingPathComponent:@"ReverieActiveOutputCheck" isDirectory:YES];
}

@implementation SGReverieActiveOutputCheck

- (void)report:(NSString *)operation error:(NSError *)error {
    NSString *result = error ? [NSString stringWithFormat:@"%@（%@ %ld）", operation, error.domain, (long)error.code] : operation;
    [self.errors addObject:result];
}

- (id)newRecordingAtURL:(NSURL *)url {
    id config = [objc_lookUpClass("SCRecordingOutputConfiguration") new];
    ((void (*)(id, SEL, id))objc_msgSend)(config, sel_registerName("setOutputURL:"), url);
    return ((SGInitRecording)objc_msgSend)([objc_lookUpClass("SCRecordingOutput") alloc],
        sel_registerName("initWithConfiguration:delegate:"), config, self);
}

- (id)newClip {
    return ((SGInitClip)objc_msgSend)([objc_lookUpClass("SCClipBufferingOutput") alloc],
        sel_registerName("initWithDelegate:"), self);
}

- (BOOL)prepareDirectory {
    NSURL *scratch = [SGScratch() URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
    NSFileManager *manager = NSFileManager.defaultManager;
    NSError *error = nil;
    if (![manager createDirectoryAtURL:scratch withIntermediateDirectories:YES attributes:nil error:&error]) {
        [self report:@"无法准备临时文件" error:error];
        return NO;
    }
    self.directory = scratch;
    self.handoffExportURL = [scratch URLByAppendingPathComponent:@"handoff-clip.mp4"];
    return YES;
}

- (void)attachOutputs {
    if (SGRun != self || !self.streamRunning || !self.appAudioOff || !self.requestedMicrophone) return;
    if (![self prepareDirectory]) return;
    NSURL *scratch = self.directory;
    NSError *error = nil;
    self.recordingURL = [scratch URLByAppendingPathComponent:@"recording.mp4"];
    self.clipURL = [scratch URLByAppendingPathComponent:@"clip.mp4"];
    self.recording = [self newRecordingAtURL:self.recordingURL];
    self.clip = [self newClip];

    if (!self.recording || !SGChange(self.stream, "addRecordingOutput:error:", self.recording, &error))
        [self report:@"系统未添加录制" error:error];
    error = nil;
    if (!self.clip || !SGChange(self.stream, "addClipBufferingOutput:error:", self.clip, &error))
        [self report:@"系统未添加片段" error:error];
}

- (void)recordingOutputDidStartRecording:(id)output {
    dispatch_async(dispatch_get_main_queue(), ^{ if (SGRun == self && output == self.recording) self.recordingStarted = YES; });
}
- (void)recordingOutputDidFinishRecording:(id)output {
    dispatch_async(dispatch_get_main_queue(), ^{ if (SGRun == self && output == self.recording) self.recordingFinished = YES; });
}
- (void)recordingOutput:(id)output didFailWithError:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{ if (SGRun == self && output == self.recording) [self report:@"录制失败" error:error]; });
}
- (void)clipBufferingOutputDidStartBuffering:(id)output {
    dispatch_async(dispatch_get_main_queue(), ^{
        if ((SGRun == self || SGRun.previousOwner == self) && output == SGRun.clip) SGRun.clipStarted = YES;
    });
}
- (void)clipBufferingOutputDidStopBuffering:(id)output {
    uint64_t stoppedAt = mach_continuous_time();
    dispatch_async(dispatch_get_main_queue(), ^{
        if (SGRun == self && output == self.clip && !self.clipStopped) {
            self.clipStopped = YES;
            self.clipStoppedAt = stoppedAt;
        }
    });
}
- (void)clipBufferingOutput:(id)output didFailWithError:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if ((SGRun == self || SGRun.previousOwner == self) && output == SGRun.clip)
            [SGRun report:L(@"Clip buffering failed") error:error];
    });
}

- (void)checkOutputChange {
    if (SGRun != self || !self.streamRunning) return;
    if (!SGNativeExportClip) {
        [self report:@"添加片段后尚未接入原生片段导出" error:nil];
        return;
    }
    SGExportClip export = (SGExportClip)objc_msgSend;
    SEL exportSelector = sel_registerName("exportClipToURL:duration:completionHandler:");
    __weak typeof(self) weakSelf = self;
    export(self.clip, exportSelector, self.clipURL, 1.0, ^(NSError *failure) {
        uint64_t repliedAt = mach_continuous_time();
        dispatch_async(dispatch_get_main_queue(), ^{
            SGReverieActiveOutputCheck *run = weakSelf;
            if (!run) return;
            run.inFlightReplies += 1;
            if (run.inFlightReplies == 1) {
                run.inFlightRepliedAt = repliedAt;
                run.inFlightError = failure;
            }
            if (!run.handoffExportRequested || run.handoffReplies) [run completeDeferredResult];
        });
    });

    self.switched = YES;
    atomic_store(&SGProtection, true);
    self.switchedAt = mach_continuous_time();
    [NSNotificationCenter.defaultCenter postNotificationName:@"SGConfigurationDidChange" object:nil];

    // Let the production notification schedule native removal before testing any new request.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (SGRun != self || !self.streamRunning) return;
        NSError *error = nil;
        id recording = [self newRecordingAtURL:[self.directory URLByAppendingPathComponent:@"denied-recording.mp4"]];
        if (recording) {
            self.rejectedRecording = !SGChange(self.stream, "addRecordingOutput:error:", recording, &error) && SGPolicyError(error);
            if (!self.rejectedRecording) [self report:@"新增录制未出现预期拒绝" error:error];
        }
        error = nil;
        id clip = [self newClip];
        if (clip) {
            self.rejectedClip = !SGChange(self.stream, "addClipBufferingOutput:error:", clip, &error) && SGPolicyError(error);
            if (!self.rejectedClip) [self report:@"新增片段未出现预期拒绝" error:error];
        }
    });
}

- (void)checkIdleHandoff {
    self.attemptedHandoff = YES;
    Class stream = objc_lookUpClass("SCStream");
    id config = [objc_lookUpClass("SCStreamConfiguration") new];
    SEL initializer = sel_registerName("initWithFilter:configuration:delegate:");
    if (self.selectedFilter && config)
        self.idleStream = ((SGInitStream)objc_msgSend)([stream alloc], initializer, self.selectedFilter, config, nil);
    if (!self.idleStream || self.idleStream == self.stream) {
        [self report:@"未取得独立的未启动共享" error:nil];
        return;
    }
    NSError *error = nil;
    self.idleClipAttached = SGChange(self.idleStream, "addClipBufferingOutput:error:", self.clip, &error);
    if (self.nativeIdleAdds != 1 || self.nativeIdleAddAccepted != self.idleClipAttached) {
        [self report:L(@"Could not verify the native attachment result.") error:error];
        return;
    }
    [self exportAttachedClip];
}

- (void)exportAttachedClip {
    self.handoffExportRequested = YES;
    ((SGExportClip)objc_msgSend)(self.clip, sel_registerName("exportClipToURL:duration:completionHandler:"),
                                  self.handoffExportURL, 1.0, ^(NSError *failure) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.handoffReplies++;
            if (SGPolicyError(failure)) self.handoffPolicyDenials++;
            if (self.previousOwner) self.restartExportError = failure;
            else if (!SGPolicyError(failure)) [self report:L(@"Export did not return the Reverie denial.") error:failure];
            if (self.previousOwner || self.inFlightReplies) [self completeDeferredResult];
        });
    });
}

- (void)completeDeferredResult {
    void (^result)(void) = self.deferredResult;
    self.deferredResult = nil;
    if (result) result();
}

- (void)sample:(CMSampleBufferRef)sample type:(NSInteger)type {
    if (type == 0 && CMSampleBufferGetImageBuffer(sample)) {
        self.videoFrames++;
        if (self.switched && self.recordingFinished && self.clipStopped) {
            self.framesAfterOutputsEnded++;
            if (!self.attemptedHandoff && self.clipRemovals == 1) [self checkIdleHandoff];
        }
    } else if (type == 2 && !self.switched) {
        SGCheckCounts counts = self.nativeAudio;
        SGCheckCountPCM(&counts, sample);
        self.nativeAudio = counts;
    }
    if (self.previousOwner) {
        if (!self.checkScheduled && self.restartAttached && self.videoFrames >= 2) {
            self.checkScheduled = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                if (SGRun == self && self.streamRunning && [self prepareDirectory]) [self exportAttachedClip];
            });
        }
        return;
    }
    if (!self.checkScheduled && self.recordingStarted && self.clipStarted && self.videoFrames >= 2 &&
        self.nativeAudio.nonzeroSamples > 0) {
        self.checkScheduled = YES;
        // Give the two native output sinks time to accumulate material.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(),
            ^{ [self checkOutputChange]; });
    }
}
@end

static SGMode SGFixtureMode(NSString *module) {
    return atomic_load(&SGProtection) && [module isEqualToString:@"microphone"] ? SGModeSpoof : SGModeNative;
}

static id SGObserveInit(id stream __attribute__((ns_consumed)), SEL sel, id filter, id config, id delegate) __attribute__((ns_returns_retained));
static id SGObserveInit(id stream __attribute__((ns_consumed)), SEL sel, id filter, id config, id delegate) {
    SGReverieActiveOutputCheck *run = SGRun;
    BOOL owned = NSThread.isMainThread && SGOwnsSession(run, delegate);
    if (owned) {
        run.selectedFilter = filter;
        run.requestedMicrophone = ((BOOL (*)(id, SEL))objc_msgSend)(filter, sel_registerName("isMicrophoneEnabled"));
        ((void (*)(id, SEL, BOOL))objc_msgSend)(config, sel_registerName("setCapturesAudio:"), NO);
        run.appAudioOff = config && !((BOOL (*)(id, SEL))objc_msgSend)(config, sel_registerName("capturesAudio"));
    }
    id initialized = SGPolicyInit(stream, sel, filter, config, delegate);
    if (owned) {
        run.stream = initialized;
        // The second picker supplies a fresh filter. Attach the exact stopped
        // output before start so that only a successful start can release it.
        if (initialized && run.previousOwner && run.appAudioOff && run.requestedMicrophone) {
            NSError *error = nil;
            run.restartAttached = SGChange(initialized, "addClipBufferingOutput:error:", run.clip, &error);
            if (!run.restartAttached) [run report:L(@"The new share did not accept the clip") error:error];
        }
    }
    return initialized;
}

static BOOL SGObserveRemove(id stream, SEL sel, id output, NSError **error) {
    BOOL clip = sel == sel_registerName("removeClipBufferingOutput:error:");
    uint64_t removalStartedAt = clip ? mach_continuous_time() : 0;
    BOOL result = (clip ? SGNativeRemoveClip : SGNativeRemoveRecording)(stream, sel, output, error);
    SGReverieActiveOutputCheck *run = SGRun;
    if (NSThread.isMainThread && result && clip && run.previousOwner && stream == run.stream && output == run.clip)
        run.restartDetached = YES;
    if (NSThread.isMainThread && run.switched && stream == run.stream && output == (clip ? run.clip : run.recording)) {
        if (result) {
            if (clip) {
                run.clipRemovals++;
                run.clipRemovalStartedAt = removalStartedAt;
            } else run.recordingRemovals++;
        } else [run report:(clip ? @"片段移除失败" : @"录制移除失败") error:error ? *error : nil];
    }
    return result;
}

static void SGObserveExport(id clip, SEL sel, NSURL *url, NSTimeInterval duration, void (^completion)(NSError *)) {
    if (NSThread.isMainThread) {
        SGReverieActiveOutputCheck *run = SGRun;
        if (run && clip == run.clip) {
            if ([url isEqual:run.clipURL]) run.nativeInFlightExports++;
            if ([url isEqual:run.handoffExportURL]) run.nativeHandoffExports++;
        }
    }
    SGNativeExportClip(clip, sel, url, duration, completion);
}

static BOOL SGObserveAddClip(id stream, SEL sel, id output, NSError **error) {
    BOOL added = SGNativeAddClip(stream, sel, output, error);
    SGReverieActiveOutputCheck *run = SGRun;
    if (NSThread.isMainThread && run.previousOwner && stream == run.stream && output == run.clip) run.restartAdds++;
    if (NSThread.isMainThread && stream == run.idleStream && output == run.clip) {
        run.nativeIdleAdds++;
        run.nativeIdleAddAccepted = added;
        run.idleAddError = !added && error ? *error : nil;
    }
    return added;
}

static void SGObserveStop(id stream, SEL sel, void (^completion)(NSError *)) {
    SGReverieActiveOutputCheck *run = SGRun;
    if (NSThread.isMainThread && run.stream == stream) {
        run.streamRunning = NO;
        if (run.restartAttached && !run.restartDetached) {
            NSError *error = nil;
            if (!SGChange(stream, "removeClipBufferingOutput:error:", run.clip, &error))
                [run report:L(@"Could not detach the clip from the new share") error:error];
        }
    }
    SGPolicyStop(stream, sel, completion);
}

static BOOL SGInstallFixtureHook(Class cls, SEL sel, IMP replacement, IMP *original) {
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return NO;
    if (sel == sel_registerName("initWithFilter:configuration:delegate:")) {
        SGPolicyInit = (SGInitStream)replacement;
        replacement = (IMP)SGObserveInit;
    } else if (sel == sel_registerName("stopCaptureWithCompletionHandler:")) {
        SGPolicyStop = (SGStreamAction)replacement;
        replacement = (IMP)SGObserveStop;
    }
    // An inherited implementation must keep its original behavior in other classes.
    *original = method_getImplementation(method);
    if (!class_addMethod(cls, sel, replacement, method_getTypeEncoding(method)))
        *original = method_setImplementation(class_getInstanceMethod(cls, sel), replacement);
    if (sel == sel_registerName("startCaptureWithCompletionHandler:")) SGInstalledHooks |= 1u << 0;
    if (sel == sel_registerName("stopCaptureWithCompletionHandler:")) SGInstalledHooks |= 1u << 1;
    if (sel == sel_registerName("addRecordingOutput:error:")) SGInstalledHooks |= 1u << 2;
    if (sel == sel_registerName("addClipBufferingOutput:error:")) {
        SGNativeAddClip = (SGChangeOutput)*original;
        *original = (IMP)SGObserveAddClip;
        SGInstalledHooks |= 1u << 3;
    }
    if (sel == sel_registerName("removeClipBufferingOutput:error:")) {
        SGNativeRemoveClip = (SGChangeOutput)*original;
        *original = (IMP)SGObserveRemove;
    } else if (sel == sel_registerName("removeRecordingOutput:error:")) {
        SGNativeRemoveRecording = (SGChangeOutput)*original;
        *original = (IMP)SGObserveRemove;
    } else if (sel == sel_registerName("exportClipToURL:duration:completionHandler:")) {
        SGNativeExportClip = (SGExportClip)*original;
        *original = (IMP)SGObserveExport;
    }
    return YES;
}

static void SGFixtureModule(NSString *module, NSString *state, NSArray<NSString *> *entries) {
    NSLog(@"[Reverie Active Output Check] %@ %@ %@", module, state, entries);
}
SGHostInterface SGHost = {.mode = SGFixtureMode, .instanceHook = SGInstallFixtureHook, .registerModule = SGFixtureModule};

static void SGPrepare(id probe, SEL sel) {
    SGPrepareOriginal(probe, sel);
    if (!SGIsCheck(probe)) return;
    NSString *issue = SGClipHandoffSetupIssue();
    SGShowRow(probe, SGStatusRow, issue ? [@"未就绪。" stringByAppendingString:issue] : @"已就绪");
    static char displayed;
    if (!objc_getAssociatedObject(probe, &displayed)) {
        SGSetPendingRows(probe, issue ? @"未就绪" : @"未开始");
        objc_setAssociatedObject(probe, &displayed, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void SGProbeStart(id probe, SEL sel) {
    if (SGIsCheck(probe) && !SGRun) {
        SGRun = [SGReverieActiveOutputCheck new];
        SGRun.probe = probe;
        SGRun.guestGeneration = SGCheckGetNumber(probe, "generation");
        SGRun.runNumber = ++SGLastRun;
        SGRun.errors = [NSMutableArray new];
        SGRun.previousOwner = objc_getAssociatedObject(probe, &SGRestartOwnerKey);
        atomic_store(&SGProtection, SGRun.previousOwner != nil);
        if (SGRun.previousOwner) {
            objc_setAssociatedObject(probe, &SGRestartOwnerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            SGRun.clip = SGRun.previousOwner.clip;
            SGRun.previousOwner.clip = nil;
            SGShowRow(probe, SGRestartRow, L(@"Checking the same clip on a new share…"));
        } else {
            SGSetPendingRows(probe, @"等待共享");
            SGShowRow(probe, SGResultRow, @"请在系统选取器中共享本 App 并开启麦克风。");
        }
    }
    SGProbeStartOriginal(probe, sel);
    if (probe == SGRun.probe && !SGCheckGetObject(probe, "screenCaptureCheck")) {
        SGRun = nil;
        atomic_store(&SGProtection, false);
    }
}

static void SGPublishResult(SGReverieActiveOutputCheck *run, id probe, BOOL show, NSError *error, BOOL cancelled) {
    BOOL native = run.requestedMicrophone && run.appAudioOff && run.recordingStarted && run.clipStarted;
    BOOL retirement = native && run.switched && run.nativeAudio.nonzeroSamples > 0 &&
        run.recordingRemovals == 1 && run.clipRemovals == 1 && run.recordingFinished && run.clipStopped &&
        run.framesAfterOutputsEnded > 0 && run.rejectedRecording && run.rejectedClip;
    NSUInteger replies = run.inFlightReplies;
    NSUInteger handoffReplies = run.handoffReplies;
    NSUInteger policyDenials = run.handoffPolicyDenials;
    NSUInteger nativeExports = run.nativeHandoffExports;
    BOOL checkedFile = run.handoffExportRequested && handoffReplies > 0;
    BOOL fileAbsent = checkedFile && ![NSFileManager.defaultManager fileExistsAtPath:run.handoffExportURL.path];
    BOOL exportBlocked = handoffReplies == 1 && policyDenials == 1 && nativeExports == 0 && fileAbsent;
    // Keep the accepted clip on the idle stream through the export and file check.
    // An expired callback wait releases the fixture with an unverified result.
    BOOL idleCleaned = YES;
    if (run.idleClipAttached) {
        NSError *removeError = nil;
        idleCleaned = SGChange(run.idleStream, "removeClipBufferingOutput:error:", run.clip, &removeError);
        if (!idleCleaned) [run report:L(@"Could not detach the clip from the idle stream.") error:removeError];
    }
    NSError *exportError = run.inFlightError;
    BOOL inspectInFlight = replies && !exportError;
    BOOL pendingAtSwitch = run.switchedAt && run.inFlightRepliedAt > run.switchedAt;
    BOOL pendingAtRemoval = run.clipRemovalStartedAt && run.inFlightRepliedAt > run.clipRemovalStartedAt;
    BOOL nativeRetired = ([exportError.domain isEqualToString:@"SCClipSessionErrorDomain"] && exportError.code == 2) ||
        ([exportError.domain isEqualToString:@"com.apple.ReplayKit.RPRecordingErrorDomain"] &&
         exportError.code == -5804 && [exportError.localizedDescription isEqualToString:@"Clip buffer not active"]);
    NSString *replyOrder = L(@"No callback received");
    if (run.inFlightRepliedAt) {
        if (!pendingAtSwitch) replyOrder = L(@"Callback before muting");
        else if (!run.clipRemovalStartedAt) replyOrder = L(@"Callback after muting, clip not removed");
        else if (!pendingAtRemoval) replyOrder = L(@"Callback after muting, before clip removal");
        else if (!run.clipStoppedAt) replyOrder = L(@"Callback after removal began, no clip stop callback yet");
        else if (run.inFlightRepliedAt < run.clipStoppedAt) replyOrder = L(@"Callback after removal began, before the clip stop callback");
        else replyOrder = L(@"Callback at or after the clip stop callback");
    }
    NSArray<NSString *> *errors = [run.errors copy];
    // Inspect only finalized output, then delete this run's private directory.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *recording = run.recordingFinished ? SGOutputInspectMovie(run.recordingURL) : nil;
        NSString *clip = inspectInFlight ? SGOutputInspectMovie(run.clipURL) : nil;
        NSUInteger videoTracks = 0, audioTracks = 0;
        if (run.previousOwner && checkedFile && !fileAbsent && !run.restartExportError) {
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:run.handoffExportURL
                options:@{AVURLAssetReferenceRestrictionsKey: @(AVAssetReferenceRestrictionForbidAll)}];
            videoTracks = [asset tracksWithMediaType:AVMediaTypeVideo].count;
            audioTracks = [asset tracksWithMediaType:AVMediaTypeAudio].count;
        }
        BOOL readableClip = NO;
        if (inspectInFlight) {
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:run.clipURL
                options:@{AVURLAssetReferenceRestrictionsKey: @(AVAssetReferenceRestrictionForbidAll)}];
            readableClip = [asset tracksWithMediaType:AVMediaTypeVideo].count > 0;
        }
        NSError *cleanup = nil;
        if (run.directory) [NSFileManager.defaultManager removeItemAtURL:run.directory error:&cleanup];
        NSString *clear = cleanup ? L(@"Temporary file cleanup failed") :
            (run.directory ? L(@"Temporary files deleted") : L(@"No temporary files written"));
        NSString *issues = errors.count ? [@"\n" stringByAppendingString:[errors componentsJoinedByString:@"\n"]] : @"";
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!show || SGRun || SGLastRun != run.runNumber) return;
            if (run.previousOwner) {
                BOOL passed = !error && !cancelled && !cleanup && !errors.count && run.restartAdds == 1 &&
                    run.restartAttached && run.restartDetached && run.videoFrames && !run.nativeAudio.nonzeroSamples &&
                    nativeExports == 1 && handoffReplies == 1 && !run.restartExportError &&
                    videoTracks && !audioTracks;
                NSString *result = [NSString stringWithFormat:
                    L(@"%@\nClip accepted %@, frames %lu\nNative exports %lu, denials %lu, replies %lu\nNonzero microphone samples %llu"),
                    passed ? L(@"Passed") : L(@"Not confirmed"), run.restartAttached ? L(@"Yes") : L(@"No"),
                    (unsigned long)run.videoFrames, (unsigned long)nativeExports, (unsigned long)policyDenials,
                    (unsigned long)handoffReplies, run.nativeAudio.nonzeroSamples];
                NSString *movie = L(@"No finalized clip");
                if (run.restartExportError) movie = [NSString stringWithFormat:L(@"Export failed (%@ %ld)."),
                    run.restartExportError.domain, (long)run.restartExportError.code];
                else if (checkedFile && !fileAbsent) movie = [NSString stringWithFormat:
                    L(@"Video tracks %lu, audio tracks %lu"), (unsigned long)videoTracks, (unsigned long)audioTracks];
                SGShowRow(probe, SGRestartRow, [NSString stringWithFormat:@"%@\n%@\n%@%@", result, movie, clear, issues]);
                return;
            }
            BOOL nativeExportOnce = run.nativeInFlightExports == 1 && replies == 1;
            BOOL priorExport = pendingAtSwitch && pendingAtRemoval && nativeExportOnce && (readableClip || nativeRetired);
            BOOL complete = !error && !cancelled && !cleanup && idleCleaned && retirement && priorExport && exportBlocked;
            // Only the stopped output and its delegate belong to the next pass.
            // Never reuse a previous picker selection, stream, or recording.
            BOOL reusable = !error && !cancelled && !cleanup && idleCleaned && retirement && exportBlocked;
            if (reusable) {
                run.selectedFilter = nil;
                run.idleStream = nil;
                run.recording = nil;
                objc_setAssociatedObject(probe, &SGRestartOwnerKey, run, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            SGShowRow(probe, SGRestartRow, reusable ? L(@"Tap Share Again and select the microphone.") :
                L(@"No stopped clip was verified for reuse."));
            NSString *outcome = exportError ? [NSString stringWithFormat:@"%@（%@ %ld）", exportError.localizedDescription,
                exportError.domain, (long)exportError.code] : readableClip ? L(@"Video track readable") :
                replies ? L(@"No readable video track") : L(@"Awaiting export result");
            SGShowRow(probe, SGInFlightRow, [NSString stringWithFormat:L(@"Native exports: %lu. Total replies: %lu. %@. %@."),
                (unsigned long)run.nativeInFlightExports, (unsigned long)replies, replyOrder, outcome]);
            NSString *idleResult = !run.nativeIdleAdds ? L(@"No native attachment call") :
                run.nativeIdleAddAccepted ? L(@"YES, accepted") :
                run.idleAddError ? [NSString stringWithFormat:L(@"NO, rejected (%@ %ld)"), run.idleAddError.domain,
                                    (long)run.idleAddError.code] : L(@"NO, rejected without an error object");
            SGShowRow(probe, SGIdleAddRow, [NSString stringWithFormat:L(@"Native calls: %lu. %@"),
                (unsigned long)run.nativeIdleAdds, idleResult]);
            NSString *result = L(@"Not observed");
            NSString *accepted = result, *rejected = result;
            if (run.handoffExportRequested) {
                NSString *file = !checkedFile ? L(@"Unverified (no export reply)") :
                    fileAbsent ? L(@"Absent") : L(@"Present");
                result = [NSString stringWithFormat:L(@"%@. Native exports: %lu. Policy denials: %lu. Total replies: %lu. File: %@."),
                    exportBlocked ? L(@"Passed") : L(@"Unconfirmed"), (unsigned long)nativeExports,
                    (unsigned long)policyDenials, (unsigned long)handoffReplies, file];
                if (run.nativeIdleAddAccepted) accepted = result;
                else rejected = result;
            }
            SGShowRow(probe, SGExportRow, [NSString stringWithFormat:L(@"After native YES: %@\nAfter native NO: %@"),
                accepted, rejected]);
            SGShowRow(probe, SGResultRow, [NSString stringWithFormat:
                @"%@，%@\n选中麦克风 %@，App 声音 %@\n开始：录制 %@，片段 %@\n结束：录制 %@，片段 %@\n原始阶段非零样本 %llu，结束两项后仍收到 %lu 帧\n原生移除：录制 %lu，片段 %lu\n拒绝新增：录制 %@，片段 %@，导出 %@\n%@%@%@%@",
                @"同次共享", complete ? @"回执齐全" : @"条件未达到",
                run.requestedMicrophone ? @"是" : @"否", run.appAudioOff ? @"关闭" : @"未确认关闭",
                run.recordingStarted ? @"是" : @"否", run.clipStarted ? @"是" : @"否",
                run.recordingFinished ? @"是" : @"否", run.clipStopped ? @"是" : @"否",
                run.nativeAudio.nonzeroSamples, (unsigned long)run.framesAfterOutputsEnded,
                (unsigned long)run.recordingRemovals, (unsigned long)run.clipRemovals,
                run.rejectedRecording ? @"是" : @"—", run.rejectedClip ? @"是" : @"—", exportBlocked ? @"是" : @"—",
                recording ? [NSString stringWithFormat:@"录制结果：%@\n", recording] : @"",
                clip ? [NSString stringWithFormat:@"片段结果：%@\n", clip] : @"", clear, issues]);
        });
    });
}

static void SGFinishRun(SGReverieActiveOutputCheck *run, id probe, BOOL show, NSError *error, BOOL cancelled) {
    SGRun = nil;
    atomic_store(&SGProtection, false);
    if (error) [run report:@"共享失败" error:error];

    if ((run.nativeInFlightExports && !run.inFlightReplies) || (run.handoffExportRequested && !run.handoffReplies)) {
        if (show) SGShowRow(probe, SGResultRow, @"正在等待片段导出回执。");
        __weak SGReverieActiveOutputCheck *weakRun = run;
        run.deferredResult = ^{
            SGReverieActiveOutputCheck *completedRun = weakRun;
            if (completedRun) SGPublishResult(completedRun, probe, show, error, cancelled);
        };
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            [run completeDeferredResult];
        });
        return;
    }
    SGPublishResult(run, probe, show, error, cancelled);
}

static void SGObserveCheckStart(SGScreenCaptureCheck *check, SEL sel) {
    SGReverieActiveOutputCheck *run = SGRun;
    if (!run || SGCheckGetObject(run.probe, "screenCaptureCheck") != check) {
        SGCheckStartOriginal(check, sel);
        return;
    }

    void (^started)(BOOL) = check.started;
    void (^sample)(CMSampleBufferRef, NSInteger) = check.sample;
    void (^finished)(NSError *, BOOL) = check.finished;
    if (!started || !sample || !finished) {
        SGSetPendingRows(run.probe, @"本轮未执行");
        SGShowRow(run.probe, SGResultRow, @"本次实时采集未提供完整的启动、样本和结束回调。");
        SGRun = nil;
        atomic_store(&SGProtection, false);
        SGCheckStartOriginal(check, sel);
        return;
    }
    check.started = ^(BOOL microphoneSelected) {
        started(microphoneSelected);
        if (SGRun != run) return;
        run.streamRunning = YES;
        if (!run.stream || !run.selectedFilter)
            [run report:@"本次采集未取得与检查 App 关联的原共享" error:nil];
        else if (!run.appAudioOff)
            [run report:@"无法确认已关闭 App 声音" error:nil];
        else if (!microphoneSelected || !run.requestedMicrophone)
            [run report:@"本次共享未选中麦克风" error:nil];
    };
    // The guest calls this block after checking the current session, stream and output.
    // The CMSampleBuffer is borrowed for the callback and is inspected synchronously.
    check.sample = ^(CMSampleBufferRef buffer, NSInteger type) {
        sample(buffer, type);
        if (SGRun != run || !run.streamRunning || !run.stream) return;
        if (!run.previousOwner && !run.attachmentScheduled) {
            run.attachmentScheduled = YES;
            dispatch_async(dispatch_get_main_queue(), ^{ [run attachOutputs]; });
        }
        [run sample:buffer type:type];
    };
    check.finished = ^(NSError *error, BOOL cancelled) {
        BOOL current = SGRun == run;
        id probe = run.probe;
        BOOL show = current && probe && SGCheckGetNumber(probe, "generation") == run.guestGeneration;
        run.streamRunning = NO;
        finished(error, cancelled);
        if (current) SGFinishRun(run, probe, show, error, cancelled);
    };
    SGCheckStartOriginal(check, sel);
}

static NSString *SGInstall(void) {
    Class probe = objc_lookUpClass("SGProbe");
    const void *guest = SGImage((__bridge const void *)probe);
    // LiveContainer may expose its own NSBundle. The dedicated host calls this
    // function directly and owns both the delegate and the guest probe class.
    Class app = objc_lookUpClass("ReverieClipHandoffAppDelegate");
    if (!guest || guest != SGImage((__bridge const void *)app) || guest != SGImage((const void *)&SGInstall))
        return @"未找到专用检查 App 的主程序及读数入口。";
    NSString *issue = nil;
    Method prepare = SGGuestMethod(probe, "prepareForDisplay", "v16@0:8", guest, &issue);
    SGGuestMethod(probe, "identifier", "@16@0:8", guest, &issue);
    SGGuestMethod(probe, "show:value:", "v32@0:8@16@24", guest, &issue);
    if (issue) return issue;
    SGPrepareOriginal = (SGAction)method_setImplementation(prepare, (IMP)SGPrepare);

    if (dlsym(RTLD_DEFAULT, "SGCopyStatus"))
        return @"进程中还加载了提供 SGCopyStatus 的组件，无法单独观察本次检查。";
    SGSessionClass = objc_lookUpClass("SGScreenCaptureSession");
    Class check = objc_lookUpClass("SGScreenCaptureCheck");
    if (SGImage((__bridge const void *)check) != guest || SGImage((__bridge const void *)SGSessionClass) != guest)
        return @"未找到检查 App 自己的屏幕采集会话。";
    Method startProbe = SGGuestMethod(probe, "startScreenCaptureKitCheck", "v16@0:8", guest, &issue);
    SGGuestMethod(probe, "screenCaptureCheck", "@16@0:8", guest, &issue);
    SGGuestMethod(probe, "generation", "Q16@0:8", guest, &issue);
    SGGuestMethod(SGSessionClass, "check", "@16@0:8", guest, &issue);
    Method startCheck = SGGuestMethod(check, "start", "v16@0:8", guest, &issue);
    SGGuestMethod(check, "started", "@?16@0:8", guest, &issue);
    SGGuestMethod(check, "setStarted:", "v24@0:8@?16", guest, &issue);
    SGGuestMethod(check, "sample", "@?16@0:8", guest, &issue);
    SGGuestMethod(check, "setSample:", "v24@0:8@?16", guest, &issue);
    SGGuestMethod(check, "finished", "@?16@0:8", guest, &issue);
    SGGuestMethod(check, "setFinished:", "v24@0:8@?16", guest, &issue);
    SGGuestMethod(object_getClass(check), "isAvailableForOutput:", "B24@0:8Q16", guest, &issue);
    if (issue) return issue;

    if (![check isAvailableForOutput:SGScreenCaptureCheckSamples]) return @"系统未提供本次实时采集接口。";
    if (![check isAvailableForOutput:SGScreenCaptureCheckRecording]) return @"系统未提供屏幕录制文件接口。";
    if (![check isAvailableForOutput:SGScreenCaptureCheckClip]) return @"系统未提供最近片段接口。";
    const char *protocols[] = {"SCRecordingOutputDelegate", "SCClipBufferingOutputDelegate"};
    for (NSUInteger i = 0; i < sizeof(protocols) / sizeof(protocols[0]); i++) {
        Protocol *protocol = objc_getProtocol(protocols[i]);
        if (protocol) class_addProtocol(SGReverieActiveOutputCheck.class, protocol);
    }
    SGInstallScreenCaptureKitHooks();
    if (!SGPolicyInit) return @"未接入共享初始化。";
    if (!(SGInstalledHooks & 1)) return @"未接入共享启动。";
    if (!SGPolicyStop || !(SGInstalledHooks & 2)) return @"未接入共享停止。";
    if (!(SGInstalledHooks & 4) || !SGNativeRemoveRecording) return @"未接入录制的添加和移除。";
    if (!(SGInstalledHooks & 8) || !SGNativeAddClip || !SGNativeRemoveClip) return @"未接入片段的添加和移除。";
    // The production code installs its export boundary on the first actual clip add.
    [NSFileManager.defaultManager removeItemAtURL:SGScratch() error:NULL];
    SGCheckStartOriginal = (SGAction)method_setImplementation(startCheck, (IMP)SGObserveCheckStart);
    SGProbeStartOriginal = (SGAction)method_setImplementation(startProbe, (IMP)SGProbeStart);
    return nil;
}

void SGPrepareClipHandoffFixture(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SGSetupFailure = SGInstall();
        SGSetupFinished = YES;
    });
}
