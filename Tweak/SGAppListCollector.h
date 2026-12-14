#import "../Shared/SGFunctionRange.h"
#import <objc/runtime.h>

FOUNDATION_EXPORT const char SGAppListCollectorSignature[];
// The range is the original CoreServices legacyApplicationProxiesListWithType: method.
FOUNDATION_EXPORT BOOL SGAppListCollectorDeclaresEnumeration(SGFunctionRange range, SEL selector);
