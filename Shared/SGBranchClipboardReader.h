#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class UIPasteboard;

@interface SGBranchClipboardReader : NSObject
// Cache the matcher for this loaded image. Unsupported images return nil.
+ (nullable instancetype)readerForLoadedSDK;
// Pass __builtin_return_address(0) directly from the UIPasteboard.URL getter entry.
- (BOOL)isInstallReadFromURLCaller:(const void *_Nullable)returnAddress;
@end

typedef NS_ENUM(NSUInteger, SGClipboardURLReadOrigin) {
    SGClipboardOutsideURLGetter,
    SGClipboardUnattributedURLGetter,
    SGClipboardBranchInstallURLGetter,
};

// Supply the classification taken at the getter entry. A nil matcher yields NO.
// The original getter is called once in the reading thread's scope.
__attribute__((visibility("hidden")))
NSURL * _Nullable SGReadClipboardURLWithOrigin(UIPasteboard *board, BOOL isBranchInstallRead,
                                               NSURL * _Nullable (^readURL)(void));
// Inspect synchronously when the getter requests its representation. This describes
// the caller only. It does not establish the writer or extend to a deferred reply.
FOUNDATION_EXPORT SGClipboardURLReadOrigin SGCurrentClipboardURLReadOrigin(void);
__attribute__((visibility("hidden")))
SGClipboardURLReadOrigin SGCurrentClipboardURLReadOriginForBoard(UIPasteboard *board);

NS_ASSUME_NONNULL_END
