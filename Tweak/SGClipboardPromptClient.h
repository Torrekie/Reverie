#import "SGClipboardConsentSession.h"
#import <mach/kern_return.h>

NS_ASSUME_NONNULL_BEGIN

// A pending synchronous getter may occupy the reader's main thread.
dispatch_block_t _Nullable SGAskClipboardPresenter(SGClipboardPolicy policy, SGClipboardConsentReply completion);

// Checks the authenticated channel without reading the clipboard or showing UI.
// Connected means the service also confirmed cancellation; it is not an Allowed choice.
// An unavailable observation does not invalidate that connection. A supplied
// observation contains instance (NSData, 16 bytes) and epoch (NSNumber, uint64).
typedef void (^SGClipboardPresenterCheckReply)(BOOL connected, kern_return_t status, NSDictionary * _Nullable observation);
dispatch_block_t _Nullable SGCheckClipboardPresenter(SGClipboardPresenterCheckReply completion);

NS_ASSUME_NONNULL_END
