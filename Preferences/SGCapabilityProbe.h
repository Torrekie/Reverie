#import "../Shared/SGCapability.h"
#import <objc/runtime.h>

SGCapability SGSystemFramework(void **image, const char *path);
Method SGDeclaredMethod(Class cls, SEL selector);
const char *SGMethodImagePath(Method method);
BOOL SGMethodHasSignature(Method method, const char *result, NSUInteger count,
                          const char *const *arguments, BOOL allowTypedObjects);
SGCapability SGSystemMethodCapability(Class cls, const char *path, const char *name,
                                      const char *result, NSUInteger count, const char *const *arguments);
