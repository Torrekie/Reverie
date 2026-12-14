#import "SGOutputInspection.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>

static BOOL SGCountDecodedSamples(CMSampleBufferRef sample, unsigned long long *count, unsigned long long *nonzeroCount) {
    CMItemCount frames = CMSampleBufferGetNumSamples(sample);
    if (!frames) return YES;
    CMBlockBufferRef data = CMSampleBufferGetDataBuffer(sample);
    CMFormatDescriptionRef description = CMSampleBufferGetFormatDescription(sample);
    const AudioStreamBasicDescription *format = description ? CMAudioFormatDescriptionGetStreamBasicDescription(description) : NULL;
    if (frames < 0 || !CMSampleBufferDataIsReady(sample) || !data || !format ||
        format->mFormatID != kAudioFormatLinearPCM || format->mBitsPerChannel != 16 ||
        !format->mChannelsPerFrame || format->mBytesPerFrame != (size_t)format->mChannelsPerFrame * sizeof(int16_t) ||
        (size_t)frames > CMBlockBufferGetDataLength(data) / format->mBytesPerFrame) return NO;

    size_t bytes = (size_t)frames * format->mBytesPerFrame;
    for (size_t offset = 0; offset < bytes;) {
        int16_t samples[2048];
        size_t length = MIN(sizeof(samples), bytes - offset);
        if (CMBlockBufferCopyDataBytes(data, offset, length, samples) != kCMBlockBufferNoErr) return NO;
        size_t sampleCount = length / sizeof(samples[0]);
        size_t nonzero = 0;
        for (size_t index = 0; index < sampleCount; index++) nonzero += samples[index] != 0;
        *nonzeroCount += nonzero;
        *count += sampleCount;
        offset += length;
    }
    return YES;
}

static NSString *SGInspectAudioTrack(AVAsset *asset, AVAssetTrack *track, unsigned long long *count, unsigned long long *nonzeroCount) {
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:NULL];
    if (!reader) return @"无法打开音轨。";
    CMTime start = track.timeRange.start;
    if (!CMTIME_IS_NUMERIC(start)) return @"无法读取音轨的起始时间。";
    reader.timeRange = CMTimeRangeMake(start, CMTimeMake(10, 1));
    NSDictionary *pcm = @{AVFormatIDKey: @(kAudioFormatLinearPCM), AVLinearPCMBitDepthKey: @16,
                          AVLinearPCMIsFloatKey: @NO, AVLinearPCMIsBigEndianKey: @NO, AVLinearPCMIsNonInterleaved: @NO};
    AVAssetReaderTrackOutput *output = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:pcm];
    if (![reader canAddOutput:output]) return @"无法解码这条音轨。";
    output.alwaysCopiesSampleData = NO;
    [reader addOutput:output];
    if (![reader startReading]) return @"无法开始读取音轨。";

    CMSampleBufferRef sample;
    while ((sample = [output copyNextSampleBuffer])) {
        BOOL counted = SGCountDecodedSamples(sample, count, nonzeroCount);
        CFRelease(sample);
        if (!counted) {
            [reader cancelReading];
            return @"无法完整读取解码后的音频样本。";
        }
    }
    return reader.status == AVAssetReaderStatusCompleted ? nil : @"音轨未读取完毕。";
}

NSString *SGOutputInspectMovie(NSURL *url) {
    if (!url.isFileURL) return @"无法检查影片。请选择本地文件。";
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{AVURLAssetReferenceRestrictionsKey: @(AVAssetReferenceRestrictionForbidAll)}];
    NSArray<AVAssetTrack *> *tracks = asset.tracks;
    if ([asset statusOfValueForKey:@"tracks" error:NULL] != AVKeyValueStatusLoaded)
        return @"无法读取影片轨道。画面和音轨数量未知。\n已检查 PCM 样本 0 个，无法判断声音。";

    NSUInteger videoTracks = 0;
    NSMutableArray<AVAssetTrack *> *audioTracks = [NSMutableArray array];
    for (AVAssetTrack *track in tracks) {
        if ([track.mediaType isEqualToString:AVMediaTypeVideo]) videoTracks++;
        else if ([track.mediaType isEqualToString:AVMediaTypeAudio]) [audioTracks addObject:track];
    }
    unsigned long long count = 0;
    unsigned long long nonzeroCount = 0;
    NSString *failure = nil;
    for (AVAssetTrack *track in audioTracks) {
        failure = SGInspectAudioTrack(asset, track, &count, &nonzeroCount);
        if (failure) break;
    }
    NSString *result;
    if (failure)
        result = [failure stringByAppendingString:nonzeroCount ? @"已读部分含有非零样本。" : @"无法判定整段是否静音。"];
    else if (!audioTracks.count) result = @"影片没有音轨。";
    else if (!count) result = @"有音轨，但未读到可检查的样本。";
    else result = nonzeroCount ? [NSString stringWithFormat:@"其中 %llu 个样本非零。", nonzeroCount] : @"所有已检查样本均为零。";
    return [NSString stringWithFormat:@"画面轨道 %lu 条\n音轨 %lu 条\n已检查 PCM 样本 %llu 个（各声道合计）\n%@",
            (unsigned long)videoTracks, (unsigned long)audioTracks.count, count, result];
}
