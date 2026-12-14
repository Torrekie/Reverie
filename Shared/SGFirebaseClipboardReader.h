#import <Foundation/Foundation.h>
#import <objc/runtime.h>

NS_ASSUME_NONNULL_BEGIN

@class UIPasteboard;

typedef BOOL (*SGFirebaseClipboardHookInstaller)(Class cls, SEL selector, IMP replacement, IMP _Nullable * _Nonnull original);

@interface SGFirebaseClipboardReader : NSObject
// Inspect loaded methods without loading Firebase or starting retrieval.
+ (BOOL)installWithInstanceHook:(SGFirebaseClipboardHookInstaller)install;
@end

// Inspect only at entry to UIPasteboard.string. The marked SDK operation may
// reach this getter after its asynchronous locale callback has completed.
__attribute__((visibility("hidden")))
BOOL SGFirebaseClipboardReadIsAutomatic(void);

// Scope the classification to this invocation of the original string getter.
__attribute__((visibility("hidden")))
NSString * _Nullable SGReadFirebaseClipboardStringWithOrigin(UIPasteboard *board, BOOL automatic,
                                                             NSString * _Nullable (^readString)(void));
__attribute__((visibility("hidden")))
BOOL SGCurrentFirebaseClipboardReadForBoard(UIPasteboard *board);

NS_ASSUME_NONNULL_END
