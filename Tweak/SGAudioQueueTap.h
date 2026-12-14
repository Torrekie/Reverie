#import <AudioToolbox/AudioQueue.h>
#include <stdint.h>

uintptr_t SGAudioQueueInputIdentity(AudioQueueRef queue);
void SGRetireAudioQueueTaps(uintptr_t queueIdentity);
BOOL SGInstallAudioQueueTapHooks(void);
