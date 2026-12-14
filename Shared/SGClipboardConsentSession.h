#import "SGConfiguration.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSUInteger, SGClipboardConsentAnswer) {
    SGClipboardConsentCancelled,
    SGClipboardConsentAllowed,
    SGClipboardConsentDenied,
};

typedef void (^SGClipboardConsentReply)(SGClipboardConsentAnswer answer);
// Compare the metadata of the current board with the originally selected collection.
// May run on the calling or answering queue while the reader's main thread is waiting.
typedef BOOL (^SGClipboardCollectionCheck)(NSUUID *collectionID);
// Called only under the session's monitor. Refresh a persistent notify_check
// token and its local epoch; do not call UIKit, configuration, or other project locks.
typedef BOOL (^SGClipboardGenerationRefresh)(uint64_t *generation);
// Called on a worker queue. It may answer inline or later. A failed or closed prompt
// answers Cancelled. Return an optional handler to dismiss an abandoned prompt.
typedef dispatch_block_t _Nullable (^SGClipboardConsentPresenter)(SGClipboardPolicy policy, SGClipboardConsentReply answer);

// Keep one instance for the reader process's lifetime. Call only after attributing the read.
@interface SGClipboardConsentSession : NSObject
- (instancetype)initWithPolicy:(SGClipboardPolicy)policy;
- (instancetype)initWithPolicy:(SGClipboardPolicy)policy
             refreshGeneration:(nullable SGClipboardGenerationRefresh)refresh NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
// Capture before UIKit selects the original collection. nil means the observer
// is unavailable, not that the clipboard has generation zero.
- (nullable NSNumber *)captureGeneration;
// Publish the new effective rule before releasing the caller's configuration lock.
// Invoke the returned work once outside that lock. Pending reads follow the new rule
// with their original collection and completion; replacement prompts use its scope.
- (nullable dispatch_block_t)updatePolicy:(SGClipboardPolicy)policy;
// A change notification may be delayed or coalesced. Recheck original metadata before
// cancelling any pending read. This does not clear the user's process-wide decision.
- (void)invalidateChangedCollections;
// Allowed resumes this original read under the system's own authorization.
// Completion may run inline, on the answering/cancelling queue or on a worker.
// The returned block cancels this same request even if its prompt is replaced and is safe to call twice.
- (nullable dispatch_block_t)requestForCollection:(NSUUID *)collectionID
                                    stillCurrent:(SGClipboardCollectionCheck)stillCurrent
                                         present:(SGClipboardConsentPresenter)present
                                      completion:(SGClipboardConsentReply)completion;
// Coalesce pending first-use reads only if both began under the same local
// epoch. Native metadata in stillCurrent is always checked outside the monitor;
// the pure generation refresh and decision commit share the monitor.
- (nullable dispatch_block_t)requestForCollection:(NSUUID *)collectionID
                                   serviceChange:(nullable NSNumber *)serviceChange
                                    stillCurrent:(SGClipboardCollectionCheck)stillCurrent
                                         present:(SGClipboardConsentPresenter)present
                                      completion:(SGClipboardConsentReply)completion;
@end

NS_ASSUME_NONNULL_END
