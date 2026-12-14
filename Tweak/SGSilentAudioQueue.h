#import <AudioToolbox/AudioToolbox.h>

BOOL SGInstallSilentAudioQueueHooks(void);
BOOL SGSilentAudioQueueExists(AudioQueueRef queue);
OSStatus SGSilentAudioQueueNew(const AudioStreamBasicDescription *format, AudioQueueInputCallback callback,
    void *userData, CFRunLoopRef runLoop, CFStringRef runLoopMode, dispatch_queue_t callbackQueue,
    AudioQueueInputCallbackBlock block, UInt32 flags, AudioQueueRef *queue);
OSStatus SGSilentAudioQueueGetProperty(AudioQueueRef queue, AudioQueuePropertyID property, void *data, UInt32 *size);
OSStatus SGSilentAudioQueueStart(AudioQueueRef queue, const AudioTimeStamp *time);
OSStatus SGSilentAudioQueueStop(AudioQueueRef queue, Boolean immediate);
OSStatus SGSilentAudioQueueDispose(AudioQueueRef queue, Boolean immediate,
    OSStatus (*original)(AudioQueueRef, Boolean));
OSStatus SGSilentAudioQueueTapNew(AudioQueueRef queue, AudioQueueProcessingTapCallback callback, void *userData,
    AudioQueueProcessingTapFlags flags, UInt32 *maxFrames, AudioStreamBasicDescription *format,
    AudioQueueProcessingTapRef *ref);
OSStatus SGSilentAudioQueueTapDispose(AudioQueueProcessingTapRef ref);
