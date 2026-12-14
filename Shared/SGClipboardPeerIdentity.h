#import <Foundation/Foundation.h>
#import <mach/message.h>

NS_ASSUME_NONNULL_BEGIN

// Resolve a candidate executable path from the original kernel receive token.
FOUNDATION_EXPORT BOOL SGClipboardReaderExecutablePath(const audit_token_t *token, char *path,
                                                        uint32_t capacity, NSString * _Nullable readerID);

// Resolve the reader from system registration. token must come from the kernel
// receive trailer, never from message payload; retain it for this session.
FOUNDATION_EXPORT BOOL SGClipboardVerifyReaderToken(const audit_token_t *token,
                                                   NSBundle *registeredApp);

NS_ASSUME_NONNULL_END
