// Build from the repository root with the macOS SDK:
// clang -fobjc-arc -fblocks -ITweak -IShared Playground/Fixtures/ClipHandoff/HostHandoffCheck.m
//   Tweak/SGScreenCaptureKit.m Tweak/SGAudioSample.m -framework Foundation -framework CoreMedia -o check
#import "SGRuntime.h"
#import "SGFrameworkHooks.h"
#import <CoreMedia/CoreMedia.h>
#import <objc/runtime.h>
#include <stdio.h>
#include <stdlib.h>

typedef void (^Reply)(NSError *);
static NSError *nativeError;
static SGMode mode;
static BOOL accepted;
static const char *step;

#define CHECK(e) do { if (!(e)) { fprintf(stderr, "FAIL idle-add=%s %s: %s\n", \
    accepted ? "YES" : "NO", step, #e); exit(1); } } while (0)

@interface HostConfig : NSObject
@property(nonatomic) BOOL captureMicrophone;
@end
@implementation HostConfig
@end

@interface HostClip : NSObject
@property(nonatomic) unsigned exports;
- (void)exportClipToURL:(NSURL *)url duration:(NSTimeInterval)duration completionHandler:(Reply)reply;
@end
@implementation HostClip
- (void)exportClipToURL:(NSURL *)url duration:(NSTimeInterval)duration completionHandler:(Reply)reply {
    self.exports++;
    reply(nil);
}
@end

@interface HostStream : NSObject
@property(nonatomic, strong) HostConfig *config;
@property(nonatomic) BOOL allowAdd;
@property(nonatomic) BOOL replaceProperties;
@property(nonatomic) unsigned adds, removes, starts, stops;
@property(nonatomic, strong) id recording;
@property(nonatomic) unsigned recordingRemoves;
@property(nonatomic, copy) Reply startReply;
@property(nonatomic, copy) void (^beforeAddReturns)(HostStream *);
@property(nonatomic, copy) dispatch_block_t beforeRemoveReturns;
@property(nonatomic, copy) dispatch_block_t beforeStopReturns;
- (void)startCaptureWithCompletionHandler:(Reply)reply;
- (void)stopCaptureWithCompletionHandler:(Reply)reply;
- (BOOL)addClipBufferingOutput:(HostClip *)clip error:(NSError **)error;
@end
@implementation HostStream
- (instancetype)init {
    if ((self = [super init])) _config = [HostConfig new];
    return self;
}
- (BOOL)addClipBufferingOutput:(HostClip *)clip error:(NSError **)error {
    self.adds++;
    void (^beforeReturn)(HostStream *) = self.beforeAddReturns;
    self.beforeAddReturns = nil;
    if (beforeReturn) beforeReturn(self);
    if (!self.allowAdd && error) *error = nativeError;
    return self.allowAdd;
}
- (BOOL)removeClipBufferingOutput:(HostClip *)clip error:(NSError **)error {
    self.removes++;
    dispatch_block_t beforeReturn = self.beforeRemoveReturns;
    self.beforeRemoveReturns = nil;
    if (beforeReturn) beforeReturn();
    return YES;
}
- (BOOL)addRecordingOutput:(id)recording error:(NSError **)error {
    if (!recording || recording != self.recording) abort();
    return YES;
}
- (BOOL)removeRecordingOutput:(id)recording error:(NSError **)error {
    if (!recording || recording != self.recording) abort();
    self.recordingRemoves++;
    return YES;
}
- (NSDictionary *)serializeStreamProperties {
    return @{@"SCStreamPropertiesMicrophoneEnabled": @(self.config.captureMicrophone)};
}
- (oneway void)startCapture:(NSString *)streamID withContentFilter:(NSDictionary *)filter
           preservedFilter:(NSDictionary *)preserved transactionID:(NSString *)transaction
                properties:(NSDictionary *)properties extensionToken:(NSString *)token completionHandler:(Reply)reply {
    self.starts++;
    self.startReply = reply;
}
- (void)startCaptureWithCompletionHandler:(Reply)reply {
    NSDictionary *encoded = [self serializeStreamProperties];
    NSDictionary *submitted = self.replaceProperties ? [encoded mutableCopy] : encoded;
    if (self.replaceProperties) CHECK(submitted != encoded && [submitted isEqual:encoded]);
    [self startCapture:@"host" withContentFilter:nil preservedFilter:nil transactionID:nil
            properties:submitted extensionToken:nil completionHandler:reply];
}
- (void)stopCaptureWithCompletionHandler:(Reply)reply {
    self.stops++;
    if (self.beforeStopReturns) self.beforeStopReturns();
    reply(nil);
}
@end

static id OriginalConfig(id stream, SEL selector) { return [(HostStream *)stream config]; }

// Only the framework identity discovery and native selectors are replaced.
// The calls below dispatch to the repository's real start/add/remove/export/stop hooks.
void SGReadScreenCaptureSupport(SGScreenCaptureSupport *support) {
    *support = (SGScreenCaptureSupport){ .configuration = HostConfig.class, .stream = HostStream.class,
        .startProxy = HostStream.class,
        .submitStart = class_getMethodImplementation(HostStream.class, sel_registerName(SGScreenCaptureStartRequestName)),
        .clip = HostClip.class, .configurationMicrophone = YES, .fileOutputs = YES, .streamConfiguration = OriginalConfig };
}
BOOL SGInstallInstanceHook(Class cls, SEL selector, IMP replacement, IMP *original) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;
    *original = method_setImplementation(method, replacement);
    return *original != NULL;
}
SGMode SGCurrentMode(NSString *module) { return mode; }
void SGRegisterModule(NSString *name, NSString *state, NSArray *entries) {}

// All sends and all observations run on the main queue. A second queued action
// follows the policy's async reply/removal without sleeping or spinning.
static void OnMain(dispatch_block_t action) { dispatch_sync(dispatch_get_main_queue(), action); }

static void CheckExport(HostClip *clip, BOOL expectNative, const char *label) {
    step = label;
    __block unsigned before, replies = 0;
    __block NSError *result;
    OnMain(^{
        before = clip.exports;
        [clip exportClipToURL:[NSURL fileURLWithPath:@"/unused"] duration:1 completionHandler:^(NSError *error) {
            replies++;
            result = error;
        }];
    });
    OnMain(^{
        CHECK(replies == 1);
        CHECK(clip.exports - before == (unsigned)expectNative);
        if (expectNative) { CHECK(result == nil); }
        else { CHECK([result.domain isEqualToString:@"dev.torrekie.reverie.screenCapture"] && result.code == 1); }
        printf("  %s: native=%u callbacks=%u outcome=%s\n", label, clip.exports - before,
               replies, result ? "denied" : "success");
    });
}

static void CheckStart(HostStream *stream, HostClip *clip, BOOL success, BOOL checkPending) {
    __block unsigned replies = 0;
    __block NSError *result;
    NSError *response = success ? nil : nativeError;
    OnMain(^{
        unsigned starts = stream.starts;
        [stream startCaptureWithCompletionHandler:^(NSError *error) { replies++; result = error; }];
        CHECK(stream.starts == starts + 1 && stream.startReply != nil && replies == 0);
    });
    if (checkPending) CheckExport(clip, NO, "B start pending");
    OnMain(^{
        Reply complete = stream.startReply;
        stream.startReply = nil;
        complete(response);
        CHECK(replies == 1 && result == response);
    });
}

static void RunCase(BOOL idleAccepts) {
    accepted = idleAccepts;
    printf("idle-add=%s\n", idleAccepts ? "YES" : "NO");
    HostStream *a = [HostStream new], *b = [HostStream new];
    HostClip *clip = [HostClip new];
    step = "A start";
    OnMain(^{ mode = SGModeNative; a.config.captureMicrophone = YES; a.allowAdd = YES; });
    CheckStart(a, clip, YES, NO);
    OnMain(^{ CHECK([a addClipBufferingOutput:clip error:NULL]); CHECK(a.adds == 1); });
    CheckExport(clip, YES, "A native baseline");
    OnMain(^{
        mode = SGModeSpoof;
        [NSNotificationCenter.defaultCenter postNotificationName:@"SGConfigurationDidChange" object:nil];
    });
    step = "policy removes A clip";
    OnMain(^{ CHECK(a.removes == 1); });
    CheckExport(clip, NO, "A after removal");
    OnMain(^{
        b.allowAdd = idleAccepts;
        NSError *error = nil;
        CHECK([b addClipBufferingOutput:clip error:&error] == idleAccepts);
        CHECK(b.adds == 1 && b.starts == 0 && error == (idleAccepts ? nil : nativeError));
    });
    CheckExport(clip, NO, "B idle add returned");
    OnMain(^{
        __block unsigned replies = 0;
        [a stopCaptureWithCompletionHandler:^(NSError *error) { CHECK(!error); replies++; }];
        CHECK(a.stops == 1 && replies == 1);
    });
    CheckExport(clip, NO, "A stopped");
    CheckStart(b, clip, NO, YES);
    CheckExport(clip, NO, "B start failed");
    CheckStart(b, clip, YES, YES);  // B's configuration has microphone off.
    CheckExport(clip, idleAccepts, "B started");
    if (!idleAccepts) {
        OnMain(^{
            b.allowAdd = YES;
            CHECK([b addClipBufferingOutput:clip error:NULL]);
            CHECK(b.adds == 2);
        });
        CheckExport(clip, YES, "B accepted first attachment after start");
    }
}

static void RunUnknownConfigurationCase(BOOL initiallyProtected, BOOL replaceProperties) {
    HostStream *stream = [HostStream new];
    HostClip *clip = [HostClip new];
    __block unsigned replies = 0;
    step = replaceProperties ? "replaced properties start" : "unknown configuration start";
    OnMain(^{
        mode = initiallyProtected ? SGModeSpoof : SGModeNative;
        if (replaceProperties) stream.replaceProperties = YES;
        else stream.config = nil;
        stream.allowAdd = YES;
        CHECK([stream addClipBufferingOutput:clip error:NULL]);
        [stream startCaptureWithCompletionHandler:^(NSError *error) { CHECK(!error); replies++; }];
        CHECK(stream.starts == 1 && stream.startReply != nil && replies == 0);
        if (!initiallyProtected) {
            mode = SGModeSpoof;
            [NSNotificationCenter.defaultCenter postNotificationName:@"SGConfigurationDidChange" object:nil];
            NSError *error = nil;
            CHECK(![stream addRecordingOutput:[NSObject new] error:&error]);
            CHECK([error.domain isEqualToString:@"dev.torrekie.reverie.screenCapture"] && error.code == 1);
        }
    });
    // The protected-entry case must latch without an intervening add or export.
    if (!initiallyProtected) CheckExport(clip, NO, "unknown configuration pending");
    OnMain(^{
        // Returning to native must not erase the restriction latched while waiting.
        mode = SGModeNative;
        [NSNotificationCenter.defaultCenter postNotificationName:@"SGConfigurationDidChange" object:nil];
        Reply complete = stream.startReply;
        stream.startReply = nil;
        complete(nil);
        CHECK(replies == 1);
    });
    step = initiallyProtected ? "initially protected completion" : "unknown configuration completion";
    OnMain(^{ CHECK(stream.removes == 1); });
    CheckExport(clip, NO, replaceProperties ? "equal replacement dictionary" :
                initiallyProtected ? "initially protected succeeded" : "unknown configuration succeeded");
}

static void RunParallelStartsCase(void) {
    HostStream *stream = [HostStream new];
    HostClip *clip = [HostClip new];
    __block Reply first, second;
    __block unsigned firstReplies = 0, secondReplies = 0;
    step = "parallel starts";
    OnMain(^{
        mode = SGModeNative;
        stream.config = nil;
        stream.allowAdd = YES;
        CHECK([stream addClipBufferingOutput:clip error:NULL]);
        [stream startCaptureWithCompletionHandler:^(NSError *error) { CHECK(error == nativeError); firstReplies++; }];
        first = stream.startReply;
        mode = SGModeSpoof;
        [NSNotificationCenter.defaultCenter postNotificationName:@"SGConfigurationDidChange" object:nil];
        mode = SGModeNative;
        [NSNotificationCenter.defaultCenter postNotificationName:@"SGConfigurationDidChange" object:nil];
        stream.config = [HostConfig new];
        stream.config.captureMicrophone = YES;
        [stream startCaptureWithCompletionHandler:^(NSError *error) { CHECK(!error); secondReplies++; }];
        second = stream.startReply;
        stream.startReply = nil;
        CHECK(stream.starts == 2 && first != nil && second != nil);
        first(nativeError);
        first = nil;
        CHECK(firstReplies == 1 && secondReplies == 0);
    });
    CheckExport(clip, YES, "failed start does not restrict pending sibling");
    OnMain(^{
        second(nil);
        second = nil;
        CHECK(firstReplies == 1 && secondReplies == 1);
    });
    step = "parallel start completion";
    OnMain(^{ CHECK(stream.removes == 0); });
    CheckExport(clip, YES, "successful sibling retains its own policy");
}

static void RunAddOverlapsStartCase(void) {
    HostStream *stream = [HostStream new];
    HostClip *clip = [HostClip new];
    __block unsigned startReplies = 0, exportReplies = 0;
    __block NSError *exportError;
    step = "export during native add and pending start";
    OnMain(^{
        mode = SGModeNative;
        stream.allowAdd = YES;
        stream.config.captureMicrophone = YES;
        stream.beforeAddReturns = ^(HostStream *addingStream) {
            [addingStream startCaptureWithCompletionHandler:^(NSError *error) { CHECK(!error); startReplies++; }];
            CHECK(addingStream.starts == 1 && addingStream.startReply && startReplies == 0);
            mode = SGModeSpoof;
            [NSNotificationCenter.defaultCenter postNotificationName:@"SGConfigurationDidChange" object:nil];
            [clip exportClipToURL:[NSURL fileURLWithPath:@"/unused"] duration:1 completionHandler:^(NSError *error) {
                exportReplies++;
                exportError = error;
            }];
            CHECK(clip.exports == 0);
        };
        CHECK([stream addClipBufferingOutput:clip error:NULL] && stream.adds == 1);
    });
    OnMain(^{
        CHECK(exportReplies == 1 && [exportError.domain isEqualToString:@"dev.torrekie.reverie.screenCapture"] && exportError.code == 1);
        mode = SGModeNative;
        Reply complete = stream.startReply;
        stream.startReply = nil;
        complete(nil);
        CHECK(startReplies == 1);
    });
    step = "overlapping add accepted and later removed";
    OnMain(^{ CHECK(stream.removes == 1); });
    CheckExport(clip, NO, "overlapping add remains restricted");
}

static void RunStopDuringAddCase(BOOL addSucceeds, BOOL removeDuringAdd) {
    HostStream *stream = [HostStream new];
    HostClip *clip = [HostClip new];
    __block unsigned stopReplies = 0, exportReplies = 0;
    __block NSError *exportError;
    step = "start before late clip add";
    OnMain(^{ mode = SGModeNative; stream.config.captureMicrophone = YES; });
    CheckStart(stream, clip, YES, NO);
    step = removeDuringAdd ? "mute and stop during native clip add and remove" : "mute and stop during native clip add";
    OnMain(^{
        stream.allowAdd = addSucceeds;
        stream.beforeAddReturns = ^(HostStream *addingStream) {
            mode = SGModeSpoof;
            [NSNotificationCenter.defaultCenter postNotificationName:@"SGConfigurationDidChange" object:nil];
            dispatch_block_t stop = ^{
                [addingStream stopCaptureWithCompletionHandler:^(NSError *error) { CHECK(!error); stopReplies++; }];
            };
            if (removeDuringAdd) {
                addingStream.beforeRemoveReturns = stop;
                CHECK([addingStream removeClipBufferingOutput:clip error:NULL]);
            } else stop();
            CHECK(addingStream.stops == 1 && stopReplies == 1);
            mode = SGModeNative;
            if (addSucceeds) {
                [clip exportClipToURL:[NSURL fileURLWithPath:@"/unused"] duration:1 completionHandler:^(NSError *error) {
                    exportReplies++;
                    exportError = error;
                }];
            }
        };
        NSError *error = nil;
        CHECK([stream addClipBufferingOutput:clip error:&error] == addSucceeds);
        CHECK(stream.adds == 1 && stream.removes == (unsigned)removeDuringAdd);
        CHECK(error == (addSucceeds ? nil : nativeError));
    });
    if (addSucceeds) {
        OnMain(^{
            CHECK(clip.exports == 0 && exportReplies == 1);
            CHECK([exportError.domain isEqualToString:@"dev.torrekie.reverie.screenCapture"] && exportError.code == 1);
        });
    }
    const char *label = "failed add leaves prior export policy intact";
    if (removeDuringAdd) label = "removed pending clip remains restricted after stop";
    else if (addSucceeds) label = "accepted add remains restricted after stop";
    CheckExport(clip, !addSucceeds, label);
}

static void RunMuteBeforeShareRetires(BOOL replaced) {
    HostStream *stream = [HostStream new];
    HostClip *clip = [HostClip new];
    step = "start before delayed policy notification";
    OnMain(^{ mode = SGModeNative; stream.config.captureMicrophone = YES; stream.allowAdd = YES; });
    CheckStart(stream, clip, YES, NO);
    OnMain(^{ CHECK([stream addClipBufferingOutput:clip error:NULL]); });
    CheckExport(clip, YES, "old share native baseline");
    OnMain(^{
        __block unsigned replies = 0;
        Reply reply = ^(NSError *error) { CHECK(!error); replies++; };
        if (replaced) {
            stream.config.captureMicrophone = NO;
            [stream startCaptureWithCompletionHandler:reply];
            CHECK(stream.starts == 2 && replies == 0);
            Reply complete = stream.startReply;
            stream.startReply = nil;
            mode = SGModeSpoof;
            complete(nil);
        } else {
            stream.beforeStopReturns = ^{ mode = SGModeSpoof; };
            [stream stopCaptureWithCompletionHandler:reply];
            CHECK(stream.stops == 1);
        }
        CHECK(replies == 1);
        [NSNotificationCenter.defaultCenter postNotificationName:@"SGConfigurationDidChange" object:nil];
        mode = SGModeNative;
    });
    OnMain(^{ CHECK(stream.removes == 0); });
    CheckExport(clip, NO, replaced ? "old clip after replacement" : "old clip after stop");
}

static void RunMuteDuringNativeRemove(void) {
    HostStream *a = [HostStream new], *b = [HostStream new];
    HostClip *clip = [HostClip new];
    step = "start before native clip removal";
    OnMain(^{
        mode = SGModeNative;
        a.config.captureMicrophone = YES;
        a.allowAdd = b.allowAdd = YES;
        a.recording = [NSObject new];
    });
    CheckStart(a, clip, YES, NO);
    OnMain(^{
        CHECK([a addRecordingOutput:a.recording error:NULL]);
        CHECK([a addClipBufferingOutput:clip error:NULL]);
    });
    CheckExport(clip, YES, "clip before native removal");
    OnMain(^{
        a.beforeRemoveReturns = ^{
            CHECK([b addClipBufferingOutput:clip error:NULL] && b.starts == 0);
            mode = SGModeSpoof;
        };
        CHECK([a removeClipBufferingOutput:clip error:NULL]);
        CHECK(a.removes == 1 && b.adds == 1);
        [NSNotificationCenter.defaultCenter postNotificationName:@"SGConfigurationDidChange" object:nil];
        mode = SGModeNative;
    });
    OnMain(^{ CHECK(a.removes == 1 && a.recordingRemoves == 1); });
    CheckExport(clip, NO, "reattached clip before new share starts");
    CheckStart(b, clip, YES, NO);
    CheckExport(clip, YES, "reattached clip after new share starts");
}

@protocol HostSampleOutput
- (void)stream:(id)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(NSInteger)type;
@end

@interface HostSampleTarget : NSObject <HostSampleOutput>
@property(nonatomic) SGMode modeAfterQuery;
@property(nonatomic) unsigned queries, samples;
@property(nonatomic) int16_t value;
@end

@implementation HostSampleTarget
- (BOOL)respondsToSelector:(SEL)selector {
    if (selector == @selector(stream:didOutputSampleBuffer:ofType:)) {
        self.queries++;
        mode = self.modeAfterQuery;
    }
    return [super respondsToSelector:selector];
}
- (void)stream:(id)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(NSInteger)type {
    int16_t value;
    CHECK(type == 2 && !CMBlockBufferCopyDataBytes(CMSampleBufferGetDataBuffer(sample), 0, sizeof(value), &value));
    self.value = value;
    self.samples++;
}
@end

static void RunModeChangeDuringSampleLookup(void) {
    step = "sample policy changes during optional method lookup";
    OnMain(^{
        AudioStreamBasicDescription audio = {
            .mSampleRate = 48000, .mFormatID = kAudioFormatLinearPCM, .mFormatFlags = kAudioFormatFlagIsSignedInteger,
            .mBytesPerPacket = 2, .mFramesPerPacket = 1, .mBytesPerFrame = 2, .mChannelsPerFrame = 1, .mBitsPerChannel = 16
        };
        CMAudioFormatDescriptionRef format = NULL;
        CMBlockBufferRef data = NULL;
        CMSampleBufferRef sample = NULL;
        int16_t original = 123;
        size_t size = sizeof(original);
        CMSampleTimingInfo timing = {CMTimeMake(1, 48000), kCMTimeZero, kCMTimeInvalid};
        CHECK(!CMAudioFormatDescriptionCreate(NULL, &audio, 0, NULL, 0, NULL, NULL, &format));
        CHECK(!CMBlockBufferCreateWithMemoryBlock(NULL, NULL, size, NULL, NULL, 0, size,
            kCMBlockBufferAssureMemoryNowFlag, &data));
        CHECK(!CMBlockBufferReplaceDataBytes(&original, data, 0, size));
        CHECK(!CMSampleBufferCreateReady(NULL, data, format, 1, 1, &timing, 1, &size, &sample));
        HostSampleTarget *target = [HostSampleTarget new];
        id<HostSampleOutput> proxy = [NSClassFromString(@"SGScreenCaptureOutputProxy") new];
        [(id)proxy setValue:target forKey:@"target"];
        mode = target.modeAfterQuery = SGModeNative;
        [proxy stream:nil didOutputSampleBuffer:sample ofType:2];
        CHECK(target.queries == 1 && target.samples == 1 && target.value == original);
        target.modeAfterQuery = SGModeSpoof;
        [proxy stream:nil didOutputSampleBuffer:sample ofType:2];
        CHECK(target.queries == 2 && target.samples == 2 && target.value == 0);
        target.modeAfterQuery = SGModeUnavailable;
        [proxy stream:nil didOutputSampleBuffer:sample ofType:2];
        CHECK(target.queries == 3 && target.samples == 2);
        CFRelease(sample);
        CFRelease(data);
        CFRelease(format);
        puts("  sample lookup: native 123, mute 0, unavailable dropped");
    });
}

int main(void) {
    @autoreleasepool {
        step = "install";
        nativeError = [NSError errorWithDomain:@"HostNativeTransport" code:7 userInfo:nil];
        SGInstallScreenCaptureKitHooks();
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                RunCase(YES);
                RunCase(NO);
                RunUnknownConfigurationCase(NO, NO);
                RunUnknownConfigurationCase(YES, NO);
                RunUnknownConfigurationCase(YES, YES);
                RunParallelStartsCase();
                RunAddOverlapsStartCase();
                RunStopDuringAddCase(YES, NO);
                RunStopDuringAddCase(NO, NO);
                RunStopDuringAddCase(YES, YES);
                RunMuteBeforeShareRetires(NO);
                RunMuteBeforeShareRetires(YES);
                RunMuteDuringNativeRemove();
                RunModeChangeDuringSampleLookup();
                puts("PASS");
                exit(0);
            }
        });
        dispatch_main();
    }
}
