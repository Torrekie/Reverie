#import <Foundation/Foundation.h>
#import <mach/mach.h>
#import <sys/types.h>

NS_ASSUME_NONNULL_BEGIN

enum { SGClipboardMachNonceSize = 16, SGClipboardMachInstanceSize = 16 };
FOUNDATION_EXPORT __attribute__((visibility("hidden"))) const char SGClipboardMachServiceName[];

typedef NS_ENUM(uint32_t, SGClipboardMachOperation) {
    SGClipboardMachOpenCheck = 1,
    SGClipboardMachOpenQuestion,
    SGClipboardMachReady,
    SGClipboardMachAnswer,
    SGClipboardMachCancel,
    SGClipboardMachACK,
    SGClipboardMachCheckAnswer,
    // Generated only from an authenticated kernel dead-name notification.
    SGClipboardMachPeerDied,
};

typedef struct {
    uint8_t instance[SGClipboardMachInstanceSize];
    uint64_t epoch;
} SGClipboardMachObservation;

typedef struct {
    SGClipboardMachOperation operation;
    uint32_t value;
    uint8_t nonce[SGClipboardMachNonceSize];
    // CheckAnswer only. A valid observation has a nonzero instance; epoch may be zero.
    BOOL observationValid;
    SGClipboardMachObservation observation;
    audit_token_t sender;
    // Receive transfers ownership of these send rights to this structure.
    // Set a field to MACH_PORT_NULL when adopting its right into a session.
    mach_port_t replyPort;   // Open only: client's private reply port.
    mach_port_t controlPort; // Ready only: presenter's private control port.
    // Owns the notification's additional dead-name reference. The session's
    // original watched reference remains separately owned by that session.
    mach_port_t deadPort;
} SGClipboardMachReceived;

// Question: Open -> Ready -> ACK -> Answer -> ACK. The first ACK authorizes
// presentation, not reading. Check: OpenCheck -> Ready -> Cancel ->
// CheckAnswer(Cancelled, optional observation) -> ACK. A Check never represents
// the user's Allowed choice. Other operations carry no observation fields.
// Every message in a session has the same nonce and verified sender token.

// Lookup returns one owned send right. CheckIn returns one owned receive right.
// Native cy: lookup is preferred; the only alternate is the installed
// RocketBootstrap API. Neither check-in nor publication proves sandbox access.
FOUNDATION_EXPORT __attribute__((visibility("hidden"))) kern_return_t SGClipboardMachLookup(mach_port_t *service);
FOUNDATION_EXPORT __attribute__((visibility("hidden"))) kern_return_t SGClipboardMachCheckIn(mach_port_t *receivePort);
FOUNDATION_EXPORT __attribute__((visibility("hidden"))) kern_return_t SGClipboardMachUnlock(mach_port_t receivePort);

// Send borrows destination and the supplied receive rights. Only Open supplies
// replyReceive; only Ready supplies controlReceive. MAKE_SEND creates the
// recipient's right while this process retains its receive right.
// The send is nonblocking; a full queue returns MACH_SEND_TIMED_OUT.
FOUNDATION_EXPORT __attribute__((visibility("hidden"))) kern_return_t SGClipboardMachSend(mach_port_t destination,
    mach_port_t replyReceive, mach_port_t controlReceive,
    SGClipboardMachOperation operation, uint32_t value,
    const uint8_t nonce[_Nonnull SGClipboardMachNonceSize]);
// CheckAnswer always confirms cancellation. NULL reports an authenticated
// connection without a usable observation, rather than a fabricated epoch.
FOUNDATION_EXPORT __attribute__((visibility("hidden"))) kern_return_t SGClipboardMachSendCheckAnswer(mach_port_t destination,
    const uint8_t nonce[_Nonnull SGClipboardMachNonceSize],
    const SGClipboardMachObservation * _Nullable observation);

// Receive is nonblocking and requests the kernel audit trailer directly.
// MACH_RCV_TIMED_OUT means the queue is empty. Malformed messages are destroyed
// and return MIG_TYPE_ERROR; this includes oversized messages discarded by the
// kernel, so callers may continue draining after that error.
FOUNDATION_EXPORT __attribute__((visibility("hidden"))) kern_return_t SGClipboardMachReceive(mach_port_t receivePort,
                                                      SGClipboardMachReceived *message);
FOUNDATION_EXPORT __attribute__((visibility("hidden"))) void SGClipboardMachDispose(SGClipboardMachReceived *message);
// notificationReceive must be a dedicated receive right owned by the caller.
// Dispose a received PeerDied message as well as the session's watched right.
FOUNDATION_EXPORT __attribute__((visibility("hidden"))) kern_return_t SGClipboardMachWatchPeer(mach_port_t sendRight,
                                                        mach_port_t notificationReceive);
FOUNDATION_EXPORT __attribute__((visibility("hidden"))) BOOL SGClipboardMachTokensEqual(const audit_token_t *left,
                                                 const audit_token_t *right);
FOUNDATION_EXPORT __attribute__((visibility("hidden"))) pid_t SGClipboardMachPID(audit_token_t token);
FOUNDATION_EXPORT __attribute__((visibility("hidden"))) uid_t SGClipboardMachEUID(audit_token_t token);

NS_ASSUME_NONNULL_END
