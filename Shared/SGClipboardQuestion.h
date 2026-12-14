#import "SGClipboardConsentSession.h"

NS_ASSUME_NONNULL_BEGIN

// Only checks the independent presenter's local presentation interfaces.
FOUNDATION_EXPORT BOOL SGClipboardQuestionPresentationAvailable(void);

// For the independent presenter. Supply the installed bundle resolved by the
// trusted caller for this request, and the bundle that owns ClipboardQuestion.strings.
// Closing the request must invoke the returned block. All terminal paths reply once.
FOUNDATION_EXPORT dispatch_block_t _Nullable SGPresentClipboardQuestion(
    NSBundle *reader, SGClipboardPolicy policy, NSBundle *resources, SGClipboardConsentReply reply);

NS_ASSUME_NONNULL_END
