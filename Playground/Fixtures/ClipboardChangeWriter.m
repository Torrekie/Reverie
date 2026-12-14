// Standalone temporary sender for a real cross-process clipboard-change check.
// Not linked into Reverie or Check. Its only entitlement is its own application identifier.
#import <UIKit/UIKit.h>
#include <notify.h>
#include <unistd.h>

typedef NS_ENUM(NSUInteger, SGWriterMode) {
    SGWriteOnActivation,
    SGWriteOnForegroundSignal,
    SGWriteOnBackgroundSignal,
};

@interface SGClipboardChangeWriter : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) UILabel *result;
@property (nonatomic) BOOL attemptedWrite;
@property (nonatomic) SGWriterMode mode;
@property (nonatomic) int token;
@property (nonatomic) UIBackgroundTaskIdentifier backgroundTask;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *stages;
@property (nonatomic, copy) NSString *receiptPath;
@end

@implementation SGClipboardChangeWriter
- (BOOL)recordStage:(NSString *)stage fields:(NSDictionary *)fields {
    UIApplicationState state = UIApplication.sharedApplication.applicationState;
    NSDictionary *event = @{@"stage": stage, @"uptime": @(NSProcessInfo.processInfo.systemUptime),
                            @"state": @(state),
                            @"taskValid": @(self.backgroundTask != UIBackgroundTaskInvalid)};
    [self.stages addObject:event];
    NSMutableDictionary *receipt = [@{@"pid": @(getpid()), @"uid": @(getuid()),
        @"background": @(state == UIApplicationStateBackground), @"stages": self.stages} mutableCopy];
    if (fields) [receipt addEntriesFromDictionary:fields];
    return [receipt writeToFile:self.receiptPath atomically:YES];
}

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    self.stages = [NSMutableArray array];
    NSString *name = [NSString stringWithFormat:@"ClipboardChangeWriter-%d-%@.plist", getpid(), NSUUID.UUID.UUIDString];
    self.receiptPath = [[NSTemporaryDirectory() stringByAppendingPathComponent:name]
        stringByResolvingSymlinksInPath];
    self.backgroundTask = UIBackgroundTaskInvalid;
    self.token = NOTIFY_TOKEN_INVALID;
    if ([[NSBundle.mainBundle objectForInfoDictionaryKey:@"ReverieWaitForForegroundWrite"] boolValue])
        self.mode = SGWriteOnForegroundSignal;
    else if ([[NSBundle.mainBundle objectForInfoDictionaryKey:@"ReverieWaitForBackgroundWrite"] boolValue])
        self.mode = SGWriteOnBackgroundSignal;
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIViewController *controller = [UIViewController new];
    controller.view.backgroundColor = UIColor.whiteColor;
    self.result = [UILabel new];
    self.result.textColor = UIColor.blackColor;
    self.result.text = @"等待写入测试链接";
    self.result.numberOfLines = 0;
    self.result.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    self.result.translatesAutoresizingMaskIntoConstraints = NO;
    [controller.view addSubview:self.result];
    [NSLayoutConstraint activateConstraints:@[
        [self.result.leadingAnchor constraintEqualToAnchor:controller.view.leadingAnchor constant:24],
        [self.result.trailingAnchor constraintEqualToAnchor:controller.view.trailingAnchor constant:-24],
        [self.result.centerYAnchor constraintEqualToAnchor:controller.view.centerYAnchor]
    ]];
    self.window.rootViewController = controller;
    [self.window makeKeyAndVisible];
    if (self.mode == SGWriteOnBackgroundSignal) [self registerWriteSignal:application];
    return YES;
}
- (void)registerWriteSignal:(UIApplication *)application {
    if (self.attemptedWrite || self.token != NOTIFY_TOKEN_INVALID) return;
    int token;
    uint32_t status = notify_register_dispatch("dev.torrekie.reverie.fixture.clipboard-change.write",
        &token, dispatch_get_main_queue(), ^(int deliveredToken) {
            if (self.token != deliveredToken || self.attemptedWrite) return;
            [self recordStage:@"notified" fields:nil];
            if (self.mode == SGWriteOnBackgroundSignal && (self.backgroundTask == UIBackgroundTaskInvalid ||
                application.applicationState != UIApplicationStateBackground)) return;
            [self writeTestLink];
            [self finishWaiting:application];
        });
    if (status != NOTIFY_STATUS_OK) {
        [self recordStage:@"registrationFailed" fields:@{@"status": @(status)}];
        self.result.text = @"无法登记写入通知";
        return;
    }
    self.token = token;
    self.result.text = [self recordStage:@"registered" fields:nil]
        ? [NSString stringWithFormat:@"准备%@写入，PID %d，UID %d\n回执文件：%@",
            self.mode == SGWriteOnForegroundSignal ? @"前台" : @"后台", getpid(), getuid(), self.receiptPath]
        : @"不能保存写入检查回执";
}
- (void)applicationDidBecomeActive:(UIApplication *)application {
    if (self.mode == SGWriteOnActivation) [self writeTestLink];
    else if (self.mode == SGWriteOnForegroundSignal) [self registerWriteSignal:application];
}
- (void)applicationWillResignActive:(UIApplication *)application {
    if (self.mode != SGWriteOnBackgroundSignal || self.attemptedWrite || self.token == NOTIFY_TOKEN_INVALID ||
        self.backgroundTask != UIBackgroundTaskInvalid) return;
    self.backgroundTask = [application beginBackgroundTaskWithExpirationHandler:^{
        [self recordStage:@"expired" fields:nil];
        self.result.text = @"后台写入时间已到，未写入";
        [self finishWaiting:application];
    }];
    [self recordStage:@"requestedBackgroundTime" fields:nil];
    if (self.backgroundTask == UIBackgroundTaskInvalid) {
        self.result.text = @"未获得后台执行时间";
        [self finishWaiting:application];
    }
}
- (void)applicationDidEnterBackground:(UIApplication *)application {
    // An alert can make a visible split-view App inactive without backgrounding it.
    if (self.mode == SGWriteOnForegroundSignal && self.token != NOTIFY_TOKEN_INVALID) {
        [self finishWaiting:application];
        [self recordStage:@"foregroundWaitEnded" fields:nil];
    }
    if (self.mode == SGWriteOnBackgroundSignal && !self.attemptedWrite) [self recordStage:@"enteredBackground" fields:nil];
}
- (void)finishWaiting:(UIApplication *)application {
    if (self.token != NOTIFY_TOKEN_INVALID) {
        notify_cancel(self.token);
        self.token = NOTIFY_TOKEN_INVALID;
    }
    if (self.backgroundTask != UIBackgroundTaskInvalid) {
        [application endBackgroundTask:self.backgroundTask];
        self.backgroundTask = UIBackgroundTaskInvalid;
    }
}
- (void)writeTestLink {
    if (self.attemptedWrite) return;
    self.attemptedWrite = YES;
    if (getuid() != 501 || geteuid() != 501) {
        [self recordStage:@"unexpectedIdentity" fields:nil];
        self.result.text = @"未能完成测试写入";
        return;
    }
    [self recordStage:@"readingBeforeCount" fields:nil];
    UIPasteboard *board = UIPasteboard.generalPasteboard;
    NSInteger before = board.changeCount;
    UIApplicationState stateBefore = UIApplication.sharedApplication.applicationState;
    if (self.mode == SGWriteOnForegroundSignal && (stateBefore == UIApplicationStateBackground || self.window.hidden)) {
        [self recordStage:@"notInForeground" fields:@{@"before": @(before)}];
        self.result.text = @"写方未在前台，未写入";
        return;
    }
    [self recordStage:@"callingSetItems" fields:@{@"before": @(before)}];
    NSTimeInterval start = NSProcessInfo.processInfo.systemUptime;
    [board setItems:@[@{@"public.url": [NSURL URLWithString:@"https://reverie.app.link.invalid/ReverieA"]}]
           options:@{UIPasteboardOptionLocalOnly: @YES,
                     UIPasteboardOptionExpirationDate: [NSDate dateWithTimeIntervalSinceNow:150]}];
    NSTimeInterval end = NSProcessInfo.processInfo.systemUptime;
    UIApplicationState stateAfter = UIApplication.sharedApplication.applicationState;
    [self recordStage:@"returnedFromSetItems" fields:@{@"before": @(before)}];
    NSInteger after = board.changeCount;
    BOOL saved = [self recordStage:@"finished" fields:@{@"before": @(before), @"after": @(after),
        @"stateBefore": @(stateBefore), @"stateAfter": @(stateAfter), @"countChanged": @(after != before),
        @"startUptime": @(start), @"endUptime": @(end)}];
    NSString *receipt = saved ? self.receiptPath : @"未能保存";
    self.result.text = [NSString stringWithFormat:@"%@写入调用已返回，PID %d，UID %d\n变更计数 %ld → %ld\n系统运行时间 %.3f → %.3f 秒\n回执文件：%@",
        self.mode == SGWriteOnBackgroundSignal ? @"后台" : @"前台", getpid(), getuid(), (long)before, (long)after, start, end, receipt];
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(SGClipboardChangeWriter.class));
    }
}
