#import "SGPrivacyCheckController.h"
#import <NetworkExtension/NetworkExtension.h>
#import <Photos/Photos.h>
#import <WebKit/WebKit.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <string.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif

static NSString *SGL(NSString *value) { return NSLocalizedString(value, nil); }
static NSString * const SGCheckPhotoIdentifiersKey = @"reverie.check.photoIdentifiers";
static BOOL SGCreatingCheckPhotos;

// Only the last two values are passed to PhotoKit as access levels.
typedef NS_ENUM(NSInteger, SGCheckPhotoPermission) {
    SGCheckPhotoLegacy = 0,
    SGCheckPhotoAddOnly = 1,
    SGCheckPhotoReadWrite = 2,
};

enum { SGCheckPhotoLimited = 4 };
enum { SGCheckPhotoPickerRow = 6, SGCheckPhotoForgetRow };

typedef id (*SGCheckPhotoPickerInit)(id __attribute__((ns_consumed)), SEL, id) __attribute__((ns_returns_retained));

typedef NS_ENUM(NSUInteger, SGPrivacyCheckKind) {
    SGPrivacyCheckPhotos,
    SGPrivacyCheckLinkProbe,
    SGPrivacyCheckLinkOpen,
    SGPrivacyCheckWebLink,
    SGPrivacyCheckVPN,
    SGPrivacyCheckDevice,
    SGPrivacyCheckRegion,
    SGPrivacyCheckInstallation,
};

static Class SGCheckPhotosLibrary(void) {
    Class library = NSClassFromString(@"PHPhotoLibrary");
    if (!library && dlopen("/System/Library/Frameworks/Photos.framework/Photos", RTLD_LAZY | RTLD_LOCAL))
        library = NSClassFromString(@"PHPhotoLibrary");
    return library;
}

static Class SGCheckPhotoPickerClass(void) {
    Class picker = NSClassFromString(@"PHPickerViewController");
    if (!picker && dlopen("/System/Library/Frameworks/PhotosUI.framework/PhotosUI", RTLD_LAZY | RTLD_LOCAL))
        picker = NSClassFromString(@"PHPickerViewController");
    if (![picker instancesRespondToSelector:sel_registerName("initWithConfiguration:")] ||
        ![picker instancesRespondToSelector:sel_registerName("setDelegate:")] ||
        ![NSClassFromString(@"PHPickerConfiguration") instancesRespondToSelector:sel_registerName("setFilter:")] ||
        ![NSClassFromString(@"PHPickerFilter") respondsToSelector:sel_registerName("imagesFilter")] ||
        ![NSClassFromString(@"PHPickerResult") instancesRespondToSelector:sel_registerName("itemProvider")])
        return Nil;
    // The named protocol need not be registered for the delegate callback to work.
    Protocol *delegate = objc_getProtocol("PHPickerViewControllerDelegate");
    if (delegate) class_addProtocol(SGPrivacyCheckController.class, delegate);
    return picker;
}

static Class SGCheckVPNManager(void) {
    Class manager = NSClassFromString(@"NEVPNManager");
    if (!manager && dlopen("/System/Library/Frameworks/NetworkExtension.framework/NetworkExtension", RTLD_LAZY | RTLD_LOCAL))
        manager = NSClassFromString(@"NEVPNManager");
    return manager;
}

static PHAuthorizationStatus SGCheckLegacyPhotoAuthorization(Class library) {
    return ((PHAuthorizationStatus (*)(id, SEL))objc_msgSend)(library, @selector(authorizationStatus));
}

static PHAuthorizationStatus SGCheckPhotoAuthorization(Class library, SGCheckPhotoPermission level) {
    SEL selector = sel_registerName("authorizationStatusForAccessLevel:");
    if ([library respondsToSelector:selector])
        return ((PHAuthorizationStatus (*)(id, SEL, NSInteger))objc_msgSend)(library, selector, level);
    return SGCheckLegacyPhotoAuthorization(library);
}

static NSString *SGCheckPhotoStatus(NSInteger status, SGCheckPhotoPermission level) {
    switch (status) {
        case PHAuthorizationStatusNotDetermined: return SGL(@"Not requested");
        case PHAuthorizationStatusRestricted: return SGL(@"Restricted");
        case PHAuthorizationStatusDenied: return SGL(@"Denied");
        case PHAuthorizationStatusAuthorized:
            if (level == SGCheckPhotoLegacy)
                return SGL(@"Allowed (the older method does not distinguish full from limited access)");
            return SGL(level == SGCheckPhotoAddOnly ? @"Allowed" : @"Full access");
        case SGCheckPhotoLimited: return SGL(@"Limited access");
    }
    return [NSString stringWithFormat:SGL(@"Unknown status (%ld)"), (long)status];
}

static NSString *SGCheckVPNStatus(NEVPNStatus status) {
    switch (status) {
        case NEVPNStatusInvalid: return SGL(@"No VPN configuration for this app");
        case NEVPNStatusDisconnected: return SGL(@"Disconnected");
        case NEVPNStatusConnecting: return SGL(@"Connecting");
        case NEVPNStatusConnected: return SGL(@"Connected");
        case NEVPNStatusReasserting: return SGL(@"Reconnecting");
        case NEVPNStatusDisconnecting: return SGL(@"Disconnecting");
    }
    return [NSString stringWithFormat:SGL(@"Unknown status (%ld)"), (long)status];
}

static UIImage *SGCheckPhoto(BOOL second) {
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(240, 180)];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [(second ? UIColor.blueColor : UIColor.redColor) setFill];
        [context fillRect:CGRectMake(0, 0, 240, 180)];
        NSString *text = second ? @"B" : @"A";
        NSDictionary *attributes = @{NSFontAttributeName: [UIFont boldSystemFontOfSize:96],
                                     NSForegroundColorAttributeName: UIColor.whiteColor};
        CGSize size = [text sizeWithAttributes:attributes];
        [text drawAtPoint:CGPointMake((240 - size.width) / 2, (180 - size.height) / 2) withAttributes:attributes];
    }];
}

@interface SGWebLinkCheckController : UIViewController <WKNavigationDelegate>
- (instancetype)initWithURL:(NSURL *)url;
@end

@implementation SGWebLinkCheckController {
    NSURL *_url;
}

- (instancetype)initWithURL:(NSURL *)url {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _url = url;
        self.title = SGL(@"Web link");
    }
    return self;
}

- (void)loadView {
    WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
    configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    WKWebView *webView = [[WKWebView alloc] initWithFrame:CGRectZero configuration:configuration];
    webView.navigationDelegate = self;
    self.view = webView;

    NSString *address = [_url.absoluteString stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    address = [address stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
    address = [address stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
    NSString *html = [NSString stringWithFormat:@"<!doctype html><meta name='viewport' content='width=device-width,initial-scale=1'>"
        "<meta name='color-scheme' content='light dark'>"
        "<style>body{margin:16px;font:-apple-system-body}a{display:block;padding:12px 0;overflow-wrap:break-word}</style>"
        "<a href=\"%@\">%@</a>", address, address];
    [webView loadHTMLString:html baseURL:[NSURL URLWithString:@"https://link-check.reverie.invalid/"]];
}

// Leave link decisions to WebKit so taps take the same route as links in other apps.
- (void)webView:(WKWebView *)webView didStartProvisionalNavigation:(WKNavigation *)navigation {
    self.navigationItem.prompt = nil;
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    if ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled) return;
    self.navigationItem.prompt = SGL(@"The webpage could not load.");
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    [self webView:webView didFailProvisionalNavigation:navigation withError:error];
}
@end

@interface SGPrivacyCheckController () <UIAdaptivePresentationControllerDelegate>
@end

@implementation SGPrivacyCheckController {
    SGPrivacyCheckKind _kind;
    NSString *_note;
    NSString *_link;
    NSDictionary<NSString *, NSString *> *_readings;
    id _savedInstallationState;
    NSDate *_previousVPNDate;
    NSUInteger _linkRequest;
    BOOL _hasReadVPNDate;
    Class _photoLibrary;
    Class _photoPickerClass;
    UIViewController *_photoPicker;
    NSProgress *_pickedImageLoad;
    BOOL _busy;
}

+ (NSArray<NSDictionary *> *)examples {
    return @[
        @{@"id": @"privacy-clipboard", @"title": @"Clipboard",
          @"note": @"Compare an automatic read with Paste in the system menu using test text or a link."},
        @{@"id": @"privacy-photos", @"kind": @(SGPrivacyCheckPhotos), @"title": @"Photo library",
          @"note": @"Compare permission reports and check which of two dedicated test photos this app can read."},
        @{@"id": @"privacy-link-probe", @"kind": @(SGPrivacyCheckLinkProbe), @"title": @"Links — check availability",
          @"note": @"Check whether the system says this link can be opened. The check does not open it."},
        @{@"id": @"privacy-link-open", @"kind": @(SGPrivacyCheckLinkOpen), @"title": @"Links — try to open",
          @"note": @"Try opening a link. This can leave Reverie Check. Return here to see the reported result."},
        @{@"id": @"privacy-web-link", @"kind": @(SGPrivacyCheckWebLink), @"title": @"Links — from a webpage",
          @"note": @"Enter a web address and tap it on the next page. A link can stay in the browser or open another app."},
        @{@"id": @"privacy-installation", @"kind": @(SGPrivacyCheckInstallation), @"title": @"Can apps see Reverie Check?",
          @"note": @"Turn protection off and read values to establish the original results. Then compare with protection on and Reverie Check hidden. App lists show only counts and whether they include this app."},
        @{@"id": @"privacy-vpn", @"kind": @(SGPrivacyCheckVPN), @"title": @"VPN status",
          @"note": @"Read the VPN status and connection time available through this app’s Network Extension connection."},
        @{@"id": @"privacy-device", @"kind": @(SGPrivacyCheckDevice), @"title": @"Device details",
          @"note": @"Read the device name, model, system information, and vendor identifier reported to this app."},
        @{@"id": @"privacy-region", @"kind": @(SGPrivacyCheckRegion), @"title": @"Language and region",
          @"note": @"Read the preferred languages, locale, time zone, and calendar reported to this app."},
    ];
}

- (instancetype)initWithExample:(NSDictionary *)example {
    if ((self = [super initWithStyle:UITableViewStyleGrouped])) {
        _kind = [example[@"kind"] unsignedIntegerValue];
        self.title = SGL(example[@"title"]);
        _note = SGL(example[@"note"]);
        _link = _kind == SGPrivacyCheckWebLink ? @"" : @"shortcuts://";
        _readings = _kind == SGPrivacyCheckWebLink ? @{} : @{@"Status": SGL(@"Ready")};
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 48;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    if (_kind == SGPrivacyCheckPhotos) {
        _photoLibrary = SGCheckPhotosLibrary();
        _photoPickerClass = SGCheckPhotoPickerClass();
    }
}

- (void)dealloc {
    [_pickedImageLoad cancel];
}

- (BOOL)isLinkCheck {
    return _kind == SGPrivacyCheckLinkProbe || _kind == SGPrivacyCheckLinkOpen || _kind == SGPrivacyCheckWebLink;
}

- (void)showReadings:(NSDictionary<NSString *, NSString *> *)values {
    _readings = [values copy];
    [self.tableView reloadData];
}

- (NSArray<NSString *> *)actions {
    switch (_kind) {
        case SGPrivacyCheckPhotos:
            return @[@"View permission", @"Request read and write access", @"Request add-only access",
                     @"Request access using older method", @"Create check photos", @"Read check photos",
                     @"Open system photo picker", @"Forget photo pair…"];
        case SGPrivacyCheckLinkProbe: return @[@"Check link"];
        case SGPrivacyCheckLinkOpen: return @[@"Open link", @"Try older opening method"];
        case SGPrivacyCheckWebLink: return @[@"Show link on a webpage"];
        case SGPrivacyCheckInstallation:
            return @[@"Read values", @"Read app enumeration", @"Stop app enumeration after first item"];
        default: return @[@"Read values"];
    }
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return _kind == SGPrivacyCheckWebLink && !_readings.count ? 1 : 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? self.actions.count + (self.isLinkCheck ? 1 : 0) : _readings.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 1) return _kind == SGPrivacyCheckWebLink ? nil : SGL(@"Readings");
    return SGL(self.isLinkCheck ? @"Link address" : @"Actions");
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 1) return nil;
    switch (_kind) {
        case SGPrivacyCheckPhotos:
            if (!_photoLibrary) return SGL(@"Photo library unavailable");
            if (![_photoLibrary respondsToSelector:sel_registerName("authorizationStatusForAccessLevel:")] ||
                ![_photoLibrary respondsToSelector:sel_registerName("requestAuthorizationForAccessLevel:handler:")])
                return SGL(@"Use the older permission request to create and read the check photos. Limited access is unavailable with this method. Delete both check photos from Photos when finished.");
            return SGL(@"Create red A and blue B with add-only access. In Settings, choose limited read access and select only red A. Check that A is returned and B is missing before enabling protection. You can delete both check photos from Photos when finished.");
        case SGPrivacyCheckLinkProbe:
            return SGL(@"With Shortcuts installed, first check shortcuts:// with Reverie protection off. Then compare the same link with protection on.");
        case SGPrivacyCheckLinkOpen:
            return _note;
        case SGPrivacyCheckVPN:
            return SGL(@"This reads the connection visible to this app. It does not list system-wide VPNs or change any connection.");
        case SGPrivacyCheckInstallation:
            return [_note stringByAppendingFormat:@"\n\n%@", SGL(@"Each enumeration runs once. Read the full enumeration, then request stop after the first callback and compare the counts. Receiving no callbacks does not confirm stopping.")];
        default: return _note;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    cell.textLabel.adjustsFontForContentSizeCategory = YES;
    cell.detailTextLabel.adjustsFontForContentSizeCategory = YES;
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.numberOfLines = 0;
    if (indexPath.section == 1) {
        NSString *key = [_readings.allKeys sortedArrayUsingSelector:@selector(localizedStandardCompare:)][indexPath.row];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.textLabel.text = SGL(key);
        cell.detailTextLabel.text = _readings[key];
    } else if (self.isLinkCheck && indexPath.row == 0) {
        UITextField *input = [UITextField new];
        input.translatesAutoresizingMaskIntoConstraints = NO;
        input.text = _link;
        if (_kind == SGPrivacyCheckWebLink) input.placeholder = @"https://";
        input.accessibilityLabel = SGL(@"Link address");
        input.keyboardType = UIKeyboardTypeURL;
        input.autocapitalizationType = UITextAutocapitalizationTypeNone;
        input.autocorrectionType = UITextAutocorrectionTypeNo;
        input.clearButtonMode = UITextFieldViewModeWhileEditing;
        input.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        input.adjustsFontForContentSizeCategory = YES;
        [input addTarget:self action:@selector(linkChanged:) forControlEvents:UIControlEventEditingChanged];
        [cell.contentView addSubview:input];
        UILayoutGuide *layout = cell.contentView.layoutMarginsGuide;
        [NSLayoutConstraint activateConstraints:@[
            [input.leadingAnchor constraintEqualToAnchor:layout.leadingAnchor],
            [input.trailingAnchor constraintEqualToAnchor:layout.trailingAnchor],
            [input.topAnchor constraintEqualToAnchor:layout.topAnchor],
            [input.bottomAnchor constraintEqualToAnchor:layout.bottomAnchor],
            [cell.contentView.heightAnchor constraintGreaterThanOrEqualToConstant:44.0],
        ]];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        cell.textLabel.text = SGL(self.actions[indexPath.row - (self.isLinkCheck ? 1 : 0)]);
        BOOL available = [self isActionAvailableAtRow:indexPath.row];
        if (available) {
            cell.textLabel.textColor = self.view.tintColor;
            if (_kind == SGPrivacyCheckPhotos && indexPath.row == SGCheckPhotoPickerRow)
                cell.detailTextLabel.text = SGL(@"Choose one photo without granting library access. Only the result is shown.");
        } else {
            cell.detailTextLabel.text = SGL(@"Reading method unavailable");
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
        }
        cell.textLabel.enabled = available && !_busy;
        cell.userInteractionEnabled = available && !_busy;
        cell.accessibilityTraits |= UIAccessibilityTraitButton;
    }
    return cell;
}

- (BOOL)isActionAvailableAtRow:(NSInteger)row {
    if (_kind != SGPrivacyCheckPhotos || row == 0 || row == SGCheckPhotoForgetRow) return YES;
    if (row == SGCheckPhotoPickerRow) return _photoPickerClass != Nil;
    if (row == 1 || row == 2) return [_photoLibrary respondsToSelector:sel_registerName("requestAuthorizationForAccessLevel:handler:")];
    return _photoLibrary != Nil;
}

- (void)linkChanged:(UITextField *)input { _link = [input.text copy]; }

- (void)prepareWebLink {
    [self.view endEditing:YES];
    NSString *value = [_link stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSURL *url = [NSURL URLWithString:value];
    NSString *scheme = url.scheme.lowercaseString;
    if (!url.host.length || !([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"])) {
        [self showReadings:@{@"Status": SGL(@"Enter a complete web address.")}];
        return;
    }
    [self showReadings:@{}];
    [self.navigationController pushViewController:[[SGWebLinkCheckController alloc] initWithURL:url] animated:YES];
}

- (void)readLinkUsingOlderMethod:(BOOL)older {
    [self.view endEditing:YES];
    NSString *value = [_link stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSURL *url = [NSURL URLWithString:value];
    if (!url.scheme.length) {
        [self showReadings:@{@"Status": SGL(@"Enter a complete link address.")}];
        return;
    }
    UIApplication *application = UIApplication.sharedApplication;
    if (_kind == SGPrivacyCheckLinkProbe) {
        BOOL canOpen = [application canOpenURL:url];
        NSMutableDictionary *readings = [@{@"Checked link": value, @"Can open": SGL(canOpen ? @"Yes" : @"No")} mutableCopy];
        NSArray<NSString *> *declaredSchemes = [NSBundle.mainBundle objectForInfoDictionaryKey:@"LSApplicationQueriesSchemes"];
        if (!canOpen && ![declaredSchemes containsObject:url.scheme.lowercaseString])
            readings[@"Status"] = SGL(@"iOS may reject checks for this link type even when protection is off.");
        [self showReadings:readings];
        return;
    }
    NSUInteger request = ++_linkRequest;
    if (older) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        BOOL opened = [application openURL:url];
#pragma clang diagnostic pop
        [self showReadings:@{@"Requested link": value, @"Open result": SGL(opened ? @"Opened" : @"Did not open")}];
        return;
    }
    _busy = YES;
    [self showReadings:@{@"Requested link": value, @"Open result": SGL(@"Waiting for a result…")}];
    __weak typeof(self) weakSelf = self;
    __block BOOL returned = NO;
    __block NSUInteger replies = 0;
    __block BOOL allRepliesOnMain = YES;
    __block BOOL replyDuringCall = NO;
    [application openURL:url options:@{} completionHandler:^(BOOL opened) {
        BOOL onMain = NSThread.isMainThread;
        BOOL duringCall = onMain && !returned;
        dispatch_async(dispatch_get_main_queue(), ^{
            SGPrivacyCheckController *controller = weakSelf;
            if (!controller || controller->_linkRequest != request) return;
            allRepliesOnMain = allRepliesOnMain && onMain;
            replyDuringCall = replyDuringCall || duringCall;
            controller->_busy = NO;
            [controller showReadings:@{@"Requested link": value, @"Open result": SGL(opened ? @"Opened" : @"Did not open"),
                @"Replies received": @(++replies).stringValue,
                @"All replies on the main thread": SGL(allRepliesOnMain ? @"Yes" : @"No"),
                @"Reply during the call": SGL(replyDuringCall ? @"Yes" : (allRepliesOnMain ? @"No" : @"Unknown"))}];
        });
    }];
    returned = YES;
}

static BOOL SGCheckCanSend(id receiver, SEL selector, const char *encoding) {
    Method method = class_getInstanceMethod(object_getClass(receiver), selector);
    return method && !strcmp(method_getTypeEncoding(method), encoding);
}

static BOOL SGCheckCoreServicesMethod(id receiver, SEL selector, const char *encoding) {
    Class cls = object_getClass(receiver);
    const char *path = cls ? class_getImageName(cls) : NULL;
    if (!path || strcmp(path, "/System/Library/Frameworks/CoreServices.framework/CoreServices") ||
        !SGCheckCanSend(receiver, selector, encoding)) return NO;
    const void *implementation = (const void *)class_getMethodImplementation(cls, selector);
#if __has_feature(ptrauth_calls)
    implementation = ptrauth_strip(implementation, ptrauth_key_function_pointer);
#endif
    Dl_info image = {0};
    return dladdr(implementation, &image) && image.dli_fname && !strcmp(image.dli_fname, path);
}

static NSString *SGCheckAppRecordIdentifier(id entry, Class proxyClass) {
    SEL getter = @selector(bundleIdentifier);
    if (!proxyClass || ![entry isKindOfClass:proxyClass] || !SGCheckCanSend(entry, getter, "@16@0:8")) return nil;
    id identifier = ((id (*)(id, SEL))objc_msgSend)(entry, getter);
    return [identifier isKindOfClass:NSString.class] && [identifier length] ? identifier : nil;
}

static NSString *SGCheckAppListSummary(id result, Class proxyClass, NSString *identifier) {
    if (!result) return SGL(@"No app list returned");
    if (![result isKindOfClass:NSArray.class]) return SGL(@"Returned value is not an app list");
    NSArray *entries = result;
    NSUInteger unreadable = 0;
    BOOL containsApp = NO;
    for (id entry in entries) {
        NSString *entryIdentifier = SGCheckAppRecordIdentifier(entry, proxyClass);
        if (!entryIdentifier) unreadable++;
        else if ([entryIdentifier isEqualToString:identifier]) containsApp = YES;
    }
    NSString *membership = SGL(containsApp ? @"Yes" : (unreadable ? @"Unknown" : @"No"));
    return [NSString stringWithFormat:SGL(@"Items: %1$lu\nIncludes this app: %2$@\nUnreadable app records: %3$lu"),
        (unsigned long)entries.count, membership, (unsigned long)unreadable];
}

static NSString *SGCheckAppEnumerationSummary(id workspace, Class proxyClass, NSString *identifier, BOOL stopAfterFirst) {
    SEL selector = sel_registerName("enumerateBundlesOfType:legacySPI:block:");
    Method method = class_getInstanceMethod(object_getClass(workspace), selector);
    if (!method) return SGL(@"Reading method unavailable");
    if (strcmp(method_getTypeEncoding(method), "v36@0:8Q16B24@?28"))
        return SGL(@"Reading method signature does not match");
    __block NSUInteger callbacks = 0, unreadable = 0, callbacksAfterStop = 0;
    __block BOOL containsApp = NO, requestedStop = NO;
    typedef void (^SGCheckAppProxyHandler)(id, BOOL *);
    SGCheckAppProxyHandler handler = ^(id entry, BOOL *stop) {
        if (requestedStop) ++callbacksAfterStop;
        ++callbacks;
        // Write the native pointer only in the first actual callback. Neither
        // an empty enumeration nor a missing pointer can confirm stopping.
        if (stopAfterFirst && callbacks == 1 && stop) {
            *stop = YES;
            requestedStop = YES;
        }
        NSString *entryIdentifier = SGCheckAppRecordIdentifier(entry, proxyClass);
        if (!entryIdentifier) ++unreadable;
        else if ([entryIdentifier isEqualToString:identifier]) containsApp = YES;
    };
    ((void (*)(id, SEL, uint64_t, BOOL, SGCheckAppProxyHandler))objc_msgSend)(workspace, selector, 1, YES, handler);
    NSString *membership = SGL(containsApp ? @"Yes" : (unreadable ? @"Unknown" : @"No"));
    NSString *summary = [NSString stringWithFormat:SGL(@"Callbacks: %1$lu\nIncludes this app: %2$@\nUnreadable app records: %3$lu"),
        (unsigned long)callbacks, membership, (unsigned long)unreadable];
    if (stopAfterFirst) {
        summary = [summary stringByAppendingFormat:@"\n%@", [NSString stringWithFormat:
            SGL(@"Stop requested on first callback: %1$@\nCallbacks after stop request: %2$lu"),
            SGL(requestedStop ? @"Yes" : @"No"), (unsigned long)callbacksAfterStop]];
        if (callbacks && !requestedStop)
            summary = [summary stringByAppendingFormat:@"\n%@", SGL(@"The first callback did not provide a stop pointer.")];
    }
    if (!callbacks)
        summary = [summary stringByAppendingFormat:@"\n%@", SGL(@"No app callbacks were received. There is no enumeration result to compare.")];
    return summary;
}

- (void)readAppEnumerationStoppingAfterFirst:(BOOL)stopAfterFirst {
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    SEL selector = sel_registerName("defaultWorkspace");
    id workspace = nil;
    if (SGCheckCanSend(workspaceClass, selector, "@16@0:8"))
        workspace = ((id (*)(id, SEL))objc_msgSend)(workspaceClass, selector);
    NSString *summary = SGL(@"Reading method unavailable");
    if ([workspace isKindOfClass:workspaceClass])
        summary = SGCheckAppEnumerationSummary(workspace, NSClassFromString(@"LSApplicationProxy"),
            NSBundle.mainBundle.bundleIdentifier, stopAfterFirst);
    NSMutableDictionary *values = [_readings mutableCopy];
    [values removeObjectForKey:@"Status"];
    values[stopAfterFirst ? @"App enumeration stop check" : @"App enumeration"] = summary;
    [self showReadings:values];
}

- (void)readInstallation {
    NSString *identifier = NSBundle.mainBundle.bundleIdentifier;
    NSString *direct = SGL(@"Reading method unavailable");
    NSString *record = direct;
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    SEL workspaceSelector = sel_registerName("defaultWorkspace");
    SEL query = sel_registerName("applicationIsInstalled:");
    id workspace = nil;
    if (SGCheckCanSend(workspaceClass, workspaceSelector, "@16@0:8")) {
        workspace = ((id (*)(id, SEL))objc_msgSend)(workspaceClass, workspaceSelector);
        if (SGCheckCanSend(workspace, query, "B24@0:8@16")) {
            BOOL installed = ((BOOL (*)(id, SEL, id))objc_msgSend)(workspace, query, identifier);
            direct = SGL(installed ? @"Reported installed" : @"Not reported as installed");
        }
    }
    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    SEL lookup = sel_registerName("applicationProxyForIdentifier:");
    SEL flag = sel_registerName("isInstalled");
    id proxy = nil;
    if (SGCheckCanSend(proxyClass, lookup, "@24@0:8@16")) {
        proxy = ((id (*)(id, SEL, id))objc_msgSend)(proxyClass, lookup, identifier);
        if (!proxy) record = SGL(@"No app record returned");
        else if (SGCheckCanSend(proxy, flag, "B16@0:8")) {
            BOOL installed = ((BOOL (*)(id, SEL))objc_msgSend)(proxy, flag);
            record = SGL(installed ? @"Reported installed" : @"Not reported as installed");
        }
    }
    NSString *stateReceived = SGL(@"The app state interface could not be confirmed.");
    NSString *stateMatches = SGL(@"Not checked"), *stateInstalled = stateMatches;
    SEL appState = sel_registerName("appState");
    if ([proxy isKindOfClass:proxyClass] && SGCheckCoreServicesMethod(proxy, appState, "@16@0:8")) {
        id state = ((id (*)(id, SEL))objc_msgSend)(proxy, appState);
        Class stateClass = NSClassFromString(@"_LSApplicationState");
        const char *statePath = stateClass ? class_getImageName(stateClass) : NULL;
        if (!state) stateReceived = SGL(@"No app state returned");
        else if (object_getClass(state) != stateClass || !statePath ||
                 strcmp(statePath, "/System/Library/Frameworks/CoreServices.framework/CoreServices"))
            stateReceived = SGL(@"Unexpected app state object");
        else {
            stateReceived = SGL(@"Yes");
            BOOL matchesApp = NO;
            if (SGCheckCoreServicesMethod(state, @selector(bundleIdentifier), "@16@0:8")) {
                id stateIdentifier = ((id (*)(id, SEL))objc_msgSend)(state, @selector(bundleIdentifier));
                if ([stateIdentifier isKindOfClass:NSString.class] && [stateIdentifier length]) {
                    matchesApp = [stateIdentifier isEqualToString:identifier];
                    stateMatches = SGL(matchesApp ? @"Yes" : @"No");
                } else stateMatches = SGL(@"Unknown");
            } else stateMatches = SGL(@"Reading method unavailable");
            if (SGCheckCanSend(state, flag, "B16@0:8")) {
                if (!_savedInstallationState && matchesApp) _savedInstallationState = state;
                // Use current dispatch so the protection wrapper remains observable.
                BOOL installed = ((BOOL (*)(id, SEL))objc_msgSend)(state, flag);
                stateInstalled = SGL(installed ? @"Reported installed" : @"Not reported as installed");
            } else stateInstalled = SGL(@"Reading method unavailable");
        }
    }
    NSString *savedStateInstalled = SGL(@"Not checked");
    if (_savedInstallationState) {
        if (SGCheckCanSend(_savedInstallationState, flag, "B16@0:8")) {
            BOOL installed = ((BOOL (*)(id, SEL))objc_msgSend)(_savedInstallationState, flag);
            savedStateInstalled = SGL(installed ? @"Reported installed" : @"Not reported as installed");
        } else savedStateInstalled = SGL(@"Reading method unavailable");
    }
    NSString *allApps = SGL(@"Reading method unavailable"), *typedApps = allApps;
    if ([workspace isKindOfClass:workspaceClass]) {
        SEL all = sel_registerName("allInstalledApplications");
        Method allMethod = class_getInstanceMethod(object_getClass(workspace), all);
        if (allMethod) {
            if (strcmp(method_getTypeEncoding(allMethod), "@16@0:8"))
                allApps = SGL(@"Reading method signature does not match");
            else {
                id result = ((id (*)(id, SEL))objc_msgSend)(workspace, all);
                allApps = SGCheckAppListSummary(result, proxyClass, identifier);
            }
        }
        SEL typed = sel_registerName("legacyApplicationProxiesListWithType:");
        Method typedMethod = class_getInstanceMethod(object_getClass(workspace), typed);
        if (typedMethod) {
            if (strcmp(method_getTypeEncoding(typedMethod), "@24@0:8Q16"))
                typedApps = SGL(@"Reading method signature does not match");
            else {
                id result = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(workspace, typed, 1);
                typedApps = SGCheckAppListSummary(result, proxyClass, identifier);
            }
        }
    }
    [self showReadings:@{@"Direct lookup": direct, @"App record": record,
        @"App state returned": stateReceived, @"App state matches this app": stateMatches, @"App state installation flag": stateInstalled,
        @"Saved installation flag": savedStateInstalled,
        @"Installed app list": allApps, @"Typed app list": typedApps}];
}

- (void)readVPN {
    Class managerClass = SGCheckVPNManager();
    NEVPNManager *manager = [managerClass sharedManager];
    NEVPNConnection *connection = manager.connection;
    if (!connection) {
        [self showReadings:@{@"Status": SGL(@"No VPN connection was returned.")}];
        return;
    }
    NEVPNStatus status = connection.status;
    NSDate *date = connection.connectedDate;
    NSString *dateString = date ? [NSDateFormatter localizedStringFromDate:date dateStyle:NSDateFormatterMediumStyle
                                                                timeStyle:NSDateFormatterMediumStyle] : SGL(@"No value");
    BOOL sameDate = date == _previousVPNDate || (_previousVPNDate && [date isEqualToDate:_previousVPNDate]);
    NSString *comparison = SGL(!_hasReadVPNDate ? @"First reading" : (sameDate ? @"Unchanged" : @"Changed"));
    _previousVPNDate = date;
    _hasReadVPNDate = YES;
    [self showReadings:@{@"Connection status": SGCheckVPNStatus(status), @"Connected since": dateString,
                         @"Connection time since previous read": comparison}];
}

- (void)readDevice {
    UIDevice *device = UIDevice.currentDevice;
    [self showReadings:@{@"Device name": device.name ?: SGL(@"No value"),
                         @"Device model": device.model ?: SGL(@"No value"),
                         @"Localized model": device.localizedModel ?: SGL(@"No value"),
                         @"System name": device.systemName ?: SGL(@"No value"),
                         @"System version": device.systemVersion ?: SGL(@"No value"),
                         @"Vendor identifier": device.identifierForVendor.UUIDString ?: SGL(@"No value"),
                         @"Interface type": @(device.userInterfaceIdiom).stringValue,
                         @"Multitasking supported": SGL(device.multitaskingSupported ? @"Yes" : @"No")}];
}

- (void)readRegion {
    [self showReadings:@{@"Locale": NSLocale.currentLocale.localeIdentifier,
                         @"Automatically updated locale": NSLocale.autoupdatingCurrentLocale.localeIdentifier,
                         @"System locale": NSLocale.systemLocale.localeIdentifier,
                         @"Preferred languages": [NSLocale.preferredLanguages componentsJoinedByString:@", "],
                         @"System time zone": NSTimeZone.systemTimeZone.name,
                         @"Default time zone": NSTimeZone.defaultTimeZone.name,
                         @"Local time zone": NSTimeZone.localTimeZone.name,
                         @"Calendar": NSCalendar.currentCalendar.calendarIdentifier,
                         @"Automatically updated calendar": NSCalendar.autoupdatingCurrentCalendar.calendarIdentifier}];
}

- (NSMutableDictionary<NSString *, NSString *> *)photoPermissionReadings:(Class)library {
    if (!library) return [@{@"Status": SGL(@"Photo library unavailable")} mutableCopy];
    NSMutableDictionary *readings = [@{@"Older permission report": SGCheckPhotoStatus(SGCheckLegacyPhotoAuthorization(library), SGCheckPhotoLegacy)} mutableCopy];
    if ([library respondsToSelector:sel_registerName("authorizationStatusForAccessLevel:")]) {
        readings[@"Read and write access"] = SGCheckPhotoStatus(SGCheckPhotoAuthorization(library, SGCheckPhotoReadWrite), SGCheckPhotoReadWrite);
        readings[@"Add-only access"] = SGCheckPhotoStatus(SGCheckPhotoAuthorization(library, SGCheckPhotoAddOnly), SGCheckPhotoAddOnly);
    } else {
        readings[@"Read and write access"] = SGL(@"Reading method unavailable");
        readings[@"Add-only access"] = SGL(@"Reading method unavailable");
    }
    return readings;
}

- (void)requestPhotoPermission:(SGCheckPhotoPermission)level library:(Class)library {
    SEL selector = sel_registerName("requestAuthorizationForAccessLevel:handler:");
    _busy = YES;
    [self showReadings:@{@"Status": SGL(@"Waiting for a result…")}];
    __weak typeof(self) weakSelf = self;
    void (^reply)(PHAuthorizationStatus) = ^(PHAuthorizationStatus status) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf finishPhotoPermission:status library:library level:level];
        });
    };
    if (level == SGCheckPhotoLegacy) [library requestAuthorization:reply];
    else ((void (*)(id, SEL, NSInteger, void (^)(PHAuthorizationStatus)))objc_msgSend)(library, selector, level, reply);
}

- (void)finishPhotoPermission:(PHAuthorizationStatus)status library:(Class)library level:(SGCheckPhotoPermission)level {
    _busy = NO;
    NSMutableDictionary *readings = [self photoPermissionReadings:library];
    readings[@"Permission request result"] = SGCheckPhotoStatus(status, level);
    [self showReadings:readings];
}

- (void)createCheckPhotos:(Class)library {
    if (SGCreatingCheckPhotos) {
        [self showReadings:@{@"Status": SGL(@"Creating check photos…")}];
        return;
    }
    if ([NSUserDefaults.standardUserDefaults arrayForKey:SGCheckPhotoIdentifiersKey].count == 2) {
        [self showReadings:@{@"Status": SGL(@"This check still remembers a photo pair. After deleting both check photos in Photos, choose Forget photo pair.")}];
        return;
    }
    PHAuthorizationStatus readStatus = SGCheckPhotoAuthorization(library, SGCheckPhotoReadWrite);
    PHAuthorizationStatus addStatus = SGCheckPhotoAuthorization(library, SGCheckPhotoAddOnly);
    if (readStatus != PHAuthorizationStatusAuthorized && readStatus != SGCheckPhotoLimited &&
        addStatus != PHAuthorizationStatusAuthorized) {
        [self showReadings:@{@"Status": SGL(@"Grant photo access before creating check photos.")}];
        return;
    }
    _busy = YES;
    SGCreatingCheckPhotos = YES;
    [self showReadings:@{@"Status": SGL(@"Creating check photos…")}];
    UIImage *photoA = SGCheckPhoto(NO);
    UIImage *photoB = SGCheckPhoto(YES);
    Class changeRequest = NSClassFromString(@"PHAssetChangeRequest");
    __block NSString *identifierA, *identifierB;
    __weak typeof(self) weakSelf = self;
    [[library sharedPhotoLibrary] performChanges:^{
        PHAssetChangeRequest *requestA = [changeRequest creationRequestForAssetFromImage:photoA];
        PHAssetChangeRequest *requestB = [changeRequest creationRequestForAssetFromImage:photoB];
        identifierA = requestA.placeholderForCreatedAsset.localIdentifier;
        identifierB = requestB.placeholderForCreatedAsset.localIdentifier;
    } completionHandler:^(BOOL success, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            BOOL savedPair = success && identifierA.length && identifierB.length;
            if (savedPair) [NSUserDefaults.standardUserDefaults setObject:@[identifierA, identifierB] forKey:SGCheckPhotoIdentifiersKey];
            SGCreatingCheckPhotos = NO;
            [weakSelf finishCheckPhotos:savedPair error:error];
        });
    }];
}

- (void)finishCheckPhotos:(BOOL)savedPair error:(NSError *)error {
    _busy = NO;
    NSString *result = savedPair ? SGL(@"The red A and blue B photos are in your library.") :
        (error.localizedDescription ?: SGL(@"The photo pair could not be saved."));
    [self showReadings:@{@"Status": result}];
}

- (void)readCheckPhotos:(Class)library {
    NSMutableDictionary *readings = [self photoPermissionReadings:library];
    NSArray<NSString *> *identifiers = [NSUserDefaults.standardUserDefaults arrayForKey:SGCheckPhotoIdentifiersKey];
    PHAuthorizationStatus status = SGCheckPhotoAuthorization(library, SGCheckPhotoReadWrite);
    if (identifiers.count != 2 || (status != PHAuthorizationStatusAuthorized && status != SGCheckPhotoLimited)) {
        readings[@"Status"] = SGL(identifiers.count != 2 ? @"Create the check photos first." : @"Grant read access before looking up check photos.");
        [self showReadings:readings];
        return;
    }
    _busy = YES;
    [self showReadings:@{@"Status": SGL(@"Reading check photos…")}];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        Class assetClass = NSClassFromString(@"PHAsset");
        Class managerClass = NSClassFromString(@"PHImageManager");
        PHImageManager *manager = ((PHImageManager *(*)(id, SEL))objc_msgSend)(managerClass, @selector(defaultManager));
        PHImageRequestOptions *options = [NSClassFromString(@"PHImageRequestOptions") new];
        options.synchronous = YES;
        options.networkAccessAllowed = NO;
        for (NSUInteger i = 0; i < identifiers.count; i++) {
            PHFetchResult<PHAsset *> *assets = [assetClass fetchAssetsWithLocalIdentifiers:@[identifiers[i]] options:nil];
            PHAsset *asset = assets.firstObject;
            __block BOOL receivedImage = NO;
            if (asset) {
                [manager requestImageForAsset:asset targetSize:CGSizeMake(120, 90)
                                  contentMode:PHImageContentModeAspectFit options:options
                                resultHandler:^(UIImage *image, NSDictionary *info) {
                    if (image) receivedImage = YES;
                }];
            }
            NSString *status = !asset ? @"Not returned" : (receivedImage ? @"Image received" : @"Asset found, image unavailable");
            readings[i == 0 ? @"Red check photo A" : @"Blue check photo B"] = SGL(status);
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf finishReadCheckPhotos:readings]; });
    });
}

- (void)finishReadCheckPhotos:(NSDictionary *)readings {
    _busy = NO;
    [self showReadings:readings];
}

- (void)openSystemPhotoPicker {
    // The default configuration allows one selection and returns no asset identifier.
    id configuration = [NSClassFromString(@"PHPickerConfiguration") new];
    id filter = ((id (*)(id, SEL))objc_msgSend)(NSClassFromString(@"PHPickerFilter"), sel_registerName("imagesFilter"));
    ((void (*)(id, SEL, id))objc_msgSend)(configuration, sel_registerName("setFilter:"), filter);
    SGCheckPhotoPickerInit initialize = (SGCheckPhotoPickerInit)objc_msgSend;
    UIViewController *picker = initialize([_photoPickerClass alloc], sel_registerName("initWithConfiguration:"), configuration);
    ((void (*)(id, SEL, id))objc_msgSend)(picker, sel_registerName("setDelegate:"), self);
    _photoPicker = picker;
    _busy = YES;
    [self showReadings:@{@"Status": SGL(@"Waiting for a result…")}];
    [self presentViewController:picker animated:YES completion:nil];
    picker.presentationController.delegate = self;
}

- (void)finishPhotoPickerWithSelection:(BOOL)selected imageReceived:(BOOL)received {
    _photoPicker = nil;
    _pickedImageLoad = nil;
    _busy = NO;
    [self showReadings:selected ?
        @{@"Photo selection": SGL(@"Photo selected"), @"Image delivery": SGL(received ? @"Image received" : @"No image received")} :
        @{@"Photo selection": SGL(@"No photo selected")}];
}

- (void)presentationControllerDidDismiss:(UIPresentationController *)presentationController {
    if (presentationController.presentedViewController == _photoPicker)
        [self finishPhotoPickerWithSelection:NO imageReceived:NO];
}

- (void)picker:(UIViewController *)picker didFinishPicking:(NSArray *)results {
    if (picker != _photoPicker) return;
    _photoPicker = nil;
    [picker dismissViewControllerAnimated:YES completion:nil];
    id result = results.firstObject;
    if (!result) {
        [self finishPhotoPickerWithSelection:NO imageReceived:NO];
        return;
    }
    NSItemProvider *provider = ((id (*)(id, SEL))objc_msgSend)(result, sel_registerName("itemProvider"));
    if (![provider canLoadObjectOfClass:UIImage.class]) {
        [self finishPhotoPickerWithSelection:YES imageReceived:NO];
        return;
    }

    [self showReadings:@{@"Photo selection": SGL(@"Photo selected"), @"Image delivery": SGL(@"Waiting for a result…")}];
    __weak typeof(self) weakSelf = self;
    _pickedImageLoad = [provider loadObjectOfClass:UIImage.class completionHandler:^(id<NSItemProviderReading> object, NSError *error) {
        BOOL received = !error && [object isKindOfClass:UIImage.class];
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf finishPhotoPickerWithSelection:YES imageReceived:received];
        });
    }];
}

- (void)forgetCheckPhotos {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (![defaults arrayForKey:SGCheckPhotoIdentifiersKey].count) {
        [self showReadings:@{@"Status": SGL(@"There is no saved photo pair.")}];
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:SGL(@"Forget check photo pair?")
        message:SGL(@"Use this after deleting the red A and blue B check photos in Photos. Forgetting the pair only clears this check’s record. Any remaining photos stay in your library.")
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:SGL(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:SGL(@"Forget pair") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [defaults removeObjectForKey:SGCheckPhotoIdentifiersKey];
        [weakSelf showReadings:@{@"Status": SGL(@"Photo pair forgotten. Choose Create check photos to start again.")}];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != 0 || _busy || ![self isActionAvailableAtRow:indexPath.row]) return;
    if (_kind == SGPrivacyCheckWebLink) {
        if (indexPath.row == 1) [self prepareWebLink];
    } else if (self.isLinkCheck) {
        if (indexPath.row > 0) [self readLinkUsingOlderMethod:indexPath.row == 2];
    } else if (_kind == SGPrivacyCheckPhotos) {
        Class library = _photoLibrary;
        switch (indexPath.row) {
            case 0: [self showReadings:[self photoPermissionReadings:library]]; break;
            case 1: [self requestPhotoPermission:SGCheckPhotoReadWrite library:library]; break;
            case 2: [self requestPhotoPermission:SGCheckPhotoAddOnly library:library]; break;
            case 3: [self requestPhotoPermission:SGCheckPhotoLegacy library:library]; break;
            case 4: [self createCheckPhotos:library]; break;
            case 5: [self readCheckPhotos:library]; break;
            case SGCheckPhotoPickerRow: [self openSystemPhotoPicker]; break;
            case SGCheckPhotoForgetRow: [self forgetCheckPhotos]; break;
        }
    } else if (_kind == SGPrivacyCheckInstallation) {
        if (indexPath.row == 0) [self readInstallation];
        else [self readAppEnumerationStoppingAfterFirst:indexPath.row == 2];
    } else if (_kind == SGPrivacyCheckVPN) {
        [self readVPN];
    } else if (_kind == SGPrivacyCheckDevice) {
        [self readDevice];
    } else if (_kind == SGPrivacyCheckRegion) {
        [self readRegion];
    }
}
@end
