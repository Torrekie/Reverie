#import "SGClipboardActivation.h"
#import "SGClipboardCapability.h"
#import "SGClipboardMach.h"
#import "SGClipboardPeerIdentity.h"
#import "SGClipboardProbe.h"
#import "SGClipboardQuestion.h"
#import "SGConfiguration.h"
#import <dlfcn.h>
#import <limits.h>
#import <mach/notify.h>
#include <notify.h>
#include <string.h>
#include <unistd.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

@protocol SGClipboardApplicationRegistration
+ (id)applicationProxyForIdentifier:(NSString *)identifier;
- (BOOL)isInstalled;
- (NSString *)bundleIdentifier;
- (NSURL *)bundleURL;
@end

static const char SGClipboardCoreServices[] = "/System/Library/Frameworks/CoreServices.framework/CoreServices";

static BOOL SGClipboardRegistrationMethodMatches(Method method, const char *encoding) {
    if (!method || strcmp(method_getTypeEncoding(method), encoding)) return NO;
    const void *implementation = (const void *)method_getImplementation(method);
#if __has_feature(ptrauth_calls)
    implementation = ptrauth_strip(implementation, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    return dladdr(implementation, &image) && SGClipboardSystemImagePath(image.dli_fname, SGClipboardCoreServices);
}

static Class SGClipboardRegistrationClass(void) {
    Class proxy = objc_lookUpClass("LSApplicationProxy");
    if (!proxy) {
        dlopen(SGClipboardCoreServices, RTLD_LAZY | RTLD_LOCAL);
        proxy = objc_lookUpClass("LSApplicationProxy");
    }
    if (!proxy || !SGClipboardSystemImagePath(class_getImageName(proxy), SGClipboardCoreServices)) return Nil;
    Method factory = class_getClassMethod(proxy, @selector(applicationProxyForIdentifier:));
    return SGClipboardRegistrationMethodMatches(factory, "@24@0:8@16") ? proxy : Nil;
}

static NSBundle *SGRegisteredReader(audit_token_t token) {
    static Class proxy;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        proxy = SGClipboardRegistrationClass();
    });
    char path[4 * PATH_MAX] = {0};
    if (!proxy || !SGClipboardReaderExecutablePath(&token, path, sizeof(path), nil) || path[0] != '/') return nil;
    NSURL *executable = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
    NSURL *directory = executable.URLByDeletingLastPathComponent;
    if (![directory.pathExtension isEqualToString:@"app"]) return nil;
    NSBundle *candidate = [NSBundle bundleWithURL:directory];
    NSString *identifier = candidate.bundleIdentifier;
    if (!SGIsApplicationBundle(candidate) || !identifier.length) return nil;

    // The executable path locates one registration. Verify that registration
    // and the signing identity against the original kernel token below.
    id registration = [(Class<SGClipboardApplicationRegistration>)proxy applicationProxyForIdentifier:identifier];
    if (![registration isKindOfClass:proxy]) return nil;
    Class actual = object_getClass(registration);
    if (!SGClipboardRegistrationMethodMatches(class_getInstanceMethod(actual, @selector(isInstalled)), "B16@0:8") ||
        !SGClipboardRegistrationMethodMatches(class_getInstanceMethod(actual, @selector(bundleIdentifier)), "@16@0:8") ||
        !SGClipboardRegistrationMethodMatches(class_getInstanceMethod(actual, @selector(bundleURL)), "@16@0:8")) return nil;
    id<SGClipboardApplicationRegistration> app = registration;
    if (!app.isInstalled || ![app.bundleIdentifier isEqualToString:identifier]) return nil;
    NSURL *bundleURL = app.bundleURL;
    if (!bundleURL.isFileURL) return nil;
    NSBundle *reader = [NSBundle bundleWithURL:bundleURL];
    if (!SGIsApplicationBundle(reader) || ![reader.bundleIdentifier isEqualToString:identifier] ||
        !SGClipboardVerifyReaderToken(&token, reader)) return nil;
    SGClipboardProbe(identifier, "reader-verified");
    return reader;
}

static NSString *SGClipboardQuestionReaderPath(NSBundle *reader) {
    return [reader.bundleIdentifier hasPrefix:@"com.apple."] ? nil : reader.executablePath;
}

static BOOL SGSavedPolicyMatches(NSBundle *reader, SGClipboardPolicy policy) {
    NSDictionary *configuration = SGReadConfigurationSnapshotWithError(NULL);
    NSString *path = SGClipboardQuestionReaderPath(reader);
    if (!configuration || !path) return NO;
    if (!configuration[@"processes"][path]) path = reader.executableURL.URLByResolvingSymlinksInPath.path;
    NSDictionary *rule = SGEffectiveRule(configuration, reader.bundleIdentifier, nil, path, YES, @"clipboard");
    return SGClipboardPolicyForRule(rule) == policy;
}

enum {
    SGClipboardConcurrentLookups = 4,
    SGClipboardQueuedLookups = 32,
    SGClipboardQuestionsPerReader = 4,
    SGClipboardConcurrentQuestions = 24,
    SGClipboardHandshakeSeconds = 15,
    SGClipboardDeliverySeconds = 5
};

@interface SGClipboardOpenRequest : NSObject
@property(nonatomic) SGClipboardMachOperation operation;
@property(nonatomic) uint32_t value;
@property(nonatomic) audit_token_t token;
@property(nonatomic) mach_port_t replyPort;
@property(nonatomic, strong) NSData *nonce;
@property(nonatomic, strong) NSData *key;
@end

@implementation SGClipboardOpenRequest
- (void)dealloc {
    if (MACH_PORT_VALID(_replyPort)) mach_port_deallocate(mach_task_self(), _replyPort);
}
@end

@class SGClipboardPresenterSession;
@interface SGClipboardActivation : NSObject
@property(nonatomic, strong, readonly) dispatch_queue_t queue;
- (instancetype)initForConnectionCheck:(BOOL)checkOnly;
- (void)enqueue:(SGClipboardMachReceived *)message;
- (void)finishedSession:(SGClipboardPresenterSession *)session;
- (BOOL)readChangeObservation:(SGClipboardMachObservation *)observation;
- (void)stop;
@end

typedef NS_ENUM(NSUInteger, SGClipboardPresenterState) {
    SGClipboardPresenterWaitingForReadyACK,
    SGClipboardPresenterWaitingForCheckCancel,
    SGClipboardPresenterQuestioning,
    SGClipboardPresenterWaitingForAnswerACK,
    SGClipboardPresenterFinished
};

@interface SGClipboardPresenterSession : NSObject
@property(nonatomic, strong, readonly) NSData *key;
@property(nonatomic, readonly) pid_t readerPID;
@property(nonatomic, readonly) BOOL question;
- (instancetype)initWithRequest:(SGClipboardOpenRequest *)request reader:(NSBundle *)reader
                      resources:(NSBundle *)resources owner:(SGClipboardActivation *)owner;
- (void)start;
- (void)finish;
@end

@implementation SGClipboardPresenterSession {
    __weak SGClipboardActivation *_owner;
    NSBundle *_reader, *_resources;
    SGClipboardPolicy _policy;
    SGClipboardPresenterState _state;
    audit_token_t _readerToken;
    NSData *_nonce;
    mach_port_t _replyPort, _controlPort, _deathPort;
    dispatch_source_t _controls, _death, _deadline;
    dispatch_block_t _withdraw;
}

- (instancetype)initWithRequest:(SGClipboardOpenRequest *)request reader:(NSBundle *)reader
                      resources:(NSBundle *)resources owner:(SGClipboardActivation *)owner {
    if ((self = [super init])) {
        _owner = owner;
        _reader = reader;
        _resources = resources;
        _readerToken = request.token;
        _readerPID = SGClipboardMachPID(_readerToken);
        _question = request.operation == SGClipboardMachOpenQuestion;
        _policy = (SGClipboardPolicy)request.value;
        _nonce = request.nonce;
        _key = request.key;
        _replyPort = request.replyPort;
        request.replyPort = MACH_PORT_NULL;
        _state = _question ? SGClipboardPresenterWaitingForReadyACK : SGClipboardPresenterWaitingForCheckCancel;
    }
    return self;
}

- (void)setDeadline:(NSUInteger)seconds {
    if (_deadline) {
        dispatch_source_cancel(_deadline);
        _deadline = nil;
    }
    if (!seconds) return;
    _deadline = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _owner.queue);
    __weak SGClipboardPresenterSession *weakSelf = self;
    dispatch_source_set_event_handler(_deadline, ^{ [weakSelf finish]; });
    dispatch_source_set_timer(_deadline, dispatch_time(DISPATCH_TIME_NOW, seconds * NSEC_PER_SEC),
                              DISPATCH_TIME_FOREVER, 100 * NSEC_PER_MSEC);
    dispatch_resume(_deadline);
}

- (void)finish {
    if (_state == SGClipboardPresenterFinished) return;
    _state = SGClipboardPresenterFinished;
    dispatch_block_t withdraw = _withdraw;
    _withdraw = nil;
    if (withdraw) withdraw();
    [self setDeadline:0];

    if (MACH_PORT_VALID(_replyPort)) {
        mach_port_t previous = MACH_PORT_NULL;
        mach_port_request_notification(mach_task_self(), _replyPort, MACH_NOTIFY_DEAD_NAME, 0,
            MACH_PORT_NULL, MACH_MSG_TYPE_MOVE_SEND_ONCE, &previous);
        if (MACH_PORT_VALID(previous)) mach_port_deallocate(mach_task_self(), previous);
        // This receive right belongs to one watch. Dispose an already queued
        // notification's extra dead-name reference before our watched one.
        if (MACH_PORT_VALID(_deathPort)) {
            SGClipboardMachReceived pending = {0};
            if (SGClipboardMachReceive(_deathPort, &pending) == KERN_SUCCESS)
                SGClipboardMachDispose(&pending);
        }
        mach_port_deallocate(mach_task_self(), _replyPort);
        _replyPort = MACH_PORT_NULL;
    }
    if (_controls) {
        dispatch_source_cancel(_controls);
        _controls = nil;
    } else if (MACH_PORT_VALID(_controlPort)) {
        mach_port_mod_refs(mach_task_self(), _controlPort, MACH_PORT_RIGHT_RECEIVE, -1);
    }
    _controlPort = MACH_PORT_NULL;
    if (_death) {
        dispatch_source_cancel(_death);
        _death = nil;
    } else if (MACH_PORT_VALID(_deathPort)) {
        mach_port_mod_refs(mach_task_self(), _deathPort, MACH_PORT_RIGHT_RECEIVE, -1);
    }
    _deathPort = MACH_PORT_NULL;
    [_owner finishedSession:self];
}

- (void)answer:(SGClipboardConsentAnswer)answer {
    if (_state == SGClipboardPresenterFinished || _state == SGClipboardPresenterWaitingForAnswerACK) return;
    _state = SGClipboardPresenterWaitingForAnswerACK;
    dispatch_block_t withdraw = _withdraw;
    _withdraw = nil;
    if (withdraw) withdraw();
    kern_return_t status;
    if (_question) {
        status = SGClipboardMachSend(_replyPort, MACH_PORT_NULL, MACH_PORT_NULL, SGClipboardMachAnswer,
                                     (uint32_t)answer, _nonce.bytes);
    } else {
        SGClipboardMachObservation observation = {.instance = {0}};
        BOOL valid = [_owner readChangeObservation:&observation];
        status = SGClipboardMachSendCheckAnswer(_replyPort, _nonce.bytes, valid ? &observation : NULL);
    }
    if (status != KERN_SUCCESS) {
        [self finish];
        return;
    }
    [self setDeadline:SGClipboardDeliverySeconds];
}

- (void)receiveControls {
    for (NSUInteger i = 0; i < SGClipboardQueuedLookups; i++) {
        SGClipboardMachReceived message = {0};
        kern_return_t result = SGClipboardMachReceive(_controlPort, &message);
        if (result == MACH_RCV_TIMED_OUT) return;
        if (result != KERN_SUCCESS) {
            if (result != MIG_TYPE_ERROR) [self finish];
            if (_state == SGClipboardPresenterFinished) return;
            continue;
        }
        BOOL matches = SGClipboardMachTokensEqual(&message.sender, &_readerToken) &&
            !memcmp(message.nonce, _nonce.bytes, SGClipboardMachNonceSize) && !message.value &&
            !MACH_PORT_VALID(message.replyPort) && !MACH_PORT_VALID(message.controlPort);
        SGClipboardMachOperation operation = message.operation;
        SGClipboardMachDispose(&message);
        if (!matches) continue;
        if (operation == SGClipboardMachCancel) {
            [self answer:SGClipboardConsentCancelled];
        } else if (operation == SGClipboardMachACK && _state == SGClipboardPresenterWaitingForAnswerACK) {
            SGClipboardProbe(_reader.bundleIdentifier, "answer-acknowledged");
            [self finish];
        } else if (operation == SGClipboardMachACK && _state == SGClipboardPresenterWaitingForReadyACK) {
            [self setDeadline:0];
            if (!SGSavedPolicyMatches(_reader, _policy)) {
                [self answer:SGClipboardConsentCancelled];
                continue;
            }
            _state = SGClipboardPresenterQuestioning;
            SGClipboardProbe(_reader.bundleIdentifier, "admitted");
            __weak SGClipboardPresenterSession *weakSelf = self;
            dispatch_queue_t queue = _owner.queue;
            _withdraw = SGPresentClipboardQuestion(_reader, _policy, _resources, ^(SGClipboardConsentAnswer answer) {
                dispatch_async(queue, ^{
                    SGClipboardPresenterSession *session = weakSelf;
                    if (!session || session->_state != SGClipboardPresenterQuestioning) return;
                    session->_withdraw = nil;
                    SGClipboardConsentAnswer result = SGSavedPolicyMatches(session->_reader, session->_policy)
                        ? answer : SGClipboardConsentCancelled;
                    [session answer:result];
                });
            });
        }
        if (_state == SGClipboardPresenterFinished) return;
    }
}

- (void)receiveDeath {
    SGClipboardMachReceived message = {0};
    kern_return_t result = SGClipboardMachReceive(_deathPort, &message);
    if (result == MACH_RCV_TIMED_OUT) return;
    if (result != KERN_SUCCESS) {
        if (result != MIG_TYPE_ERROR) [self finish];
        return;
    }
    BOOL died = message.operation == SGClipboardMachPeerDied && message.deadPort == _replyPort;
    SGClipboardMachDispose(&message);
    if (died) [self finish];
}

- (void)start {
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &_controlPort) != KERN_SUCCESS ||
        mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &_deathPort) != KERN_SUCCESS ||
        SGClipboardMachWatchPeer(_replyPort, _deathPort) != KERN_SUCCESS) {
        [self finish];
        return;
    }
    dispatch_queue_t queue = _owner.queue;
    _controls = dispatch_source_create(DISPATCH_SOURCE_TYPE_MACH_RECV, _controlPort, 0, queue);
    _death = dispatch_source_create(DISPATCH_SOURCE_TYPE_MACH_RECV, _deathPort, 0, queue);
    __weak SGClipboardPresenterSession *weakSelf = self;
    if (_controls) {
        mach_port_t port = _controlPort;
        dispatch_source_set_event_handler(_controls, ^{ [weakSelf receiveControls]; });
        dispatch_source_set_cancel_handler(_controls, ^{
            mach_port_mod_refs(mach_task_self(), port, MACH_PORT_RIGHT_RECEIVE, -1);
        });
        dispatch_resume(_controls);
    }
    if (_death) {
        mach_port_t port = _deathPort;
        dispatch_source_set_event_handler(_death, ^{ [weakSelf receiveDeath]; });
        dispatch_source_set_cancel_handler(_death, ^{
            mach_port_mod_refs(mach_task_self(), port, MACH_PORT_RIGHT_RECEIVE, -1);
        });
        dispatch_resume(_death);
    }
    if (!_controls || !_death || SGClipboardMachSend(_replyPort, MACH_PORT_NULL, _controlPort,
        SGClipboardMachReady, 0, _nonce.bytes) != KERN_SUCCESS) {
        [self finish];
        return;
    }
    [self setDeadline:SGClipboardHandshakeSeconds];
}
@end

@implementation SGClipboardActivation {
    BOOL _supportsQuestions, _stopped;
    NSMutableArray<SGClipboardOpenRequest *> *_waiting;
    NSMutableSet<NSData *> *_tickets;
    NSMutableSet<SGClipboardPresenterSession *> *_sessions;
    NSCountedSet<NSNumber *> *_readers;
    NSUInteger _lookingUp, _asking;
    int _changeToken;
    BOOL _observingChanges;
    SGClipboardMachObservation _changeObservation;
}

- (instancetype)initForConnectionCheck:(BOOL)checkOnly {
    if ((self = [super init])) {
        _supportsQuestions = !checkOnly && SGSupportsClipboardConsentPresentation() &&
            SGClipboardQuestionPresentationAvailable();
        _queue = dispatch_queue_create("dev.torrekie.reverie.clipboard-service", DISPATCH_QUEUE_SERIAL);
        _waiting = [NSMutableArray new];
        _tickets = [NSMutableSet new];
        _sessions = [NSMutableSet new];
        _readers = [NSCountedSet new];
    }
    return self;
}

- (void)clearChangeObservation {
    if (_observingChanges) notify_cancel(_changeToken);
    _observingChanges = NO;
    _changeToken = 0;
    _changeObservation = (SGClipboardMachObservation){.instance = {0}};
}

- (BOOL)readChangeObservation:(SGClipboardMachObservation *)observation {
    if (_stopped) return NO;
    if (!_observingChanges) {
        NSString *name = SGClipboardChangeNotificationName();
        if (!name) return NO;
        int token = 0;
        if (notify_register_check(name.UTF8String, &token) != NOTIFY_STATUS_OK) return NO;
        _changeToken = token;
        _observingChanges = YES;
        int initial = 0;
        // Registration's initial changed result is not a clipboard event.
        if (notify_check(_changeToken, &initial) != NOTIFY_STATUS_OK) {
            [self clearChangeObservation];
            return NO;
        }
        [NSUUID.UUID getUUIDBytes:_changeObservation.instance];
    }
    int changed = 0;
    if (notify_check(_changeToken, &changed) != NOTIFY_STATUS_OK) {
        [self clearChangeObservation];
        return NO;
    }
    if (changed) ++_changeObservation.epoch;
    *observation = _changeObservation;
    return YES;
}

- (void)dealloc {
    if (_observingChanges) notify_cancel(_changeToken);
}

- (void)startReadyLookups {
    while (!_stopped && _lookingUp < SGClipboardConcurrentLookups && _waiting.count) {
        SGClipboardOpenRequest *request = _waiting.firstObject;
        [_waiting removeObjectAtIndex:0];
        ++_lookingUp;
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            @autoreleasepool {
                NSBundle *reader = SGRegisteredReader(request.token);
                NSBundle *resources = nil;
                BOOL question = request.operation == SGClipboardMachOpenQuestion;
                BOOL eligible = reader != nil;
                if (eligible && question) {
                    resources = [NSBundle bundleWithPath:@SG_CLIPBOARD_RESOURCES_PATH];
                    // Settle stale or unreadable policy through the authenticated
                    // cancellation reply. Policy is checked before any prompt.
                    eligible = SGClipboardQuestionReaderPath(reader) &&
                        [resources pathForResource:@"ClipboardQuestion" ofType:@"strings"];
                }
                dispatch_async(self->_queue, ^{
                    --self->_lookingUp;
                    NSNumber *pid = @(SGClipboardMachPID(request.token));
                    if (eligible && !self->_stopped && self->_sessions.count < SGClipboardConcurrentQuestions &&
                        [self->_readers countForObject:pid] < SGClipboardQuestionsPerReader &&
                        (!question || self->_asking < SGClipboardConcurrentQuestions)) {
                        SGClipboardPresenterSession *session = [[SGClipboardPresenterSession alloc]
                            initWithRequest:request reader:reader resources:resources owner:self];
                        [self->_sessions addObject:session];
                        [self->_readers addObject:pid];
                        if (question) ++self->_asking;
                        [session start];
                    } else {
                        [self->_tickets removeObject:request.key];
                    }
                    [self startReadyLookups];
                });
            }
        });
    }
}

- (void)enqueue:(SGClipboardMachReceived *)message {
    BOOL question = message->operation == SGClipboardMachOpenQuestion;
    BOOL check = message->operation == SGClipboardMachOpenCheck;
    if (_stopped || (!question && !check) || (question && !_supportsQuestions) ||
        (check && message->value) ||
        (question && message->value != SGClipboardPolicyAskOnFirstUse && message->value != SGClipboardPolicyAskEveryTime) ||
        SGClipboardMachPID(message->sender) <= 1 || SGClipboardMachEUID(message->sender) != geteuid() ||
        !MACH_PORT_VALID(message->replyPort) || _waiting.count >= SGClipboardQueuedLookups) return;
    NSMutableData *key = [NSMutableData dataWithBytes:&message->sender length:sizeof(message->sender)];
    [key appendBytes:message->nonce length:sizeof(message->nonce)];
    if ([_tickets containsObject:key]) return;
    SGClipboardOpenRequest *request = [SGClipboardOpenRequest new];
    request.operation = message->operation;
    request.value = message->value;
    request.token = message->sender;
    request.replyPort = message->replyPort;
    message->replyPort = MACH_PORT_NULL;
    request.nonce = [NSData dataWithBytes:message->nonce length:sizeof(message->nonce)];
    request.key = key;
    [_tickets addObject:key];
    [_waiting addObject:request];
    [self startReadyLookups];
}

- (void)finishedSession:(SGClipboardPresenterSession *)session {
    if (![_sessions containsObject:session]) return;
    [_sessions removeObject:session];
    [_tickets removeObject:session.key];
    [_readers removeObject:@(session.readerPID)];
    if (session.question) --_asking;
}

- (void)stop {
    if (_stopped) return;
    _stopped = YES;
    [self clearChangeObservation];
    [_waiting removeAllObjects];
    for (SGClipboardPresenterSession *session in _sessions.allObjects) [session finish];
    [_tickets removeAllObjects];
}
@end

int SGRunClipboardActivation(BOOL connectionCheckOnly) {
    if (geteuid() == 0 || geteuid() != getuid()) return 2;
    mach_port_t service = MACH_PORT_NULL;
    if (SGClipboardMachCheckIn(&service) != KERN_SUCCESS) return 1;
    // Rootful publication must happen during launchd's RunAtLoad start, before
    // a sandboxed reader needs the first lookup to wake this service.
    if (SGClipboardMachUnlock(service) != KERN_SUCCESS) {
        mach_port_mod_refs(mach_task_self(), service, MACH_PORT_RIGHT_RECEIVE, -1);
        return 1;
    }
    __attribute__((objc_precise_lifetime)) SGClipboardActivation *server =
        [[SGClipboardActivation alloc] initForConnectionCheck:connectionCheckOnly];
    dispatch_source_t receive = dispatch_source_create(DISPATCH_SOURCE_TYPE_MACH_RECV, service, 0, server.queue);
    if (!receive) {
        mach_port_mod_refs(mach_task_self(), service, MACH_PORT_RIGHT_RECEIVE, -1);
        return 1;
    }
    dispatch_group_t ended = dispatch_group_create();
    dispatch_group_enter(ended);
    dispatch_source_set_cancel_handler(receive, ^{
        mach_port_mod_refs(mach_task_self(), service, MACH_PORT_RIGHT_RECEIVE, -1);
        dispatch_group_leave(ended);
    });
    dispatch_source_set_event_handler(receive, ^{
        @autoreleasepool {
            for (NSUInteger i = 0; i < SGClipboardQueuedLookups; i++) {
                SGClipboardMachReceived message = {0};
                kern_return_t result = SGClipboardMachReceive(service, &message);
                if (result == MACH_RCV_TIMED_OUT) return;
                if (result != KERN_SUCCESS) {
                    if (result == MIG_TYPE_ERROR) continue;
                    [server stop];
                    dispatch_source_cancel(receive);
                    return;
                }
                [server enqueue:&message];
                SGClipboardMachDispose(&message);
            }
        }
    });
    dispatch_resume(receive);
    dispatch_group_wait(ended, DISPATCH_TIME_FOREVER);
    return 1;
}
