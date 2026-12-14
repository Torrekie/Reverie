#import <UIKit/UIKit.h>
#import "SGCheckNavigation.h"
#import "SGPrivacyCheckController.h"
#import "SGClipboardCheckController.h"
#import "SGProbe.h"
#import "SGClipboardPromptClient.h"
#import "../Shared/SGClipboardCapability.h"
#import "../Shared/SGArtwork.h"
#import "../Shared/SGDreamSceneView.h"
#import <AVFoundation/AVFoundation.h>
#import <WebKit/WebKit.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>

static NSString *SGL(NSString *value) { return NSLocalizedString(value, nil); }

static NSString * const SGWebCheckPageURL = @"https://sensor-check.reverie.invalid/";

@interface SGWebSensorController : UIViewController <WKNavigationDelegate, WKUIDelegate>
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, strong) UILabel *errorLabel;
@end

@implementation SGWebSensorController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = SGL(@"Web page — location and motion");
    self.view.backgroundColor = UIColor.whiteColor;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(webCheckDidEnterBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [center addObserver:self selector:@selector(webCheckDidBecomeActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self openWebCheckIfVisible];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.navigationController.topViewController != self) [self stopWebCheck];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)webCheckDidEnterBackground:(NSNotification *)notification { [self stopWebCheck]; }
- (void)webCheckDidBecomeActive:(NSNotification *)notification { [self openWebCheckIfVisible]; }

- (void)openWebCheckIfVisible {
    if (self.webView || !self.viewIfLoaded.window || self.navigationController.topViewController != self) return;
    NSBundle *bundle = NSBundle.mainBundle;
    NSURL *resource = [bundle URLForResource:@"WebSensorCheck" withExtension:@"html"];
    NSString *html = resource ? [NSString stringWithContentsOfURL:resource encoding:NSUTF8StringEncoding error:NULL] : nil;
    if (!html) { [self showWebCheckError]; return; }
    [self.errorLabel removeFromSuperview];
    self.errorLabel = nil;
    WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
    configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    configuration.allowsInlineMediaPlayback = YES;
    configuration.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeAudio;
    NSString *language = [bundle.preferredLocalizations.firstObject isEqualToString:@"zh-Hans"] ? @"zh-Hans" : @"en";
    NSString *source = [NSString stringWithFormat:@"window.reverieLanguage = '%@';", language];
    WKUserScript *localize = [[WKUserScript alloc] initWithSource:source
        injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:YES];
    [configuration.userContentController addUserScript:localize];
    WKWebView *webView = [[WKWebView alloc] initWithFrame:CGRectZero configuration:configuration];
    webView.translatesAutoresizingMaskIntoConstraints = NO;
    webView.navigationDelegate = self;
    // Older WebKit builds require a UI delegate to present their motion permission alert.
    webView.UIDelegate = self;
    self.webView = webView;
    [self.view addSubview:webView];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [webView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [webView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [webView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [webView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
    ]];
    [webView loadHTMLString:html baseURL:[NSURL URLWithString:SGWebCheckPageURL]];
}

- (void)stopWebCheck {
    WKWebView *webView = self.webView;
    self.webView = nil;
    webView.navigationDelegate = nil;
    webView.UIDelegate = nil;
    [webView evaluateJavaScript:@"if (window.stopWebSensorChecks) window.stopWebSensorChecks();" completionHandler:nil];
    [webView stopLoading];
    [webView removeFromSuperview];
}

- (void)showWebCheckError {
    [self stopWebCheck];
    if (self.errorLabel) return;
    UILabel *label = [UILabel new];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.text = SGL(@"Could not open the web check. Reopen it to try again.");
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    label.adjustsFontForContentSizeCategory = YES;
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentCenter;
    [self.view addSubview:label];
    UILayoutGuide *layout = self.view.layoutMarginsGuide;
    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:layout.leadingAnchor],
        [label.trailingAnchor constraintEqualToAnchor:layout.trailingAnchor],
        [label.centerYAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.centerYAnchor],
    ]];
    self.errorLabel = label;
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)action
 decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    NSString *url = action.request.URL.absoluteString;
    BOOL localPage = webView == self.webView && action.targetFrame.isMainFrame &&
        ([url isEqualToString:SGWebCheckPageURL] || [url isEqualToString:@"about:blank"]);
    decisionHandler(localPage ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    if (webView == self.webView) [self showWebCheckError];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    if (webView == self.webView) [self showWebCheckError];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    if (webView == self.webView) [self showWebCheckError];
}
@end

@interface SGProbe (SGSavedSampleActions)
- (BOOL)supportsSavedSample;
- (BOOL)hasSavedSample;
- (void)readSavedSample;
- (void)pauseForSavedSample;
@end

typedef NS_OPTIONS(NSUInteger, SGReverieComponents) {
    SGReverieLoader = 1 << 0,
    SGReverieSensorSupport = 1 << 1,
};

static SGReverieComponents SGComponentForImage(const char *path) {
    if (!path) return 0;
    NSString *name = [NSString stringWithUTF8String:path].lastPathComponent;
    if ([name isEqual:@"Reverie.dylib"]) return SGReverieLoader;
    if ([name isEqual:@"ReverieSensors.dylib"]) return SGReverieSensorSupport;
    return 0;
}

BOOL SGCheckDetectsReverie(void) {
    if (dlsym(RTLD_DEFAULT, "SGCopyStatus")) return YES;
    for (uint32_t i = 0; i < _dyld_image_count(); i++)
        if (SGComponentForImage(_dyld_get_image_name(i))) return YES;
    return NO;
}

static NSDictionary *SGConnectionStatus(SGReverieComponents *loadedComponents) {
    CFDictionaryRef (*copyStatus)(void) = (CFDictionaryRef (*)(void))dlsym(RTLD_DEFAULT, "SGCopyStatus");
    void *loader = NULL;
    if (loadedComponents) *loadedComponents = 0;
    if (loadedComponents || !copyStatus) {
        for (uint32_t i = 0; i < _dyld_image_count(); i++) {
            const char *path = _dyld_get_image_name(i);
            SGReverieComponents component = SGComponentForImage(path);
            if (loadedComponents) *loadedComponents |= component;
            if (component == SGReverieLoader) {
                if (!copyStatus && !loader) {
                    loader = dlopen(path, RTLD_NOW | RTLD_NOLOAD);
                    if (loader) copyStatus = (CFDictionaryRef (*)(void))dlsym(loader, "SGCopyStatus");
                }
                if (!loadedComponents) break;
            }
        }
    }
    NSDictionary *status = copyStatus ? CFBridgingRelease(copyStatus()) : nil;
    if (loader) dlclose(loader);
    return status;
}

typedef NS_ENUM(NSUInteger, SGSettingsReport) {
    SGSettingsUnreported,
    SGSettingsCurrent,
    SGSettingsPrevious,
};

static SGSettingsReport SGConnectionSettingsReport(NSDictionary *status) {
    NSNumber *available = status[@"configurationAvailable"];
    if ([available isEqual:@NO] || (!status[@"enabled"] && ![status[@"effectiveModes"] count])) return SGSettingsUnreported;
    if (![status[@"configurationReceived"] isEqual:@NO]) return SGSettingsCurrent;
    // Older loaders always published a switch value, even before the first successful read.
    if ([available isEqual:@YES] || [status[@"initialConfigurationReceived"] isEqual:@YES] ||
        [status[@"enabled"] isEqual:@YES]) return SGSettingsPrevious;
    return SGSettingsUnreported;
}

static NSNumber *SGReportedProtection(NSDictionary *status) {
    NSNumber *enabled = status[@"enabled"];
    if (SGConnectionSettingsReport(status) == SGSettingsUnreported) return nil;
    return [enabled isKindOfClass:NSNumber.class] ? enabled : nil;
}

static SGProbeCameraMode SGObjectDetectionCameraMode(void) {
    SGReverieComponents components;
    NSDictionary *status = SGConnectionStatus(&components);
    if (!components && !status) return SGProbeCameraModeUninjected;
    if (![status[@"loaded"] isEqual:@YES] || !(components & SGReverieSensorSupport) ||
        ![status[@"sensorLoadState"] isEqual:@"completed"] || ![status[@"configurationReceived"] isEqual:@YES])
        return SGProbeCameraModeUnknown;
    NSString *mode = status[@"effectiveModes"][@"camera"];
    if ([mode isEqual:@"native"]) return SGProbeCameraModeOriginal;
    if ([mode isEqual:@"spoof"]) return SGProbeCameraModeBlank;
    return SGProbeCameraModeUnknown;
}

static NSString *SGConnectionReadingTitle(NSString *key, SGSettingsReport report) {
    if (report == SGSettingsUnreported) return SGL(@"Not reported");
    NSString *title = SGL(key);
    return report == SGSettingsPrevious ? [NSString stringWithFormat:SGL(@"Last read: %@"), title] : title;
}

NSString *SGCheckConnectionTitle(void) {
    SGReverieComponents components;
    NSDictionary *status = SGConnectionStatus(&components);
    if (![status[@"loaded"] boolValue])
        return SGL(components || status ? @"Not reported" : @"No injection detected");
    if (!(components & SGReverieSensorSupport) || ![status[@"sensorLoadState"] isEqual:@"completed"])
        return SGL(@"Not reported");

    SGSettingsReport report = SGConnectionSettingsReport(status);
    if (report == SGSettingsUnreported) return SGL(@"Not reported");
    NSDictionary *modes = status[@"effectiveModes"];
    BOOL usesOriginalReadings = modes.count > 0;
    for (NSString *module in modes) {
        NSString *mode = modes[module];
        if ([module isEqual:@"clipboard"]) {
            if ([mode isEqual:@"askOnFirstUse"] || [mode isEqual:@"askEveryTime"] || [mode isEqual:@"deny"])
                return SGConnectionReadingTitle(@"Protection configured", report);
            if ([mode isEqual:@"native"] || [mode isEqual:@"allow"]) continue;
            usesOriginalReadings = NO;
            continue;
        }
        if ([mode isEqual:@"spoof"] || [mode isEqual:@"unavailable"])
            return SGConnectionReadingTitle(@"Protection configured", report);
        if (![mode isEqual:@"native"]) usesOriginalReadings = NO;
    }
    return usesOriginalReadings ? SGConnectionReadingTitle(@"Original readings", report) : SGL(@"Not reported");
}

static NSString *SGConnectionModuleTitle(NSString *module) {
    NSString *title = @{@"battery": @"Battery", @"brightness": @"Screen brightness", @"thermal": @"Heat level", @"lowPower": @"Low Power Mode",
        @"proximity": @"Near and far", @"proximityLegacyCallback": @"Near and far — older events",
        @"orientation": @"Device position", @"motion": @"Motion and attitude", @"motionRead": @"Saved movement readings", @"fusionRead": @"Saved attitude readings",
        @"motionHistory": @"Recorded movement", @"headphoneMotion": @"Headphone movement", @"legacyAcceleration": @"Acceleration — older method",
        @"location": @"Location", @"locationRead": @"Saved location readings", @"headingRead": @"Saved compass readings", @"locationUpdates": @"Location update readings", @"mapLocation": @"Location — map",
        @"locationAuthorization": @"Location authorization changes",
        @"locationFloorRead": @"Saved floor", @"locationSourceRead": @"Saved location source",
        @"locationVisits": @"Location — visits", @"locationVisitRead": @"Saved visits",
        @"locationVisitStorage": @"Saved visit monitoring", @"locationRegions": @"Location — area monitoring",
        @"locationConditions": @"Area — condition monitoring",
        @"microphone": @"Sound — direct input", @"webMediaHost": @"Camera and sound — in-app web pages", @"camera": @"Camera",
        @"legacyWebContent": @"Motion — in-app web pages", @"webContentMedia": @"Camera and sound — in-app web pages",
        @"pedometer": @"Steps", @"pedometerRead": @"Saved step readings", @"altimeter": @"Height and air pressure", @"activity": @"Activity", @"activityRead": @"Saved activity readings",
        @"wifi": @"Current Wi-Fi", @"wifiFetch": @"Current Wi-Fi details", @"cellular": @"Cellular details",
        @"networkPath": @"Connection type",
        @"cellularNotifications": @"Cellular network changes", @"cellularDelegate": @"Data line changes",
        @"bluetooth": @"Bluetooth", @"captureAudio": @"Sound — capture session",
        @"capturePreview": @"Camera — live preview", @"capturePressure": @"Camera — operating status",
        @"systemCameraPicker": @"System camera — opening and cancellation", @"systemCameraPickerLive": @"System camera — while open",
        @"documentCamera": @"Camera — document scan", @"documentCameraPages": @"Saved scan pages",
        @"captureDepth": @"Camera — depth readings", @"captureDepthRead": @"Saved depth readings",
        @"captureMetadata": @"Camera detection", @"captureSynchronizer": @"Synchronized camera and sound", @"capturePhoto": @"Camera — one photo", @"captureStillBracket": @"Camera — exposure bracket (older method)", @"capturePhotoRead": @"Photo contents", @"arVisual": @"AR images",
        @"capturePhotoBacking": @"Saved photo details", @"arMicrophone": @"AR — microphone",
        @"microphoneEngine": @"Sound — audio engine", @"microphoneRecorder": @"Sound — recording", @"microphoneReplayKit": @"Sound — screen capture",
        @"microphoneReplayKitRecording": @"Sound — screen recording file",
        @"microphoneSpeechActivity": @"Sound — speech activity",
        @"cameraReplayKit": @"Camera — screen capture preview", @"cameraReplayKitRequests": @"Camera — screen recording and capture",
        @"microphoneReplayKitBroadcast": @"Sound — screen broadcast",
        @"microphoneAudioQueue": @"Sound — Audio Queue", @"microphoneAudioQueueTaps": @"Sound — Audio Queue processing tap",
        @"microphoneAudioQueueSilent": @"Sound — simulated input",
        @"pedometerEvents": @"Walking pauses", @"stepCounter": @"Steps — older interface",
        @"altimeterAbsolute": @"Height above sea level", @"altimeterAbsoluteRead": @"Saved altitude readings", @"research": @"Research readings",
        @"researchRecording": @"Research recording", @"loader": @"Reading support",
        @"clipboardAutomatic": @"Automatic clipboard reads", @"clipboard": @"Automatic clipboard reads", @"photos": @"Photo library", @"url": @"External links", @"urlProbe": @"Link availability", @"urlOpen": @"Link opening",
        @"urlWebAppLinks": @"Web links to apps", @"appList": @"App list",
        @"vpn": @"VPN status", @"deviceInfo": @"Device details", @"region": @"Language and region",
        @"microphoneScreenCaptureKit": @"Sound — newer screen capture"}[module];
    return SGL(title ?: @"Other reading methods");
}

static NSString *SGConnectionSettingReceived(id received) {
    if (![received isKindOfClass:NSNumber.class]) return SGL(@"Not reported");
    return SGL([received boolValue] ? @"Yes" : @"No");
}

static NSString *SGClipboardCapabilityTitle(id capability) {
    if ([capability isEqual:@"systemManaged"]) return SGL(@"Managed by the System");
    if ([capability isEqual:@"legacy"]) return SGL(@"No Paste Prompt");
    if ([capability isEqual:@"unconfirmed"]) return SGL(@"Not Confirmed");
    return SGL(@"Not reported");
}

static NSString *SGClipboardConfirmationEvidence(NSDictionary *facts) {
    if ([facts[@"systemPasteControl"] isEqual:@YES]) return SGL(@"Confirmed by System Paste Interface");
    if ([facts[@"confirmationFromSystemVersion"] isEqual:@YES]) return SGL(@"Inferred from Running System Version");
    return SGL(@"Not reported");
}

static NSDictionary *SGLocalClipboardRuntime(void) {
    SGClipboardRuntimeFacts facts = SGReadClipboardRuntimeFacts();
    NSString *capability = facts.capability == SGClipboardCapabilitySystemManaged ? @"systemManaged" :
        facts.capability == SGClipboardCapabilityLegacy ? @"legacy" : @"unconfirmed";
    return @{@"capability": capability, @"systemPasteControl": @(facts.systemPasteControl),
        @"confirmationFromSystemVersion": @(facts.confirmationFromSystemVersion),
        @"automaticReadBoundary": @(facts.automaticReadBoundary), @"changeNotifications": @(facts.changeNotifications),
        @"presenterProtocolBuilt": @(facts.presenterProtocolBuilt)};
}

static NSString *SGConnectionLinkRule(NSDictionary *rule, BOOL probing) {
    if (!rule) return SGL(@"Custom link rules");
    NSString *action = rule[probing ? @"probeDefaultAction" : @"defaultAction"];
    NSString *label = [action isEqual:@"allow"] ? @"Unlisted links allowed" :
        ([action isEqual:@"ask"] ? @"Ask for unlisted links" : @"Unlisted links blocked");
    NSMutableArray *lines = [NSMutableArray arrayWithObject:SGL(label)];
    if (!probing && [rule[@"askEveryTime"] boolValue]) [lines addObject:SGL(@"Ask before allowed openings")];
    NSNumber *allowed = rule[probing ? @"probeAllowedSchemeCount" : @"allowedSchemeCount"];
    NSNumber *blocked = rule[probing ? @"probeBlockedSchemeCount" : @"blockedSchemeCount"];
    if ([allowed unsignedIntegerValue]) [lines addObject:[NSString stringWithFormat:SGL(@"Allowed scheme count: %@"), allowed]];
    if ([blocked unsignedIntegerValue]) [lines addObject:[NSString stringWithFormat:SGL(@"Blocked scheme count: %@"), blocked]];
    return [lines componentsJoinedByString:@"\n"];
}

@interface SGConnectionDiagnosticController : UITableViewController
- (instancetype)initWithConnection:(NSDictionary *)connection module:(NSString *)module;
@end

@implementation SGConnectionDiagnosticController {
    NSDictionary *_connection;
    NSString *_module;
    NSArray<NSDictionary *> *_hooks;
}
- (instancetype)initWithConnection:(NSDictionary *)connection module:(NSString *)module {
    if ((self = [super initWithStyle:UITableViewStyleGrouped])) {
        self.title = SGL(@"Diagnostic information");
        _connection = [connection copy];
        _module = [module copy];
        if (!module) _hooks = connection[@"hooks"];
        else if ([module isEqual:@"capturePhoto"]) {
            NSMutableArray *hooks = [NSMutableArray array];
            for (NSDictionary *hook in connection[@"hooks"]) {
                if ([hook[@"entry"] isEqual:@"AVCapturePhotoOutput capturePhotoWithSettings:delegate:"]) [hooks addObject:hook];
            }
            _hooks = [hooks copy];
        }
    }
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 54;
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return _module && !_hooks ? 2 : 3; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return _module ? 2 : 20;
    if (section == 1) return _module ? MAX([_connection[@"modules"][_module][@"entries"] count], 1) : 1;
    return MAX(_hooks.count, 1);
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return SGL(@"Reported status");
    if (section == 1) return SGL(_module ? @"Reported details" : @"About this information");
    return SGL(_module ? @"Photo capture method" : @"Connected reading methods");
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section != 0) return nil;
    return SGL(_module ? @"Technical details reflect the last connection refresh. They do not confirm that a reading was changed." :
        @"Runtime details reflect the last refresh. The question connection result is from the last check in this app. Neither confirms that a clipboard read was protected.");
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    cell.textLabel.adjustsFontForContentSizeCategory = YES;
    cell.detailTextLabel.adjustsFontForContentSizeCategory = YES;
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.numberOfLines = 0;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    if (indexPath.section == 0) {
        NSArray *titles = _module ? @[@"Module identifier", @"Reported state"] : @[@"App identifier", @"Containing app identifier",
            @"First settings error domain", @"First settings error code", @"Settings error domain", @"Settings error code",
            @"Reading support load state", @"Startup selection reasons", @"Support information source",
            @"Clipboard permission handling", @"Paste Permission Evidence", @"System paste control detected", @"Recognized automatic read boundary",
            @"Clipboard change notification interface detected", @"Question support included", @"Last question connection check",
            @"Question connection return code", @"Clipboard comparison available", @"Change observer instance", @"Change observer sequence"];
        NSDictionary *clipboard = _connection[@"clipboardRuntime"];
        NSArray *values = _module ? @[_module, _connection[@"modules"][_module][@"state"] ?: SGL(@"Not reported")] :
            @[_connection[@"bundleID"] ?: SGL(@"Not reported"), _connection[@"containingApplicationID"] ?: SGL(@"Not reported"),
              _connection[@"initialConfigurationError"] ?: SGL(@"Not reported"), _connection[@"initialConfigurationErrorCode"] ?: SGL(@"Not reported"),
              _connection[@"configurationError"] ?: SGL(@"Not reported"),
              _connection[@"configurationErrorCode"] ?: SGL(@"Not reported"),
              _connection[@"sensorLoadState"] ?: SGL(@"Not reported"),
              [_connection[@"selectionReasons"] componentsJoinedByString:@"\n"] ?: SGL(@"Not reported"),
              _connection[@"clipboardRuntimeSource"] ?: SGL(@"Not reported"),
              SGClipboardCapabilityTitle(clipboard[@"capability"]),
              SGClipboardConfirmationEvidence(clipboard),
              SGConnectionSettingReceived(clipboard[@"systemPasteControl"]),
              SGConnectionSettingReceived(clipboard[@"automaticReadBoundary"]),
              SGConnectionSettingReceived(clipboard[@"changeNotifications"]),
              SGConnectionSettingReceived(clipboard[@"presenterProtocolBuilt"]),
              _connection[@"questionConnectionResult"] ?: SGL(@"Not checked"),
              _connection[@"questionConnectionStatus"] ?: SGL(_connection[@"questionConnectionResult"] ?
                  @"No return value was received" : @"Not checked"),
              SGConnectionSettingReceived(_connection[@"questionObservationAvailable"]),
              _connection[@"questionObservation"][@"instance"] ?: SGL(@"Not reported"),
              _connection[@"questionObservation"][@"epoch"] ?: SGL(@"Not reported")];
        cell.textLabel.text = SGL(titles[indexPath.row]);
        id value = values[indexPath.row];
        cell.detailTextLabel.text = [value isKindOfClass:NSString.class] && ![value length] ? SGL(@"None") : [value description];
    } else if (indexPath.section == 1) {
        if (_module) {
            NSArray *entries = _connection[@"modules"][_module][@"entries"];
            cell.textLabel.text = SGL(entries.count ? entries[indexPath.row] : @"No details were reported.");
        } else cell.textLabel.text = SGL(@"The list below contains the reading methods Reverie connected in this app. It is not a list of every method this app can use.");
    } else if (_hooks.count) {
        NSDictionary *hook = _hooks[indexPath.row];
        NSDictionary *library = hook[@"library"];
        NSMutableArray *details = [NSMutableArray array];
        if (hook[@"encoding"]) [details addObject:hook[@"encoding"]];
        for (NSString *key in @[@"image", @"version", @"uuid"]) if ([library[key] length]) [details addObject:library[key]];
        cell.textLabel.text = hook[@"entry"];
        cell.detailTextLabel.text = [details componentsJoinedByString:@"\n"];
    } else cell.textLabel.text = SGL(_module ? @"No matching photo capture method was reported as connected." : @"No connected reading methods were reported.");
    return cell;
}
@end

@interface SGConnectionController : UITableViewController
@end

@implementation SGConnectionController {
    NSDictionary *_connection;
    SGDreamSceneView *_protectionScene;
    SGReverieComponents _loadedComponents;
    NSArray<NSString *> *_modeIdentifiers;
    NSArray<NSString *> *_moduleIdentifiers;
    NSString *_questionConnectionResult;
    NSNumber *_questionConnectionStatus;
    NSDictionary *_questionObservation;
    NSNumber *_questionObservationAvailable;
    dispatch_block_t _questionConnectionCancel;
    NSUInteger _questionConnectionAttempt;
    NSDictionary *_clipboardRuntime;
    NSString *_clipboardRuntimeSource;
}
- (instancetype)init {
    if ((self = [super initWithStyle:UITableViewStyleGrouped])) {
        self.title = SGL(@"Connection");
        _modeIdentifiers = @[@"battery", @"brightness", @"thermal", @"lowPower", @"proximity", @"orientation", @"motion", @"motionHistory",
            @"location", @"microphone", @"camera", @"pedometer", @"altimeter", @"activity", @"wifi", @"cellular", @"networkPath", @"research",
            @"photos", @"urlProbe", @"urlOpen", @"appList", @"vpn", @"deviceInfo", @"region", @"clipboardAutomatic"];
    }
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 54;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh target:self action:@selector(refreshConnection)];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(connectionDidBecomeActive:)
                                               name:UIApplicationDidBecomeActiveNotification object:nil];
}
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self refreshConnection]; }
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    ++_questionConnectionAttempt;
    if (_questionConnectionCancel) {
        _questionConnectionCancel();
        _questionConnectionCancel = nil;
        _questionConnectionResult = SGL(@"The connection check was canceled.");
    }
}
- (void)dealloc { if (_questionConnectionCancel) _questionConnectionCancel(); }
- (void)connectionDidBecomeActive:(NSNotification *)notification {
    if (self.viewIfLoaded.window && self.navigationController.topViewController == self) [self refreshConnection];
}
- (void)refreshConnection {
    NSNumber *previousEnabled = SGReportedProtection(_connection);
    _connection = SGConnectionStatus(&_loadedComponents);
    NSDictionary *reportedClipboard = _connection[@"clipboardRuntime"];
    if ([reportedClipboard isKindOfClass:NSDictionary.class]) {
        _clipboardRuntime = [reportedClipboard copy];
        _clipboardRuntimeSource = SGL(@"Reported by Reverie");
    } else if (!SGCheckDetectsReverie()) {
        _clipboardRuntime = SGLocalClipboardRuntime();
        _clipboardRuntimeSource = SGL(@"Evaluated in This App");
    } else {
        _clipboardRuntime = nil;
        _clipboardRuntimeSource = SGL(@"Not reported");
    }
    NSNumber *enabled = SGReportedProtection(_connection);
    if (!enabled) {
        _protectionScene = nil;
    } else if (_protectionScene && ![enabled isEqual:previousEnabled]) {
        [_protectionScene setProtectionEnabled:enabled.boolValue animated:_protectionScene.window != nil && SGConnectionSettingsReport(_connection) == SGSettingsCurrent];
    }
    NSMutableArray *modules = [[[_connection[@"modules"] allKeys] sortedArrayUsingSelector:@selector(compare:)] mutableCopy];
    if ([modules containsObject:@"capturePhoto"]) {
        [modules removeObject:@"capturePhoto"];
        [modules insertObject:@"capturePhoto" atIndex:0];
    }
    _moduleIdentifiers = [modules copy];
    [self.tableView reloadData];
}
- (NSDictionary *)diagnosticConnection {
    NSMutableDictionary *report = _connection ? [_connection mutableCopy] : [NSMutableDictionary new];
    if (_clipboardRuntime) report[@"clipboardRuntime"] = _clipboardRuntime;
    report[@"clipboardRuntimeSource"] = _clipboardRuntimeSource;
    if (_questionConnectionResult) report[@"questionConnectionResult"] = _questionConnectionResult;
    if (_questionConnectionStatus) report[@"questionConnectionStatus"] = _questionConnectionStatus;
    if (_questionObservationAvailable) report[@"questionObservationAvailable"] = _questionObservationAvailable;
    if (_questionObservation) report[@"questionObservation"] = _questionObservation;
    return report;
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 3; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? 10 :
        (section == 1 ? _modeIdentifiers.count : MAX(_moduleIdentifiers.count, 1));
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 1) {
        SGSettingsReport report = SGConnectionSettingsReport(_connection);
        if (report == SGSettingsPrevious) return SGL(@"Last known reading choices");
        if (report == SGSettingsUnreported) return SGL(@"Reading choices");
    }
    return SGL(@[@"Connection", @"Current reading choices", @"Reading support"][section]);
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        if (![_connection[@"loaded"] boolValue]) return SGL(_loadedComponents ?
            @"Reverie components were detected. Their status is unavailable." :
            @"No protection connection was found in this app. Check your settings, then close and reopen the app.");
        NSString *loadState = _connection[@"sensorLoadState"];
        if (loadState && [@[@"pathUnavailable", @"libraryUnavailable", @"entryUnavailable"] containsObject:loadState]) return SGL(@"Reading support could not be loaded. Check that Reverie is installed correctly, then close and reopen this app.");
        if ([loadState isEqual:@"notSelected"]) return SGL(@"Reading support was not loaded for this app. Review its settings, then close and reopen it.");
        SGSettingsReport report = SGConnectionSettingsReport(_connection);
        if (report == SGSettingsPrevious) return SGL(@"The latest settings could not be read. This app is using its last known settings.");
        if (report == SGSettingsUnreported) return SGL(@"This app could not confirm its settings.");
        return nil;
    }
    if (section == 1 && SGConnectionSettingsReport(_connection) == SGSettingsUnreported) return nil;
    return SGL(section == 1 ? @"These choices apply to this app and leave system permissions unchanged. They do not mean every reading method is connected." :
        @"Some reading methods can remain unchanged even when a fixed choice is selected. Tap an item for diagnostic information. A connection does not confirm that a reading was changed.");
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    cell.textLabel.adjustsFontForContentSizeCategory = YES;
    cell.detailTextLabel.adjustsFontForContentSizeCategory = YES;
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.numberOfLines = 0;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    CGSize badgeSize = CGSizeMake(24, 24);
    if (indexPath.section == 0) {
        cell.textLabel.text = SGL(@[@"Connection", @"Loaded Reverie components", @"Settings read at startup", @"Settings received on last attempt",
            @"Protection switch", @"Reading support setup", @"Reading methods connected", @"Diagnostic information", @"Check question connection",
            @"Clipboard support"][indexPath.row]);
        switch (indexPath.row) {
            case 0: cell.detailTextLabel.text = SGL([_connection[@"loaded"] boolValue] ? @"Connected" : @"Not connected"); break;
            case 1:
                cell.detailTextLabel.text = SGL(@[@"Neither component detected", @"Loader only", @"Reading support only", @"Loader and reading support"][_loadedComponents]);
                break;
            case 2: cell.detailTextLabel.text = SGConnectionSettingReceived(_connection[@"initialConfigurationReceived"]); break;
            case 3: cell.detailTextLabel.text = SGConnectionSettingReceived(_connection[@"configurationReceived"]); break;
            case 4: {
                NSNumber *enabled = SGReportedProtection(_connection);
                cell.detailTextLabel.text = enabled ? SGConnectionReadingTitle(enabled.boolValue ? @"On" : @"Off", SGConnectionSettingsReport(_connection)) : SGL(@"Not reported");
                if (enabled) {
                    cell.imageView.image = SGArtworkImage(enabled.boolValue ? SGArtworkDreaming : SGArtworkResting, badgeSize);
                    if (!_protectionScene) {
                        _protectionScene = [[SGDreamSceneView alloc] initWithFrame:CGRectMake(0, 0, 82, 82)];
                        _protectionScene.sceneOptions = SGDreamScenePearlShell | SGDreamSceneByteCurrent;
                        [_protectionScene setProtectionEnabled:enabled.boolValue animated:NO];
                    }
                    cell.accessoryView = _protectionScene;
                    NSLayoutConstraint *minimumHeight = [cell.contentView.heightAnchor constraintGreaterThanOrEqualToConstant:94];
                    minimumHeight.priority = UILayoutPriorityRequired - 1;
                    minimumHeight.active = YES;
                }
                break;
            }
            case 5: {
                NSString *state = _connection[@"sensorLoadState"];
                NSString *title = state ? @{@"initializing": @"Preparing", @"notSelected": @"Not loaded",
                    @"pathUnavailable": @"Could not load", @"loadingLibrary": @"Preparing", @"libraryUnavailable": @"Could not load",
                    @"entryUnavailable": @"Could not load", @"installing": @"Preparing", @"completed": @"Checks finished"}[state] : nil;
                cell.detailTextLabel.text = SGL(title ?: @"Not reported");
                break;
            }
            case 6: cell.detailTextLabel.text = _connection[@"hooks"] ? [NSString stringWithFormat:@"%lu", (unsigned long)[_connection[@"hooks"] count]] : SGL(@"Not reported"); break;
            case 7:
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
            case 8:
                cell.textLabel.textColor = self.view.tintColor;
                cell.detailTextLabel.text = _questionConnectionResult ?: SGL(@"Checks the question service and whether copied items can be checked for changes. Clipboard contents are not read.");
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                cell.accessibilityTraits |= UIAccessibilityTraitButton;
                break;
            case 9: {
                NSString *scope = [_clipboardRuntime[@"automaticReadBoundary"] isEqual:@YES] ?
                    @"Recognized Reads Only" : @"Not Confirmed";
                NSString *questions = @"Not Confirmed";
                if ([_clipboardRuntime[@"capability"] isEqual:@"systemManaged"]) {
                    scope = questions = @"Managed by the System";
                } else if ([_clipboardRuntime[@"capability"] isEqual:@"legacy"] &&
                           [_clipboardRuntime[@"automaticReadBoundary"] isEqual:@YES]) {
                    if ([_clipboardRuntime[@"presenterProtocolBuilt"] isEqual:@YES]) {
                        if ([_clipboardRuntime[@"changeNotifications"] isEqual:@YES]) questions = @"Question support included";
                    } else questions = @"Not Available in This Edition";
                }
                cell.detailTextLabel.text = [NSString stringWithFormat:SGL(@"%1$@\n%2$@\n%3$@\nAutomatic reads: %4$@\nAsking: %5$@\nThese facts do not confirm a question connection."),
                    _clipboardRuntimeSource, SGClipboardCapabilityTitle(_clipboardRuntime[@"capability"]),
                    SGClipboardConfirmationEvidence(_clipboardRuntime), SGL(scope), SGL(questions)];
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
                break;
            }
        }
    } else if (indexPath.section == 1) {
        NSString *module = _modeIdentifiers[indexPath.row];
        if ([module isEqual:@"clipboardAutomatic"] && _connection[@"effectiveModes"][@"clipboard"])
            module = @"clipboard";
        BOOL link = [module isEqual:@"urlProbe"] || [module isEqual:@"urlOpen"];
        NSString *mode = SGConnectionSettingsReport(_connection) == SGSettingsUnreported ? nil : _connection[@"effectiveModes"][link ? @"url" : module];
        NSDictionary *details = _connection[@"effectiveRuleDetails"];
        NSString *title = @"Not reported";
        if (mode && [module isEqual:@"clipboard"]) {
            title = @{@"native": @"Use System Behavior", @"allow": @"Allow", @"askOnFirstUse": @"Ask Once per App Run",
                      @"askEveryTime": @"Ask Every Time", @"deny": @"Deny"}[mode] ?: @"Not reported";
        } else if ([mode isEqual:@"native"]) {
            title = [module isEqual:@"appList"] ? @"System app list" : @"Original readings";
        } else if ([mode isEqual:@"spoof"]) {
            title = [@{@"microphone": @"Silence", @"camera": @"Blank picture", @"motionHistory": @"Fixed records",
                @"photos": @"Report Full Access", @"appList": @"Hide selected apps", @"deviceInfo": @"Fixed device details",
                @"region": @"Fixed region", @"vpn": @"Fixed VPN status"} objectForKey:module] ?: @"Fixed readings";
        } else if ([mode isEqual:@"unavailable"]) {
            title = [@{@"wifi": @"No network details", @"cellular": @"Hide details", @"networkPath": @"Hide Connection Type",
                @"motionHistory": @"Empty records", @"research": @"Empty records", @"deviceInfo": @"Hide device details",
                @"region": @"Neutral Region", @"vpn": @"Report disconnected", @"appList": @"Hide all apps",
                @"clipboardAutomatic": @"Block known automatic reads", @"urlProbe": @"Block all link checks", @"urlOpen": @"Block all link openings"} objectForKey:module] ?: @"No readings";
        }
        cell.imageView.image = SGReadingModeImage(module, mode, badgeSize);
        cell.textLabel.text = SGConnectionModuleTitle(module);
        if (link && [mode isEqual:@"spoof"])
            cell.detailTextLabel.text = SGConnectionLinkRule(details[@"url"], [module isEqual:@"urlProbe"]);
        else if ([module isEqual:@"vpn"] && [mode isEqual:@"spoof"] && details[@"vpn"][@"connected"])
            cell.detailTextLabel.text = SGL([details[@"vpn"][@"connected"] boolValue] ? @"Report connected" : @"Report disconnected");
        else cell.detailTextLabel.text = SGL(title);
    } else if (_moduleIdentifiers.count) {
        NSString *module = _moduleIdentifiers[indexPath.row];
        NSString *state = _connection[@"modules"][module][@"state"];
        NSString *title = state ? @{@"available": @"Available", @"installed": @"Connected", @"partial": @"Some methods connected", @"unavailable": @"Reading support unavailable", @"unsupported": @"Reading support unavailable",
            @"unverified": @"Not verified in this app", @"waitingForFramework": @"Waiting for this app to use the feature",
            @"waitingForHost": @"Waiting for the app connection",
            @"notImplemented": @"Not implemented", @"fixedDataUnavailable": @"Fixed readings unavailable", @"restartRequired": @"Close and reopen the app",
            @"storageError": @"Recording history could not be stored or read", @"invalidRequest": @"Recording request not supported",
            @"persistenceUnavailable": [module isEqual:@"locationRegions"] ? @"Area monitoring could not be saved or restored" : @"Visit monitoring could not be saved or restored",
            @"unsupportedContext": @"Recording history unavailable"}[state] : nil;
        if ([module isEqual:@"photos"] && [state isEqual:@"installed"]) title = @"Limited-access reports connected";
        cell.textLabel.text = SGConnectionModuleTitle(module);
        cell.detailTextLabel.text = SGL(title ?: @"Not reported");
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else cell.textLabel.text = SGL(@"No reading support details were reported.");
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0 && indexPath.row == 8) {
        NSUInteger attempt = ++_questionConnectionAttempt;
        if (_questionConnectionCancel) _questionConnectionCancel();
        _questionObservation = nil;
        _questionObservationAvailable = nil;
        _questionConnectionStatus = nil;
        _questionConnectionResult = SGL(@"Checking the connection…");
        [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
        __weak SGConnectionController *weakSelf = self;
        _questionConnectionCancel = SGCheckClipboardPresenter(^(BOOL connected, kern_return_t status, NSDictionary *observation) {
            dispatch_async(dispatch_get_main_queue(), ^{
                SGConnectionController *controller = weakSelf;
                if (!controller || controller->_questionConnectionAttempt != attempt) return;
                controller->_questionConnectionCancel = nil;
                controller->_questionConnectionStatus = @(status);
                BOOL available = connected && [observation isKindOfClass:NSDictionary.class] &&
                    [observation[@"instance"] isKindOfClass:NSData.class] && [observation[@"instance"] length] == 16 &&
                    [observation[@"epoch"] isKindOfClass:NSNumber.class];
                controller->_questionObservation = available ? observation : nil;
                controller->_questionObservationAvailable = @(available);
                NSString *connection = SGL(connected ?
                    @"Identity and cancellation were confirmed. No clipboard contents were read." :
                    @"The question connection could not be confirmed. Check that Reverie is installed, then try again.");
                NSString *comparison = SGL(available ? @"Copied items can be checked for changes." :
                    @"Changes to copied items could not be checked.");
                controller->_questionConnectionResult = [NSString stringWithFormat:@"%@\n%@", connection, comparison];
                [controller.tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
            });
        });
    } else if (indexPath.section == 0 && (indexPath.row == 7 || indexPath.row == 9)) {
        [self.navigationController pushViewController:[[SGConnectionDiagnosticController alloc] initWithConnection:[self diagnosticConnection] module:nil] animated:YES];
    } else if (indexPath.section == 2 && _moduleIdentifiers.count) {
        [self.navigationController pushViewController:[[SGConnectionDiagnosticController alloc] initWithConnection:_connection module:_moduleIdentifiers[indexPath.row]] animated:YES];
    }
}
@end

@interface SGCameraPreviewView : UIView
@end

@implementation SGCameraPreviewView
+ (Class)layerClass { return AVCaptureVideoPreviewLayer.class; }
@end

static const struct {
    SGProbeRegionRegistrationAction action;
    __unsafe_unretained NSString *title;
} SGRegionRegistrationActions[] = {
    {SGProbeRegionRegistrationStop, @"Stop as soon as registered"},
    {SGProbeRegionRegistrationReplace, @"Replace as soon as registered"},
    {SGProbeRegionRegistrationDisableEntryInReply, @"Register with entry alerts on, then switch off"},
    {SGProbeRegionRegistrationEnableEntryInReply, @"Register with entry alerts off, then switch on"},
};

@interface SGReadingController : UITableViewController
@property (nonatomic, strong) SGProbe *probe;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *readings;
@property (nonatomic, copy) NSString *note;
@property (nonatomic, weak) SGCameraPreviewView *previewView;
@property (nonatomic, strong) UIView *arSurfaceContainer;
@end

@implementation SGReadingController {
    UIImageView *_cameraPlaceholder;
    UIImage *_idleCameraArtwork;
    UIImage *_cameraPermissionArtwork;
}
- (instancetype)initWithExample:(NSDictionary *)example {
    if ((self = [super initWithStyle:UITableViewStyleGrouped])) {
        self.title = SGL(example[@"title"]);
        _note = SGL(example[@"note"]);
        _probe = [[SGProbe alloc] initWithIdentifier:example[@"id"]];
        if ([_probe.identifier isEqualToString:@"camera-metadata"])
            _probe.readObjectDetectionCameraMode = ^{ return SGObjectDetectionCameraMode(); };
        _readings = @{@"Status": SGL(@"Ready")};
        __weak typeof(self) weakSelf = self;
        _probe.updated = ^(NSDictionary *values) {
            weakSelf.readings = values;
            [weakSelf refreshCameraPlaceholder];
            UIView *container = weakSelf.arSurfaceContainer;
            if (container) {
                UIView *header = weakSelf.probe.running && container.subviews.count ? container : nil;
                if (weakSelf.tableView.tableHeaderView != header) weakSelf.tableView.tableHeaderView = header;
            }
            [weakSelf.tableView reloadData];
        };
    }
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 44;
    if (self.probe.showsCameraPreview) {
        UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, CGRectGetWidth(self.tableView.bounds), 200)];
        CGSize artworkSize = CGSizeMake(160, 96);
        _idleCameraArtwork = SGArtworkImage(SGArtworkSensorCard, artworkSize);
        _cameraPermissionArtwork = SGArtworkImage(SGArtworkPermission, artworkSize);
        _cameraPlaceholder = [[UIImageView alloc] initWithFrame:(CGRect){CGPointZero, artworkSize}];
        _cameraPlaceholder.center = CGPointMake(CGRectGetMidX(container.bounds), CGRectGetMidY(container.bounds));
        _cameraPlaceholder.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
            UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
        _cameraPlaceholder.isAccessibilityElement = NO;
        [container addSubview:_cameraPlaceholder];
        SGCameraPreviewView *preview = [[SGCameraPreviewView alloc] initWithFrame:container.bounds];
        preview.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        preview.backgroundColor = UIColor.grayColor;
        AVCaptureVideoPreviewLayer *layer = (AVCaptureVideoPreviewLayer *)preview.layer;
        layer.videoGravity = AVLayerVideoGravityResizeAspect;
        [container addSubview:preview];
        self.tableView.tableHeaderView = container;
        self.previewView = preview;
        self.probe.cameraPreviewLayer = layer;
        [self refreshCameraPlaceholder];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(cameraAuthorizationMayHaveChanged:) name:UIApplicationDidBecomeActiveNotification object:nil];
    } else if (self.probe.showsARSurfaceView) {
        UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, CGRectGetWidth(self.tableView.bounds), 200)];
        container.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        self.arSurfaceContainer = container;
        self.probe.arSurfaceContainer = container;
    }
    if ([@[@"camera-document", @"camera-picker", @"camera-picker-video"] containsObject:self.probe.identifier]) self.probe.cameraCheckPresenter = self;
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(stopForBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [self.probe prepareForDisplay];
}
- (void)cameraAuthorizationMayHaveChanged:(NSNotification *)notification { [self refreshCameraPlaceholder]; }
- (void)refreshCameraPlaceholder {
    if (!_cameraPlaceholder) return;
    BOOL running = self.probe.running;
    self.previewView.hidden = !running;
    _cameraPlaceholder.hidden = running;
    if (running) return;
    AVAuthorizationStatus permission = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    _cameraPlaceholder.image = permission == AVAuthorizationStatusAuthorized ? _idleCameraArtwork : _cameraPermissionArtwork;
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if ((self.probe.presentingCameraCheck || self.probe.presentingScreenCapturePicker) && !self.isMovingFromParentViewController &&
        !self.isBeingDismissed && !self.navigationController.isBeingDismissed) return;
    [self.probe stop];
}
- (void)stopForBackground {
    if ([self.probe supportsSavedSample]) [self.probe pauseForSavedSample];
    else [self.probe stop];
}
- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; }
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }
- (BOOL)usesScreenSharingPicker { return [self.probe.identifier hasPrefix:@"screencapturekit-"]; }
- (NSInteger)actionIndexForRow:(NSInteger)row { return row > 0 && [self usesScreenSharingPicker] ? row + 1 : row; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section != 0) return self.readings.count;
    if ([self usesScreenSharingPicker]) return 3;
    if ([self.probe.identifier isEqualToString:@"camera-document"] || [self.probe.identifier isEqualToString:@"ar-scene-depth"]) return 6;
    if ([self.probe.identifier isEqualToString:@"region-monitor"])
        return 4 + sizeof(SGRegionRegistrationActions) / sizeof(SGRegionRegistrationActions[0]);
    if ([self.probe.identifier isEqualToString:@"ar"] || self.probe.showsARSurfaceView) return self.probe.showsARSurfaceView ? 8 : 7;
    return [self.probe supportsSavedSample] || self.probe.audioQueuePreparationAction ||
        [@[@"ar-anchors", @"ar-reference-object", @"camera-preview", @"camera-metadata"] containsObject:self.probe.identifier] ? 5 : 4;
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return SGL(section == 0 ? @"Actions" : @"Readings");
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section != 0) return SGL(@"Readings are shown as received. A connection alone does not prove that a reading was changed.");
    if ([self.probe.identifier isEqualToString:@"region-monitor"])
        return [NSString stringWithFormat:@"%@\n\n%@", self.note,
            SGL(@"When registration is confirmed, you can stop monitoring, replace the 500 m area with a 750 m area, or switch entry alerts on or off in the reply. Watch the event order, then tap Stop.")];
    if ([self.probe.identifier isEqualToString:@"location-condition"]) return self.note;
    return [self.probe supportsSavedSample] ? [NSString stringWithFormat:@"%@\n\n%@", self.note,
        SGL(@"Receive a sample, change your settings, then return and read the saved sample again. Collection pauses while away and does not restart automatically. Start, Stop, or leaving this page clears the sample.")] : self.note;
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    cell.textLabel.adjustsFontForContentSizeCategory = YES;
    cell.detailTextLabel.adjustsFontForContentSizeCategory = YES;
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.numberOfLines = 0;
    if (indexPath.section == 0) {
        NSInteger actionIndex = [self actionIndexForRow:indexPath.row];
        BOOL monitorsArea = [self.probe.identifier isEqualToString:@"region-monitor"];
        if (monitorsArea && indexPath.row >= 4) {
            cell.textLabel.text = SGL(SGRegionRegistrationActions[indexPath.row - 4].title);
            cell.textLabel.textColor = self.view.tintColor;
            cell.textLabel.enabled = !self.probe.running;
            cell.userInteractionEnabled = !self.probe.running;
            cell.accessibilityTraits |= UIAccessibilityTraitButton;
            if (self.probe.running) cell.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
            return cell;
        }
        NSString *preparation = indexPath.row == 4 ? self.probe.audioQueuePreparationAction : nil;
        BOOL exportScan = indexPath.row == 5 && [self.probe.identifier isEqualToString:@"camera-document"];
        BOOL pairedDepth = indexPath.row == 5 && [self.probe.identifier isEqualToString:@"ar-scene-depth"];
        BOOL viewSurfaceAction = indexPath.row == 4 && self.probe.showsARSurfaceView;
        BOOL removeARMarker = (indexPath.row == 4 && [self.probe.identifier isEqualToString:@"ar-anchors"]) ||
            (indexPath.row == 5 && self.probe.showsARSurfaceView);
        BOOL requestARReferenceObject = indexPath.row == 4 && [self.probe.identifier isEqualToString:@"ar-reference-object"];
        BOOL focusOnce = indexPath.row == 4 && [self.probe.identifier isEqualToString:@"camera-preview"];
        BOOL metadataOutputOnly = indexPath.row == 4 && [self.probe.identifier isEqualToString:@"camera-metadata"];
        NSString *action = @[@"View permission", @"Request permission", @"Start", @"Stop", @"Read saved sample again",
            @"Request world map", @"Find surfaces", @"Pause rendering"][actionIndex];
        if (indexPath.row == 4 && [self.probe.identifier isEqualToString:@"location-condition"]) action = @"Read condition again";
        if (exportScan) action = @"Check temporary scan export";
        if (pairedDepth) action = @"Check both depth fields in one frame";
        if (removeARMarker) action = @"Remove check marker";
        if (indexPath.row == 6 && self.probe.showsARSurfaceView) action = @"Check preview pixels";
        if (indexPath.row == 7 && self.probe.showsARSurfaceView)
            action = self.probe.arRenderingPaused ? @"Resume rendering" : @"Pause rendering";
        if (requestARReferenceObject) action = @"Request scan result";
        if (focusOnce) action = @"Focus once";
        if (metadataOutputOnly) action = @"Start without camera input";
        cell.textLabel.text = SGL(viewSurfaceAction ? @"Find surfaces" : (preparation ?: action));
        cell.textLabel.textColor = self.view.tintColor;
        BOOL enabled = YES;
        switch (actionIndex) {
            case 2: enabled = self.probe.canStart; break;
            case 3: enabled = self.probe.canStop; break;
            case 4:
                if (viewSurfaceAction) enabled = self.probe.canCheckARSurfaces;
                else if (removeARMarker) enabled = self.probe.canRemoveARCheckAnchor;
                else if (requestARReferenceObject) enabled = self.probe.canRequestARReferenceObject;
                else if (focusOnce) enabled = self.probe.canFocusCameraOnce;
                else if (metadataOutputOnly) enabled = self.probe.canStart;
                else enabled = preparation ? self.probe.canPrepareAudioQueue : [self.probe hasSavedSample];
                break;
            case 5:
                if (pairedDepth) enabled = self.probe.canStart;
                else if (exportScan) enabled = [self.probe hasSavedSample];
                else enabled = removeARMarker ? self.probe.canRemoveARCheckAnchor : self.probe.canRequestARWorldMap;
                break;
            case 6: enabled = self.probe.canCheckARSurfaces; break;
            case 7: enabled = self.probe.canToggleARRendering; break;
        }
        cell.userInteractionEnabled = enabled;
        cell.textLabel.enabled = enabled;
        cell.accessibilityTraits |= UIAccessibilityTraitButton;
    } else {
        NSString *key = [[self.readings.allKeys sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)] objectAtIndex:indexPath.row];
        cell.textLabel.text = SGL(key);
        cell.detailTextLabel.text = self.readings[key];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != 0) return;
    if ([self.probe.identifier isEqualToString:@"region-monitor"] && indexPath.row >= 4) {
        [self.probe startWithRegionRegistrationAction:SGRegionRegistrationActions[indexPath.row - 4].action];
        return;
    }
    switch ([self actionIndexForRow:indexPath.row]) {
        case 0: [self.probe readPermission]; break;
        case 1: [self.probe requestPermission]; break;
        case 2: [self.probe start]; break;
        case 3: [self.probe requestStop]; break;
        case 4:
            if (self.probe.showsARSurfaceView) [self.probe checkARSurfaces];
            else if ([self.probe.identifier isEqualToString:@"ar-anchors"]) [self.probe removeARCheckAnchor];
            else if ([self.probe.identifier isEqualToString:@"ar-reference-object"]) [self.probe requestARReferenceObject];
            else if ([self.probe.identifier isEqualToString:@"camera-preview"]) [self.probe focusCameraOnce];
            else if ([self.probe.identifier isEqualToString:@"camera-metadata"]) [self.probe startMetadataOutputOnly];
            else if (self.probe.audioQueuePreparationAction) [self.probe prepareAudioQueue];
            else [self.probe readSavedSample];
            break;
        case 5:
            if ([self.probe.identifier isEqualToString:@"camera-document"]) [self.probe checkDocumentScanExport];
            else if ([self.probe.identifier isEqualToString:@"ar-scene-depth"]) [self.probe startPairedSceneDepth];
            else if (self.probe.showsARSurfaceView) [self.probe removeARCheckAnchor];
            else [self.probe requestARWorldMap];
            break;
        case 6:
            if (self.probe.showsARSurfaceView) [self.probe sampleARRenderedView];
            else [self.probe checkARSurfaces];
            break;
        case 7:
            if (self.probe.showsARSurfaceView) [self.probe toggleARRendering];
            break;
    }
}
@end

static NSArray<NSArray<NSString *> *> *SGCheckGroups(void) {
    return @[@[@"motion", @"Movement"], @[@"location", @"Location"], @[@"compass", @"Compass"],
             @[@"microphone", @"Microphone"], @[@"camera", @"Camera"], @[@"device", @"Device"],
             @[@"connection", @"Connections"], @[@"privacy", @"Privacy"], @[@"other", @"More checks"]];
}

static BOOL SGCheckBelongsToGroup(NSString *identifier, NSString *group) {
    if ([group isEqualToString:@"motion"]) {
        return [identifier hasPrefix:@"accel"] || [identifier hasPrefix:@"gyro"] || [identifier hasPrefix:@"motion"] ||
            [identifier hasPrefix:@"steps"] || [identifier hasPrefix:@"stepcounter"] || [identifier hasPrefix:@"activity"] ||
            [identifier hasPrefix:@"altitude"] || [identifier hasPrefix:@"ambient-pressure"] || [identifier hasPrefix:@"headphones"] ||
            [identifier hasPrefix:@"recorded-motion"] || [@[@"controller", @"legacy-acceleration"] containsObject:identifier];
    }
    if ([group isEqualToString:@"location"]) return [identifier hasPrefix:@"location"] || [identifier hasPrefix:@"region-"];
    if ([group isEqualToString:@"compass"]) return [@[@"heading", @"orientation", @"magnetic", @"web-sensors"] containsObject:identifier];
    if ([group isEqualToString:@"microphone"]) {
        return [identifier hasPrefix:@"engine"] || [identifier hasPrefix:@"recorder"] || [identifier hasPrefix:@"capture-audio"] ||
            [identifier hasPrefix:@"replaykit-microphone"] || [identifier hasPrefix:@"remoteio"] || [identifier hasPrefix:@"audio-unit"] ||
            [identifier hasPrefix:@"audio-queue"] || [identifier hasPrefix:@"screencapturekit-"] ||
            [@[@"ar-audio", @"live-photo-audio"] containsObject:identifier];
    }
    if ([group isEqualToString:@"camera"]) {
        return [identifier hasPrefix:@"camera"] || [identifier hasPrefix:@"photo"] || [identifier hasPrefix:@"ar"] ||
            [identifier isEqualToString:@"live-photo-audio"];
    }
    if ([group isEqualToString:@"device"]) {
        return [@[@"battery", @"brightness", @"thermal", @"lowPower", @"proximity", @"proximity-legacy"] containsObject:identifier];
    }
    if ([group isEqualToString:@"connection"]) {
        return [@[@"bluetooth", @"bluetooth-values", @"wifi", @"wifi-fetch", @"cellular", @"network", @"nfc"] containsObject:identifier];
    }
    if ([group isEqualToString:@"privacy"]) return [identifier hasPrefix:@"privacy-"];
    for (NSArray<NSString *> *entry in SGCheckGroups()) {
        NSString *key = entry.firstObject;
        if (![key isEqualToString:@"other"] && SGCheckBelongsToGroup(identifier, key)) return NO;
    }
    return YES;
}

@interface SGCheckCatalogController : UITableViewController <UISearchResultsUpdating>
@end

@implementation SGCheckCatalogController {
    NSArray<NSDictionary *> *_examples;
    NSArray<NSDictionary *> *_visibleExamples;
    NSString *_group;
}
- (instancetype)init {
    if ((self = [super initWithStyle:UITableViewStyleGrouped])) {
        self.title = SGL(@"All checks");
        _examples = [SGProbeCatalog() arrayByAddingObjectsFromArray:[SGPrivacyCheckController examples]];
        _visibleExamples = _examples;
    }
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 54;
    UISearchController *search = [[UISearchController alloc] initWithSearchResultsController:nil];
    search.searchBar.placeholder = SGL(@"Search checks");
    search.searchResultsUpdater = self;
    search.obscuresBackgroundDuringPresentation = NO;
    search.hidesNavigationBarDuringPresentation = NO;
    self.navigationItem.searchController = search;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:SGL(@"Filter") style:UIBarButtonItemStylePlain
                                                                           target:self action:@selector(chooseGroup)];
    self.navigationItem.rightBarButtonItem.accessibilityValue = self.title;
    self.definesPresentationContext = YES;
}
- (void)chooseGroup {
    UIAlertController *picker = [UIAlertController alertControllerWithTitle:SGL(@"Filter") message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    void (^addChoice)(NSString *, NSString *) = ^(NSString *group, NSString *title) {
        UIAlertAction *action = [UIAlertAction actionWithTitle:SGL(title) style:UIAlertActionStyleDefault handler:^(UIAlertAction *selected) {
            [weakSelf selectGroup:group title:title];
        }];
        [picker addAction:action];
    };
    addChoice(nil, @"All checks");
    for (NSArray<NSString *> *entry in SGCheckGroups()) addChoice(entry[0], entry[1]);
    [picker addAction:[UIAlertAction actionWithTitle:SGL(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    picker.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItem;
    [self.navigationItem.searchController.searchBar endEditing:YES];
    UIViewController *presenter = self.presentedViewController ?: self;
    [presenter presentViewController:picker animated:YES completion:nil];
}
- (void)selectGroup:(NSString *)group title:(NSString *)title {
    _group = [group copy];
    self.title = SGL(title);
    self.navigationItem.rightBarButtonItem.accessibilityValue = self.title;
    [self updateSearchResultsForSearchController:self.navigationItem.searchController];
}
- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    NSString *query = [searchController.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSMutableArray<NSDictionary *> *matches = [NSMutableArray array];
    for (NSDictionary *example in _examples) {
        NSString *identifier = example[@"id"];
        if (_group && !SGCheckBelongsToGroup(identifier, _group)) continue;
        NSString *title = example[@"title"];
        if (!query.length || [SGL(title) localizedStandardContainsString:query] ||
            [title localizedStandardContainsString:query] || [identifier localizedStandardContainsString:query]) {
            [matches addObject:example];
        }
    }
    _visibleExamples = [matches copy];
    [self.tableView reloadData];
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return _visibleExamples.count; }
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return _visibleExamples.count ? nil : SGL(@"No matching checks.");
}
- (UIView *)tableView:(UITableView *)tableView viewForFooterInSection:(NSInteger)section {
    if (_visibleExamples.count) return nil;
    UITableViewHeaderFooterView *footer = [[UITableViewHeaderFooterView alloc] initWithReuseIdentifier:nil];
    CGSize size = CGSizeMake(112, 70);
    UIImageView *artwork = [[UIImageView alloc] initWithImage:SGArtworkImage(SGArtworkEmpty, size)];
    artwork.translatesAutoresizingMaskIntoConstraints = NO;
    artwork.isAccessibilityElement = NO;
    UILabel *label = [UILabel new];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.text = [self tableView:tableView titleForFooterInSection:section];
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    label.adjustsFontForContentSizeCategory = YES;
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentCenter;
    if (@available(iOS 13.0, *)) label.textColor = UIColor.secondaryLabelColor;
    else label.textColor = UIColor.darkGrayColor;
    [footer.contentView addSubview:artwork];
    [footer.contentView addSubview:label];
    UILayoutGuide *margins = footer.contentView.layoutMarginsGuide;
    [NSLayoutConstraint activateConstraints:@[
        [artwork.topAnchor constraintEqualToAnchor:margins.topAnchor],
        [artwork.centerXAnchor constraintEqualToAnchor:margins.centerXAnchor],
        [artwork.widthAnchor constraintEqualToConstant:size.width],
        [artwork.heightAnchor constraintEqualToConstant:size.height],
        [label.topAnchor constraintEqualToAnchor:artwork.bottomAnchor constant:4],
        [label.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
        [label.trailingAnchor constraintEqualToAnchor:margins.trailingAnchor],
        [label.bottomAnchor constraintEqualToAnchor:margins.bottomAnchor],
    ]];
    return footer;
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.numberOfLines = 0;
    cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    cell.textLabel.adjustsFontForContentSizeCategory = YES;
    cell.detailTextLabel.adjustsFontForContentSizeCategory = YES;
    NSDictionary *example = _visibleExamples[indexPath.row];
    cell.textLabel.text = SGL(example[@"title"]);
    cell.detailTextLabel.text = SGL(example[@"note"]);
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    UIViewController *controller = SGMakeCheckDetail(_visibleExamples[indexPath.row]);
    [self.navigationItem.searchController.searchBar endEditing:YES];
    [self.navigationController pushViewController:controller animated:YES];
}
@end

UIViewController *SGMakeCheckCatalog(void) {
    return [SGCheckCatalogController new];
}

UIViewController *SGMakeCheckDetail(NSDictionary *example) {
    NSString *identifier = example[@"id"];
    if ([identifier isEqualToString:@"web-sensors"]) return [SGWebSensorController new];
    if ([identifier isEqualToString:@"privacy-clipboard"]) return [SGClipboardCheckController new];
    if ([identifier hasPrefix:@"privacy-"]) return [[SGPrivacyCheckController alloc] initWithExample:example];
    return [[SGReadingController alloc] initWithExample:example];
}

UIViewController *SGMakeConnection(void) {
    return [SGConnectionController new];
}
