#import "SGBranchClipboardReader.h"
#import "SGClipboardConsentSession.h"
#import <objc/runtime.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^SGClipboardRepresentationReply)(id _Nullable value, id _Nullable file, NSError *_Nullable error);
typedef dispatch_block_t _Nullable (^SGClipboardRepresentationDecision)(SGClipboardConsentReply complete);
typedef void (^SGClipboardRepresentationLoad)(SGClipboardRepresentationReply _Nullable reply);
// Called only for Denied and Cancelled.
typedef NSError *_Nonnull (^SGClipboardRepresentationError)(SGClipboardConsentAnswer answer);

// Resolve the original system method and its typed three-object protocol reply.
// Reverie's stable compatibility errors preserve the two delivered request forms.
FOUNDATION_EXPORT SGClipboardRepresentationError _Nullable SGClipboardErrorsForRepresentationMethod(Method _Nullable method);

// The caller has attributed this original representation request to an automatic read.
FOUNDATION_EXPORT dispatch_block_t _Nullable SGRequestAutomaticClipboardRepresentation(
    BOOL automatic, NSUUID *_Nullable collection,
    SGClipboardRepresentationDecision decide, SGClipboardRepresentationError _Nullable errorForAnswer,
    SGClipboardRepresentationLoad load, SGClipboardRepresentationReply _Nullable reply);

// For the public.url representation selected by the original getter on the general board.
// Only a recognized automatic read is subject to the decision, regardless of who wrote the item.
// The load block submits the original arguments once under the system's own access checks.
FOUNDATION_EXPORT dispatch_block_t _Nullable SGRequestAutomaticClipboardURLRepresentation(
    SGClipboardURLReadOrigin origin, NSUUID *_Nullable collection,
    SGClipboardRepresentationDecision decide, SGClipboardRepresentationError _Nullable errorForAnswer,
    SGClipboardRepresentationLoad load, SGClipboardRepresentationReply _Nullable reply);

// Retained for existing binaries. The former writer classification is ignored.
FOUNDATION_EXPORT dispatch_block_t _Nullable SGRequestClipboardURLRepresentation(
    SGClipboardURLReadOrigin origin, BOOL confirmedOtherLocalWriter, NSUUID *_Nullable collection,
    SGClipboardRepresentationDecision decide, SGClipboardRepresentationError _Nullable errorForAnswer,
    SGClipboardRepresentationLoad load, SGClipboardRepresentationReply _Nullable reply);

NS_ASSUME_NONNULL_END
