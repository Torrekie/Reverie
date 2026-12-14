#import "SGClipboardMach.h"
#import <dlfcn.h>
#import <mach/mig_errors.h>
#import <mach/notify.h>
#include <stddef.h>
#include <string.h>

const char SGClipboardMachServiceName[] = "cy:dev.torrekie.reverie.clipboard-presenter";

enum { SGClipboardMachVersion = 2, SGClipboardMachMessageID = 0x52564350,
       SGClipboardMachObservationValid = 1u << 0 };

typedef struct {
    uint32_t version;
    uint32_t operation;
    uint32_t value;
    uint32_t flags;
    uint8_t nonce[SGClipboardMachNonceSize];
    SGClipboardMachObservation observation;
} SGClipboardMachPayload;

_Static_assert(sizeof(SGClipboardMachPayload) == 56 &&
               offsetof(SGClipboardMachPayload, nonce) == 16 &&
               offsetof(SGClipboardMachPayload, observation.instance) == 32 &&
               offsetof(SGClipboardMachPayload, observation.epoch) == 48,
               "Unexpected clipboard Mach v2 payload layout");

typedef struct {
    mach_msg_header_t header;
    SGClipboardMachPayload payload;
} SGClipboardMachSimpleMessage;

typedef struct {
    mach_msg_header_t header;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t control;
    SGClipboardMachPayload payload;
} SGClipboardMachReadyMessage;

// These signatures are the installed RocketBootstrap API. The library remains
// optional: Dopamine's cy: lookup can use launchd without a client-side shim.
// Apple bootstrap.h declares these name arguments as const name_t (char[128]),
// which decays to const char *. The public iOS SDK omits that private header.
static kern_return_t (*SGBootstrapLookup)(mach_port_t, const char *, mach_port_t *);
static kern_return_t (*SGBootstrapCheckIn)(mach_port_t, const char *, mach_port_t *);
static kern_return_t (*SGRocketLookup)(mach_port_t, const char *, mach_port_t *);
static kern_return_t (*SGRocketUnlock)(const char *);

static void SGLoadClipboardBootstrap(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SGBootstrapLookup = dlsym(RTLD_DEFAULT, "bootstrap_look_up");
        SGBootstrapCheckIn = dlsym(RTLD_DEFAULT, "bootstrap_check_in");
        void *library = dlopen("/usr/lib/librocketbootstrap.dylib", RTLD_LAZY | RTLD_LOCAL);
        if (library) {
            SGRocketLookup = dlsym(library, "rocketbootstrap_look_up");
            SGRocketUnlock = dlsym(library, "rocketbootstrap_unlock");
        }
    });
}

kern_return_t SGClipboardMachLookup(mach_port_t *service) {
    *service = MACH_PORT_NULL;
    SGLoadClipboardBootstrap();
    if (!SGBootstrapLookup) return KERN_NOT_SUPPORTED;
    kern_return_t result = SGBootstrapLookup(bootstrap_port, SGClipboardMachServiceName, service);
    if (result == KERN_SUCCESS) return result;
    return SGRocketLookup ? SGRocketLookup(bootstrap_port, SGClipboardMachServiceName, service) : result;
}

kern_return_t SGClipboardMachCheckIn(mach_port_t *receivePort) {
    *receivePort = MACH_PORT_NULL;
    SGLoadClipboardBootstrap();
    return SGBootstrapCheckIn ? SGBootstrapCheckIn(bootstrap_port, SGClipboardMachServiceName, receivePort) : KERN_NOT_SUPPORTED;
}

kern_return_t SGClipboardMachUnlock(mach_port_t receivePort) {
    SGLoadClipboardBootstrap();
    if (!SGRocketUnlock && !SGRocketLookup) return KERN_SUCCESS;
    if (!SGRocketUnlock || !SGRocketLookup) return KERN_NOT_SUPPORTED;
    kern_return_t result = SGRocketUnlock(SGClipboardMachServiceName);
    if (result == KERN_SUCCESS) return result;

    // An existing redirection is acceptable only if it names our checked-in
    // receive right. Mach coalesces rights for that port in this IPC namespace.
    mach_port_t published = MACH_PORT_NULL;
    kern_return_t lookup = SGRocketLookup(bootstrap_port, SGClipboardMachServiceName, &published);
    BOOL same = lookup == KERN_SUCCESS && published == receivePort;
    if (MACH_PORT_VALID(published)) mach_port_deallocate(mach_task_self(), published);
    return same ? KERN_SUCCESS : result;
}

static BOOL SGClipboardMachIsOpen(SGClipboardMachOperation operation) {
    return operation == SGClipboardMachOpenCheck || operation == SGClipboardMachOpenQuestion;
}

static BOOL SGClipboardMachHasInstance(const SGClipboardMachObservation *observation) {
    static const uint8_t empty[SGClipboardMachInstanceSize];
    return memcmp(observation->instance, empty, sizeof(empty)) != 0;
}

static kern_return_t SGClipboardMachSendMessage(mach_port_t destination, mach_port_t replyReceive,
    mach_port_t controlReceive, SGClipboardMachOperation operation, uint32_t value,
    const uint8_t nonce[SGClipboardMachNonceSize], const SGClipboardMachObservation *observation) {
    BOOL open = SGClipboardMachIsOpen(operation);
    BOOL ready = operation == SGClipboardMachReady;
    if (!MACH_PORT_VALID(destination) || operation < SGClipboardMachOpenCheck || operation > SGClipboardMachCheckAnswer ||
        open != MACH_PORT_VALID(replyReceive) || ready != MACH_PORT_VALID(controlReceive) ||
        (observation && (operation != SGClipboardMachCheckAnswer || !SGClipboardMachHasInstance(observation))) ||
        (operation == SGClipboardMachCheckAnswer && value))
        return KERN_INVALID_ARGUMENT;

    union {
        SGClipboardMachSimpleMessage simple;
        SGClipboardMachReadyMessage ready;
    } message = {.ready = {.header = {0}}};
    mach_msg_header_t *header = &message.simple.header;
    header->msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, open ? MACH_MSG_TYPE_MAKE_SEND : 0);
    header->msgh_size = ready ? sizeof(message.ready) : sizeof(message.simple);
    header->msgh_remote_port = destination;
    header->msgh_local_port = replyReceive;
    header->msgh_id = SGClipboardMachMessageID;
    SGClipboardMachPayload *payload;
    if (ready) {
        header->msgh_bits |= MACH_MSGH_BITS_COMPLEX;
        message.ready.body.msgh_descriptor_count = 1;
        message.ready.control.name = controlReceive;
        message.ready.control.disposition = MACH_MSG_TYPE_MAKE_SEND;
        message.ready.control.type = MACH_MSG_PORT_DESCRIPTOR;
        payload = &message.ready.payload;
    } else payload = &message.simple.payload;
    payload->version = SGClipboardMachVersion;
    payload->operation = operation;
    payload->value = value;
    memcpy(payload->nonce, nonce, sizeof(payload->nonce));
    if (observation) {
        payload->flags = SGClipboardMachObservationValid;
        payload->observation = *observation;
    }
    return mach_msg(header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, header->msgh_size,
                    0, MACH_PORT_NULL, 0, MACH_PORT_NULL);
}

kern_return_t SGClipboardMachSend(mach_port_t destination, mach_port_t replyReceive,
    mach_port_t controlReceive, SGClipboardMachOperation operation, uint32_t value,
    const uint8_t nonce[SGClipboardMachNonceSize]) {
    if (operation == SGClipboardMachCheckAnswer) return KERN_INVALID_ARGUMENT;
    return SGClipboardMachSendMessage(destination, replyReceive, controlReceive, operation, value, nonce, NULL);
}

kern_return_t SGClipboardMachSendCheckAnswer(mach_port_t destination,
    const uint8_t nonce[SGClipboardMachNonceSize], const SGClipboardMachObservation *observation) {
    return SGClipboardMachSendMessage(destination, MACH_PORT_NULL, MACH_PORT_NULL,
                                     SGClipboardMachCheckAnswer, 0, nonce, observation);
}

BOOL SGClipboardMachTokensEqual(const audit_token_t *left, const audit_token_t *right) {
    return memcmp(left, right, sizeof(*left)) == 0;
}

static pid_t (*SGTokenPID)(audit_token_t);
static uid_t (*SGTokenEUID)(audit_token_t);

static void SGLoadClipboardAudit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // libbsm declares these signatures and exports them on the old target.
        // The iOS SDK hides direct calls; dynamic lookup avoids a new strong
        // dependency and does not assume the opaque token's field layout.
        void *library = dlopen("/usr/lib/libbsm.dylib", RTLD_LAZY | RTLD_LOCAL);
        if (library) {
            SGTokenPID = dlsym(library, "audit_token_to_pid");
            SGTokenEUID = dlsym(library, "audit_token_to_euid");
        }
    });
}

pid_t SGClipboardMachPID(audit_token_t token) {
    SGLoadClipboardAudit();
    return SGTokenPID ? SGTokenPID(token) : -1;
}

uid_t SGClipboardMachEUID(audit_token_t token) {
    SGLoadClipboardAudit();
    return SGTokenEUID ? SGTokenEUID(token) : (uid_t)-1;
}

kern_return_t SGClipboardMachReceive(mach_port_t receivePort, SGClipboardMachReceived *message) {
    *message = (SGClipboardMachReceived){0};
    union {
        mach_msg_header_t header;
        SGClipboardMachReadyMessage ready;
        mach_dead_name_notification_t dead;
        uint8_t bytes[sizeof(SGClipboardMachReadyMessage) + sizeof(mach_msg_audit_trailer_t)];
    } buffer = {.bytes = {0}};
    mach_msg_option_t options = MACH_RCV_MSG | MACH_RCV_TIMEOUT |
        MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0) |
        MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT);
    // Without MACH_RCV_LARGE, the kernel removes an oversized message and its
    // rights instead of leaving an unreceivable head permanently in this queue.
    kern_return_t result = mach_msg(&buffer.header, options, 0, sizeof(buffer),
                                    receivePort, 0, MACH_PORT_NULL);
    if (result != KERN_SUCCESS) {
        if ((result & ~MACH_MSG_MASK) == MACH_RCV_BODY_ERROR) {
            mach_msg_destroy(&buffer.header);
            return MIG_TYPE_ERROR;
        }
        if (result == MACH_RCV_TOO_LARGE) return MIG_TYPE_ERROR;
        return result;
    }

    mach_msg_header_t *header = &buffer.header;
    size_t trailerOffset = (header->msgh_size + 3u) & ~3u;
    if (header->msgh_size < sizeof(*header) || trailerOffset > sizeof(buffer) - sizeof(mach_msg_audit_trailer_t))
        goto invalid;
    const mach_msg_audit_trailer_t *trailer = (const void *)(buffer.bytes + trailerOffset);
    if (trailer->msgh_trailer_type != MACH_MSG_TRAILER_FORMAT_0 ||
        trailer->msgh_trailer_size != sizeof(*trailer)) goto invalid;

    if (header->msgh_id == MACH_NOTIFY_DEAD_NAME) {
        static const audit_token_t kernel = KERNEL_AUDIT_TOKEN_VALUE;
        if (header->msgh_size != offsetof(mach_dead_name_notification_t, trailer) ||
            (header->msgh_bits & MACH_MSGH_BITS_COMPLEX) || header->msgh_remote_port != MACH_PORT_NULL ||
            !SGClipboardMachTokensEqual(&trailer->msgh_audit, &kernel) || !MACH_PORT_VALID(buffer.dead.not_port))
            goto invalid;
        message->operation = SGClipboardMachPeerDied;
        message->sender = trailer->msgh_audit;
        message->deadPort = buffer.dead.not_port;
        return KERN_SUCCESS;
    }
    if (header->msgh_id != SGClipboardMachMessageID) goto invalid;

    BOOL ready = (header->msgh_bits & MACH_MSGH_BITS_COMPLEX) != 0;
    const SGClipboardMachPayload *payload;
    if (ready) {
        if (header->msgh_size != sizeof(SGClipboardMachReadyMessage) ||
            buffer.ready.body.msgh_descriptor_count != 1 ||
            buffer.ready.control.type != MACH_MSG_PORT_DESCRIPTOR ||
            buffer.ready.control.disposition != MACH_MSG_TYPE_PORT_SEND ||
            !MACH_PORT_VALID(buffer.ready.control.name)) goto invalid;
        payload = &buffer.ready.payload;
    } else {
        if (header->msgh_size != sizeof(SGClipboardMachSimpleMessage)) goto invalid;
        payload = &((SGClipboardMachSimpleMessage *)&buffer)->payload;
    }
    if (payload->version != SGClipboardMachVersion || (payload->flags & ~SGClipboardMachObservationValid) ||
        payload->operation < SGClipboardMachOpenCheck || payload->operation > SGClipboardMachCheckAnswer ||
        ready != (payload->operation == SGClipboardMachReady)) goto invalid;
    BOOL observationValid = (payload->flags & SGClipboardMachObservationValid) != 0;
    if ((payload->operation != SGClipboardMachCheckAnswer && observationValid) ||
        (payload->operation == SGClipboardMachCheckAnswer && payload->value) ||
        (observationValid && !SGClipboardMachHasInstance(&payload->observation)) ||
        (!observationValid && (SGClipboardMachHasInstance(&payload->observation) || payload->observation.epoch))) goto invalid;
    BOOL open = SGClipboardMachIsOpen(payload->operation);
    if (open) {
        if (!MACH_PORT_VALID(header->msgh_remote_port) ||
            MACH_MSGH_BITS_REMOTE(header->msgh_bits) != MACH_MSG_TYPE_PORT_SEND) goto invalid;
    } else if (header->msgh_remote_port != MACH_PORT_NULL || MACH_MSGH_BITS_REMOTE(header->msgh_bits)) goto invalid;
    message->operation = payload->operation;
    message->value = payload->value;
    memcpy(message->nonce, payload->nonce, sizeof(message->nonce));
    message->observationValid = observationValid;
    message->observation = payload->observation;
    message->sender = trailer->msgh_audit;
    message->replyPort = header->msgh_remote_port;
    if (ready) message->controlPort = buffer.ready.control.name;
    return KERN_SUCCESS;

invalid:
    mach_msg_destroy(header);
    return MIG_TYPE_ERROR;
}

void SGClipboardMachDispose(SGClipboardMachReceived *message) {
    for (NSUInteger i = 0; i < 3; ++i) {
        mach_port_t port = i == 0 ? message->replyPort : (i == 1 ? message->controlPort : message->deadPort);
        if (MACH_PORT_VALID(port)) mach_port_deallocate(mach_task_self(), port);
    }
    *message = (SGClipboardMachReceived){0};
}

kern_return_t SGClipboardMachWatchPeer(mach_port_t sendRight, mach_port_t notificationReceive) {
    mach_port_t previous = MACH_PORT_NULL;
    kern_return_t result = mach_port_request_notification(mach_task_self(), sendRight,
        MACH_NOTIFY_DEAD_NAME, 1, notificationReceive, MACH_MSG_TYPE_MAKE_SEND_ONCE, &previous);
    if (MACH_PORT_VALID(previous)) mach_port_deallocate(mach_task_self(), previous);
    return result;
}
