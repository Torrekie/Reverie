#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <stdatomic.h>

__attribute__((visibility("hidden")))
BOOL SGInstallPhotoReadHook(Class cls, Method method, IMP replacement, _Atomic(IMP) *predecessor);
void SGInstallPhotoMatteReadHooks(void);
void SGRememberPhotoMatte(id matte);
