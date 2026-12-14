#import "SGClipboardPromptClient.h"
#import "SGClipboardMach.h"
#import "SGClipboardProbe.h"
#import <mach/mig_errors.h>
#import <mach/notify.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static dispatch_queue_t SGClipboardQuestionQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("dev.torrekie.reverie.clipboard-replies", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

static void SGCloseClipboardReceivePort(mach_port_t port) {
    // A queued dead-name notification owns a reference independently of the
    // session's stored send right. Drain it at the receive port's final close.
    for (;;) {
        SGClipboardMachReceived message = {0};
        kern_return_t status = SGClipboardMachReceive(port, &message);
        if (status == MIG_TYPE_ERROR) continue;
        if (status != KERN_SUCCESS) break;
        SGClipboardMachDispose(&message);
    }
    mach_port_mod_refs(mach_task_self(), port, MACH_PORT_RIGHT_RECEIVE, -1);
}

@interface SGClipboardPromptConnection : NSObject
- (instancetype)initWithPolicy:(SGClipboardPolicy)policy reply:(nullable SGClipboardConsentReply)reply
                         check:(nullable SGClipboardPresenterCheckReply)check;
- (void)start;
- (void)cancel;
@end

@implementation SGClipboardPromptConnection {
    SGClipboardPolicy _policy;
    SGClipboardConsentReply _reply;
    SGClipboardPresenterCheckReply _check;
    BOOL _finished;
    BOOL _authenticated;
    BOOL _watchingPeer;
    mach_port_t _service;
    mach_port_t _control;
    mach_port_t _replyPort;
    mach_port_t _deathPort;
    dispatch_source_t _replySource;
    dispatch_source_t _deathSource;
    dispatch_source_t _connectionTimeout;
    audit_token_t _presenter;
    uint8_t _nonce[SGClipboardMachNonceSize];
}
- (instancetype)initWithPolicy:(SGClipboardPolicy)policy reply:(SGClipboardConsentReply)reply
                         check:(SGClipboardPresenterCheckReply)check {
    if ((self = [super init])) {
        _policy = policy;
        _reply = [reply copy];
        _check = [check copy];
        arc4random_buf(_nonce, sizeof(_nonce));
    }
    return self;
}
- (void)stopConnectionTimeout {
    if (_connectionTimeout) {
        dispatch_source_cancel(_connectionTimeout);
        _connectionTimeout = nil;
    }
}
- (void)closePorts {
    if (_watchingPeer) {
        mach_port_t previous = MACH_PORT_NULL;
        (void)mach_port_request_notification(mach_task_self(), _control, MACH_NOTIFY_DEAD_NAME, 0,
                                             MACH_PORT_NULL, MACH_MSG_TYPE_MOVE_SEND_ONCE, &previous);
        if (MACH_PORT_VALID(previous)) mach_port_deallocate(mach_task_self(), previous);
        _watchingPeer = NO;
    }
    if (_replySource) {
        dispatch_source_cancel(_replySource);
        _replySource = nil;
    } else if (MACH_PORT_VALID(_replyPort)) {
        SGCloseClipboardReceivePort(_replyPort);
    }
    _replyPort = MACH_PORT_NULL;
    if (_deathSource) {
        dispatch_source_cancel(_deathSource);
        _deathSource = nil;
    } else if (MACH_PORT_VALID(_deathPort)) {
        SGCloseClipboardReceivePort(_deathPort);
    }
    _deathPort = MACH_PORT_NULL;
    if (MACH_PORT_VALID(_control)) mach_port_deallocate(mach_task_self(), _control);
    if (MACH_PORT_VALID(_service)) mach_port_deallocate(mach_task_self(), _service);
    _control = _service = MACH_PORT_NULL;
}
- (void)finish:(SGClipboardConsentAnswer)answer connected:(BOOL)connected status:(kern_return_t)status
   observation:(NSDictionary *)observation {
    if (_finished) return;
    _finished = YES;
    SGClipboardConsentReply reply = _reply;
    SGClipboardPresenterCheckReply check = _check;
    _reply = nil;
    _check = nil;
    [self stopConnectionTimeout];
    [self closePorts];
    if (check) check(connected, status, observation);
    if (reply) reply(answer);
}
- (void)cancel {
    if (_finished) return;
    if (_authenticated)
        (void)SGClipboardMachSend(_control, MACH_PORT_NULL, MACH_PORT_NULL,
                                  SGClipboardMachCancel, 0, _nonce);
    [self finish:SGClipboardConsentCancelled connected:NO status:KERN_ABORTED observation:nil];
}
- (void)receiveMessage:(SGClipboardMachReceived *)message {
    if (message->operation == SGClipboardMachPeerDied) {
        if (_authenticated && message->deadPort == _control)
            [self finish:SGClipboardConsentCancelled connected:NO status:MACH_SEND_INVALID_DEST observation:nil];
        return;
    }
    if (memcmp(message->nonce, _nonce, sizeof(_nonce))) return;
    if (!_authenticated) {
        if (message->operation != SGClipboardMachReady || message->value ||
            !MACH_PORT_VALID(message->controlPort) || SGClipboardMachPID(message->sender) <= 1 ||
            SGClipboardMachPID(message->sender) == getpid() || SGClipboardMachEUID(message->sender) != geteuid()) return;
        // Only the looked-up service received this private reply port. Its first
        // kernel token binds the session; no payload-supplied identity is trusted.
        _presenter = message->sender;
        _control = message->controlPort;
        message->controlPort = MACH_PORT_NULL;
        _authenticated = YES;
        kern_return_t status = SGClipboardMachWatchPeer(_control, _deathPort);
        if (status == KERN_SUCCESS) _watchingPeer = YES;
        if (MACH_PORT_VALID(_service)) mach_port_deallocate(mach_task_self(), _service);
        _service = MACH_PORT_NULL;
        if (status == KERN_SUCCESS)
            status = SGClipboardMachSend(_control, MACH_PORT_NULL, MACH_PORT_NULL,
                _check ? SGClipboardMachCancel : SGClipboardMachACK, 0, _nonce);
        if (status != KERN_SUCCESS) {
            [self finish:SGClipboardConsentCancelled connected:NO status:status observation:nil];
            return;
        }
        SGClipboardProbe(NSBundle.mainBundle.bundleIdentifier, "presenter-ready");
        // Checks still have a bounded cancellation round trip. A question's user
        // decision is untimed after the authenticated admission acknowledgement.
        if (!_check) [self stopConnectionTimeout];
        return;
    }
    if (!SGClipboardMachTokensEqual(&_presenter, &message->sender)) return;
    SGClipboardMachOperation answerOperation = _check ? SGClipboardMachCheckAnswer : SGClipboardMachAnswer;
    if (message->operation != answerOperation || message->value > SGClipboardConsentDenied ||
        (_check && message->value != SGClipboardConsentCancelled)) {
        [self finish:SGClipboardConsentCancelled connected:NO status:KERN_INVALID_ARGUMENT observation:nil];
        return;
    }
    kern_return_t status = SGClipboardMachSend(_control, MACH_PORT_NULL, MACH_PORT_NULL,
                                              SGClipboardMachACK, 0, _nonce);
    if (status != KERN_SUCCESS) {
        [self finish:SGClipboardConsentCancelled connected:NO status:status observation:nil];
        return;
    }
    NSDictionary *observation = nil;
    if (_check && message->observationValid) {
        observation = @{@"instance": [NSData dataWithBytes:message->observation.instance length:SGClipboardMachInstanceSize],
                        @"epoch": @(message->observation.epoch)};
    }
    [self finish:(SGClipboardConsentAnswer)message->value connected:_check != nil status:KERN_SUCCESS observation:observation];
}
- (void)drainPort:(mach_port_t)port {
    while (!_finished) {
        SGClipboardMachReceived message = {0};
        kern_return_t status = SGClipboardMachReceive(port, &message);
        if (status == MACH_RCV_TIMED_OUT || status == MACH_RCV_INTERRUPTED) return;
        if (status == MIG_TYPE_ERROR) continue;
        if (status != KERN_SUCCESS) {
            [self finish:SGClipboardConsentCancelled connected:NO status:status observation:nil];
            return;
        }
        [self receiveMessage:&message];
        SGClipboardMachDispose(&message);
    }
}
- (dispatch_source_t)sourceForPort:(mach_port_t)port {
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_MACH_RECV, port, 0, SGClipboardQuestionQueue());
    if (source) {
        dispatch_source_set_cancel_handler(source, ^{ SGCloseClipboardReceivePort(port); });
        dispatch_source_set_event_handler(source, ^{ [self drainPort:port]; });
        dispatch_resume(source);
    }
    return source;
}
- (void)start {
    if (_finished) return;
    kern_return_t status = SGClipboardMachLookup(&_service);
    if (status == KERN_SUCCESS)
        status = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &_replyPort);
    if (status == KERN_SUCCESS)
        status = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &_deathPort);
    if (status != KERN_SUCCESS) {
        [self finish:SGClipboardConsentCancelled connected:NO status:status observation:nil];
        return;
    }
    _replySource = [self sourceForPort:_replyPort];
    _deathSource = [self sourceForPort:_deathPort];
    if (!_replySource || !_deathSource) {
        [self finish:SGClipboardConsentCancelled connected:NO status:KERN_RESOURCE_SHORTAGE observation:nil];
        return;
    }
    _connectionTimeout = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, SGClipboardQuestionQueue());
    dispatch_source_set_timer(_connectionTimeout, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), DISPATCH_TIME_FOREVER, 0);
    dispatch_source_set_event_handler(_connectionTimeout, ^{
        if (self->_connectionTimeout)
            [self finish:SGClipboardConsentCancelled connected:NO status:MACH_RCV_TIMED_OUT observation:nil];
    });
    dispatch_resume(_connectionTimeout);
    status = SGClipboardMachSend(_service, _replyPort, MACH_PORT_NULL,
        _check ? SGClipboardMachOpenCheck : SGClipboardMachOpenQuestion, _check ? 0 : (uint32_t)_policy, _nonce);
    if (status == KERN_SUCCESS)
        SGClipboardProbe(NSBundle.mainBundle.bundleIdentifier, "open-sent");
    else
        [self finish:SGClipboardConsentCancelled connected:NO status:status observation:nil];
}
@end

dispatch_block_t SGAskClipboardPresenter(SGClipboardPolicy policy, SGClipboardConsentReply completion) {
    SGClipboardPromptConnection *connection = [[SGClipboardPromptConnection alloc] initWithPolicy:policy reply:completion check:nil];
    dispatch_async(SGClipboardQuestionQueue(), ^{ [connection start]; });
    return ^{ dispatch_async(SGClipboardQuestionQueue(), ^{ [connection cancel]; }); };
}

dispatch_block_t SGCheckClipboardPresenter(SGClipboardPresenterCheckReply completion) {
    SGClipboardPromptConnection *connection = [[SGClipboardPromptConnection alloc]
        initWithPolicy:SGClipboardPolicyUnspecified reply:nil check:completion];
    dispatch_async(SGClipboardQuestionQueue(), ^{ [connection start]; });
    return ^{ dispatch_async(SGClipboardQuestionQueue(), ^{ [connection cancel]; }); };
}
