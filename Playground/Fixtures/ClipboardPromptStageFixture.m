// Standalone UIKit fixture for the development presenter. Build with
// ARC, UIKit, Foundation and the Shared and Tweak include paths. The installed
// reader must use dev.torrekie.reverie.check.branchsync as its identifier.
// The request remains in memory. Its private tmp/receipt.plist distinguishes
// observed test stages from the answer delivered by the product session.
#import <UIKit/UIKit.h>
#import "SGClipboardPromptClient.h"
#include <dlfcn.h>
#import <objc/runtime.h>
#include <notify.h>
#include <unistd.h>

@interface Reader : UIViewController
@end

@implementation Reader {
    NSMutableArray<NSNumber *> *_answers;
    UILabel *_status;
    UIButton *_askButton;
    SGClipboardConsentSession *_session;
    NSUUID *_collection;
    SGClipboardPolicy _policy;
    __typeof__(&SGAskClipboardPresenter) _ask;
    NSUInteger _presented, _requests;
    NSString *_statusKey;
    BOOL _readerScoped, _productClass;
    dispatch_block_t _cancel;
    NSMutableArray<NSNumber *> *_observerTokens;
    NSMutableSet<NSString *> *_observedStages;
}

- (NSString *)receiptPath {
    return [NSTemporaryDirectory() stringByAppendingPathComponent:@"receipt.plist"];
}

- (BOOL)saveReceipt {
    NSDictionary *receipt = @{@"pid": @(getpid()), @"count": @(_answers.count), @"answers": _answers, @"requests":@(_requests), @"presented":@(_presented),
        @"uid":@(getuid()), @"bundle":NSBundle.mainBundle.bundleIdentifier, @"executable":NSBundle.mainBundle.executablePath, @"policy":@(_policy), @"readerScoped":@(_readerScoped),
        @"productClass":@(_productClass), @"stage":_statusKey ?: @"startup", @"probeRun":_collection.UUIDString,
        @"observerCount":@(_observerTokens.count), @"observedStages":[_observedStages.allObjects sortedArrayUsingSelector:@selector(compare:)]};
    return [receipt writeToFile:self.receiptPath atomically:YES];
}

- (BOOL)registerStageObservers {
    _observerTokens = [NSMutableArray array];
    _observedStages = [NSMutableSet set];
    __weak Reader *weakSelf = self;
    for (NSString *stage in @[@"wake-sent", @"reader-found", @"reader-verified", @"origin-sent", @"origin-accepted",
                              @"request-received", @"admitted", @"ui-created", @"ui-answered"]) {
        NSString *name = [@"dev.torrekie.reverie.clipboard-probe." stringByAppendingString:stage];
        int token = NOTIFY_TOKEN_INVALID;
        if (notify_register_dispatch(name.UTF8String, &token, dispatch_get_main_queue(), ^(int unused) {
            Reader *reader = weakSelf;
            if (!reader || reader->_requests != 1 || [reader->_observedStages containsObject:stage]) return;
            // A marker can reach this queue after the independent reply callback.
            [reader->_observedStages addObject:stage];
            if (![reader saveReceipt]) reader->_status.text = @"无法写入检查阶段";
        }) != NOTIFY_STATUS_OK) return NO;
        [_observerTokens addObject:@(token)];
    }
    return YES;
}

- (void)dealloc {
    for (NSNumber *token in _observerTokens) notify_cancel(token.intValue);
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.whiteColor;
    _answers = [NSMutableArray array];
    _status = [UILabel new];
    _status.textColor = UIColor.blackColor;
    _status.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    _status.adjustsFontForContentSizeCategory = YES;
    _status.numberOfLines = 0;
    _status.textAlignment = NSTextAlignmentCenter;
    _collection = NSUUID.UUID;
    Class sessionClass = objc_lookUpClass("SGClipboardConsentSession");
    const char *classImage = sessionClass ? class_getImageName(sessionClass) : NULL;
    BOOL reverieImage = classImage && [[NSString stringWithUTF8String:classImage].lastPathComponent isEqual:@"Reverie.dylib"];
    void *image = reverieImage ? dlopen(classImage, RTLD_LAZY | RTLD_NOLOAD | RTLD_FIRST) : NULL;
    Dl_info metadata = {0};
    __typeof__(&SGReadConfigurationSnapshotWithError) read = image ? dlsym(image, "SGReadConfigurationSnapshotWithError") : NULL;
    __typeof__(&SGEffectiveRule) resolve = image ? dlsym(image, "SGEffectiveRule") : NULL;
    __typeof__(&SGClipboardPolicyForRule) policy = image ? dlsym(image, "SGClipboardPolicyForRule") : NULL;
    _ask = image ? dlsym(image,"SGAskClipboardPresenter") : NULL;
    _productClass = _ask && dladdr(_ask, &metadata) && metadata.dli_fname && classImage &&
                 !strcmp(classImage, metadata.dli_fname);
    if (read && resolve && policy && _productClass) {
        NSString *bid = NSBundle.mainBundle.bundleIdentifier;
        NSDictionary *cfg = read(NULL);
        NSDictionary *app = cfg[@"applications"][bid];
        _readerScoped = [cfg[@"enabled"] boolValue] && [cfg[@"allApplications"] isEqual:@NO] &&
            [app[@"enabled"] boolValue] && [app[@"modules"][@"clipboard"][@"mode"] isEqual:@"askEveryTime"] && [cfg[@"applications"] count] == 1 &&
            !cfg[@"defaults"][@"modules"][@"clipboard"] && ![cfg[@"processes"] count];
        if (_readerScoped) {
            _policy = policy(resolve(cfg, bid, nil, NSBundle.mainBundle.executablePath, YES, @"clipboard"));
            if (_policy == SGClipboardPolicyAskEveryTime)
                _session = [[sessionClass alloc] initWithPolicy:_policy];
        }
    }
    NSDictionary *previous = [NSDictionary dictionaryWithContentsOfFile:self.receiptPath];
    BOOL attempted = previous[@"probeRun"] && [previous[@"requests"] unsignedIntegerValue] > 0;
    BOOL listening = !attempted && [self registerStageObservers];
    BOOL canStart = _session && listening;
    if (attempted) {
        _status.text = @"本次检查已发出请求，已保留回执";
    } else {
        _statusKey = canStart ? @"ready" : @"notReady";
        _status.text = canStart ? @"可以开始一次问询" : (listening ? @"无法连接到逐次询问" : @"无法登记检查阶段");
        if (![self saveReceipt]) {
            _status.text = @"无法写入本次检查结果";
            canStart = NO;
        }
    }
    _askButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_askButton setTitle:@"请求一次询问" forState:UIControlStateNormal];
    _askButton.enabled = canStart;
    _askButton.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    _askButton.titleLabel.adjustsFontForContentSizeCategory = YES;
    [_askButton addTarget:self action:@selector(ask) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[_status, _askButton]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 24;
    [self.view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.view.layoutMarginsGuide.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:self.view.layoutMarginsGuide.trailingAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [_askButton.heightAnchor constraintGreaterThanOrEqualToConstant:44]
    ]];
}

- (void)ask {
    if (!_askButton.enabled || _requests) return;
    ++_requests;
    _statusKey = @"pending";
    _askButton.enabled = NO;
    _status.text = @"等待答复";
    if (![self saveReceipt]) {
        _status.text = @"无法记录本次请求";
        return;
    }
    NSUUID *collection = _collection;
    _cancel = [_session requestForCollection:collection
        stillCurrent:^BOOL(NSUUID *candidate) { return [collection isEqual:candidate]; }
        present:^dispatch_block_t(SGClipboardPolicy scope, SGClipboardConsentReply reply) {
            dispatch_async(dispatch_get_main_queue(), ^{
                ++self->_presented;
                if (![self saveReceipt]) self->_status.text = @"无法写入检查阶段";
            });
            return self->_ask(scope, reply);
        } completion:^(SGClipboardConsentAnswer answer) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_cancel = nil;
            self->_statusKey = @"answered";
            [self->_answers addObject:@(answer)];
            NSString *decision = answer == SGClipboardConsentAllowed ? @"允许" :
                answer == SGClipboardConsentDenied ? @"拒绝" : @"已取消";
            self->_status.text = [self saveReceipt] ?
                [NSString stringWithFormat:@"第 %lu 次答复：%@", (unsigned long)self->_answers.count, decision] :
                @"无法写入本次检查结果";
        });
    }];
}
@end


@interface App : UIResponder <UIApplicationDelegate>
@property(strong,nonatomic) UIWindow *window;
@end
@implementation App
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [Reader new];
    [self.window makeKeyAndVisible]; return YES;
}
@end
int main(int argc,char **argv) {
    @autoreleasepool {return UIApplicationMain(argc,argv,nil,NSStringFromClass(App.class));}
}
