#import "SGAudioSample.h"
#import <AudioToolbox/AudioToolbox.h>

CMSampleBufferRef SGCreateSilentPCMSample(CMSampleBufferRef sample) CF_RETURNS_RETAINED {
    if (!CMSampleBufferDataIsReady(sample)) return NULL;
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
    if (!format || CMFormatDescriptionGetMediaType(format) != kCMMediaType_Audio) return NULL;
    const AudioStreamBasicDescription *stream = CMAudioFormatDescriptionGetStreamBasicDescription(format);
    if (!stream || stream->mFormatID != kAudioFormatLinearPCM || !stream->mChannelsPerFrame ||
        stream->mFramesPerPacket != 1 || !stream->mBytesPerFrame || stream->mBytesPerPacket != stream->mBytesPerFrame ||
        (stream->mFormatFlags & kAudioFormatFlagIsNonInterleaved)) return NULL;
    AudioFormatFlags encoding = stream->mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsSignedInteger);
    if (encoding != kAudioFormatFlagIsFloat && encoding != kAudioFormatFlagIsSignedInteger) return NULL;

    // Support constant-size interleaved Float or signed PCM with a single
    // timing entry. Do not copy payload bytes or arbitrary attachments.
    CMItemCount frames = CMSampleBufferGetNumSamples(sample);
    if (frames <= 0 || (size_t)frames > SIZE_MAX / stream->mBytesPerFrame) return NULL;
    size_t frameSize = stream->mBytesPerFrame;
    size_t declaredSize;
    CMItemCount sizes;
    OSStatus sizeStatus = CMSampleBufferGetSampleSizeArray(sample, 1, &declaredSize, &sizes);
    BOOL hasSizes = sizeStatus == noErr;
    if (hasSizes) {
        if (sizes != 1 || declaredSize != frameSize) return NULL;
    } else if (sizeStatus != kCMSampleBufferError_BufferHasNoSampleSizes) return NULL;
    CMSampleTimingInfo timing;
    CMItemCount timings;
    if (CMSampleBufferGetSampleTimingInfoArray(sample, 1, &timing, &timings) || timings != 1 ||
        CMTimeCompare(CMSampleBufferGetOutputDuration(sample), CMSampleBufferGetDuration(sample)) ||
        CMTimeCompare(CMSampleBufferGetOutputPresentationTimeStamp(sample), CMSampleBufferGetPresentationTimeStamp(sample)) ||
        CMTimeCompare(CMSampleBufferGetOutputDecodeTimeStamp(sample), CMSampleBufferGetDecodeTimeStamp(sample))) return NULL;

    size_t bytes = (size_t)frames * frameSize;
    CMBlockBufferRef source = CMSampleBufferGetDataBuffer(sample);
    if (!source || CMBlockBufferGetDataLength(source) != bytes) return NULL;
    CMBlockBufferRef data = NULL;
    if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, bytes, kCFAllocatorDefault, NULL, 0,
            bytes, kCMBlockBufferAssureMemoryNowFlag, &data)) return NULL;
    CMSampleBufferRef silence = NULL;
    // ReplayKit's decoder can omit the size table for fixed-size PCM.
    // The checked ASBD and data length still determine every frame's size.
    if (!CMBlockBufferFillDataBytes(0, data, 0, bytes))
        CMSampleBufferCreateReady(kCFAllocatorDefault, data, format, frames, 1, &timing,
            hasSizes ? 1 : 0, hasSizes ? &frameSize : NULL, &silence);
    CFRelease(data);
    return silence;
}
