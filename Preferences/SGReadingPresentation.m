#import "SGReadingPresentation.h"
#import "../Shared/SGConfiguration.h"

BOOL SGConfirmedStandaloneProcess(NSString *path) {
    NSString *resolved = path.stringByResolvingSymlinksInPath;
    BOOL directory;
    NSFileManager *files = NSFileManager.defaultManager;
    if (!resolved.length || ![files fileExistsAtPath:resolved isDirectory:&directory] || directory ||
        ![files isExecutableFileAtPath:resolved]) return NO;
    for (NSString *component in resolved.pathComponents)
        if ([@[@"app", @"appex", @"xpc"] containsObject:component.pathExtension]) return NO;
    return YES;
}

static NSString *SGText(NSString *key) {
    return [[NSBundle bundleForClass:SGReadingPresentation.class] localizedStringForKey:key value:key table:nil];
}

NSString *SGClipboardPolicyTitle(NSString *mode) {
    NSDictionary *titles = @{@"allow": @"Allow", @"askOnFirstUse": @"Ask Once per App Run",
                             @"askEveryTime": @"Ask Every Time", @"deny": @"Deny", @"inherit": @"Use Inherited Setting"};
    return SGText(titles[mode] ?: @"Use System Behavior");
}

static NSString *SGModeTitle(NSString *module, NSString *mode) {
    if ([module isEqual:@"clipboard"]) return SGClipboardPolicyTitle(mode);
    if ([module isEqual:@"clipboardAutomatic"])
        return SGText([mode isEqual:@"unavailable"] ? @"Block Known Automatic Reads" : @"Use System Behavior");
    if ([mode isEqual:@"spoof"]) {
        NSDictionary *titles = @{@"camera":@"Blank Picture", @"microphone":@"Silence", @"motionHistory":@"Fixed Records",
            @"appList":@"Hide Selected Apps", @"url":@"Control Links", @"photos":@"Report Full Access",
            @"deviceInfo":@"Fixed Details", @"region":@"Fixed Region", @"vpn":@"Fixed Status"};
        return SGText(titles[module] ?: @"Fixed Readings");
    }
    if ([mode isEqual:@"unavailable"] && ![module isEqual:@"photos"]) {
        NSDictionary *titles = @{@"motionHistory":@"Empty Records", @"research":@"Empty Records", @"appList":@"Hide All Apps",
            @"url":@"Block All Links", @"wifi":@"No Network Details", @"networkPath":@"Hide Connection Type",
            @"cellular":@"Hide Details", @"deviceInfo":@"Hide Details", @"region":@"Neutral Region", @"vpn":@"Report Off"};
        return SGText(titles[module] ?: @"No Readings");
    }
    return SGText([module isEqual:@"appList"] ? @"System App List" : @"Original Readings");
}

@implementation SGReadingPresentation {
    NSString *_kind;
    NSString *_bundleID;
    NSString *_ownerID;
    NSString *_path;
    BOOL _thirdParty;
    BOOL _unknownOwner;
    NSArray<NSDictionary *> *_layers;
    NSArray<NSString *> *_sourceNames;
    NSNumber *_protected;
    NSString *_gateSummary;
}

- (instancetype)initWithConfiguration:(NSDictionary *)configuration scope:(NSString *)kind
                           identifier:(NSString *)identifier processBundle:(NSBundle *)bundle {
    if (!(self = [super init])) return nil;
    _configuration = configuration;
    _kind = kind;
    NSDictionary *apps = configuration[@"applications"];
    BOOL process = [kind isEqual:@"processes"];
    _bundleID = process ? bundle.bundleIdentifier : ([kind isEqual:@"applications"] ? identifier : nil);
    _ownerID = process ? SGContainingApplicationIdentifier(bundle) : nil;
    _path = process ? identifier : nil;
    _thirdParty = _bundleID.length && ![_bundleID hasPrefix:@"com.apple."];
    BOOL standalone = process && !bundle && SGConfirmedStandaloneProcess(identifier);
    _unknownOwner = process && ((!bundle && !standalone) ||
        ([bundle.bundleURL.pathExtension isEqual:@"appex"] && !_ownerID));
    BOOL systemBundle = _bundleID.length && !_thirdParty;
    NSDictionary *owner = _ownerID ? apps[_ownerID] : nil;
    NSDictionary *app = _bundleID ? apps[_bundleID] : nil;
    NSDictionary *program = process ? configuration[@"processes"][identifier] : nil;
    static NSDictionary *builtIn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ builtIn = SGDefaultConfiguration()[@"defaults"]; });
    _layers = @[builtIn, configuration[@"defaults"] ?: @{},
                owner ?: @{}, app ?: @{}, program ?: @{}];
    NSString *appName = !process ? @"App setting" : ([bundle.bundleURL.pathExtension isEqual:@"appex"] ?
        @"Extension setting" : @"From owning app");
    _sourceNames = @[@"Built-in default", @"Default Readings", @"From owning app", appName, @"Program setting"];

    if (!configuration) {
        _gateSummary = @"Settings not read";
    } else if (![configuration[@"enabled"] boolValue]) {
        _protected = @NO;
        _gateSummary = @"Original readings (protection off)";
    } else if ([kind isEqual:@"defaults"]) {
        _gateSummary = @"Defaults for protected apps and programs";
    } else if (!SGAllProcessesInjectionScope(configuration) && (systemBundle || standalone)) {
        _protected = @NO;
        _gateSummary = @"Preset inactive in User Apps scope";
    } else {
        NSNumber *choice = program[@"enabled"] ?: app[@"enabled"] ?: owner[@"enabled"];
        if (choice) {
            _protected = choice;
            if (program[@"enabled"]) _gateSummary = choice.boolValue ? @"Protected by program setting" : @"Original readings (program exempt)";
            else _gateSummary = choice.boolValue ? @"Protected by app setting" : @"Original readings (app exempt)";
        } else if (_unknownOwner) {
            _gateSummary = @"Owning app unknown";
        } else {
            _protected = @(_thirdParty && [configuration[@"allApplications"] ?: @YES boolValue]);
            _gateSummary = _protected.boolValue ? @"Protected by default" : @"Original readings (outside default scope)";
        }
    }
    return self;
}

- (NSString *)protectionSummary { return SGText(_gateSummary); }

- (NSDictionary *)presetForModule:(NSString *)module {
    NSMutableDictionary *rule = [NSMutableDictionary dictionary];
    // A missing owner could supply every inherited field. Only later layers are certain.
    NSUInteger start = _unknownOwner ? (_bundleID ? 3 : 4) : 0;
    for (NSUInteger i = start; i < _layers.count; ++i) {
        NSDictionary *entry = _layers[i][@"modules"][module];
        if (entry && ![entry[@"mode"] isEqual:@"inherit"]) [rule addEntriesFromDictionary:entry];
    }
    return rule;
}

- (NSUInteger)sourceForField:(NSString *)field module:(NSString *)module {
    for (NSInteger i = _layers.count - 1; i >= 0; --i) {
        NSDictionary *entry = _layers[i][@"modules"][module];
        if (entry[field] && ![entry[@"mode"] isEqual:@"inherit"]) return i;
    }
    return NSNotFound;
}

- (NSString *)summaryForModule:(NSString *)module {
    if (!_configuration || (_protected && !_protected.boolValue && ![_kind isEqual:@"defaults"])) return self.protectionSummary;
    NSUInteger source = [self sourceForField:@"mode" module:module];
    if (_unknownOwner && (!_protected || source < (_bundleID ? 3u : 4u))) return SGText(@"Owning app unknown");
    NSDictionary *rule = [_kind isEqual:@"defaults"] ? [self presetForModule:module] :
        SGEffectiveRule(_configuration, _bundleID, _ownerID, _path, _thirdParty, module);
    return [NSString stringWithFormat:SGText(@"%2$@ (%1$@)"), SGText(_sourceNames[source]), SGModeTitle(module, rule[@"mode"])];
}

- (NSString *)detailForModule:(NSString *)module {
    if (!_configuration) return self.protectionSummary;
    NSDictionary *preset = [self presetForModule:module];
    NSUInteger source = [self sourceForField:@"mode" module:module];
    BOOL knownMode = !_unknownOwner || source >= (_bundleID ? 3u : 4u);
    NSMutableArray *lines = [NSMutableArray arrayWithObject:self.protectionSummary];
    if (_unknownOwner && ![_gateSummary isEqual:@"Owning app unknown"]) [lines addObject:SGText(@"Owning app unknown")];
    if (!knownMode) return [lines componentsJoinedByString:@"\n"];
    NSString *mode = preset[@"mode"];
    NSString *summary = [NSString stringWithFormat:SGText(@"%2$@ (%1$@)"), SGText(_sourceNames[source]), SGModeTitle(module, mode)];
    [lines addObject:[NSString stringWithFormat:SGText(@"Reading preset: %@"), summary]];
    if ([module isEqual:@"url"] && [mode isEqual:@"spoof"] && !_unknownOwner) {
        NSString *probe = [preset[@"probeDefaultAction"] isEqual:@"allow"] ? @"Allow" : @"Block";
        NSString *open = @"Block";
        if ([preset[@"defaultAction"] isEqual:@"allow"]) open = [preset[@"askEveryTime"] boolValue] ? @"Ask" : @"Allow";
        if ([preset[@"defaultAction"] isEqual:@"ask"] && [preset[@"prompt"] boolValue]) open = @"Ask";
        [lines addObject:[NSString stringWithFormat:SGText(@"Other links use %1$@ for detection and %2$@ for opening."), SGText(probe), SGText(open)]];
    }
    if ([mode isEqual:@"spoof"]) {
        for (NSString *key in preset) {
            if ([self sourceForField:key module:module] == source) continue;
            [lines addObject:SGText(@"Some values are inherited separately from the reading mode.")];
            break;
        }
    }
    return [lines componentsJoinedByString:@"\n"];
}
@end
