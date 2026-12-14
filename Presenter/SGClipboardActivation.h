#import <Foundation/Foundation.h>
#import <sys/types.h>

NS_ASSUME_NONNULL_BEGIN

// Check-only mode authenticates ordinary readers and exchanges cancellation
// receipts without loading configuration, strings or presenting a question.
int SGRunClipboardActivation(BOOL connectionCheckOnly);

NS_ASSUME_NONNULL_END
