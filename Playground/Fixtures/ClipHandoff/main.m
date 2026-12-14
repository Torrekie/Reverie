#import <UIKit/UIKit.h>
#if REVERIE_CAPTURE_METADATA_ONLY || REVERIE_CAPTURE_START_CHECK
extern NSDictionary<NSString *, NSString *> *SGClipHandoffRPCMetadata(void);
#if REVERIE_CAPTURE_START_CHECK
#import "SGScreenCaptureCheck.h"
extern NSString *SGPrepareStartCheck(void);
extern BOOL SGBeginStartCheck(BOOL mute);
extern NSString *SGStartCheckResult(BOOL mute, BOOL selected, NSUInteger frames, BOOL *matched);
static NSString *const resultRows[] = {@"Original request", @"Muted request", @"Native method",
    @"Adopted protocol declarations", @"Extended callback declaration"};
#else
static NSString *const resultRows[] = {@"Native method", @"Adopted protocol declarations", @"Extended callback declaration"};
#endif
#else
#import "SGProbe.h"
#import "SGScreenCaptureCheck.h"

extern void SGPrepareClipHandoffFixture(void);
extern NSString *SGClipHandoffSetupIssue(void);
extern BOOL SGClipAvailableForRestart(id probe);

static NSString *const setupRow = @"片段交接插件";
static NSString *const resultRows[] = {@"切换前的在途导出", @"未启动共享添加原片段", @"交接后导出原片段",
    @"Export after sharing again"};
static NSString *const detailsRow = @"共享中途静音检查";
#endif
static NSString *L(NSString *key) { return NSLocalizedStringFromTable(key, @"Handoff", nil); }

@interface ReverieClipHandoffController : UITableViewController
@end

@implementation ReverieClipHandoffController {
    NSDictionary<NSString *, NSString *> *_readings;
#if REVERIE_CAPTURE_START_CHECK
    SGScreenCaptureCheck *_check;
    BOOL _nextMuted, _complete;
#elif !REVERIE_CAPTURE_METADATA_ONLY
    SGProbe *_probe;
    NSString *_issue;
    NSArray<NSString *> *_details;
#endif
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 70;
#if REVERIE_CAPTURE_START_CHECK
    self.title = L(@"Capture start check");
    // Load the framework before reading the declarations and keep it loaded for both starts.
    [SGScreenCaptureCheck isAvailable];
    NSMutableDictionary *readings = [SGClipHandoffRPCMetadata() mutableCopy];
    NSString *issue = SGPrepareStartCheck();
    readings[resultRows[0]] = issue ?: L(@"Ready");
    readings[resultRows[1]] = L(@"Waiting for the original request.");
    _readings = readings;
    _complete = issue != nil;
    [self refreshAction];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(enteredBackground:)
        name:UIApplicationDidEnterBackgroundNotification object:nil];
#elif REVERIE_CAPTURE_METADATA_ONLY
    self.title = L(@"Capture interface declarations");
    _readings = SGClipHandoffRPCMetadata();
#else
    self.title = L(@"Clip handoff");
    SGPrepareClipHandoffFixture();
    _issue = SGClipHandoffSetupIssue();
    _probe = [[SGProbe alloc] initWithIdentifier:@"screencapturekit-microphone"];
    __weak typeof(self) weakSelf = self;
    _probe.updated = ^(NSDictionary *values) { [weakSelf displayReadings:values]; };
    [_probe prepareForDisplay];
    [self refreshAction];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(enteredBackground:)
        name:UIApplicationDidEnterBackgroundNotification object:nil];
#endif
}

#if REVERIE_CAPTURE_START_CHECK
- (void)enteredBackground:(NSNotification *)notification { [_check stop]; }

- (void)refreshAction {
    NSString *title = _check ? L(@"Stop") : L(_nextMuted ? @"Start muted" : @"Start original");
    self.navigationItem.rightBarButtonItem = _complete ? nil :
        [[UIBarButtonItem alloc] initWithTitle:title style:UIBarButtonItemStylePlain target:self action:@selector(handleAction)];
}

- (void)showStart:(NSString *)value muted:(BOOL)mute {
    NSMutableDictionary *readings = [_readings mutableCopy];
    readings[resultRows[mute ? 1 : 0]] = value;
    if (_nextMuted && !mute) readings[resultRows[1]] = L(@"Ready");
    _readings = readings;
    [self refreshAction];
    [self.tableView reloadData];
}

- (void)handleAction {
    if (_check) { [_check stop]; return; }
    BOOL mute = _nextMuted;
    if (!SGBeginStartCheck(mute)) {
        _complete = YES;
        [self showStart:L(@"The microphone rule was not installed for this start.") muted:mute];
        return;
    }
    _check = [SGScreenCaptureCheck new];
    _check.output = SGScreenCaptureCheckSamples;
    __weak SGScreenCaptureCheck *check = _check;
    __weak typeof(self) weakSelf = self;
    __block BOOL selected = NO;
    __block NSUInteger frames = 0;
    _check.started = ^(BOOL microphone) {
        selected = microphone;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            [check stop];
        });
    };
    _check.sample = ^(CMSampleBufferRef sample, NSInteger type) {
        if (type == 0 && CMSampleBufferGetImageBuffer(sample)) frames++;
    };
    _check.finished = ^(NSError *error, BOOL cancelled) {
        typeof(self) page = weakSelf;
        if (!page || page->_check != check) return;
        page->_check = nil;
        BOOL matched = NO;
        NSString *result = error ? [NSString stringWithFormat:L(@"Sharing failed (%@ %ld)."), error.domain, (long)error.code] :
            cancelled ? L(@"Cancelled") : SGStartCheckResult(mute, selected, frames, &matched);
        if (matched && mute) page->_complete = YES;
        if (matched && !mute) page->_nextMuted = YES;
        [page showStart:result muted:mute];
    };
    [self showStart:L(@"Checking this start…") muted:mute];
    [_check start];
}
#elif !REVERIE_CAPTURE_METADATA_ONLY
- (void)enteredBackground:(NSNotification *)notification { [_probe stop]; }

- (BOOL)ready {
    return !_issue && _readings[setupRow] && _readings[resultRows[0]]
        && _readings[resultRows[1]] && _readings[resultRows[2]];
}

- (void)displayReadings:(NSDictionary *)values {
    _readings = values;
    NSMutableArray *details = [NSMutableArray array];
    for (NSString *key in @[@"Status", @"Error", detailsRow]) if (values[key]) [details addObject:key];
    _details = details;
    [self refreshAction];
    [self.tableView reloadData];
}

- (void)refreshAction {
    NSString *title = _probe.running ? L(@"Stop") : SGClipAvailableForRestart(_probe) ? L(@"Share Again") : L(@"Start");
    UIBarButtonItem *button = self.navigationItem.rightBarButtonItem;
    if (!button) {
        button = [[UIBarButtonItem alloc] initWithTitle:title style:UIBarButtonItemStylePlain
            target:self action:@selector(handleAction)];
        self.navigationItem.rightBarButtonItem = button;
    }
    button.title = title;
    button.enabled = _probe.running ? _probe.canStop : self.ready && _probe.canStart;
}

- (void)handleAction {
    if (_probe.running) [_probe requestStop];
    else if (self.ready && _probe.canStart) [_probe start];
    [self refreshAction];
}
#endif

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
#if REVERIE_CAPTURE_METADATA_ONLY || REVERIE_CAPTURE_START_CHECK
    return 1;
#else
    return 3;
#endif
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
#if REVERIE_CAPTURE_METADATA_ONLY || REVERIE_CAPTURE_START_CHECK
    return sizeof(resultRows) / sizeof(resultRows[0]);
#else
    if (section == 0) return 1;
    if (section == 1) return sizeof(resultRows) / sizeof(resultRows[0]);
    return _details.count;
#endif
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
#if REVERIE_CAPTURE_START_CHECK
    return L(@"For each start, share only this app and select the microphone. Sharing stops automatically. No audio or video is saved.");
#elif REVERIE_CAPTURE_METADATA_ONLY
    return L(@"Checks interface declarations and how configuration updates complete. No screen sharing or microphone access is started.");
#else
    return section == 0 && self.ready ? L(@"Share only this app and enable the microphone. Temporary clips are deleted after inspection.") : nil;
#endif
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"reading"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"reading"];
        cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        cell.textLabel.adjustsFontForContentSizeCategory = YES;
        cell.detailTextLabel.adjustsFontForContentSizeCategory = YES;
        cell.textLabel.numberOfLines = cell.detailTextLabel.numberOfLines = 0;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    NSString *key;
    NSString *value;
#if REVERIE_CAPTURE_METADATA_ONLY || REVERIE_CAPTURE_START_CHECK
    key = resultRows[indexPath.row];
    value = _readings[key];
#else
    if (indexPath.section == 0) {
        key = setupRow;
        value = _issue ?: (self.ready ? _readings[key] : L(@"The handoff check has not registered its readings."));
    } else if (indexPath.section == 1) {
        key = resultRows[indexPath.row];
        value = _readings[key] ?: L(@"Unavailable");
    } else {
        key = _details[indexPath.row];
        value = _readings[key];
    }
#endif
    cell.textLabel.text = L(key);
    cell.detailTextLabel.text = value;
    return cell;
}
@end

@interface ReverieClipHandoffAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation ReverieClipHandoffAppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options {
#if !REVERIE_CAPTURE_METADATA_ONLY && !REVERIE_CAPTURE_START_CHECK
    [SGScreenCaptureCheck discardInterruptedMovie];
#endif
    ReverieClipHandoffController *page = [[ReverieClipHandoffController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [[UINavigationController alloc] initWithRootViewController:page];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(ReverieClipHandoffAppDelegate.class)); }
}
