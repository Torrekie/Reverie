// Temporary observer of Check's real synchronized capture callbacks and explicit Stop.
// No capture API, input, collection, policy or user-facing readout is replaced.
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <objc/runtime.h>
#import <substrate.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static Class SGSyncReadoutProbeClass;
static const void *SGSyncReadoutMainImage;
static void (*SGSyncReadoutOriginal)(id, SEL, AVCaptureDataOutputSynchronizer *, AVCaptureSynchronizedDataCollection *);
static id (*SGSyncReadoutIdentifier)(id, SEL), (*SGSyncReadoutVideoOutput)(id, SEL);
static id (*SGSyncReadoutMetadataOutput)(id, SEL), (*SGSyncReadoutSynchronizer)(id, SEL);
static id (*SGSyncReadoutAudioOutput)(id, SEL), (*SGSyncReadoutSession)(id, SEL);
static dispatch_queue_t (*SGSyncReadoutQueue)(id, SEL);
static void (*SGSyncReadoutOriginalStop)(id, SEL);
static CFDictionaryRef (*SGSyncReadoutCopyStatus)(void);
static BOOL SGSyncReadoutReverieImageSeen;
static NSMutableArray *SGSyncReadoutResults;
static uint64_t SGSyncReadoutCallbacks, SGSyncReadoutSequence;
static char SGSyncReadoutRunKey;

// Each Check page owns a separate probe and serial queue. A previous page's
// asynchronous Stop can finish after the next page has begun receiving groups.
@interface SGSyncReadoutRun : NSObject {
@public
    __weak AVCaptureDataOutputSynchronizer *synchronizer;
    NSDictionary *mode;
    NSDictionary *pending;
    NSMutableDictionary *heldForStop;
    BOOL finished, threeObserved;
}
@end
@implementation SGSyncReadoutRun
@end

static const void *SGSyncReadoutAddress(const void *address) {
#if __has_feature(ptrauth_calls)
    return ptrauth_strip(address, ptrauth_key_function_pointer);
#else
    return address;
#endif
}

static Method SGSyncReadoutMethod(Class cls, SEL selector, const char *types) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method == class_getInstanceMethod(class_getSuperclass(cls), selector) ||
        strcmp(method_getTypeEncoding(method), types)) return NULL;
    Dl_info image = {0};
    return dladdr(SGSyncReadoutAddress((const void *)method_getImplementation(method)), &image) &&
        image.dli_fbase == SGSyncReadoutMainImage ? method : NULL;
}

static void SGSyncReadoutWrite(NSDictionary *receipt) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:receipt
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    if (!data) return;
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"ReverieSynchronizedOutputReadout.plist"];
    char *temporary = strdup([[path stringByAppendingString:@".XXXXXX"] fileSystemRepresentation]);
    if (!temporary) return;
    int fd = mkstemp(temporary); // This App's atomic replacement starts with mode 0600.
    if (fd >= 0) {
        const uint8_t *bytes = data.bytes;
        size_t remaining = data.length;
        BOOL complete = YES;
        while (remaining) {
            ssize_t written = write(fd, bytes, remaining);
            if (written < 0 && errno == EINTR) continue;
            if (written <= 0) { complete = NO; break; }
            bytes += written;
            remaining -= (size_t)written;
        }
        if (close(fd)) complete = NO;
        if (complete) rename(temporary, path.fileSystemRepresentation);
        unlink(temporary);
    }
    free(temporary);
}

static NSDictionary *SGSyncReadoutStatus(void) {
    if (!SGSyncReadoutCopyStatus) {
        // The loader may be RTLD_LOCAL; resolve only from its actual loaded image.
        for (uint32_t index = 0; index < _dyld_image_count(); index++) {
            const char *path = _dyld_get_image_name(index);
            const char *name = path ? strrchr(path, '/') : NULL;
            if (!name || strcmp(name + 1, "Reverie.dylib")) continue;
            SGSyncReadoutReverieImageSeen = YES;
            void *image = dlopen(path, RTLD_NOLOAD | RTLD_LAZY | RTLD_FIRST);
            void *address = image ? dlsym(image, "SGCopyStatus") : NULL;
            Dl_info owner = {0};
            if (address && dladdr(SGSyncReadoutAddress(address), &owner) && owner.dli_fname &&
                !strcmp(owner.dli_fname, path)) {
                SGSyncReadoutCopyStatus = (CFDictionaryRef (*)(void))address;
                // Keep this verified image loaded for subsequent status calls.
                break;
            }
            if (image) dlclose(image);
            return nil;
        }
    }
    return SGSyncReadoutCopyStatus ? CFBridgingRelease(SGSyncReadoutCopyStatus()) : nil;
}

static NSDictionary *SGSyncReadoutMode(BOOL withAudio) {
    NSDictionary *status = SGSyncReadoutStatus();
    if (!SGSyncReadoutCopyStatus) return SGSyncReadoutReverieImageSeen ? nil :
        @{@"reverieLoaded": @NO, @"mode": @"native-observation"};
    NSString *mode = status[@"effectiveModes"][@"camera"];
    if (!mode || ![@[@"native", @"spoof", @"unavailable"] containsObject:mode]) return nil;
    if (!withAudio) return @{@"reverieLoaded": @YES, @"mode": mode};
    NSString *microphone = status[@"effectiveModes"][@"microphone"];
    return microphone ? @{@"reverieLoaded": @YES, @"mode": mode, @"microphoneMode": microphone} : nil;
}

static NSDictionary *SGSyncReadoutQualification(void) {
    NSDictionary *status = SGSyncReadoutStatus();
    if (!status) return @{@"reverieLoaded": @(SGSyncReadoutReverieImageSeen), @"statusAvailable": @NO};
    NSMutableArray *hooks = [NSMutableArray new];
    for (NSDictionary *hook in status[@"hooks"]) {
        NSString *entry = hook[@"entry"];
        if ([entry hasPrefix:@"AVCaptureDataOutputSynchronizer "] || [entry hasPrefix:@"AVCaptureSynchronized"])
            [hooks addObject:hook];
    }
    NSMutableDictionary *result = [@{@"reverieLoaded": @YES, @"hooks": hooks} mutableCopy];
    if (status[@"modules"][@"captureSynchronizer"])
        result[@"captureSynchronizer"] = status[@"modules"][@"captureSynchronizer"];
    return result;
}

static NSDictionary *SGSyncReadoutTime(CMTime time) {
    return @{@"numeric": @(CMTIME_IS_NUMERIC(time)), @"value": @(time.value),
        @"timescale": @(time.timescale), @"flags": @(time.flags), @"epoch": @(time.epoch)};
}

static NSDictionary *SGSyncReadoutBlack(CVPixelBufferRef image) {
    OSType format = CVPixelBufferGetPixelFormatType(image);
    BOOL bgra = format == kCVPixelFormatType_32BGRA;
    BOOL yuv = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
        format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    if (!bgra && !yuv) return @{@"supported": @NO, @"readable": @NO};
    if (CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess)
        return @{@"supported": @YES, @"readable": @NO};
    BOOL readable = bgra ? !CVPixelBufferIsPlanar(image) :
        CVPixelBufferIsPlanar(image) && CVPixelBufferGetPlaneCount(image) == 2;
    BOOL black = YES;
    NSUInteger checked = 0;
    for (size_t plane = 0; readable && plane < (bgra ? 1 : 2); plane++) {
        size_t width = bgra ? CVPixelBufferGetWidth(image) : CVPixelBufferGetWidthOfPlane(image, plane);
        size_t height = bgra ? CVPixelBufferGetHeight(image) : CVPixelBufferGetHeightOfPlane(image, plane);
        size_t stride = bgra ? CVPixelBufferGetBytesPerRow(image) : CVPixelBufferGetBytesPerRowOfPlane(image, plane);
        const uint8_t *bytes = bgra ? CVPixelBufferGetBaseAddress(image) : CVPixelBufferGetBaseAddressOfPlane(image, plane);
        size_t components = bgra ? 4 : (plane ? 2 : 1);
        if (!bytes || !width || !height || stride < width * components) { readable = NO; break; }
        size_t columns[] = {0, width / 2, width - 1}, rows[] = {0, height / 2, height - 1};
        uint8_t expected = plane ? 128 :
            (format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 16 : 0);
        for (NSUInteger row = 0; row < 3; row++) for (NSUInteger column = 0; column < 3; column++) {
            const uint8_t *pixel = bytes + rows[row] * stride + columns[column] * components;
            for (size_t component = 0; component < (bgra ? 3 : components); component++)
                if (pixel[component] != expected) black = NO;
            checked++;
        }
    }
    CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    return @{@"supported": @YES, @"readable": @(readable), @"checkedLocations": @(checked),
        @"allCheckedLocationsBlack": @(readable && black)};
}

typedef struct {
    CMSampleBufferRef video;
    CMSampleBufferRef audio;
} SGSyncReadoutBuffers;

// Report the inspected bytes only. Padding, unsigned PCM and other encodings
// have no byte-for-byte silence interpretation in this check.
static NSDictionary *SGSyncReadoutAudio(CMSampleBufferRef sample) {
    CMItemCount frames = sample ? CMSampleBufferGetNumSamples(sample) : 0;
    NSMutableDictionary *result = [@{@"frames": @(frames), @"checkedBytes": @0} mutableCopy];
    if (frames <= 0 || !CMSampleBufferDataIsReady(sample)) return result;
    CMFormatDescriptionRef description = CMSampleBufferGetFormatDescription(sample);
    BOOL isAudio = description && CMFormatDescriptionGetMediaType(description) == kCMMediaType_Audio;
    result[@"audioMediaType"] = @(isAudio);
    const AudioStreamBasicDescription *format = isAudio ?
        CMAudioFormatDescriptionGetStreamBasicDescription(description) : NULL;
    if (!format || format->mFormatID != kAudioFormatLinearPCM || !format->mBytesPerFrame ||
        !(format->mFormatFlags & (kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsFloat)) ||
        !(format->mFormatFlags & kAudioFormatFlagIsPacked) || (format->mFormatFlags & kAudioFormatFlagIsNonInterleaved)) return result;
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
    uint8_t bytes[4096];
    size_t checkedFrames = MIN((size_t)frames, sizeof(bytes) / format->mBytesPerFrame);
    size_t length = checkedFrames * format->mBytesPerFrame;
    if (!block || !length || length > CMBlockBufferGetDataLength(block) ||
        CMBlockBufferCopyDataBytes(block, 0, length, bytes) != kCMBlockBufferNoErr) return result;
    BOOL zero = YES;
    for (size_t i = 0; i < length; i++) if (bytes[i]) { zero = NO; break; }
    result[@"checkedBytes"] = @(length);
    result[@"allCheckedBytesZero"] = @(zero);
    return result;
}

static NSDictionary *SGSyncReadoutFields(AVCaptureSynchronizedDataCollection *collection,
        AVCaptureOutput *videoOutput, AVCaptureOutput *audioOutput, AVCaptureOutput *metadataOutput,
        SGSyncReadoutBuffers *buffers, const SGSyncReadoutBuffers *retained) {
    if (![collection isKindOfClass:AVCaptureSynchronizedDataCollection.class]) return nil;
    AVCaptureSynchronizedSampleBufferData *video = (id)[collection synchronizedDataForCaptureOutput:videoOutput];
    AVCaptureSynchronizedSampleBufferData *audio = audioOutput ? (id)[collection synchronizedDataForCaptureOutput:audioOutput] : nil;
    AVCaptureSynchronizedMetadataObjectData *metadata = metadataOutput ? (id)[collection synchronizedDataForCaptureOutput:metadataOutput] : nil;
    if (![video isKindOfClass:AVCaptureSynchronizedSampleBufferData.class] ||
        (audio && ![audio isKindOfClass:AVCaptureSynchronizedSampleBufferData.class]) ||
        (metadata && ![metadata isKindOfClass:AVCaptureSynchronizedMetadataObjectData.class])) return nil;
    NSUInteger enumerated = 0, videoKeys = 0, audioKeys = 0, metadataKeys = 0;
    for (AVCaptureOutput *output in collection) {
        enumerated++;
        if (output == videoOutput) videoKeys++;
        if (output == audioOutput) audioKeys++;
        if (output == metadataOutput) metadataKeys++;
    }
    buffers->video = video.sampleBuffer;
    buffers->audio = audio.sampleBuffer;
    // Outside the callback inspect contents only through references retained
    // there. A new borrowed pointer can be compared but cannot be dereferenced.
    CMSampleBufferRef sample = retained ? retained->video : buffers->video;
    CMSampleBufferRef sound = retained ? retained->audio : buffers->audio;
    CVPixelBufferRef pixels = sample ? CMSampleBufferGetImageBuffer(sample) : NULL;
    NSArray *objects = metadata.metadataObjects;
    CMTime videoTime = video.timestamp, audioTime = audio ? audio.timestamp : kCMTimeInvalid;
    CMTime metadataTime = metadata ? metadata.timestamp : kCMTimeInvalid;
    BOOL match = CMTIME_IS_NUMERIC(videoTime) && CMTIME_IS_NUMERIC(metadataTime) && !CMTimeCompare(videoTime, metadataTime);
    NSMutableDictionary *fields = [@{@"collectionCount": @(collection.count), @"enumeratedCount": @(enumerated),
        @"videoOutputEnumeratedOnce": @(videoKeys == 1), @"metadataOutputEnumeratedOnce": @(metadataKeys == 1),
        @"videoPresent": @YES, @"metadataPresent": @(metadata != nil),
        @"videoLookupMatchesSubscript": @(collection[videoOutput] == video),
        @"metadataLookupMatchesSubscript": @(metadata && collection[metadataOutput] == metadata),
        @"sampleNonNULL": @(sample != NULL), @"sampleValid": @(sample && CMSampleBufferIsValid(sample)),
        @"videoDropped": @(video.sampleBufferWasDropped), @"imageNonNULL": @(pixels != NULL),
        @"blackCheck": pixels ? SGSyncReadoutBlack(pixels) : @{@"supported": @NO, @"readable": @NO},
        @"metadataArrayReturned": @([objects isKindOfClass:NSArray.class]),
        @"metadataObjectsEmpty": @(objects && objects.count == 0),
        @"videoTimestamp": SGSyncReadoutTime(videoTime), @"metadataTimestamp": SGSyncReadoutTime(metadataTime),
        @"timestampsEqual": @(match)} mutableCopy];
    if (audioOutput) {
        fields[@"audioPresent"] = @(audio != nil);
        fields[@"audioOutputEnumeratedOnce"] = @(audioKeys == 1);
        fields[@"audioLookupMatchesSubscript"] = @(audio && collection[audioOutput] == audio);
        fields[@"audioDropped"] = @(audio.sampleBufferWasDropped);
        fields[@"audioSampleValid"] = @(sound && CMSampleBufferIsValid(sound));
        fields[@"audioTimestamp"] = SGSyncReadoutTime(audioTime);
        fields[@"audioPCM"] = SGSyncReadoutAudio(sound);
        fields[@"threeEntries"] = @(collection.count == 3 && enumerated == 3 && videoKeys == 1 && audioKeys == 1 &&
            metadataKeys == 1 && audio && metadata);
        fields[@"threeTimestampsEqual"] = @(match && CMTIME_IS_NUMERIC(audioTime) && !CMTimeCompare(audioTime, videoTime));
    }
    return fields;
}

static void SGSyncReadoutPublish(NSString *identifier) {
    SGSyncReadoutWrite(@{@"pid": @(getpid()), @"identifier": identifier,
        @"sequence": @(++SGSyncReadoutSequence), @"qualification": SGSyncReadoutQualification(),
        @"observations": [SGSyncReadoutResults copy]});
}

static BOOL SGSyncReadoutHasThreeSamples(NSDictionary *fields) {
    return [fields[@"threeEntries"] boolValue] && ![fields[@"videoDropped"] boolValue] &&
        ![fields[@"audioDropped"] boolValue] && [fields[@"audioSampleValid"] boolValue] &&
        [fields[@"audioPCM"][@"audioMediaType"] boolValue];
}

static void SGSyncReadoutRecord(id receiver, AVCaptureDataOutputSynchronizer *synchronizer,
        AVCaptureSynchronizedDataCollection *collection) {
    if (object_getClass(receiver) != SGSyncReadoutProbeClass) return;
    NSString *identifier = SGSyncReadoutIdentifier(receiver, sel_registerName("identifier"));
    BOOL withAudio = [identifier isEqual:@"camera-metadata-sync-camera-only"];
    if ((withAudio && !SGSyncReadoutAudioOutput) || (!withAudio && ![identifier isEqual:@"camera-metadata-sync"]) ||
        SGSyncReadoutSynchronizer(receiver, sel_registerName("metadataSynchronizer")) != synchronizer) return;
    @synchronized (SGSyncReadoutProbeClass) {
        SGSyncReadoutCallbacks++;
        NSDictionary *mode = SGSyncReadoutMode(withAudio);
        if (!mode) return;
        SGSyncReadoutRun *run = objc_getAssociatedObject(receiver, &SGSyncReadoutRunKey);
        if (!run || run->synchronizer != synchronizer || ![run->mode isEqual:mode]) {
            if (run && run->heldForStop)
                run->heldForStop[@"result"][@"lifetimeStage"] = @"Capture or policy changed before Stop";
            run = [SGSyncReadoutRun new];
            run->synchronizer = synchronizer;
            run->mode = mode;
            objc_setAssociatedObject(receiver, &SGSyncReadoutRunKey, run, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (run->finished && (!withAudio || run->threeObserved)) return;
        AVCaptureOutput *video = SGSyncReadoutVideoOutput(receiver, sel_registerName("metadataVideoOutput"));
        AVCaptureOutput *metadata = SGSyncReadoutMetadataOutput(receiver, sel_registerName("metadataOutput"));
        AVCaptureOutput *audio = withAudio ? SGSyncReadoutAudioOutput(receiver, sel_registerName("metadataAudioOutput")) : nil;
        if (![video isKindOfClass:AVCaptureVideoDataOutput.class] ||
            (withAudio && ![audio isKindOfClass:AVCaptureAudioDataOutput.class]) ||
            ((!withAudio || metadata) && ![metadata isKindOfClass:AVCaptureMetadataOutput.class])) return;
        SGSyncReadoutBuffers buffers = {0};
        if (run->pending) {
            NSDictionary *pending = run->pending;
            SGSyncReadoutBuffers retained = {(__bridge CMSampleBufferRef)pending[@"sample"], (__bridge CMSampleBufferRef)pending[@"audioSample"]};
            NSDictionary *reread = SGSyncReadoutFields(pending[@"collection"], pending[@"videoOutput"],
                pending[@"audioOutput"], pending[@"metadataOutput"], &buffers, &retained);
            if (![mode isEqual:SGSyncReadoutMode(withAudio)]) { run->pending = nil; return; }
            NSMutableDictionary *result = [mode mutableCopy];
            result[@"identifier"] = identifier;
            result[@"firstCallback"] = pending[@"callback"];
            result[@"rereadCallback"] = @(SGSyncReadoutCallbacks);
            result[@"initial"] = pending[@"fields"];
            result[@"retainedRereadAvailable"] = @(reread != nil);
            if (reread) result[@"retainedReread"] = reread;
            result[@"retainedFieldsUnchanged"] = @([pending[@"fields"] isEqual:reread]);
            result[@"retainedSampleIdentityUnchanged"] = @(buffers.video == retained.video);
            if (retained.audio) result[@"retainedAudioSampleIdentityUnchanged"] = @(buffers.audio == retained.audio);
            AVCaptureSynchronizedDataCollection *original = pending[@"collection"];
            for (NSString *kind in pending[@"entries"]) {
                AVCaptureOutput *output = pending[[kind stringByAppendingString:@"Output"]];
                result[[kind stringByAppendingString:@"EntryIdentityUnchanged"]] =
                    @([original synchronizedDataForCaptureOutput:output] == pending[@"entries"][kind]);
            }
            result[@"originalOutputIdentitiesUnchanged"] = @(video == pending[@"videoOutput"] &&
                audio == pending[@"audioOutput"] && metadata == pending[@"metadataOutput"]);
            [SGSyncReadoutResults addObject:result];
            run->finished = YES;
            run->threeObserved = SGSyncReadoutHasThreeSamples(pending[@"fields"]);
            if (run->threeObserved && !run->heldForStop && retained.audio && reread) {
                AVCaptureSession *session = SGSyncReadoutSession(receiver, sel_registerName("captureSession"));
                dispatch_queue_t queue = SGSyncReadoutQueue(receiver, sel_registerName("captureQueue"));
                id audioEntry = [original synchronizedDataForCaptureOutput:pending[@"audioOutput"]];
                if (session && queue && session.running && audioEntry) {
                    run->heldForStop = [pending mutableCopy];
                    [run->heldForStop removeObjectForKey:@"entries"];
                    run->heldForStop[@"session"] = session;
                    run->heldForStop[@"synchronizer"] = synchronizer;
                    run->heldForStop[@"queue"] = queue;
                    run->heldForStop[@"audioEntry"] = audioEntry;
                    run->heldForStop[@"result"] = result;
                    result[@"lifetimeStage"] = @"Waiting for explicit Stop";
                }
            }
            run->pending = nil;
            SGSyncReadoutPublish(identifier);
            return;
        }
        // Publish a native partial group once, but keep looking for a full
        // three-entry group if later callbacks supply audio and detections.
        if (run->finished && (!metadata || !collection[audio] || !collection[metadata])) return;
        NSDictionary *fields = SGSyncReadoutFields(collection, video, audio, metadata, &buffers, NULL);
        if (!buffers.video || ![fields[@"sampleValid"] boolValue] || ![fields[@"imageNonNULL"] boolValue] ||
            (!withAudio && [mode[@"mode"] isEqual:@"spoof"] && ![fields[@"metadataPresent"] boolValue]) ||
            (run->finished && !SGSyncReadoutHasThreeSamples(fields)) ||
            ![mode isEqual:SGSyncReadoutMode(withAudio)]) return;
        NSMutableDictionary *pending = [@{@"collection": collection, @"videoOutput": video,
            @"sample": CFBridgingRelease(CFRetain(buffers.video)), @"fields": fields, @"callback": @(SGSyncReadoutCallbacks)} mutableCopy];
        pending[@"metadataOutput"] = metadata;
        pending[@"audioOutput"] = audio;
        NSMutableDictionary *entries = [NSMutableDictionary dictionary];
        entries[@"video"] = [collection synchronizedDataForCaptureOutput:video];
        if (audio) entries[@"audio"] = [collection synchronizedDataForCaptureOutput:audio];
        if (metadata) entries[@"metadata"] = [collection synchronizedDataForCaptureOutput:metadata];
        pending[@"entries"] = entries;
        if (buffers.audio) pending[@"audioSample"] = CFBridgingRelease(CFRetain(buffers.audio));
        run->pending = pending;
    }
}

static void SGSyncReadoutObserve(id receiver, SEL selector, AVCaptureDataOutputSynchronizer *synchronizer,
        AVCaptureSynchronizedDataCollection *collection) {
    SGSyncReadoutOriginal(receiver, selector, synchronizer, collection);
    // In particular, the temporary lookup dictionary retains the three entries.
    // Do not let a queue-wide autorelease pool carry it into the Stop readings.
    @autoreleasepool { SGSyncReadoutRecord(receiver, synchronizer, collection); }
}

// Called on Check's capture queue after its Stop teardown. Keep weak reads in
// separate pools so a temporary strong read cannot affect the next stage.
static void SGSyncReadoutStopped(id receiver, NSMutableDictionary *held, dispatch_queue_t queue) {
    NSMutableDictionary *result = held[@"result"];
    __weak id weakCollection, weakVideo, weakAudio, weakMetadata;
    @autoreleasepool {
        AVCaptureSession *session = held[@"session"];
        AVCaptureDataOutputSynchronizer *sync = held[@"synchronizer"];
        result[@"sessionStopped"] = @(!session.running);
        result[@"delegateRemoved"] = @(sync.delegate == nil);
        result[@"originalCaptureQueueDrained"] = @(held[@"queue"] == queue);
        BOOL detached = SGSyncReadoutSynchronizer(receiver, sel_registerName("metadataSynchronizer")) == nil &&
            SGSyncReadoutSession(receiver, sel_registerName("captureSession")) == nil;
        result[@"checkDetached"] = @(detached);
        if (session.running || sync.delegate || !detached || held[@"queue"] != queue) {
            result[@"lifetimeStage"] = @"Capture teardown not confirmed";
            return;
        }
        AVCaptureSynchronizedDataCollection *collection = held[@"collection"];
        weakCollection = collection;
        weakVideo = [collection synchronizedDataForCaptureOutput:held[@"videoOutput"]];
        weakAudio = held[@"audioEntry"];
        weakMetadata = [collection synchronizedDataForCaptureOutput:held[@"metadataOutput"]];
        BOOL alive = weakCollection && weakVideo && weakAudio && weakMetadata &&
            [collection synchronizedDataForCaptureOutput:held[@"audioOutput"]] == held[@"audioEntry"];
        result[@"allWrappersAliveBeforeRelease"] = @(alive);
        if (!alive) {
            result[@"lifetimeStage"] = @"The retained wrappers could not all be confirmed";
            return;
        }
        [held removeObjectsForKeys:@[@"collection", @"session", @"synchronizer"]];
    }
    @autoreleasepool {
        result[@"collectionReleased"] = @(weakCollection == nil);
        result[@"videoEntryReleasedWithCollection"] = @(weakVideo == nil);
        result[@"metadataEntryReleasedWithCollection"] = @(weakMetadata == nil);
        result[@"audioEntrySurvivedCollectionRelease"] = @(weakAudio != nil);
    }
    [held removeObjectForKey:@"audioEntry"];
    @autoreleasepool { result[@"audioEntryReleasedAfterSeparateHold"] = @(weakAudio == nil); }
    // Releasing our own two buffer references does not observe CF finalization.
    [held removeObjectsForKeys:@[@"sample", @"audioSample"]];
    result[@"lifetimeStage"] = @"Wrapper observations complete";
}

static void SGSyncReadoutStop(id receiver, SEL selector) {
    SGSyncReadoutOriginalStop(receiver, selector);
    if (object_getClass(receiver) != SGSyncReadoutProbeClass) return;
    NSString *identifier = SGSyncReadoutIdentifier(receiver, sel_registerName("identifier"));
    if (![identifier isEqual:@"camera-metadata-sync-camera-only"] && ![identifier isEqual:@"camera-metadata-sync"]) return;
    // stopKeepingLocationManager: has queued stopRunning and delegate removal.
    // Any observation still in its delegate callback finishes before this block.
    dispatch_queue_t queue = SGSyncReadoutQueue(receiver, sel_registerName("captureQueue"));
    dispatch_async(queue, ^{
        @synchronized (SGSyncReadoutProbeClass) {
            SGSyncReadoutRun *run = objc_getAssociatedObject(receiver, &SGSyncReadoutRunKey);
            if (!run) return;
            NSMutableDictionary *held = run->heldForStop;
            objc_setAssociatedObject(receiver, &SGSyncReadoutRunKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            run->pending = nil;
            run->heldForStop = nil;
            if (!held) return;
            SGSyncReadoutStopped(receiver, held, queue);
            SGSyncReadoutPublish(identifier);
        }
    });
}

static void SGSyncReadoutInstall(void) {
    if (getuid() != 501 || geteuid() != 501) return;
    NSString *identifier = NSBundle.mainBundle.bundleIdentifier;
    if (![identifier isEqual:@"dev.torrekie.reverie.check"] &&
        ![identifier isEqual:@"dev.torrekie.reverie.check.development"]) return;
    SGSyncReadoutWrite(@{@"pid": @(getpid()), @"status": @"Observer loaded"});
    const char *mainPath = NSBundle.mainBundle.executablePath.fileSystemRepresentation;
    const char *name = mainPath ? strrchr(mainPath, '/') : NULL;
    if (!name || strcmp(name + 1, "ReverieCheck")) return;
    Class cls = objc_lookUpClass("SGProbe");
    const char *owner = cls ? class_getImageName(cls) : NULL;
    if (!owner || strcmp(owner, mainPath)) {
        SGSyncReadoutWrite(@{@"pid": @(getpid()), @"status": @"The Check probe owner did not match"});
        return;
    }
    SEL callback = sel_registerName("dataOutputSynchronizer:didOutputSynchronizedDataCollection:");
    Method method = class_getInstanceMethod(cls, callback);
    Dl_info mainImage = {0};
    if (!method || !dladdr(SGSyncReadoutAddress((const void *)method_getImplementation(method)), &mainImage) ||
        !mainImage.dli_fname || strcmp(mainImage.dli_fname, mainPath)) {
        SGSyncReadoutWrite(@{@"pid": @(getpid()), @"status": @"The Check callback owner did not match"});
        return;
    }
    SGSyncReadoutMainImage = mainImage.dli_fbase;
    Method operation = SGSyncReadoutMethod(cls, callback, "v32@0:8@16@24");
    Method caseID = SGSyncReadoutMethod(cls, sel_registerName("identifier"), "@16@0:8");
    Method video = SGSyncReadoutMethod(cls, sel_registerName("metadataVideoOutput"), "@16@0:8");
    Method metadata = SGSyncReadoutMethod(cls, sel_registerName("metadataOutput"), "@16@0:8");
    Method synchronizer = SGSyncReadoutMethod(cls, sel_registerName("metadataSynchronizer"), "@16@0:8");
    if (!operation || !caseID || !video || !metadata || !synchronizer) {
        SGSyncReadoutWrite(@{@"pid": @(getpid()), @"status": @"The Check method contract did not match",
            @"callback": @(operation != NULL), @"identifier": @(caseID != NULL),
            @"videoOutput": @(video != NULL), @"metadataOutput": @(metadata != NULL),
            @"synchronizer": @(synchronizer != NULL)});
        return;
    }
    SGSyncReadoutProbeClass = cls;
    SGSyncReadoutIdentifier = (id (*)(id, SEL))method_getImplementation(caseID);
    SGSyncReadoutVideoOutput = (id (*)(id, SEL))method_getImplementation(video);
    SGSyncReadoutMetadataOutput = (id (*)(id, SEL))method_getImplementation(metadata);
    SGSyncReadoutSynchronizer = (id (*)(id, SEL))method_getImplementation(synchronizer);
    Method audio = SGSyncReadoutMethod(cls, sel_registerName("metadataAudioOutput"), "@16@0:8");
    Method session = SGSyncReadoutMethod(cls, sel_registerName("captureSession"), "@16@0:8");
    Method queue = SGSyncReadoutMethod(cls, sel_registerName("captureQueue"), "@16@0:8");
    Method stop = SGSyncReadoutMethod(cls, sel_registerName("stop"), "v16@0:8");
    if (audio && session && queue && stop) {
        SGSyncReadoutSession = (id (*)(id, SEL))method_getImplementation(session);
        SGSyncReadoutQueue = (dispatch_queue_t (*)(id, SEL))method_getImplementation(queue);
        MSHookMessageEx(cls, sel_registerName("stop"), (IMP)SGSyncReadoutStop, (IMP *)&SGSyncReadoutOriginalStop);
        if (SGSyncReadoutOriginalStop) SGSyncReadoutAudioOutput = (id (*)(id, SEL))method_getImplementation(audio);
    }
    SGSyncReadoutResults = [NSMutableArray new];
    MSHookMessageEx(cls, callback, (IMP)SGSyncReadoutObserve, (IMP *)&SGSyncReadoutOriginal);
    if (SGSyncReadoutOriginal) SGSyncReadoutWrite(@{@"pid": @(getpid()), @"status": @"Observation ready",
        @"threeEntryObservationReady": @(SGSyncReadoutAudioOutput != NULL), @"qualification": SGSyncReadoutQualification()});
}

__attribute__((constructor)) static void SGSyncReadoutInitialize(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ SGSyncReadoutInstall(); });
}
