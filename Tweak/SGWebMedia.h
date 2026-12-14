#import "../Shared/SGConfiguration.h"
#include <stdatomic.h>
#include <stdint.h>
#include <sys/stat.h>

// Existing host and WebContent processes may have loaded the microphone-only layout.
#define SGWebMediaMessageKey "dev.torrekie.reverie.web-microphone-v1"
#define SGWebMediaNotification "dev.torrekie.reverie.web-microphone-changed"
#define SGWebHostInfoMessageKey "dev.torrekie.reverie.web-host-info-v1"
#define SGWebMediaPageSignature UINT32_C(0x53475731)
#define SGWebMediaModeMask UINT32_C(3)
#define SGWebMediaCameraShift 2
#define SGWebMediaPairedModes (UINT32_C(1) << 4)

typedef struct {
    uint32_t signature;
    _Atomic(uint32_t) microphoneMode;
    _Atomic(uint32_t) modes;
} SGWebMediaPage;

FOUNDATION_EXPORT BOOL SGInstallWebMediaHost(void);
FOUNDATION_EXPORT void SGPublishWebMediaModes(SGMode camera, SGMode microphone);
FOUNDATION_EXPORT BOOL SGWebKitSupportsWebMedia(const void *address);
// The expected path comes from a native kernel path or a sender-side realpath.
FOUNDATION_EXPORT BOOL SGWebApplicationInfoDescriptorMatches(int descriptor, const char *path, struct stat *attributes);
