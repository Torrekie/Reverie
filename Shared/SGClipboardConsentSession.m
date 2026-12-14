#import "SGClipboardConsentSession.h"

@class SGClipboardConsentPrompt;

@interface SGClipboardConsentRead : NSObject
@property(nonatomic, copy) NSUUID *collectionID;
@property(nonatomic, copy) NSNumber *serviceChange;
@property(nonatomic, copy) SGClipboardCollectionCheck stillCurrent;
@property(nonatomic, copy) SGClipboardConsentPresenter present;
@property(nonatomic, copy) SGClipboardConsentReply complete;
@property(nonatomic, weak) SGClipboardConsentPrompt *prompt;
- (BOOL)matchesGenerationOfRead:(SGClipboardConsentRead *)read;
@end
@implementation SGClipboardConsentRead
- (BOOL)matchesGenerationOfRead:(SGClipboardConsentRead *)read {
    return [_collectionID isEqual:read.collectionID] &&
           (_serviceChange == read.serviceChange || [_serviceChange isEqual:read.serviceChange]);
}
@end

@interface SGClipboardConsentPrompt : NSObject
@property(nonatomic, readonly) NSMutableArray<SGClipboardConsentRead *> *reads;
@property(nonatomic, copy) dispatch_block_t dismiss;
@property(nonatomic) BOOL abandoned;
@property(nonatomic) BOOL answering;
@property(nonatomic) BOOL remembersAnswer;
@property(nonatomic) BOOL presenting;
@property(nonatomic) BOOL withdrawAfterPresentation;
@end
@implementation SGClipboardConsentPrompt
- (instancetype)init {
    if ((self = [super init])) _reads = [NSMutableArray new];
    return self;
}
@end

static BOOL SGAsksForClipboard(SGClipboardPolicy policy) {
    return policy == SGClipboardPolicyAskOnFirstUse || policy == SGClipboardPolicyAskEveryTime;
}

@implementation SGClipboardConsentSession {
    NSMutableSet<SGClipboardConsentRead *> *_pendingReads;
    NSMutableSet<SGClipboardConsentPrompt *> *_pendingPrompts;
    dispatch_group_t _withdrawals;
    NSUInteger _policyRevision;
    NSUInteger _firstPromptRevision;
    SGClipboardConsentAnswer _firstAnswer;
    SGClipboardPolicy _policy;
    SGClipboardGenerationRefresh _refreshGeneration;
}

- (instancetype)initWithPolicy:(SGClipboardPolicy)policy {
    return [self initWithPolicy:policy refreshGeneration:nil];
}

- (instancetype)initWithPolicy:(SGClipboardPolicy)policy refreshGeneration:(SGClipboardGenerationRefresh)refresh {
    if ((self = [super init])) {
        _pendingReads = [NSMutableSet new];
        _pendingPrompts = [NSMutableSet new];
        _withdrawals = dispatch_group_create();
        _policy = policy;
        _refreshGeneration = [refresh copy];
    }
    return self;
}

- (NSNumber *)captureGeneration {
    @synchronized (self) {
        uint64_t generation;
        return _refreshGeneration && _refreshGeneration(&generation) ? @(generation) : nil;
    }
}

// Only the pure notify_check refresh runs here. Native metadata and callbacks
// stay outside this monitor, which configuration publication also acquires.
- (BOOL)generationMatchesReadLocked:(SGClipboardConsentRead *)read {
    if (!_refreshGeneration) return YES;
    uint64_t generation;
    return read.serviceChange && _refreshGeneration(&generation) &&
        read.serviceChange.unsignedLongLongValue == generation;
}

// An unrelated pasteboard can advance the epoch while the collection UUID stays the same.
- (SGClipboardConsentPrompt *)attachRead:(SGClipboardConsentRead *)read policy:(SGClipboardPolicy)policy {
    BOOL first = policy == SGClipboardPolicyAskOnFirstUse;
    SGClipboardConsentPrompt *prompt = nil;
    if (first) {
        for (SGClipboardConsentPrompt *pending in _pendingPrompts) {
            if (pending.remembersAnswer && [pending.reads.firstObject matchesGenerationOfRead:read]) {
                prompt = pending;
                break;
            }
        }
    }
    if (!prompt) {
        prompt = [SGClipboardConsentPrompt new];
        prompt.remembersAnswer = first;
        [_pendingPrompts addObject:prompt];
        if (first) ++_firstPromptRevision;
    }
    read.prompt = prompt;
    [prompt.reads addObject:read];
    return prompt;
}

- (dispatch_block_t)withdrawPromptLocked:(SGClipboardConsentPrompt *)prompt {
    prompt.abandoned = YES;
    if (prompt.presenting) {
        // The presenter has not returned its dismissal handler yet.
        prompt.withdrawAfterPresentation = YES;
        dispatch_group_enter(_withdrawals);
    }
    dispatch_block_t dismiss = prompt.dismiss;
    prompt.dismiss = nil;
    return dismiss;
}

- (dispatch_block_t)updatePolicy:(SGClipboardPolicy)policy {
    NSUInteger revision;
    NSArray<SGClipboardConsentRead *> *reads;
    NSArray<SGClipboardConsentPrompt *> *replacements = nil;
    NSMutableArray<dispatch_block_t> *dismissals;
    @synchronized (self) {
        if (_policy == policy) return nil;
        BOOL asking = SGAsksForClipboard(_policy);
        _policy = policy;
        revision = ++_policyRevision;
        if (!_pendingReads.count) return nil;
        dismissals = [NSMutableArray new];
        reads = _pendingReads.allObjects;
        if (asking && policy == SGClipboardPolicyAskOnFirstUse)
            _firstAnswer = SGClipboardConsentCancelled;

        for (SGClipboardConsentPrompt *prompt in _pendingPrompts) {
            dispatch_block_t dismiss = [self withdrawPromptLocked:prompt];
            if (dismiss) [dismissals addObject:dismiss];
            for (SGClipboardConsentRead *read in prompt.reads) read.prompt = nil;
            [prompt.reads removeAllObjects];
        }
        [_pendingPrompts removeAllObjects];
        if (dismissals.count) dispatch_group_enter(_withdrawals);
        if (SGAsksForClipboard(policy) &&
            (policy != SGClipboardPolicyAskOnFirstUse || _firstAnswer == SGClipboardConsentCancelled)) {
            // Regroup every outstanding read before any replacement can answer inline.
            for (SGClipboardConsentRead *read in reads) [self attachRead:read policy:policy];
            replacements = _pendingPrompts.allObjects;
        }
    }
    return ^{
        for (dispatch_block_t dismiss in dismissals) dismiss();
        if (dismissals.count) dispatch_group_leave(self->_withdrawals);
        if (replacements) {
            for (SGClipboardConsentPrompt *prompt in replacements) [self presentPrompt:prompt policy:policy];
        } else {
            for (SGClipboardConsentRead *read in reads) [self routeRead:read revision:revision];
        }
    };
}

- (void)cancelReads:(NSArray<SGClipboardConsentRead *> *)reads inPrompt:(SGClipboardConsentPrompt *)expected {
    if (!reads.count) return;
    NSMutableArray<dispatch_block_t> *dismissals = [NSMutableArray new];
    NSMutableArray<SGClipboardConsentReply> *replies = [NSMutableArray new];
    NSMutableArray<SGClipboardConsentReply> *presentingReplies = [NSMutableArray new];
    @synchronized (self) {
        for (SGClipboardConsentRead *read in reads) {
            if (![_pendingReads containsObject:read] || (expected && read.prompt != expected)) continue;
            [_pendingReads removeObject:read];
            SGClipboardConsentPrompt *prompt = read.prompt;
            [prompt.reads removeObject:read];
            read.prompt = nil;
            [(prompt.presenting ? presentingReplies : replies) addObject:read.complete];
            if (prompt && !prompt.reads.count) {
                [_pendingPrompts removeObject:prompt];
                dispatch_block_t dismiss = [self withdrawPromptLocked:prompt];
                if (dismiss) [dismissals addObject:dismiss];
            }
        }
        if (dismissals.count) dispatch_group_enter(_withdrawals);
    }
    for (dispatch_block_t dismiss in dismissals) dismiss();
    if (dismissals.count) dispatch_group_leave(_withdrawals);
    // An inline answer can cancel while present() is on the stack. Let it
    // return its handler even if the App waits for a new prompt from its reply.
    for (SGClipboardConsentReply reply in presentingReplies)
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ reply(SGClipboardConsentCancelled); });
    for (SGClipboardConsentReply reply in replies) reply(SGClipboardConsentCancelled);
}

- (void)invalidateReads:(NSArray<SGClipboardConsentRead *> *)reads inPrompt:(SGClipboardConsentPrompt *)expected {
    if (!reads.count) return;
    NSMutableArray<SGClipboardConsentRead *> *invalid = [NSMutableArray new];
    for (SGClipboardConsentRead *read in reads) {
        BOOL current = read.stillCurrent(read.collectionID);
        @synchronized (self) {
            if (![_pendingReads containsObject:read] || (expected && read.prompt != expected)) continue;
            current = current && [self generationMatchesReadLocked:read];
        }
        if (!current) [invalid addObject:read];
    }
    [self cancelReads:invalid inPrompt:expected];
}

- (void)invalidateChangedCollections {
    NSArray<SGClipboardConsentRead *> *reads;
    @synchronized (self) { reads = _pendingReads.allObjects; }
    [self invalidateReads:reads inPrompt:nil];
}

- (void)finishPrompt:(SGClipboardConsentPrompt *)prompt answer:(SGClipboardConsentAnswer)answer {
    for (;;) {
        NSUInteger revision, policyRevision;
        SGClipboardConsentRead *representative;
        @synchronized (self) {
            if (![_pendingPrompts containsObject:prompt] || prompt.answering) return;
            representative = prompt.reads.firstObject;
            revision = _firstPromptRevision;
            policyRevision = _policyRevision;
        }
        BOOL current = answer == SGClipboardConsentCancelled || representative.stillCurrent(representative.collectionID);
        @synchronized (self) {
            if (![_pendingPrompts containsObject:prompt] || prompt.answering) return;
            if (![prompt.reads containsObject:representative]) continue;
            if (policyRevision != _policyRevision) continue;
            if (prompt.remembersAnswer && revision != _firstPromptRevision) continue;
            if (answer != SGClipboardConsentCancelled)
                current = current && [self generationMatchesReadLocked:representative];
            if (current) {
                if (answer == SGClipboardConsentCancelled) prompt.remembersAnswer = NO;
                prompt.answering = YES;
                prompt.dismiss = nil;
                break;
            }
        }
        [self cancelReads:@[representative] inPrompt:prompt];
    }
    for (;;) {
        SGClipboardConsentRead *read;
        NSUInteger revision, policyRevision;
        @synchronized (self) {
            read = prompt.reads.firstObject;
            if (!read) return;
            revision = _firstPromptRevision;
            policyRevision = _policyRevision;
        }
        SGClipboardConsentAnswer result = answer;
        // A preceding completion may itself replace the board.
        if (result != SGClipboardConsentCancelled && !read.stillCurrent(read.collectionID))
            result = SGClipboardConsentCancelled;
        @synchronized (self) {
            if (![prompt.reads containsObject:read]) continue;
            if (policyRevision != _policyRevision) continue;
            if (result != SGClipboardConsentCancelled && ![self generationMatchesReadLocked:read])
                result = SGClipboardConsentCancelled;
            if (prompt.remembersAnswer && result != SGClipboardConsentCancelled) {
                if (revision != _firstPromptRevision) continue;
                // The fresh generation check is this decision's linearization
                // point. A later change may cancel the native load without
                // clearing a valid process-wide answer already committed here.
                if (_firstAnswer == SGClipboardConsentCancelled) _firstAnswer = result;
            }
            [prompt.reads removeObject:read];
            [_pendingReads removeObject:read];
            if (!prompt.reads.count) [_pendingPrompts removeObject:prompt];
        }
        read.complete(result);
    }
}

- (void)presentPrompt:(SGClipboardConsentPrompt *)prompt policy:(SGClipboardPolicy)policy {
    dispatch_group_notify(_withdrawals, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<SGClipboardConsentRead *> *reads;
        @synchronized (self) {
            if (prompt.abandoned) return;
            reads = [prompt.reads copy];
        }
        [self invalidateReads:reads inPrompt:prompt];
        SGClipboardConsentRead *read;
        for (;;) {
            NSUInteger revision;
            @synchronized (self) {
                if (prompt.abandoned || prompt.answering) return;
                read = prompt.reads.firstObject;
                revision = _policyRevision;
            }
            BOOL current = read.stillCurrent(read.collectionID);
            BOOL waitForWithdrawal = NO;
            @synchronized (self) {
                if (prompt.abandoned || prompt.answering) return;
                if (read.prompt != prompt || revision != _policyRevision) continue;
                current = current && [self generationMatchesReadLocked:read];
                if (current) {
                    // A withdrawal can start after this worker was notified.
                    waitForWithdrawal = dispatch_group_wait(_withdrawals, DISPATCH_TIME_NOW) != 0;
                    if (!waitForWithdrawal) {
                        prompt.presenting = YES;
                        break;
                    }
                }
            }
            if (waitForWithdrawal) {
                [self presentPrompt:prompt policy:policy];
                return;
            }
            [self cancelReads:@[read] inPrompt:prompt];
        }
        dispatch_block_t dismiss = read.present(policy, ^(SGClipboardConsentAnswer answer) {
            [self finishPrompt:prompt answer:answer];
        });
        BOOL abandoned, withdrawAfterPresentation;
        @synchronized (self) {
            prompt.presenting = NO;
            abandoned = prompt.abandoned;
            withdrawAfterPresentation = prompt.withdrawAfterPresentation;
            if (!abandoned && !prompt.answering) prompt.dismiss = dismiss;
        }
        if (abandoned && dismiss) dismiss();
        if (withdrawAfterPresentation) dispatch_group_leave(self->_withdrawals);
    });
}

// Initial routing and reclassification of an outstanding read use the same collection,
// per-read presenter and completion. A newer settings publication owns any remaining work.
- (void)routeRead:(SGClipboardConsentRead *)read revision:(NSUInteger)revision {
    @synchronized (self) {
        if (revision != _policyRevision || ![_pendingReads containsObject:read] || read.prompt) return;
    }
    BOOL current = read.stillCurrent(read.collectionID);
    SGClipboardPolicy policy;
    SGClipboardConsentAnswer result = SGClipboardConsentCancelled;
    SGClipboardConsentPrompt *prompt = nil;
    BOOL needsPrompt = NO;
    NSMutableArray<SGClipboardConsentRead *> *otherCollections = nil;
    @synchronized (self) {
        if (revision != _policyRevision || ![_pendingReads containsObject:read] || read.prompt) return;
        current = current && [self generationMatchesReadLocked:read];
        policy = _policy;
        BOOL first = policy == SGClipboardPolicyAskOnFirstUse;
        BOOL needsAnswer = SGAsksForClipboard(policy) && (!first || _firstAnswer == SGClipboardConsentCancelled);
        if (current && needsAnswer) {
            for (SGClipboardConsentPrompt *pending in _pendingPrompts) {
                if (![pending.reads.firstObject matchesGenerationOfRead:read]) {
                    if (!otherCollections) otherCollections = [NSMutableArray new];
                    [otherCollections addObjectsFromArray:pending.reads];
                }
            }
            prompt = [self attachRead:read policy:policy];
            needsPrompt = prompt.reads.count == 1;
        } else {
            [_pendingReads removeObject:read];
            if (current) {
                if (policy == SGClipboardPolicyDeny) result = SGClipboardConsentDenied;
                else result = first ? _firstAnswer : SGClipboardConsentAllowed;
            }
        }
    }
    [self invalidateReads:otherCollections inPrompt:nil];
    if (!prompt) read.complete(result);
    else if (needsPrompt) [self presentPrompt:prompt policy:policy];
}

- (dispatch_block_t)requestForCollection:(NSUUID *)collectionID
                            stillCurrent:(SGClipboardCollectionCheck)stillCurrent
                                 present:(SGClipboardConsentPresenter)present
                              completion:(SGClipboardConsentReply)completion {
    return [self requestForCollection:collectionID serviceChange:nil stillCurrent:stillCurrent
                              present:present completion:completion];
}

- (dispatch_block_t)requestForCollection:(NSUUID *)collectionID
                           serviceChange:(NSNumber *)serviceChange
                            stillCurrent:(SGClipboardCollectionCheck)stillCurrent
                                 present:(SGClipboardConsentPresenter)present
                              completion:(SGClipboardConsentReply)completion {
    SGClipboardConsentRead *read = [SGClipboardConsentRead new];
    read.collectionID = collectionID;
    read.serviceChange = serviceChange;
    read.stillCurrent = stillCurrent;
    read.present = present;
    read.complete = completion;

    NSUInteger revision;
    @synchronized (self) {
        revision = _policyRevision;
        [_pendingReads addObject:read];
    }
    // UIKit can select the representation after the effective rule has changed.
    [self routeRead:read revision:revision];
    @synchronized (self) {
        if (![_pendingReads containsObject:read]) return nil;
    }
    __weak SGClipboardConsentRead *weakRead = read;
    return ^{
        SGClipboardConsentRead *pending = weakRead;
        if (pending) [self cancelReads:@[pending] inPrompt:nil];
    };
}
@end
