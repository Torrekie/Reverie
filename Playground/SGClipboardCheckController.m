#import "SGClipboardCheckController.h"
#import "SGCheckNavigation.h"
#import "SGClipboardPromptClient.h"
#import "../Shared/SGClipboardCapability.h"
#import <dlfcn.h>
#import <mach-o/loader.h>
#import <objc/runtime.h>
#import <sys/sysctl.h>
#include <string.h>

static NSString *SGL(NSString *key) { return NSLocalizedString(key, nil); }
static NSString * const SGClipboardLinkModeKey = @"SGClipboardCheckLinks";
static BOOL SGCheckObtainedClipboard;

static UIPasteboard *SGCheckGeneralClipboard(void) {
    __atomic_store_n(&SGCheckObtainedClipboard, YES, __ATOMIC_RELAXED);
    return UIPasteboard.generalPasteboard;
}

static NSBundle *SGBranchFramework(void) {
    static NSBundle *framework;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        framework = [NSBundle bundleWithPath:[NSBundle.mainBundle.privateFrameworksPath stringByAppendingPathComponent:@"Branch.framework"]];
    });
    return framework;
}

static NSString *SGTestMarker(BOOL links, BOOL external) {
    // The SDK recognizes its built-in app.link substring. This test hostname
    // ends in .invalid, so the check needs no registered domain or SDK setting.
    if (links && SGBranchFramework())
        return external ? @"https://reverie.app.link.invalid/ReverieA" : @"https://reverie.app.link.invalid/ReverieB";
    if (links) return external ? @"https://example.org/ReverieA" : @"https://example.org/ReverieB";
    return external ? @"ReverieA" : @"ReverieB";
}

typedef NS_ENUM(NSInteger, SGClipboardAction) {
    SGClipboardReadMain,
    SGClipboardReadWorker,
    SGClipboardReadProvider,
    SGClipboardSystemPaste,
    SGClipboardHasType,
    SGClipboardReadOnReturn,
    SGClipboardReadBranchInstall,
};

typedef NS_ENUM(NSInteger, SGClipboardReturnStep) {
    SGClipboardNotArmed,
    SGClipboardAwaitingBackground,
    SGClipboardAwaitingReturn,
};

typedef NS_ENUM(NSInteger, SGBranchCheckMode) {
    SGBranchCheckInstall,
    SGBranchCheckFirstRead,
    SGBranchCheckLaterLoad,
};

typedef NS_ENUM(NSInteger, SGClipboardMatch) {
    SGClipboardNoValue,
    SGClipboardUnrecognizedValue,
    SGClipboardExternalValue,
    SGClipboardOwnValue,
};

static SGClipboardMatch SGMatchValue(NSString *value, BOOL links) {
    if ([value isEqualToString:SGTestMarker(links, YES)]) return SGClipboardExternalValue;
    if ([value isEqualToString:SGTestMarker(links, NO)]) return SGClipboardOwnValue;
    return value ? SGClipboardUnrecognizedValue : SGClipboardNoValue;
}

static SGClipboardMatch SGReadClipboard(BOOL links) {
    UIPasteboard *board = SGCheckGeneralClipboard();
    return SGMatchValue(links ? board.URL.absoluteString : board.string, links);
}

static NSString *SGClipboardBootIdentifier(void) {
    // Wall-clock corrections can change kern.boottime without a restart.
    char value[128] = {0};
    size_t length = sizeof(value);
    if (sysctlbyname("kern.bootsessionuuid", value, &length, NULL, 0) || !length || length >= sizeof(value)) return nil;
    value[length] = 0;
    NSUUID *identifier = [[NSUUID alloc] initWithUUIDString:[NSString stringWithUTF8String:value]];
    return identifier.UUIDString;
}

static BOOL SGClipboardObservationValid(id observation) {
    if (![observation isKindOfClass:NSDictionary.class]) return NO;
    return [observation[@"instance"] isKindOfClass:NSData.class] && [observation[@"instance"] length] == 16 &&
        [observation[@"epoch"] isKindOfClass:NSNumber.class];
}

static BOOL SGClipboardObservationsMatch(NSDictionary *before, NSDictionary *after) {
    return SGClipboardObservationValid(before) && SGClipboardObservationValid(after) &&
        [before[@"instance"] isEqual:after[@"instance"]] && [before[@"epoch"] isEqual:after[@"epoch"]];
}

// These selectors belong to the pinned Branch release. Only the install request is
// constructed. Its synchronous transport receives the parameters and never sends them.
@protocol SGBranchInstallAPI
+ (instancetype)sharedInstance;
- (BOOL)checkOnInstall;
- (void)setCheckOnInstall:(BOOL)enabled;
- (instancetype)initWithCallback:(id)callback;
- (void)makeRequest:(id)server key:(NSString *)key callback:(id)callback;
@end

@interface SGBranchLocalInstall : NSObject
@property(nonatomic) NSUInteger deliveries;
@property(nonatomic) SGClipboardMatch match;
@end

@implementation SGBranchLocalInstall
- (void)postRequest:(NSDictionary *)params url:(NSString *)url key:(NSString *)key callback:(id)callback {
    ++_deliveries;
    _match = SGMatchValue(params[@"local_url"], YES);
}
@end

static NSString *SGClipboardCheckerEdition(void) {
    static NSString *edition;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSBundle *framework = SGBranchFramework();
        if (!framework) {
            edition = @"plain";
            return;
        }
        // The standard and no-IDFA archives report the same version and bundle ID.
        // The embed step writes the variant only after checking the archive digest.
        NSString *path = [NSBundle.mainBundle pathForResource:@"ReverieBranchVariant" ofType:@"txt"];
        if (!path) return;
        NSString *variant = [[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil]
                             stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *version = [framework objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        if ([variant isEqualToString:@"standard"]) {
            if ([version isEqualToString:@"1.45.0"]) edition = @"branch-1.45.0";
            else if ([version isEqualToString:@"1.40.2"]) edition = @"branch-1.40.2";
        } else if ([variant isEqualToString:@"noidfa"] && [version isEqualToString:@"1.45.0"]) {
            edition = @"branch-1.45.0-noidfa";
        }
    });
    return edition;
}

static NSString *SGClipboardReaderIdentity(void) {
    static NSString *identity;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bundleID = NSBundle.mainBundle.bundleIdentifier;
        Dl_info image;
        // This storage belongs to the check executable, including when launched in a host.
        if (!bundleID.length || !dladdr(&once, &image)) return;
        const struct mach_header_64 *header = image.dli_fbase;
        if (header->magic != MH_MAGIC_64) return;
        const struct load_command *command = (const void *)(header + 1);
        for (uint32_t i = 0; i < header->ncmds; i++) {
            if (command->cmd == LC_UUID && command->cmdsize == sizeof(struct uuid_command)) {
                NSUUID *uuid = [[NSUUID alloc] initWithUUIDBytes:((const struct uuid_command *)command)->uuid];
                identity = [NSString stringWithFormat:@"%@-%@", bundleID, uuid.UUIDString];
                return;
            }
            command = (const void *)((const uint8_t *)command + command->cmdsize);
        }
    });
    return identity;
}

static NSString *SGClipboardComparisonPath(BOOL links, BOOL typeOnly) {
    NSString *reader = SGClipboardReaderIdentity();
    NSString *edition = SGClipboardCheckerEdition();
    if (!reader || !edition) return nil;
    NSString *name = [NSString stringWithFormat:@"%@-%@-clipboard-%@-%@.plist",
                      reader, edition, links ? @"link" : @"text", typeOnly ? @"type" : @"comparison"];
    return [NSTemporaryDirectory() stringByAppendingPathComponent:name];
}

@implementation SGClipboardCheckController {
    BOOL _links;
    NSString *_lastAction;
    NSString *_result;
    NSUInteger _reads;
    NSUInteger _callbacks;
    NSUInteger _generation;
    NSUInteger _pasteMenuGeneration;
    NSProgress *_load;
    BOOL _waiting;
    SGClipboardReturnStep _returnStep;
    SGClipboardAction _contentAction;
    NSInteger _startingChangeCount;
    NSDictionary *_startingObservation;
    dispatch_block_t _observationCancel;
    NSUInteger _observationAttempt;
    NSString *_contentReadMethod;
    NSString *_branchContext;
}

- (instancetype)init {
    if ((self = [super initWithStyle:UITableViewStyleGrouped])) {
        self.title = SGL(@"Clipboard");
        _links = [NSUserDefaults.standardUserDefaults boolForKey:SGClipboardLinkModeKey];
        _result = SGL(@"No check has run.");
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 58;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(enteredBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [center addObserver:self selector:@selector(becameActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(pasteMenuDidHide:) name:UIMenuControllerDidHideMenuNotification object:UIMenuController.sharedMenuController];
}

- (void)dealloc { [_load cancel]; if (_observationCancel) _observationCancel(); }

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self becomeFirstResponder];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    ++_generation;
    [self cancelObservation];
    [_load cancel];
    _waiting = NO;
    _returnStep = SGClipboardNotArmed;
    _pasteMenuGeneration = 0;
    [self resignFirstResponder];
}

- (void)enteredBackground:(NSNotification *)notification {
    if (_returnStep == SGClipboardAwaitingBackground) _returnStep = SGClipboardAwaitingReturn;
}

- (void)becameActive:(NSNotification *)notification {
    if (_returnStep != SGClipboardAwaitingReturn || self.navigationController.topViewController != self) return;
    _returnStep = SGClipboardNotArmed;
    [self beginContentRead:SGClipboardReadOnReturn perform:^{
        ++self->_reads;
        [self finishMatch:SGReadClipboard(self->_links)];
    }];
}

- (BOOL)canBecomeFirstResponder { return YES; }

- (BOOL)canPerformAction:(SEL)action withSender:(id)sender {
    if (action == @selector(paste:)) return !_waiting;
    return [super canPerformAction:action withSender:sender];
}

- (NSString *)titleForAction:(SGClipboardAction)action {
    switch (action) {
        case SGClipboardReadMain: return _links ? @"Read a link on the main thread" : @"Read text on the main thread";
        case SGClipboardReadWorker: return _links ? @"Read a link on a background thread" : @"Read text on a background thread";
        case SGClipboardReadProvider: return _links ? @"Load a link from an item provider" : @"Load text from an item provider";
        case SGClipboardSystemPaste: return @"Open the system Paste menu";
        case SGClipboardHasType: return _links ? @"Check whether a link is available" : @"Check whether text is available";
        case SGClipboardReadOnReturn: return @"Read once when I return";
        case SGClipboardReadBranchInstall: return @"Check a Branch SDK install read";
    }
    return nil;
}

- (void)changeTestContent:(UISegmentedControl *)control {
    _links = control.selectedSegmentIndex == 1;
    [NSUserDefaults.standardUserDefaults setBool:_links forKey:SGClipboardLinkModeKey];
    ++_generation;
    [self cancelObservation];
    [_load cancel];
    _waiting = NO;
    _returnStep = SGClipboardNotArmed;
    _pasteMenuGeneration = 0;
    _startingObservation = nil;
    _lastAction = nil;
    _result = SGL(@"No check has run.");
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 3; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 3;
    if (section == 1) return SGClipboardReadOnReturn + 1 + (_links ? 1 : 0);
    return _waiting ? 2 : 1;
}

- (SGClipboardAction)actionAtRow:(NSInteger)row {
    if (_links && row == 0) return SGClipboardReadBranchInstall;
    return _links ? row - 1 : row;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return SGL(@"Test content");
    return SGL(section == 1 ? @"Actions" : @"Result");
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 1) return SGL(@"Choose Paste in the system menu or press Command-V on a connected keyboard. A read is counted when this app receives the Paste action.");
    if (section == 2) return SGL(@"First match the test item with Reverie unloaded. Keep the clipboard as it is, enable protection, reopen this app, and repeat the same action.");
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    if (path.section == 0 && path.row == 0) {
        UISegmentedControl *control = [[UISegmentedControl alloc] initWithItems:@[SGL(@"Text"), SGL(@"Link")]];
        control.accessibilityLabel = SGL(@"Test content");
        control.selectedSegmentIndex = _links ? 1 : 0;
        control.enabled = !_waiting;
        [control addTarget:self action:@selector(changeTestContent:) forControlEvents:UIControlEventValueChanged];
        control.translatesAutoresizingMaskIntoConstraints = NO;
        [cell.contentView addSubview:control];
        UILayoutGuide *margins = cell.contentView.layoutMarginsGuide;
        [NSLayoutConstraint activateConstraints:@[
            [control.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
            [control.trailingAnchor constraintEqualToAnchor:margins.trailingAnchor],
            [control.topAnchor constraintEqualToAnchor:margins.topAnchor],
            [control.bottomAnchor constraintEqualToAnchor:margins.bottomAnchor],
        ]];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.isAccessibilityElement = NO;
        return cell;
    }
    cell.textLabel.numberOfLines = 0;
    cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    cell.textLabel.adjustsFontForContentSizeCategory = YES;
    cell.detailTextLabel.numberOfLines = 0;
    cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    cell.detailTextLabel.adjustsFontForContentSizeCategory = YES;
    BOOL button = YES;
    if (path.section == 0 && path.row == 1) {
        cell.textLabel.text = SGL(_links ? @"Copy test link" : @"Copy test text");
        cell.detailTextLabel.text = [NSString stringWithFormat:SGL(@"Replaces the current clipboard contents with %@ on this device."), SGTestMarker(_links, NO)];
        button = !_waiting;
    } else if (path.section == 0) {
        cell.textLabel.text = SGL(@"To test a copy from another app");
        NSString *instructions = _links ? @"Enter %@ in Notes. Once it becomes a link, press and hold it and copy the link, then return here."
                                        : @"Type %@ in Notes or another text editor. Select and copy just that word, then return here to check it.";
        cell.detailTextLabel.text = [NSString stringWithFormat:SGL(instructions), SGTestMarker(_links, YES)];
        button = NO;
    } else if (path.section == 1) {
        SGClipboardAction action = [self actionAtRow:path.row];
        cell.textLabel.text = SGL([self titleForAction:action]);
        button = !_waiting;
        if (action == SGClipboardReadBranchInstall) {
            NSString *reason = [self branchUnavailableReason];
            cell.detailTextLabel.text = reason ?: SGL(@"Run this check with Reverie unloaded, then with protection on using the same link. The install request stays on this device.");
            button = button && !reason;
            if (!button) cell.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
        }
    } else if (path.row == 0) {
        cell.textLabel.text = _lastAction ?: SGL(@"Clipboard");
        cell.detailTextLabel.text = _lastAction ? [NSString stringWithFormat:@"%@\n%@", _result,
            [NSString stringWithFormat:SGL(@"Content reads %lu, completion callbacks %lu"), (unsigned long)_reads, (unsigned long)_callbacks]] : _result;
        button = NO;
    } else {
        cell.textLabel.text = SGL(@"Stop waiting for this result");
    }
    if (button) {
        cell.textLabel.textColor = cell.tintColor;
        cell.accessibilityTraits |= UIAccessibilityTraitButton;
    } else {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        if (_waiting && (path.section == 1 || (path.section == 0 && path.row == 1)))
            cell.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
    }
    return cell;
}

- (void)beginAction:(NSString *)action {
    ++_generation;
    [self cancelObservation];
    [_load cancel];
    _waiting = NO;
    _lastAction = SGL(action);
    _reads = 0;
    _callbacks = 0;
    _contentReadMethod = nil;
    _branchContext = nil;
    _startingObservation = nil;
}

- (void)finish:(NSString *)result {
    [self cancelObservation];
    _waiting = NO;
    _returnStep = SGClipboardNotArmed;
    _load = nil;
    _result = _branchContext.length ? [NSString stringWithFormat:@"%@\n%@", _branchContext, result] : result;
    _branchContext = nil;
    [self.tableView reloadData];
    [self.tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:2]
                          atScrollPosition:UITableViewScrollPositionNone animated:NO];
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, result);
}

- (void)cancelObservation {
    ++_observationAttempt;
    dispatch_block_t cancel = _observationCancel;
    _observationCancel = nil;
    if (cancel) cancel();
}

- (void)readObservation:(void (^)(NSDictionary *observation))completion {
    [self cancelObservation];
    if (!SGClipboardUsesChangeNotifications()) { completion(nil); return; }
    _waiting = YES;
    _result = SGL(@"Checking the copied item…");
    [self.tableView reloadData];
    NSUInteger generation = _generation, attempt = _observationAttempt;
    __weak typeof(self) weakSelf = self;
    _observationCancel = SGCheckClipboardPresenter(^(BOOL connected, kern_return_t status, NSDictionary *observation) {
        (void)status;
        dispatch_async(dispatch_get_main_queue(), ^{
            SGClipboardCheckController *owner = weakSelf;
            if (!owner || owner->_generation != generation || owner->_observationAttempt != attempt || !owner->_waiting) return;
            owner->_observationCancel = nil;
            completion(connected && SGClipboardObservationValid(observation) ? observation : nil);
        });
    });
}

- (void)beginContentRead:(SGClipboardAction)action perform:(dispatch_block_t)perform {
    _contentAction = action;
    _waiting = YES;
    [self readObservation:^(NSDictionary *observation) {
        self->_startingObservation = observation;
        self->_startingChangeCount = SGCheckGeneralClipboard().changeCount;
        perform();
    }];
}

- (NSDictionary *)savedNativeLinkBaseline {
    NSString *path = SGClipboardComparisonPath(YES, NO);
    if (!path) return nil;
    NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:path];
    NSString *boot = SGClipboardBootIdentifier();
    NSInteger marker = [saved[@"marker"] integerValue];
    if (!boot || ![saved[@"boot"] isEqual:boot] ||
        ![saved[@"count"] isKindOfClass:NSNumber.class] ||
        (marker != SGClipboardExternalValue && marker != SGClipboardOwnValue) ||
        ![saved[@"methods"] containsObject:[self titleForAction:SGClipboardReadMain]] ||
        !SGClipboardObservationValid(saved[@"observation"])) return nil;
    return saved;
}

- (NSString *)branchUnavailableReason {
    NSBundle *framework = SGBranchFramework();
    if (!framework) return SGL(@"This build does not include the optional Branch framework.");
    static BOOL canLoad;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ canLoad = [framework preflightAndReturnError:nil]; });
    if (!canLoad) return SGL(@"The Branch framework could not load on this device.");
    return nil;
}

- (NSString *)titleForBranchMode:(SGBranchCheckMode)mode {
    if (mode == SGBranchCheckFirstRead) return @"First read check";
    if (mode == SGBranchCheckLaterLoad) return @"Later loading check";
    return @"Check a Branch SDK install read";
}

- (NSString *)branchTimingUnavailableReason:(SGBranchCheckMode)mode baseline:(NSDictionary *)baseline {
    if (!SGClipboardComparisonPath(YES, NO) || !SGClipboardBootIdentifier())
        return SGL(@"A comparison across app launches is unavailable on this device.");
    if ([SGBranchFramework() isLoaded] || objc_lookUpClass("BNCPasteboard") || objc_lookUpClass("BranchInstallRequest"))
        return SGL(@"The SDK is already loaded. Close and reopen this app before checking its loading order.");
    if (!SGClipboardUsesChangeNotifications())
        return SGL(@"This device cannot confirm the saved clipboard without obtaining it first. Loading-order checks are unavailable.");
    if (!baseline)
        return SGL(@"With Reverie unloaded, copy a test link and choose Read a link on the main thread. Keep that link on the clipboard.");
    if (mode == SGBranchCheckFirstRead && __atomic_load_n(&SGCheckObtainedClipboard, __ATOMIC_RELAXED))
        return SGL(@"This check page has already obtained the clipboard. Close and reopen the app for a first read check.");
    return nil;
}

- (void)chooseBranchCheckAtRow:(NSIndexPath *)path {
    NSDictionary *baseline = [self savedNativeLinkBaseline];
    NSString *reason = [self branchUnavailableReason];
    if (reason) { [self beginAction:[self titleForAction:SGClipboardReadBranchInstall]]; [self finish:reason]; return; }
    NSString *firstReason = [self branchTimingUnavailableReason:SGBranchCheckFirstRead baseline:baseline];
    NSString *laterReason = [self branchTimingUnavailableReason:SGBranchCheckLaterLoad baseline:baseline];
    NSString *message = SGL(@"These checks count clipboard requests and local results. They do not change system permissions. The first read check lets the SDK obtain the clipboard first. The later loading check reads the prepared link before loading the SDK.");
    if (firstReason || laterReason) message = [message stringByAppendingFormat:@"\n\n%@", firstReason ?: laterReason];
    UIAlertController *choices = [UIAlertController alertControllerWithTitle:SGL(@"SDK checks") message:message preferredStyle:UIAlertControllerStyleActionSheet];
    for (SGBranchCheckMode mode = SGBranchCheckInstall; mode <= SGBranchCheckLaterLoad; mode++) {
        UIAlertAction *action = [UIAlertAction actionWithTitle:SGL([self titleForBranchMode:mode]) style:UIAlertActionStyleDefault handler:^(UIAlertAction *selected) {
            [self beginAction:[self titleForBranchMode:mode]];
            [self checkBranchInstall:mode];
        }];
        action.enabled = mode == SGBranchCheckInstall || (mode == SGBranchCheckFirstRead ? !firstReason : !laterReason);
        [choices addAction:action];
    }
    [choices addAction:[UIAlertAction actionWithTitle:SGL(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    choices.popoverPresentationController.sourceView = self.tableView;
    choices.popoverPresentationController.sourceRect = [self.tableView rectForRowAtIndexPath:path];
    [self presentViewController:choices animated:YES completion:nil];
}

- (void)checkBranchInstall:(SGBranchCheckMode)mode {
    NSDictionary *baseline = [self savedNativeLinkBaseline];
    NSString *reason = [self branchUnavailableReason];
    if (!reason && mode != SGBranchCheckInstall) reason = [self branchTimingUnavailableReason:mode baseline:baseline];
    if (reason) { [self finish:reason]; return; }
    _branchContext = mode == SGBranchCheckInstall ? nil : SGL([self titleForBranchMode:mode]);
    _contentAction = SGClipboardReadBranchInstall;
    _contentReadMethod = [self titleForBranchMode:mode];
    _waiting = YES;
    [self readObservation:^(NSDictionary *before) {
        BOOL sameBaseline = SGClipboardObservationsMatch(baseline[@"observation"], before);
        if (mode != SGBranchCheckInstall && !sameBaseline) {
            [self finish:SGL(@"The copied item could not be confirmed. Repeat the original check before trying this loading order.")];
            return;
        }
        self->_startingObservation = before;
        // Timing checks must leave the first pasteboard lookup to the SDK.
        self->_startingChangeCount = sameBaseline ? [baseline[@"count"] integerValue] : SGCheckGeneralClipboard().changeCount;
        if (mode == SGBranchCheckLaterLoad) {
            ++self->_reads;
            SGClipboardMatch manual = SGReadClipboard(YES);
            NSInteger count = SGCheckGeneralClipboard().changeCount;
            [self readObservation:^(NSDictionary *after) {
                if (manual != [baseline[@"marker"] integerValue] || count != self->_startingChangeCount ||
                    !SGClipboardObservationsMatch(before, after)) {
                    [self finish:SGL(@"The read before loading the SDK did not match the saved clipboard. No SDK request was made.")];
                    return;
                }
                self->_startingObservation = after;
                [self performBranchInstall:mode baseline:baseline];
            }];
        } else [self performBranchInstall:mode baseline:sameBaseline ? baseline : nil];
    }];
}

- (void)performBranchInstall:(SGBranchCheckMode)mode baseline:(NSDictionary *)baseline {
    Method generalGetter = class_getClassMethod(UIPasteboard.class, @selector(generalPasteboard));
    IMP generalObserver = NULL;
    UIPasteboard *(*originalGeneral)(id, SEL) = NULL;
    __block BOOL requestingInstall = NO;
    __block NSUInteger loadingRequests = 0, sdkBoardRequests = 0;
    // Both pinned releases obtain generalPasteboard for hasURLs, then again
    // for URL. Two singleton lookups correspond to one actual content read.
    // https://github.com/BranchMetrics/ios-branch-deep-linking-attribution/blob/1.45.0/Branch-SDK/BNCPasteboard.m#L29-L45
    // https://github.com/BranchMetrics/ios-branch-deep-linking-attribution/blob/1.40.2/Branch-SDK/BNCPasteboard.m#L29-L45
    if (mode != SGBranchCheckInstall) {
        if (!generalGetter || strcmp(method_getTypeEncoding(generalGetter), "@16@0:8")) {
            [self finish:SGL(@"The clipboard request count is unavailable. No SDK request was made.")];
            return;
        }
        originalGeneral = (void *)method_getImplementation(generalGetter);
        generalObserver = imp_implementationWithBlock(^UIPasteboard *(id receiver) {
            if (requestingInstall) ++sdkBoardRequests; else ++loadingRequests;
            return originalGeneral(receiver, @selector(generalPasteboard));
        });
        method_setImplementation(generalGetter, generalObserver);
    }

    __block NSUInteger reads = 0;
    __block SGClipboardMatch received = SGClipboardNoValue;
    SGBranchLocalInstall *local = [SGBranchLocalInstall new];
    NSBundle *framework = SGBranchFramework();
    @try {
        if (![framework loadAndReturnError:nil]) {
            [self finish:SGL(@"The Branch framework could not load on this device.")];
            return;
        }
        Class boardClass = [framework classNamed:@"BNCPasteboard"];
        Class requestClass = [framework classNamed:@"BranchInstallRequest"];
        Class branch = [framework classNamed:@"Branch"];
        SEL classify = NSSelectorFromString(@"isBranchLink:");
        Method predicate = class_getClassMethod(branch, classify);
        if (!predicate || ![boardClass respondsToSelector:@selector(sharedInstance)] ||
            ![requestClass instancesRespondToSelector:@selector(makeRequest:key:callback:)]) {
            [self finish:SGL(@"The Branch framework could not load on this device.")];
            return;
        }
        id<SGBranchInstallAPI> board = [(Class<SGBranchInstallAPI>)boardClass sharedInstance];
        id<SGBranchInstallAPI> request = [(id<SGBranchInstallAPI>)[requestClass alloc] initWithCallback:nil];
        BOOL previous = board.checkOnInstall;
        if (loadingRequests) {
            [self finish:SGL(@"The SDK obtained the clipboard while loading. Its first install read was not checked.")];
            return;
        }
        // In its pasteboard branch the SDK calls isBranchLink: immediately after the
        // actual URL getter, even for nil. The SDK can also use a stored link and skip
        // the clipboard; a value in the local install request alone cannot prove a read.
        BOOL (*original)(id, SEL, NSString *) = (void *)method_getImplementation(predicate);
        IMP observer = imp_implementationWithBlock(^BOOL(id receiver, NSString *value) {
            ++reads;
            received = SGMatchValue(value, YES);
            return original(receiver, classify, value);
        });
        [board setCheckOnInstall:YES];
        method_setImplementation(predicate, observer);
        @try {
            requestingInstall = YES;
            [request makeRequest:local key:@"key_test_reverie" callback:nil];
        } @finally {
            requestingInstall = NO;
            method_setImplementation(predicate, (IMP)original);
            imp_removeBlock(observer);
            [board setCheckOnInstall:previous];
        }
    } @finally {
        if (generalObserver) {
            method_setImplementation(generalGetter, (IMP)originalGeneral);
            imp_removeBlock(generalObserver);
        }
    }
    _reads += reads;
    if (mode != SGBranchCheckInstall) {
        _branchContext = [NSString stringWithFormat:SGL(@"%@\nSDK clipboard requests %lu, SDK content reads %lu"),
            SGL([self titleForBranchMode:mode]), (unsigned long)sdkBoardRequests, (unsigned long)reads];
        if (mode == SGBranchCheckLaterLoad)
            _branchContext = [_branchContext stringByAppendingFormat:@"\n%@", SGL(@"The read before loading the SDK matched the prepared link.")];
    }
    NSInteger count = SGCheckGeneralClipboard().changeCount;
    [self readObservation:^(NSDictionary *after) {
        if (mode != SGBranchCheckInstall && !SGClipboardObservationsMatch(self->_startingObservation, after)) {
            [self finish:SGL(@"The copied item could not be confirmed. Repeat the original check before trying this loading order.")];
        } else if (count != self->_startingChangeCount) {
            [self finish:SGL(@"The clipboard changed during this read. Repeat the check with the test item.")];
        } else if (local.deliveries != 1 || reads > 1) {
            [self finish:SGL(@"The SDK did not complete one local install request.")];
        } else if (!reads) {
            [self finish:SGL(@"The SDK skipped the clipboard. There is no read to compare this time.")];
        } else if (mode != SGBranchCheckInstall && (loadingRequests || sdkBoardRequests != 2)) {
            [self finish:SGL(@"The SDK did not make the expected two clipboard requests. The loading order was not confirmed.")];
        } else if (received == SGClipboardNoValue) {
            NSString *result = local.match == SGClipboardNoValue
                ? SGL(@"The SDK received no clipboard URL. The local install request contained no link.")
                : SGL(@"The SDK received no clipboard URL. The local install request still contained a link.");
            [self completeContentResult:result match:SGClipboardNoValue count:count observation:after];
        } else if ((received != SGClipboardExternalValue && received != SGClipboardOwnValue) ||
                   (baseline && received != [baseline[@"marker"] integerValue]) || local.match != received) {
            [self completeContentResult:SGL(@"The SDK read a URL. The local install request did not match the prepared test link.")
                match:SGClipboardUnrecognizedValue count:count observation:after];
        } else {
            [self completeContentResult:SGL(@"The local SDK install request contained the prepared test link.")
                match:received count:count observation:after];
        }
    }];
}

- (void)finishContentResult:(NSString *)result match:(SGClipboardMatch)match {
    NSInteger count = SGCheckGeneralClipboard().changeCount;
    [self readObservation:^(NSDictionary *observation) {
        [self completeContentResult:result match:match count:count observation:observation];
    }];
}

- (void)completeContentResult:(NSString *)result match:(SGClipboardMatch)match count:(NSInteger)count observation:(NSDictionary *)observation {
    NSString *path = SGClipboardComparisonPath(_links, NO);
    NSString *boot = SGClipboardBootIdentifier();
    NSDictionary *saved = path ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
    BOOL knownMarker = match == SGClipboardExternalValue || match == SGClipboardOwnValue;
    BOOL sameBootAndCount = boot && [saved[@"boot"] isEqual:boot] && [saved[@"count"] isEqual:@(count)];
    BOOL observationAvailable = SGClipboardObservationValid(observation);
    BOOL differentMarker = knownMarker && ![saved[@"marker"] isEqual:@(match)];
    BOOL sameBoard = sameBootAndCount && !differentMarker &&
        SGClipboardObservationsMatch(saved[@"observation"], observation);
    // A missing Presenter reply leaves the saved baseline unconfirmed.
    if (saved && boot && (!sameBootAndCount || differentMarker || (observationAvailable && !sameBoard)))
        [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    // The menu and the keyboard can both deliver paste:. Store the observed action.
    NSString *method = _contentReadMethod ?: (_contentAction == SGClipboardSystemPaste ? @"systemPaste" : [self titleForAction:_contentAction]);
    NSArray *methods = sameBoard ? saved[@"methods"] : nil;
    NSString *comparison;
    if (!SGClipboardUsesChangeNotifications() || !SGClipboardObservationValid(_startingObservation) ||
        !observationAvailable || ![_startingObservation[@"instance"] isEqual:observation[@"instance"]]) {
        comparison = SGL(@"A comparison across app launches is unavailable on this device.");
    } else if (count != _startingChangeCount || !SGClipboardObservationsMatch(_startingObservation, observation)) {
        comparison = SGL(@"The clipboard changed during this read. Repeat the check with the test item.");
    } else if (!boot || !path) {
        comparison = SGL(@"A comparison across app launches is unavailable on this device.");
    } else if (knownMarker && !SGCheckDetectsReverie()) {
        NSArray *updated = [methods containsObject:method] ? methods : [(methods ?: @[]) arrayByAddingObject:method];
        NSDictionary *record = @{@"boot": boot, @"count": @(count), @"marker": @(match), @"methods": updated,
            @"observation": observation};
        comparison = [record writeToFile:path atomically:YES]
            ? SGL(@"Saved this match for comparison after you reopen the app.")
            : SGL(@"This match could not be saved for comparison.");
    } else if ([methods containsObject:method]) {
        NSString *marker = SGTestMarker(_links, [saved[@"marker"] integerValue] == SGClipboardExternalValue);
        comparison = [NSString stringWithFormat:SGL(@"This action previously matched %@ with no Reverie components detected. Both readings used the same copied item."), marker];
    } else if (knownMarker) {
        comparison = SGL(@"Reverie is still loaded. No original comparison was saved for this action.");
    } else {
        comparison = SGL(@"No match with Reverie unloaded has been saved for this clipboard and action.");
    }
    [self finish:[NSString stringWithFormat:@"%@\n%@", result, comparison]];
}

- (void)finishMatch:(SGClipboardMatch)match {
    NSString *result;
    switch (match) {
        case SGClipboardExternalValue:
        case SGClipboardOwnValue:
            result = [NSString stringWithFormat:SGL(_links ? @"Matched the test link %@." : @"Matched the test text %@."),
                      SGTestMarker(_links, match == SGClipboardExternalValue)];
            break;
        case SGClipboardUnrecognizedValue:
            result = SGL(_links ? @"A link was returned but did not match either test." : @"Text was returned but did not match either test.");
            break;
        case SGClipboardNoValue:
            result = SGL(_links ? @"No link was returned. The read did not report a reason." : @"No text was returned. The read did not report a reason.");
            break;
    }
    [self finishContentResult:result match:match];
}

- (void)pasteMenuDidHide:(NSNotification *)notification {
    NSUInteger generation = _pasteMenuGeneration;
    if (!generation || generation != _generation) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_generation != generation || UIMenuController.sharedMenuController.menuVisible) return;
        self->_pasteMenuGeneration = 0;
        if (self->_waiting) return;
        self->_startingObservation = nil;
        // UIKit reports menu visibility separately from the paste action.
        // A later paste: still records the actual read and its result.
        self->_result = SGL(@"The Paste menu closed.");
        [self.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:0 inSection:2]]
                              withRowAnimation:UITableViewRowAnimationNone];
    });
}

- (void)paste:(id)sender {
    if (_waiting) return;
    BOOL prepared = _pasteMenuGeneration && _pasteMenuGeneration == _generation && _contentAction == SGClipboardSystemPaste;
    if (!prepared) {
        [self beginAction:@"System paste"];
        _contentAction = SGClipboardSystemPaste;
        _startingChangeCount = SGCheckGeneralClipboard().changeCount;
    } else _lastAction = SGL(@"System paste");
    _waiting = YES;
    // Keep the actual read in UIKit's paste action, including keyboard Paste.
    ++_reads;
    [self finishMatch:SGReadClipboard(_links)];
}

- (void)checkAvailableType {
    UIPasteboard *board = SGCheckGeneralClipboard();
    BOOL available = _links ? board.hasURLs : board.hasStrings;
    NSString *result = _links
        ? SGL(available ? @"A link type is available." : @"No link type was reported.")
        : SGL(available ? @"A text type is available." : @"No text type was reported.");
    NSInteger count = board.changeCount;
    [self readObservation:^(NSDictionary *observation) {
        NSString *path = SGClipboardComparisonPath(self->_links, YES);
        NSString *boot = SGClipboardBootIdentifier();
        NSString *comparison;
        if (!SGClipboardUsesChangeNotifications() || !SGClipboardObservationValid(self->_startingObservation) ||
            !SGClipboardObservationValid(observation) || ![self->_startingObservation[@"instance"] isEqual:observation[@"instance"]]) {
            comparison = SGL(@"A comparison across app launches is unavailable on this device.");
        } else if (count != self->_startingChangeCount || !SGClipboardObservationsMatch(self->_startingObservation, observation)) {
            comparison = SGL(@"The clipboard changed during this read. Repeat the check with the test item.");
        } else if (!boot || !path) {
            comparison = SGL(@"A comparison across app launches is unavailable on this device.");
        } else if (!SGCheckDetectsReverie()) {
            NSDictionary *record = @{@"boot": boot, @"count": @(count), @"available": @(available), @"observation": observation};
            comparison = [record writeToFile:path atomically:YES]
                ? SGL(@"Saved this type result for comparison after you reopen the app.")
                : SGL(@"This type result could not be saved for comparison.");
        } else {
            NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:path];
            if ([saved[@"boot"] isEqual:boot] && [saved[@"count"] isEqual:@(count)] &&
                SGClipboardObservationsMatch(saved[@"observation"], observation) && [saved[@"available"] isKindOfClass:NSNumber.class]) {
                comparison = SGL([saved[@"available"] boolValue]
                    ? @"With Reverie unloaded, this type was available for the same copied item."
                    : @"With Reverie unloaded, this type was unavailable for the same copied item.");
            } else comparison = SGL(@"To establish a comparison, copy the test item with Reverie unloaded and check its type.");
        }
        [self finish:[NSString stringWithFormat:@"%@\n%@", result, comparison]];
    }];
}

- (void)readAsync:(SGClipboardAction)action {
    _waiting = YES;
    _result = SGL(@"Waiting for a result…");
    NSUInteger generation = _generation;
    BOOL links = _links;
    __weak typeof(self) weakSelf = self;
    if (action == SGClipboardReadWorker) {
        ++_reads;
        [self.tableView reloadData];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            SGClipboardMatch match = SGReadClipboard(links);
            dispatch_async(dispatch_get_main_queue(), ^{
                SGClipboardCheckController *owner = weakSelf;
                if (owner && owner->_generation == generation && owner->_waiting) [owner finishMatch:match];
            });
        });
        return;
    }
    Class objectClass = links ? NSURL.class : NSString.class;
    NSItemProvider *provider = nil;
    for (NSItemProvider *item in SGCheckGeneralClipboard().itemProviders) {
        if ([item canLoadObjectOfClass:objectClass]) {
            provider = item;
            break;
        }
    }
    if (!provider) {
        [self finishContentResult:SGL(links ? @"No link provider was available." : @"No text provider was available.") match:SGClipboardNoValue];
        return;
    }
    ++_reads;
    [self.tableView reloadData];
    _load = [provider loadObjectOfClass:objectClass completionHandler:^(id<NSItemProviderReading> object, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGClipboardCheckController *owner = weakSelf;
            if (!owner || owner->_generation != generation) return;
            ++owner->_callbacks;
            if (!owner->_waiting) {
                [owner.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:0 inSection:2]]
                                       withRowAnimation:UITableViewRowAnimationNone];
            } else if (error) {
                [owner finishContentResult:[NSString stringWithFormat:SGL(links ? @"Link loading failed (%@, %ld)." : @"Text loading failed (%@, %ld)."),
                                            error.domain, (long)error.code] match:SGClipboardNoValue];
            } else {
                NSString *value = links ? ((NSURL *)object).absoluteString : (NSString *)object;
                [owner finishMatch:SGMatchValue(value, links)];
            }
        });
    }];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path {
    [tableView deselectRowAtIndexPath:path animated:YES];
    if (path.section == 2 && path.row == 1) {
        ++_generation;
        [self cancelObservation];
        [_load cancel];
        [self finish:SGL(@"Stopped waiting. No result was used.")];
        return;
    }
    if (_waiting || path.section == 2) return;
    if (path.section == 0) {
        if (path.row == 1) {
            [self beginAction:_links ? @"Copy test link" : @"Copy test text"];
            NSString *marker = SGTestMarker(_links, NO);
            NSDictionary *item = _links ? @{@"public.url": [NSURL URLWithString:marker]} : @{@"public.utf8-plain-text": marker};
            [SGCheckGeneralClipboard() setItems:@[item] options:@{UIPasteboardOptionLocalOnly: @YES}];
            [self finish:SGL(_links ? @"Copied this app’s test link. Choose a reading action." : @"Copied this app’s test text. Choose a reading action.")];
        }
        return;
    }
    SGClipboardAction action = [self actionAtRow:path.row];
    if (action == SGClipboardReadBranchInstall) {
        [self chooseBranchCheckAtRow:path];
        return;
    }
    [self beginAction:[self titleForAction:action]];
    switch (action) {
        case SGClipboardReadBranchInstall:
            break;
        case SGClipboardReadMain: {
            [self beginContentRead:action perform:^{
                ++self->_reads;
                [self finishMatch:SGReadClipboard(self->_links)];
            }];
            break;
        }
        case SGClipboardReadWorker:
        case SGClipboardReadProvider: {
            [self beginContentRead:action perform:^{ [self readAsync:action]; }];
            break;
        }
        case SGClipboardSystemPaste: {
            [self beginContentRead:action perform:^{
                self->_waiting = NO;
                self->_result = SGL(@"Choose Paste in the menu. Dismissing it leaves the clipboard unread.");
                [tableView reloadData];
                if (!self.isFirstResponder && ![self becomeFirstResponder]) {
                    [self finish:SGL(@"The Paste menu is unavailable.")];
                    return;
                }
                UIMenuController *menu = UIMenuController.sharedMenuController;
                [menu setTargetRect:[tableView rectForRowAtIndexPath:path] inView:tableView];
                self->_pasteMenuGeneration = self->_generation;
                [menu setMenuVisible:YES animated:YES];
            }];
            break;
        }
        case SGClipboardReadOnReturn:
            _returnStep = SGClipboardAwaitingBackground;
            _waiting = YES;
            _result = SGL(@"Switch to another app and return. Keep the test item on the clipboard. This app will read once when it becomes active.");
            [tableView reloadData];
            [tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:2] atScrollPosition:UITableViewScrollPositionNone animated:NO];
            break;
        case SGClipboardHasType: {
            [self beginContentRead:action perform:^{ [self checkAvailableType]; }];
            break;
        }
    }
}
@end
