#import <Foundation/Foundation.h>

// The caller has verified the LSAppLink method owner and outer ABI.
FOUNDATION_EXPORT BOOL SGWebAppLinkMatches(const void *address, id completion, BOOL configured, BOOL *first);
