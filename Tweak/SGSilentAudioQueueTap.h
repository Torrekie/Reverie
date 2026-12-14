#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>

enum { SGSilentInputTapMaximumFrames = 1024 };

@interface SGSilentInputTap : NSObject
@end

OSStatus SGCreateSilentInputTap(AudioQueueRef queue, const AudioStreamBasicDescription *format,
    AudioQueueProcessingTapCallback callback, void *userData, AudioQueueProcessingTapFlags flags,
    UInt32 *maxFrames, AudioStreamBasicDescription *outFormat, AudioQueueProcessingTapRef *ref,
    SGSilentInputTap *__strong *tap);
BOOL SGIsSilentInputTap(AudioQueueProcessingTapRef ref);
AudioQueueRef SGSilentInputTapQueue(AudioQueueProcessingTapRef ref);
void SGSilentInputTapRetire(SGSilentInputTap *tap);
// The queue serializes deliveries and limits each one to the reported maximum.
void SGDeliverSilentInputTap(SGSilentInputTap *tap, UInt32 frames, AudioTimeStamp time, BOOL discontinuity);
OSStatus SGSilentInputTapGetSource(AudioQueueProcessingTapRef ref, UInt32 frames, AudioTimeStamp *time,
    AudioQueueProcessingTapFlags *flags, UInt32 *outFrames, AudioBufferList *data);
