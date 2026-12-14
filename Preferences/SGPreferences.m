#import <UIKit/UIKit.h>
#import <Preferences/PSHeaderFooterView.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSListItemsController.h>
#import <Preferences/PSSpecifier.h>
#import <AltList/ATLApplicationListSubcontrollerController.h>
#import <AltList/ATLApplicationListSubcontroller.h>
#import <AltList/ATLApplicationListMultiSelectionController.h>
#import <AltList/ATLApplicationSubtitleCell.h>
#import <objc/runtime.h>
#import "../Shared/SGAppListSupport.h"
#import "../Shared/SGArtwork.h"
#import "../Shared/Artwork/SGModuleIcons.h"
#import "../Shared/SGDreamSceneView.h"
#import "../Shared/SGConfiguration.h"
#import "SGCapabilities.h"
#import "../Shared/SGClipboardCapability.h"
#import "SGFitnessCapability.h"
#import "SGNetworkCapability.h"
#import "SGReadingPresentation.h"
#import <Preferences/PSTableCell.h>
#include <float.h>
#include <math.h>

// Theos's compact header omits this native choice configuration method.
@interface PSSpecifier (SGChoiceValues)
- (void)setValues:(NSArray *)values titles:(NSArray *)titles;
@end

static NSString *SGL(NSString *key) {
    return [[NSBundle bundleForClass:NSClassFromString(@"SGRootController")] localizedStringForKey:key value:key table:nil];
}

static NSString * const SGRemoveExceptionIdentifier = @"removeException";
static NSBundle *SGBundleForProcessExecutable(NSString *path);

static id SGMutablePropertyList(id value) {
    if ([value isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *copy = [NSMutableDictionary dictionary];
        for (id key in value) copy[key] = SGMutablePropertyList(value[key]);
        return copy;
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableArray *copy = [NSMutableArray array];
        for (id child in value) [copy addObject:SGMutablePropertyList(child)];
        return copy;
    }
    return value;
}

static PSSpecifier *SGGroup(NSString *footer) {
    PSSpecifier *group = [PSSpecifier emptyGroupSpecifier];
    if (footer) [group setProperty:SGL(footer) forKey:@"footerText"];
    return group;
}

static PSSpecifier *SGLink(NSString *title, Class controller) {
    return [PSSpecifier preferenceSpecifierNamed:SGL(title) target:nil set:NULL get:NULL detail:controller cell:PSLinkCell edit:nil];
}

static UITableView *SGListTable(PSListController *controller) {
    // Some Preferences runtimes expose the list as -table only.
    if ([controller respondsToSelector:@selector(tableView)]) return controller.tableView;
    if ([controller respondsToSelector:@selector(table)]) return controller.table;
    return nil;
}

static UIImage *SGProtectionImage(BOOL enabled) {
    return SGArtworkImage(enabled ? SGArtworkDreaming : SGArtworkResting, CGSizeMake(26, 26));
}

static UIImage *SGModuleEntryImage(NSString *module) {
    static NSCache<NSString *, UIImage *> *images;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ images = [NSCache new]; });
    UIImage *image = [images objectForKey:module];
    if (image) return image;

    CGSize size = CGSizeMake(29, 29);
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    __block BOOL drawn = NO;
    image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        drawn = SGDrawModuleIcon(context.CGContext, module.UTF8String, size);
    }];
    if (!drawn) return nil;
    image = [image imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    [images setObject:image forKey:module];
    return image;
}

static BOOL SGCapabilityDisablesControl(SGCapability capability) {
    return capability == SGCapabilityAbsent || capability == SGCapabilityIncompatible;
}

static NSString *SGFixedReadingAvailabilityNote(SGCapability capability) {
    if (capability == SGCapabilityAbsent) return @"This device does not offer these reading methods.";
    if (capability == SGCapabilityIncompatible) return @"Reverie cannot provide fixed values for these reading methods.";
    if (capability == SGCapabilityUnconfirmed) return @"Reverie could not confirm support for these fixed readings.";
    return nil;
}

static NSString *SGReadingAvailabilityNote(SGCapability capability) {
    if (capability == SGCapabilityAbsent) return @"This device does not offer these reading methods.";
    if (capability == SGCapabilityIncompatible) return @"Reverie cannot change these readings on this device.";
    if (capability == SGCapabilityUnconfirmed) return @"Reverie could not confirm support for changing these readings.";
    return nil;
}

static NSString *SGScreenSharingSilenceNote(void) {
    SGScreenCaptureMicrophoneCapabilities capture = SGReadScreenCaptureMicrophoneCapabilities();
    if (capture.activeFileOutputs)
        return @"If sharing started with the microphone on, Silence ends the current recording and clears recent clips. Live video continues. Restart sharing to record or save new clips. Recordings and clips already being saved may contain earlier microphone audio.";
    if (capture.configuration == SGCapabilityPresent && capture.output == SGCapabilityPresent && capture.updates == SGCapabilityPresent)
        return @"Silence can turn off the microphone when supported apps start sharing. If sharing has already started, restart it. Any recording or clip from that session may contain microphone audio, even after you turn on Silence.";
    if (MAX(capture.configuration, capture.output) == SGCapabilityPresent)
        return @"Silence can block microphone audio in some screen-sharing modes. If sharing has already started, restart it. Any recording or clip from that session may contain microphone audio, even after you turn on Silence.";
    if (MAX(capture.configuration, capture.output) == SGCapabilityUnconfirmed)
        return @"Reverie could not confirm microphone support for screen sharing.";
    return @"The microphone controls for this type of screen sharing are unavailable.";
}

static NSString *SGFitnessReadingCoverageNote(SGCapability live, SGCapability history) {
    if (live == SGCapabilityPresent && history != SGCapabilityPresent) {
        return history == SGCapabilityUnconfirmed ? @"Reverie could not confirm support for past readings." :
            @"Fixed values are available only for live readings.";
    }
    if (history == SGCapabilityPresent && live != SGCapabilityPresent) {
        return live == SGCapabilityUnconfirmed ? @"Reverie could not confirm support for live readings." :
            @"Fixed values are available only for past readings.";
    }
    return nil;
}

typedef struct {
    NSString *__unsafe_unretained title;
    NSString *__unsafe_unretained localizedNote;
    BOOL disabled;
} SGReadingModeChoice;

static void SGShowError(UIViewController *controller, NSString *message) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:SGL(@"Could Not Save") message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:SGL(@"OK") style:UIAlertActionStyleDefault handler:nil]];
    [controller presentViewController:alert animated:YES completion:nil];
}

// Cephei may return no value for an existing key. A prior snapshot is for
// display only; every edit still starts with a fresh read.
static NSDictionary *SGLastPanelConfiguration;

static NSDictionary *SGReadPanelConfiguration(void) {
    NSDictionary *configuration = SGReadConfigurationForSettings();
    if (configuration) SGLastPanelConfiguration = configuration;
    return configuration;
}

static BOOL SGWritePanelConfiguration(NSDictionary *configuration, NSError **error) {
    if (!SGWriteConfiguration(configuration, error)) return NO;
    SGLastPanelConfiguration = [configuration copy];
    return YES;
}

static NSMutableDictionary *SGEditableConfiguration(UIViewController *controller) {
    NSDictionary *configuration = SGReadPanelConfiguration();
    if (!configuration) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:SGL(@"Could Not Read Settings") message:SGL(@"Reopen this page and try again. Your settings have not been changed.") preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:SGL(@"OK") style:UIAlertActionStyleDefault handler:nil]];
        [controller presentViewController:alert animated:YES completion:nil];
        return nil;
    }
    return SGMutablePropertyList(configuration);
}

static NSString *SGPanelInjectionScope(NSDictionary *configuration) {
    return [configuration[@"injectionScope"] isEqual:@"allProcesses"] ? @"allProcesses" : @"userApplications";
}

@interface SGScopeController : ATLApplicationListSubcontroller
@property(nonatomic, strong) SGReadingPresentation *readingPresentation;
- (NSString *)scopeKind;
- (NSString *)scopeIdentifier;
- (NSDictionary *)scopeInConfiguration:(NSDictionary *)configuration;
- (BOOL)changeScope:(void (^)(NSMutableDictionary *scope))change;
- (void)copyScopeToSpecifier:(PSSpecifier *)specifier;
@end

@interface SGModuleController : SGScopeController
@end
@interface SGApplicationsController : ATLApplicationListSubcontrollerController
@property(nonatomic, strong) NSDictionary *listConfiguration;
@end
@interface SGHiddenApplicationsController : ATLApplicationListMultiSelectionController
@end
@interface SGDisambiguatedApplicationCell : ATLApplicationSubtitleCell
@end
@interface SGProcessesController : PSListController
@end
@interface SGRootController : PSListController {
    UIView *_sceneHeader;
    SGDreamSceneView *_sceneView;
    PSSpecifier *_enabledSpecifier;
    NSDictionary *_displayedConfiguration;
    BOOL _showingPreviousConfiguration;
}
@end

@implementation SGRootController
- (void)viewDidLoad {
    [super viewDidLoad];
    _sceneHeader = [UIView new];
    _sceneHeader.accessibilityElementsHidden = YES;
    _sceneHeader.userInteractionEnabled = NO;
    _sceneView = [[SGDreamSceneView alloc] initWithFrame:CGRectZero];
    _sceneView.sceneOptions = SGDreamScenePearlShell | SGDreamSceneByteCurrent;
    [_sceneHeader addSubview:_sceneView];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(sgApplicationBecameActive:)
                                               name:UIApplicationDidBecomeActiveNotification object:nil];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    UITableView *table = SGListTable(self);
    if (![table isKindOfClass:UITableView.class]) return;
    if (!_displayedConfiguration) {
        if (table.tableHeaderView == _sceneHeader) table.tableHeaderView = nil;
        return;
    }
    CGFloat tableWidth = CGRectGetWidth(table.bounds);
    UIEdgeInsets safe = table.safeAreaInsets;
    CGFloat usable = tableWidth - safe.left - safe.right;
    CGFloat width = MIN(540, MAX(0, usable - 32));
    CGFloat height = round(width * 132.0 / 360.0);
    _sceneView.frame = CGRectMake(safe.left + (usable - width) / 2, 8, width, height);
    CGSize size = CGSizeMake(tableWidth, height + 16);
    if (table.tableHeaderView != _sceneHeader || !CGSizeEqualToSize(_sceneHeader.bounds.size, size)) {
        _sceneHeader.frame = (CGRect){CGPointZero, size};
        table.tableHeaderView = _sceneHeader;
    }
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self sgRefreshProtectionState];
}
- (void)sgApplicationBecameActive:(NSNotification *)notification {
    if (self.view.window) [self sgRefreshProtectionState];
}
- (void)sgRefreshProtectionState {
    NSDictionary *configuration = SGReadPanelConfiguration();
    [self sgDisplayConfiguration:configuration ?: SGLastPanelConfiguration
                        previous:!configuration && SGLastPanelConfiguration != nil animated:NO];
}
- (void)sgDisplayConfiguration:(NSDictionary *)configuration previous:(BOOL)previous animated:(BOOL)animated {
    BOOL hadConfiguration = _displayedConfiguration != nil;
    BOOL wasEnabled = [_displayedConfiguration[@"enabled"] boolValue];
    BOOL enabled = [configuration[@"enabled"] boolValue];
    BOOL rebuild = hadConfiguration != (configuration != nil) || _showingPreviousConfiguration != previous ||
        (previous && wasEnabled != enabled) ||
        ![(_displayedConfiguration[@"allApplications"] ?: @YES) isEqual:(configuration[@"allApplications"] ?: @YES)] ||
        ![SGPanelInjectionScope(_displayedConfiguration) isEqual:SGPanelInjectionScope(configuration)];
    _displayedConfiguration = configuration;
    _showingPreviousConfiguration = previous;
    if (configuration) [_sceneView setProtectionEnabled:enabled animated:animated];
    if (rebuild) {
        if (_specifiers) [self reloadSpecifiers];
        [self.view setNeedsLayout];
    } else if (_enabledSpecifier && wasEnabled != enabled) {
        UIImage *image = SGProtectionImage(enabled);
        [_enabledSpecifier setProperty:image forKey:@"iconImage"];
        if (animated) {
            // Preserve the switch's animation and VoiceOver focus on a successful edit.
            [self cachedCellForSpecifier:_enabledSpecifier].icon = image;
        } else {
            [self reloadSpecifier:_enabledSpecifier animated:NO];
        }
    }
}
- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        self.title = SGL(@"Reverie");
        NSMutableArray *rows = [NSMutableArray array];
        if (_displayedConfiguration) {
            BOOL enabled = [_displayedConfiguration[@"enabled"] boolValue];
            NSNumber *allApplications = _displayedConfiguration[@"allApplications"] ?: @YES;
            NSString *scopeNote = allApplications.boolValue ?
                @"When protection is on, it covers all third-party apps. You can make exceptions below. Apps keep their existing permissions." :
                @"When protection is on, it covers the apps and programs you select below. Apps keep their existing permissions.";
            NSString *title = @"Enable Protection";
            if (_showingPreviousConfiguration) {
                title = enabled ? @"Protection Was On" : @"Protection Was Off";
                scopeNote = allApplications.boolValue ?
                    @"The latest settings could not be read. The last settings covered all third-party apps, with any exceptions you chose." :
                    @"The latest settings could not be read. The last settings covered the apps and programs you selected.";
            }
            [rows addObject:SGGroup(scopeNote)];
            _enabledSpecifier = [PSSpecifier preferenceSpecifierNamed:SGL(title) target:self set:@selector(setEnabled:specifier:) get:@selector(readEnabled:) detail:nil cell:PSSwitchCell edit:nil];
            [_enabledSpecifier setProperty:SGProtectionImage(enabled) forKey:@"iconImage"];
            [rows addObject:_enabledSpecifier];
            [rows addObject:SGGroup(@"User Apps includes services with a verified user app host. All Processes also allows rules for eligible system apps, services, and standalone programs. The new scope applies when a process starts.")];
            PSSpecifier *injectionScope = [PSSpecifier preferenceSpecifierNamed:SGL(@"Injection Scope")
                target:self set:@selector(setInjectionScope:specifier:) get:@selector(readInjectionScope:)
                detail:PSListItemsController.class cell:PSLinkListCell edit:nil];
            [injectionScope setValues:@[@"userApplications", @"allProcesses"]
                              titles:@[SGL(@"User Apps"), SGL(@"All Processes")]];
            [rows addObject:injectionScope];
        } else {
            [rows addObject:SGGroup(@"Settings have not been read yet.")];
            _enabledSpecifier = nil;
            PSSpecifier *enable = [PSSpecifier preferenceSpecifierNamed:SGL(@"Enable Protection") target:self set:NULL get:NULL detail:nil cell:PSButtonCell edit:nil];
            enable.buttonAction = @selector(sgEnableProtection);
            [rows addObject:enable];
        }
        [rows addObject:SGGroup(@"Choose which readings apps receive. Reopen an app after changing its settings.")];
        PSSpecifier *defaults = SGLink(@"Default Readings", SGScopeController.class);
        [defaults setProperty:@"defaults" forKey:@"sgScope"];
        [rows addObject:defaults];
        PSSpecifier *applications = SGLink(@"Apps", SGApplicationsController.class);
        [applications setProperty:@[@{@"sectionType": @"User"}, @{@"sectionType": @"System"}] forKey:@"sections"];
        [rows addObject:applications];
        [rows addObject:SGGroup(@"For programs that run outside an app, you can add a separate exception.")];
        [rows addObject:SGLink(@"Other Programs", SGProcessesController.class)];
        [rows addObject:SGGroup(@"Coverage varies by feature and app. To see the readings an app receives, you can install Reverie Check separately.")];
        _specifiers = rows;
    }
    return _specifiers;
}
- (id)readEnabled:(PSSpecifier *)specifier {
    return @([_displayedConfiguration[@"enabled"] boolValue]);
}
- (id)readInjectionScope:(PSSpecifier *)specifier {
    return SGPanelInjectionScope(_displayedConfiguration);
}
- (void)setInjectionScope:(NSString *)value specifier:(PSSpecifier *)specifier {
    if (![value isEqual:@"userApplications"] && ![value isEqual:@"allProcesses"]) return;
    NSMutableDictionary *configuration = SGEditableConfiguration(self);
    if (!configuration) {
        [self sgDisplayConfiguration:SGLastPanelConfiguration previous:SGLastPanelConfiguration != nil animated:NO];
    } else {
        configuration[@"injectionScope"] = value;
        if (SGWritePanelConfiguration(configuration, NULL)) {
            [self sgDisplayConfiguration:configuration previous:NO animated:NO];
            return;
        }
        SGShowError(self, SGL(@"Your changes were not saved. Please try again."));
        [self sgDisplayConfiguration:SGLastPanelConfiguration previous:NO animated:NO];
    }
    if (_specifiers && specifier && [_specifiers indexOfObjectIdenticalTo:specifier] != NSNotFound)
        [self reloadSpecifier:specifier animated:NO];
}
- (void)sgEnableProtection {
    [self setEnabled:@YES specifier:nil];
}
- (void)setEnabled:(id)value specifier:(PSSpecifier *)specifier {
    NSMutableDictionary *configuration = SGEditableConfiguration(self);
    if (!configuration) {
        [self sgDisplayConfiguration:SGLastPanelConfiguration previous:SGLastPanelConfiguration != nil animated:NO];
        if (specifier && specifier == _enabledSpecifier) [self reloadSpecifier:specifier animated:NO];
        return;
    }
    configuration[@"enabled"] = @([value boolValue]);
    NSError *error;
    if (!SGWritePanelConfiguration(configuration, &error)) {
        SGShowError(self, SGL(@"Your changes were not saved. Please try again."));
        [self sgDisplayConfiguration:SGLastPanelConfiguration previous:NO animated:NO];
        if (specifier && specifier == _enabledSpecifier) [self reloadSpecifier:specifier animated:NO];
        return;
    }
    [self sgDisplayConfiguration:SGLastPanelConfiguration previous:NO animated:YES];
}
@end

static Ivar SGAltListPreviewLabelIvar(void) {
    static Ivar previewLabel;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if ([ATLApplicationListControllerBase instancesRespondToSelector:@selector(_subtitleForSpecifier:)])
            previewLabel = class_getInstanceVariable(ATLApplicationSubtitleCell.class, "_customValueLabel");
    });
    return previewLabel;
}

static CGSize SGAppListTextSize(NSString *text, UIFont *font, CGFloat width) {
    CGRect bounds = [text boundingRectWithSize:CGSizeMake(width, CGFLOAT_MAX)
                                      options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                   attributes:@{NSFontAttributeName:font} context:nil];
    return CGSizeMake(ceil(bounds.size.width), ceil(bounds.size.height));
}

@implementation SGDisambiguatedApplicationCell
- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    UILabel *preview = object_getIvar(self, SGAltListPreviewLabelIvar());
    self.textLabel.font = preview.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody compatibleWithTraitCollection:self.traitCollection];
    self.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1 compatibleWithTraitCollection:self.traitCollection];
    self.textLabel.adjustsFontForContentSizeCategory = YES;
    self.detailTextLabel.adjustsFontForContentSizeCategory = YES;
    preview.adjustsFontForContentSizeCategory = YES;
}
- (void)layoutSubviews {
    UILabel *preview = object_getIvar(self, SGAltListPreviewLabelIvar());
    CGFloat stackedWidth = [[self.specifier propertyForKey:@"sgStackedTextWidth"] doubleValue];
    BOOL stacked = stackedWidth > 0;
    self.textLabel.numberOfLines = self.detailTextLabel.numberOfLines = preview.numberOfLines = stacked ? 0 : 1;
    self.textLabel.lineBreakMode = preview.lineBreakMode = stacked ? NSLineBreakByWordWrapping : NSLineBreakByTruncatingTail;
    self.detailTextLabel.lineBreakMode = stacked ? NSLineBreakByCharWrapping : NSLineBreakByTruncatingMiddle;
    [super layoutSubviews];
    if (preview.hidden || !preview.text.length) return;
    BOOL rightToLeft = self.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    preview.textAlignment = stacked ? NSTextAlignmentNatural : (rightToLeft ? NSTextAlignmentLeft : NSTextAlignmentRight);
    if (stacked) {
        CGFloat edge = rightToLeft ? CGRectGetMaxX(self.textLabel.frame) : CGRectGetMinX(self.textLabel.frame);
        CGFloat x = rightToLeft ? edge - stackedWidth : edge;
        CGFloat y = 8;
        for (UILabel *label in @[self.textLabel, self.detailTextLabel, preview]) {
            CGFloat height = SGAppListTextSize(label.text, label.font, stackedWidth).height;
            label.frame = CGRectMake(x, y, stackedWidth, height);
            y += height + 3;
        }
        return;
    }
    CGRect content = self.contentView.bounds;
    CGRect previewFrame = preview.frame;
    CGFloat width = MIN(ceil(preview.intrinsicContentSize.width), CGRectGetWidth(content) / 2);
    if (CGRectGetWidth(previewFrame) >= width) return;

    // Long identifiers can consume all the width AltList leaves for the rule summary.
    previewFrame.origin.x = rightToLeft ? CGRectGetMinX(content) : CGRectGetMaxX(content) - width;
    previewFrame.size.width = width;
    preview.frame = previewFrame;
    for (UILabel *label in @[self.textLabel, self.detailTextLabel]) {
        CGRect frame = label.frame;
        if (rightToLeft) {
            CGFloat leading = MAX(CGRectGetMinX(frame), CGRectGetMaxX(previewFrame) + 8);
            frame.size.width = MAX(0, CGRectGetMaxX(frame) - leading);
            frame.origin.x = leading;
        } else {
            frame.size.width = MAX(0, MIN(frame.size.width, CGRectGetMinX(previewFrame) - 8 - CGRectGetMinX(frame)));
        }
        label.frame = frame;
    }
}
- (NSString *)accessibilityLabel {
    NSString *name = self.textLabel.text;
    NSString *identifier = [self.specifier propertyForKey:@"applicationIdentifier"];
    return name.length && identifier.length ? [NSString stringWithFormat:SGL(@"%1$@, %2$@"), name, identifier] : [super accessibilityLabel];
}
- (NSString *)accessibilityValue {
    UILabel *preview = object_getIvar(self, SGAltListPreviewLabelIvar());
    return preview.hidden || !preview.text.length ? [super accessibilityValue] : preview.text;
}
@end

@interface SGReadingSummaryCell : PSTableCell
@end
@implementation SGReadingSummaryCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)identifier specifier:(PSSpecifier *)specifier {
    self = [super initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:identifier specifier:specifier];
    if (self) {
        self.imageView.isAccessibilityElement = NO;
        self.detailTextLabel.text = [specifier propertyForKey:@"sgSummary"];
    }
    return self;
}
- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    self.detailTextLabel.text = [specifier propertyForKey:@"sgSummary"];
}
@end

@implementation SGApplicationsController
- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    PSSpecifier *row = [self specifierAtIndexPath:indexPath];
    if ([row propertyForKey:@"cellClass"] == SGDisambiguatedApplicationCell.class) {
        NSString *identifier = [row propertyForKey:@"applicationIdentifier"];
        NSString *summary = [self previewStringForApplicationWithIdentifier:identifier];
        UIFont *body = [UIFont preferredFontForTextStyle:UIFontTextStyleBody compatibleWithTraitCollection:tableView.traitCollection];
        UIFont *caption = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1 compatibleWithTraitCollection:tableView.traitCollection];
        // Leave room inside the grouped row for the app icon and the disclosure accessory.
        CGFloat width = CGRectGetWidth(tableView.readableContentGuide.layoutFrame) - 96;
        CGFloat nameWidth = [row.name sizeWithAttributes:@{NSFontAttributeName:body}].width;
        CGFloat idWidth = [identifier sizeWithAttributes:@{NSFontAttributeName:caption}].width;
        CGFloat summaryWidth = [summary sizeWithAttributes:@{NSFontAttributeName:body}].width;
        BOOL stacked = width > 0 && MAX(nameWidth, idWidth) + 8 + summaryWidth > width;
        [row setProperty:@(stacked ? width : 0) forKey:@"sgStackedTextWidth"];
        if (stacked) {
            return 22 + SGAppListTextSize(row.name, body, width).height +
                SGAppListTextSize(identifier, caption, width).height + SGAppListTextSize(summary, body, width).height;
        }
    }
    if ([ATLApplicationListSubcontrollerController instancesRespondToSelector:_cmd])
        return [super tableView:tableView heightForRowAtIndexPath:indexPath];
    return tableView.rowHeight;
}
- (void)viewWillAppear:(BOOL)animated {
    self.listConfiguration = SGReadPanelConfiguration();
    [super viewWillAppear:animated];
    [SGListTable(self) reloadData];
}
- (void)sgListBecameActive:(NSNotification *)notification {
    if (!self.view.window) return;
    self.listConfiguration = SGReadPanelConfiguration();
    [SGListTable(self) reloadData];
}
- (instancetype)init {
    // AltList's section initializer calls -init again; sections come from the link specifier.
    self = [super init];
    if (self) {
        self.subcontrollerClass = SGScopeController.class;
        self.useSearchBar = YES;
        self.includeIdentifiersInSearch = YES;
        self.showIdentifiersAsSubtitle = NO;
    }
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(sgListBecameActive:)
        name:UIApplicationDidBecomeActiveNotification object:nil];
    self.title = SGL(@"Apps");
}
- (NSMutableArray *)specifiers {
    BOOL rebuilding = !_allSpecifiers;
    NSMutableArray *visible = [super specifiers];
    if (!rebuilding || !_allSpecifiers.count || !SGAltListPreviewLabelIvar()) return visible;

    NSMutableDictionary<NSString *, NSString *> *firstIdentifierByName = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *duplicateNames = [NSMutableSet set];
    for (PSSpecifier *row in _allSpecifiers) {
        NSString *identifier = [row propertyForKey:@"applicationIdentifier"];
        if (!identifier.length || !row.name.length) continue;
        NSString *first = firstIdentifierByName[row.name];
        if (!first) firstIdentifierByName[row.name] = identifier;
        else if (![first isEqualToString:identifier]) [duplicateNames addObject:row.name];
    }
    for (PSSpecifier *row in _allSpecifiers) {
        if (row.name.length && [duplicateNames containsObject:row.name] && [row propertyForKey:@"applicationIdentifier"])
            [row setProperty:SGDisambiguatedApplicationCell.class forKey:@"cellClass"];
    }
    return visible;
}
- (NSString *)subtitleForApplicationWithIdentifier:(NSString *)applicationID {
    return applicationID;
}
- (NSString *)previewStringForApplicationWithIdentifier:(NSString *)applicationID {
    SGReadingPresentation *presentation = [[SGReadingPresentation alloc] initWithConfiguration:self.listConfiguration
        scope:@"applications" identifier:applicationID processBundle:nil];
    NSDictionary *scope = self.listConfiguration[@"applications"][applicationID];
    if (self.listConfiguration && ![self.listConfiguration[@"enabled"] boolValue]) {
        if (scope[@"enabled"]) return SGL([scope[@"enabled"] boolValue] ? @"Protection off (set to protect)" : @"Protection off (set to allow)");
        for (NSDictionary *rule in [scope[@"modules"] allValues])
            if (rule.count && ![rule[@"mode"] isEqual:@"inherit"]) return SGL(@"Protection off (custom preset)");
    }
    return presentation.protectionSummary;
}
@end

@implementation SGHiddenApplicationsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = SGL(@"Apps to Hide");
}
- (void)setApplicationEnabled:(NSNumber *)enabled specifier:(PSSpecifier *)specifier {
    [super setApplicationEnabled:enabled specifier:specifier];
    // AltList updates its selection before calling the settings writer.
    [self loadPreferences];
    if ([[self readApplicationEnabled:specifier] boolValue] != enabled.boolValue) [self reloadSpecifier:specifier];
}
@end

@implementation SGScopeController
- (void)useReadingConfiguration:(NSDictionary *)configuration {
    NSString *kind = self.scopeKind, *identifier = self.scopeIdentifier;
    NSBundle *bundle = [kind isEqual:@"processes"] ? SGBundleForProcessExecutable(identifier) : nil;
    self.readingPresentation = [[SGReadingPresentation alloc] initWithConfiguration:configuration scope:kind
        identifier:identifier processBundle:bundle];
}
- (NSString *)scopeKind {
    return [self.specifier propertyForKey:@"sgScope"] ?: (self.applicationID.length ? @"applications" : @"defaults");
}
- (NSString *)scopeIdentifier {
    return [self.specifier propertyForKey:@"sgIdentifier"] ?: self.applicationID;
}
- (NSDictionary *)scopeInConfiguration:(NSDictionary *)configuration {
    if ([[self scopeKind] isEqual:@"defaults"]) return configuration[@"defaults"];
    return configuration[[self scopeKind]][[self scopeIdentifier]];
}
- (void)copyScopeToSpecifier:(PSSpecifier *)specifier {
    [specifier setProperty:[self scopeKind] forKey:@"sgScope"];
    if ([self scopeIdentifier]) [specifier setProperty:[self scopeIdentifier] forKey:@"sgIdentifier"];
}
- (BOOL)changeScope:(void (^)(NSMutableDictionary *scope))change {
    NSMutableDictionary *configuration = SGEditableConfiguration(self);
    if (!configuration) return NO;
    NSString *kind = [self scopeKind];
    NSMutableDictionary *scope;
    if ([kind isEqual:@"defaults"]) {
        scope = configuration[@"defaults"];
        if (!scope) configuration[@"defaults"] = scope = [NSMutableDictionary dictionary];
    } else {
        NSMutableDictionary *scopes = configuration[kind];
        if (!scopes) configuration[kind] = scopes = [NSMutableDictionary dictionary];
        scope = scopes[[self scopeIdentifier]];
        if (!scope) scopes[[self scopeIdentifier]] = scope = [NSMutableDictionary dictionary];
    }
    change(scope);
    NSError *error;
    if (!SGWritePanelConfiguration(configuration, &error)) {
        SGShowError(self, SGL(@"Your changes were not saved. Please try again."));
        return NO;
    }
    [self useReadingConfiguration:configuration];
    return YES;
}
- (NSString *)clipboardStatus:(PSSpecifier *)specifier {
    return [specifier propertyForKey:@"sgClipboardStatus"];
}
- (NSString *)clipboardModuleForScope {
    SGClipboardRuntimeFacts facts = SGReadClipboardRuntimeFacts();
    if (facts.capability != SGClipboardCapabilityLegacy || !facts.automaticReadBoundary) return nil;
    NSString *kind = self.scopeKind;
    if (![kind isEqual:@"defaults"]) {
        NSString *identifier = self.scopeIdentifier;
        if ([kind isEqual:@"processes"]) {
            NSBundle *bundle = SGBundleForProcessExecutable(identifier);
            if (!SGIsApplicationBundle(bundle) || ![NSFileManager.defaultManager isExecutableFileAtPath:identifier]) return nil;
            identifier = bundle.bundleIdentifier;
        }
        if (!identifier.length || [identifier hasPrefix:@"com.apple."]) return nil;
    }
    return facts.presenterProtocolBuilt && facts.changeNotifications ? @"clipboard" : @"clipboardAutomatic";
}
- (NSString *)addClipboardStatusToRows:(NSMutableArray *)rows {
    SGClipboardRuntimeFacts facts = SGReadClipboardRuntimeFacts();
    NSString *status, *note;
    NSString *module = nil;
    switch (facts.capability) {
        case SGClipboardCapabilitySystemManaged:
            status = @"Managed by the System";
            note = @"The system handles permission to paste from another app.";
            break;
        case SGClipboardCapabilityLegacy:
            status = @"No Paste Prompt";
            note = @"Apps can read content copied in other apps without asking. Reverie does not yet protect these reads on this device.";
            module = [self clipboardModuleForScope];
            if (module) note = @"This system lets apps read the clipboard without asking.";
            else if (facts.automaticReadBoundary)
                note = @"Automatic clipboard rules apply to the main program of a third-party app.";
            break;
        case SGClipboardCapabilityUnconfirmed:
        default:
            status = @"Not Confirmed";
            note = @"Reverie could not confirm whether this device asks before letting an app read content copied in another app.";
            break;
    }
    PSSpecifier *group = SGGroup(note);
    NSString *readSupport = @"Not Confirmed", *askSupport = @"Not Confirmed";
    if (facts.capability == SGClipboardCapabilitySystemManaged) {
        readSupport = askSupport = @"Managed by the System";
    } else if (facts.capability == SGClipboardCapabilityLegacy && facts.automaticReadBoundary) {
        readSupport = @"Recognized Reads Only";
        askSupport = facts.presenterProtocolBuilt ?
            (facts.changeNotifications ? @"Can Be Configured" : @"Not Confirmed") : @"Not Available in This Edition";
        NSString *scope = SGL(@"Reverie can protect recognized automatic reads. Other reads and pasting from the menu follow system settings.");
        NSString *question = SGL(facts.presenterProtocolBuilt ? (facts.changeNotifications ?
            @"Asking requires the app to receive Reverie's reply. This page does not check that connection." :
            @"Support for asking before a read has not been confirmed on this device. You can still block recognized automatic reads.") :
            @"This edition can block recognized automatic reads but cannot ask before them.");
        [group setProperty:[NSString stringWithFormat:@"%@\n\n%@\n\n%@", SGL(note), scope, question] forKey:@"footerText"];
    }
    [rows addObject:group];
    NSString *confirmationEvidence = facts.systemPasteControl ? @"Confirmed by System Paste Interface" :
        facts.confirmationFromSystemVersion ? @"Inferred from Running System Version" : @"Not Confirmed";
    NSArray<NSArray<NSString *> *> *states = @[@[@"Clipboard", status],
        @[@"Paste Permission Evidence", confirmationEvidence],
        @[@"Automatic Read Support", readSupport], @[@"Ask Before Reading", askSupport]];
    for (NSArray<NSString *> *state in states) {
        PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:SGL(state[0]) target:self set:NULL
            get:@selector(clipboardStatus:) detail:nil cell:PSTitleValueCell edit:nil];
        [row setProperty:SGL(state[1]) forKey:@"sgClipboardStatus"];
        [rows addObject:row];
    }
    return module;
}
- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        if (!self.readingPresentation) [self useReadingConfiguration:SGReadPanelConfiguration()];
        self.title = self.specifier.name ?: SGL(@"Default Readings");
        NSMutableArray *rows = [NSMutableArray array];
        if (![[self scopeKind] isEqual:@"defaults"]) {
            NSString *scopeNote = [[self scopeKind] isEqual:@"processes"] ?
                @"For a program that runs on its own, choose Protect to apply the readings below." :
                @"Use defaults or choose a separate setting for this app or program.";
            PSSpecifier *identityGroup = SGGroup(nil);
            [identityGroup setProperty:[NSString stringWithFormat:SGL(@"%1$@\n\n%2$@"), [self scopeIdentifier], SGL(scopeNote)] forKey:@"footerText"];
            [rows addObject:identityGroup];
            PSSpecifier *protection = [PSSpecifier preferenceSpecifierNamed:SGL(@"Protection") target:self set:@selector(setProtection:specifier:) get:@selector(readProtection:) detail:PSListItemsController.class cell:PSLinkListCell edit:nil];
            [protection setValues:@[@"inherit", @"protect", @"allow"] titles:@[SGL(@"Use Defaults"), SGL(@"Protect"), SGL(@"Allow Original Readings")]];
            [rows addObject:protection];
        }
        PSSpecifier *resultGroup = [PSSpecifier groupSpecifierWithName:self.readingPresentation.protectionSummary];
        NSString *note = [self.scopeKind isEqual:@"applications"] ? @"Programs with their own settings may use different readings. The app keeps its system permissions." :
            @"Readings can be changed without changing the app’s system permissions.";
        [resultGroup setProperty:SGL(note) forKey:@"footerText"];
        [rows addObject:resultGroup];
        NSDictionary<NSString *, NSNumber *> *deviceCapabilities = SGReadDeviceCapabilities();
        for (NSString *entry in SGModuleIdentifiers()) {
            NSString *module = entry;
            if ([entry isEqual:@"clipboardAutomatic"]) {
                module = [self addClipboardStatusToRows:rows];
                if (!module) continue;
            }
            NSString *title = [@{@"battery":@"Battery", @"brightness":@"Screen Brightness", @"thermal":@"Heat Level", @"lowPower":@"Low Power Mode", @"proximity":@"Nearby Objects", @"orientation":@"Device Orientation", @"motion":@"Movement", @"motionHistory":@"Recorded Movement", @"location":@"Location", @"microphone":@"Microphone", @"camera":@"Camera", @"pedometer":@"Steps", @"altimeter":@"Altitude", @"activity":@"Activity", @"wifi":@"Wi-Fi", @"cellular":@"Cellular Details", @"networkPath":@"Connection type", @"research":@"Research Records", @"photos":@"Photos Access", @"url":@"External Links", @"appList":@"App List", @"deviceInfo":@"Device Details", @"region":@"Region and Time", @"vpn":@"VPN Status", @"clipboardAutomatic":@"Automatic Clipboard Reads", @"clipboard":@"Automatic Clipboard Reads"} objectForKey:module] ?: module;
            PSSpecifier *row = SGLink(title, SGModuleController.class);
            UIImage *icon = SGModuleEntryImage(module);
            if (icon) [row setProperty:icon forKey:@"iconImage"];
            [row setProperty:SGReadingSummaryCell.class forKey:@"cellClass"];
            [row setProperty:[self.readingPresentation summaryForModule:module] forKey:@"sgSummary"];
            [self copyScopeToSpecifier:row];
            [row setProperty:module forKey:@"sgModule"];
            BOOL research = [module isEqual:@"research"];
            NSNumber *capability = research ? @(SGResearchCapability()) : deviceCapabilities[module];
            if (capability) [row setProperty:capability forKey:@"sgCapability"];
            SGCapability state = capability.unsignedIntegerValue;
            if (capability && SGCapabilityDisablesControl(state)) {
                [row setProperty:SGL(state == SGCapabilityAbsent ? @"Reading unavailable on this device" : @"Unsupported reading method") forKey:@"sgSummary"];
                NSString *reason;
                if (research) reason = state == SGCapabilityAbsent ?
                    @"This device does not offer the research reading methods Reverie supports." :
                    @"Research readings are available, but Reverie does not support this device’s implementation.";
                else reason = state == SGCapabilityAbsent ?
                    @"This device does not offer these reading methods." :
                    @"Reverie cannot change these readings on this device.";
                [rows addObject:SGGroup(reason)];
                [row setProperty:@NO forKey:@"enabled"];
                [rows addObject:row];
                [rows addObject:SGGroup(nil)];
                continue;
            }
            [rows addObject:row];
        }
        if (![[self scopeKind] isEqual:@"defaults"]) {
            [rows addObject:SGGroup(nil)];
            PSSpecifier *reset = [PSSpecifier preferenceSpecifierNamed:SGL(@"Remove Exception") target:self set:NULL get:NULL detail:nil cell:PSButtonCell edit:nil];
            reset.identifier = SGRemoveExceptionIdentifier;
            [reset setProperty:@([self scopeInConfiguration:self.readingPresentation.configuration] != nil) forKey:@"enabled"];
            reset.buttonAction = @selector(removeException);
            [rows addObject:reset];
        }
        _specifiers = rows;
    }
    return _specifiers;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(sgScopeBecameActive:)
        name:UIApplicationDidBecomeActiveNotification object:nil];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshReadingConfiguration];
}
- (void)sgScopeBecameActive:(NSNotification *)notification {
    if (self.view.window) [self refreshReadingConfiguration];
}
- (void)refreshReadingConfiguration {
    NSDictionary *configuration = SGReadPanelConfiguration();
    NSDictionary *previous = self.readingPresentation.configuration;
    [self useReadingConfiguration:configuration];
    if (_specifiers && previous != configuration && ![previous isEqual:configuration]) [self reloadSpecifiers];
}
- (id)readProtection:(PSSpecifier *)specifier {
    NSDictionary *configuration = self.readingPresentation.configuration;
    if (!configuration) return nil;
    id enabled = [self scopeInConfiguration:configuration][@"enabled"];
    return enabled ? ([enabled boolValue] ? @"protect" : @"allow") : @"inherit";
}
- (void)setProtection:(NSString *)value specifier:(PSSpecifier *)specifier {
    if ([self changeScope:^(NSMutableDictionary *scope) {
        if ([value isEqual:@"inherit"]) [scope removeObjectForKey:@"enabled"];
        else scope[@"enabled"] = @([value isEqual:@"protect"]);
    }]) [self reloadSpecifiers];
    else [self reloadSpecifier:specifier];
}
- (void)removeException {
    NSString *kind = [self scopeKind];
    NSString *identifier = [self scopeIdentifier];
    NSString *effect = @"This app will follow the default settings. Separate program settings will still apply.";
    if ([kind isEqual:@"processes"]) {
        NSBundle *bundle = SGBundleForProcessExecutable(identifier);
        if ([bundle.bundleURL.pathExtension isEqual:@"appex"] && SGContainingApplicationIdentifier(bundle).length)
            effect = @"Settings for the extension and its app will still apply.";
        else if (SGIsApplicationBundle(bundle))
            effect = @"This program will follow its app’s settings.";
        else if (SGConfirmedStandaloneProcess(identifier))
            effect = @"This independent program will use original readings.";
        else
            effect = @"If this program belongs to an app, the app’s settings will apply. Independent programs use original readings.";
    }
    NSString *message = [NSString stringWithFormat:SGL(@"%1$@\n\n%2$@"), identifier, SGL(effect)];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:SGL(@"Remove Exception?") message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:SGL(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:SGL(@"Remove") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        NSMutableDictionary *configuration = SGEditableConfiguration(self);
        if (!configuration) return;
        [configuration[kind] removeObjectForKey:identifier];
        NSError *error;
        if (SGWritePanelConfiguration(configuration, &error)) {
            [self.navigationController popViewControllerAnimated:YES];
        } else {
            SGShowError(self, SGL(@"Your changes were not saved. Please try again."));
        }
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}
@end

static NSBundle *SGBundleForProcessExecutable(NSString *path) {
    path = path.stringByResolvingSymlinksInPath;
    NSBundle *bundle = [NSBundle bundleWithPath:path.stringByDeletingLastPathComponent];
    if (!SGIsApplicationBundle(bundle) && ![bundle.bundlePath.pathExtension isEqual:@"appex"]) return nil;
    NSString *executable = bundle.infoDictionary[@"CFBundleExecutable"];
    if (![executable isKindOfClass:NSString.class] || !executable.length || !bundle.bundleIdentifier.length ||
        ![bundle.executablePath.stringByResolvingSymlinksInPath isEqualToString:path]) return nil;
    return bundle;
}

@implementation SGModuleController
- (NSString *)module { return [self.specifier propertyForKey:@"sgModule"]; }
- (NSDictionary *)storedRule {
    return [self scopeInConfiguration:self.readingPresentation.configuration][@"modules"][self.module];
}
- (NSDictionary *)displayedRule {
    return [self.readingPresentation presetForModule:self.module];
}
- (BOOL)changeRule:(void (^)(NSMutableDictionary *rule))change {
    return [self changeScope:^(NSMutableDictionary *scope) {
        NSMutableDictionary *modules = scope[@"modules"];
        if (!modules) scope[@"modules"] = modules = [NSMutableDictionary dictionary];
        NSMutableDictionary *rule = modules[[self module]];
        if (!rule) modules[[self module]] = rule = [NSMutableDictionary dictionary];
        change(rule);
    }];
}
- (void)addNumber:(NSMutableArray *)rows title:(NSString *)title key:(NSString *)key minimum:(double)minimum maximum:(double)maximum scale:(double)scale {
    PSSpecifier *field = [PSSpecifier preferenceSpecifierNamed:SGL(title) target:self set:@selector(setNumber:specifier:) get:@selector(readNumber:) detail:nil cell:PSEditTextCell edit:nil];
    [field setProperty:key forKey:@"sgParameter"];
    [field setProperty:@(minimum) forKey:@"sgMinimum"];
    [field setProperty:@(maximum) forKey:@"sgMaximum"];
    [field setProperty:@(scale) forKey:@"sgScale"];
    [field setProperty:@(UIKeyboardTypeNumbersAndPunctuation) forKey:@"keyboard"];
    [field setProperty:@NO forKey:@"autoCorrection"];
    [rows addObject:field];
}
- (void)addText:(NSMutableArray *)rows title:(NSString *)title key:(NSString *)key {
    PSSpecifier *field = [PSSpecifier preferenceSpecifierNamed:SGL(title) target:self set:@selector(setText:specifier:) get:@selector(readText:) detail:nil cell:PSEditTextCell edit:nil];
    [field setProperty:key forKey:@"sgParameter"];
    [field setProperty:@([key isEqual:@"bssid"] ? UIKeyboardTypeASCIICapable : UIKeyboardTypeDefault) forKey:@"keyboard"];
    [field setProperty:@(UITextAutocapitalizationTypeNone) forKey:@"autoCaps"];
    [field setProperty:@(UITextAutocorrectionTypeNo) forKey:@"autoCorrection"];
    [rows addObject:field];
}
- (void)addURLSchemes:(NSMutableArray *)rows title:(NSString *)title key:(NSString *)key {
    [self addText:rows title:title key:key];
    [(PSSpecifier *)rows.lastObject setProperty:@YES forKey:@"sgURLSchemes"];
}
- (void)addChoice:(NSMutableArray *)rows title:(NSString *)title key:(NSString *)key values:(NSArray *)values titles:(NSArray *)titles {
    PSSpecifier *choice = [PSSpecifier preferenceSpecifierNamed:SGL(title) target:self set:@selector(setParameter:specifier:) get:@selector(readParameter:) detail:PSListItemsController.class cell:PSLinkListCell edit:nil];
    NSMutableArray *localized = [NSMutableArray array];
    for (NSString *text in titles) [localized addObject:SGL(text)];
    [choice setProperty:key forKey:@"sgParameter"];
    [choice setValues:values titles:localized];
    [rows addObject:choice];
}
- (void)addSwitch:(NSMutableArray *)rows title:(NSString *)title key:(NSString *)key {
    PSSpecifier *toggle = [PSSpecifier preferenceSpecifierNamed:SGL(title) target:self set:@selector(setParameter:specifier:) get:@selector(readParameter:) detail:nil cell:PSSwitchCell edit:nil];
    [toggle setProperty:key forKey:@"sgParameter"];
    [rows addObject:toggle];
}
- (void)addCount:(NSMutableArray *)rows title:(NSString *)title key:(NSString *)key {
    [self addNumber:rows title:title key:key minimum:0 maximum:9007199254740991.0 scale:1];
    [(PSSpecifier *)rows.lastObject setProperty:@YES forKey:@"sgInteger"];
}
- (void)addReadingModeRows:(NSMutableArray *)rows inheritNote:(NSString *)inheritNote originalTitle:(NSString *)originalTitle
                      fixed:(SGReadingModeChoice)fixed unavailable:(SGReadingModeChoice)unavailable {
    NSString *selected = [self readMode:nil];
    NSString *inheritTitle = [self.module isEqual:@"clipboardAutomatic"] ? @"Use Inherited Setting" : @"Use Defaults";
    const struct {
        NSString *__unsafe_unretained value;
        SEL action;
        SGReadingModeChoice choice;
    } options[] = {
        {@"inherit", @selector(selectInheritedReadings), {inheritTitle, inheritNote, NO}},
        {@"native", @selector(selectOriginalReadings), {originalTitle ?: @"Original Readings", nil, NO}},
        {@"spoof", @selector(selectFixedReadings), fixed},
        {@"unavailable", @selector(selectUnavailableReadings), unavailable},
    };
    NSString *previousNote = nil;
    for (NSUInteger i = [[self scopeKind] isEqual:@"defaults"] ? 1 : 0; i < sizeof(options) / sizeof(*options); i++) {
        SGReadingModeChoice option = options[i].choice;
        if (!option.title) continue;
        if (option.localizedNote || previousNote) {
            PSSpecifier *group = [PSSpecifier emptyGroupSpecifier];
            if (option.localizedNote) [group setProperty:option.localizedNote forKey:@"footerText"];
            [rows addObject:group];
        }
        PSSpecifier *choice = [PSSpecifier preferenceSpecifierNamed:SGL(option.title) target:self set:NULL get:NULL detail:nil
                                                             cell:PSButtonCell edit:nil];
        choice.identifier = options[i].value;
        choice.buttonAction = options[i].action;
        [choice setProperty:@(!option.disabled) forKey:@"enabled"];
        [choice setProperty:@([selected isEqual:options[i].value]) forKey:@"sgReadingModeSelected"];
        if ([self.module isEqual:@"appList"] && [options[i].value isEqual:@"spoof"] && self.readingPresentation.configuration) {
            NSDictionary *preset = [self displayedRule];
            NSArray *identifiers = preset[@"hiddenBundleIdentifiers"];
            if ([preset[@"mode"] isEqual:@"spoof"] && identifiers) {
                NSString *count = [NSString localizedStringWithFormat:SGL(@"%lu selected"), (unsigned long)identifiers.count];
                [choice setProperty:@(UITableViewCellStyleValue1) forKey:@"styleOverride"];
                [choice setProperty:count forKey:@"sgSelectedAppCount"];
            }
        }
        UIImage *image = SGReadingModeImage([self module], options[i].value, CGSizeMake(26, 26));
        if (image) [choice setProperty:image forKey:@"iconImage"];
        [rows addObject:choice];
        previousNote = option.localizedNote;
    }
}
- (BOOL)addRecordedModeRows:(NSMutableArray *)rows {
    SGRecorderHistoryCapabilities history = SGReadRecorderHistoryCapabilities();
    BOOL recordBlocked = SGCapabilityDisablesControl(history.record);
    BOOL queryBlocked = SGCapabilityDisablesControl(history.query);
    BOOL factoryBlocked = SGCapabilityDisablesControl(history.factory);
    BOOL fixedBlocked = recordBlocked || queryBlocked || factoryBlocked;
    BOOL emptyBlocked = recordBlocked && queryBlocked;
    NSString *fixedNote = nil;
    if (queryBlocked || factoryBlocked) fixedNote = @"Fixed records are unavailable for this device’s reading method.";
    else if (recordBlocked) fixedNote = @"Reverie cannot save new recording requests on this device.";
    else if (history.record == SGCapabilityUnconfirmed || history.query == SGCapabilityUnconfirmed ||
             history.factory == SGCapabilityUnconfirmed) fixedNote = @"Reverie could not confirm support for fixed records.";
    NSString *emptyNote = nil;
    if (emptyBlocked) emptyNote = @"Reverie cannot change these readings on this device.";
    else if (queryBlocked && history.record == SGCapabilityPresent) emptyNote = @"This setting can only block new recording requests on this device.";
    else if (history.query == SGCapabilityPresent && SGCapabilityDisablesControl(history.list))
        emptyNote = @"Supported history queries return no result on this device.";
    else if (history.query == SGCapabilityPresent && history.list == SGCapabilityPresent && recordBlocked)
        emptyNote = @"This setting applies to history queries on this device.";
    else if (history.record == SGCapabilityUnconfirmed || history.query == SGCapabilityUnconfirmed ||
             history.list == SGCapabilityUnconfirmed) emptyNote = @"Reverie could not confirm support for changing these readings.";

    [self addReadingModeRows:rows inheritNote:nil originalTitle:nil
                       fixed:(SGReadingModeChoice){@"Fixed Records", fixedNote ? SGL(fixedNote) : nil, fixedBlocked}
                 unavailable:(SGReadingModeChoice){@"Empty Records", emptyNote ? SGL(emptyNote) : nil, emptyBlocked}];
    return !fixedBlocked;
}
- (void)addAppListRows:(NSMutableArray *)rows {
    BOOL appProcess = ![[self scopeKind] isEqualToString:@"processes"] ||
        SGIsApplicationBundle(SGBundleForProcessExecutable([self scopeIdentifier]));
    SGAppListMethods methods = {0};
    BOOL canHide = appProcess && SGResolveAppListSupport(&methods) == SGCapabilityPresent;
    NSString *note = appProcess ? @"This device uses the system app list." :
                                  @"This setting is available for the main program of an app.";
    if (canHide) {
        BOOL lists = methods.allInstalledApplications || methods.legacyListWithType || methods.enumerateBundles;
        BOOL checks = methods.applicationIsInstalled || methods.proxyIsInstalled || methods.stateIsInstalled;
        if (lists && checks)
            note = @"Hide apps from supported lists and installation checks. Other ways of finding apps may still work.";
        else if (checks)
            note = @"Hidden apps appear uninstalled in supported checks. App lists stay as they are.";
        else
            note = @"Hide apps from supported installed-app lists. Apps can still check for other apps in other ways.";
    }
    [rows addObject:SGGroup(note)];
    [self addReadingModeRows:rows inheritNote:nil originalTitle:@"System App List"
                       fixed:(SGReadingModeChoice){@"Hide Selected Apps", nil, !canHide}
                 unavailable:(SGReadingModeChoice){@"Hide All Apps", nil, !canHide}];
    if (canHide && [[self readMode:nil] isEqual:@"spoof"]) {
        [rows addObject:SGGroup(@"Turn on the switch next to each app you want to hide.")];
        PSSpecifier *selection = [PSSpecifier preferenceSpecifierNamed:SGL(@"Apps to Hide") target:self
                                                                 set:@selector(setHiddenApplications:specifier:)
                                                                 get:@selector(readHiddenApplications:)
                                                              detail:SGHiddenApplicationsController.class cell:PSLinkListCell edit:nil];
        [selection setProperty:@[@{@"sectionType": @"User"}, @{@"sectionType": @"System"}] forKey:@"sections"];
        [selection setProperty:@YES forKey:@"useSearchBar"];
        [selection setProperty:@YES forKey:@"includeIdentifiersInSearch"];
        [selection setProperty:@YES forKey:@"showIdentifiersAsSubtitle"];
        [rows addObject:selection];
    }
}
- (NSArray *)readHiddenApplications:(PSSpecifier *)specifier {
    return [self displayedRule][@"hiddenBundleIdentifiers"] ?: @[];
}
- (void)setHiddenApplications:(NSArray *)identifiers specifier:(PSSpecifier *)specifier {
    if ([self changeRule:^(NSMutableDictionary *rule) {
        rule[@"hiddenBundleIdentifiers"] = identifiers;
    }]) [self reloadSpecifiers];
}
- (void)chooseReadingMode:(NSString *)mode {
    PSSpecifier *choice = [self specifierForID:mode];
    if ([[choice propertyForKey:@"enabled"] boolValue] && ![[self readMode:nil] isEqual:mode])
        [self setMode:mode specifier:choice];
}
- (void)selectInheritedReadings { [self chooseReadingMode:@"inherit"]; }
- (void)selectOriginalReadings { [self chooseReadingMode:@"native"]; }
- (void)selectFixedReadings { [self chooseReadingMode:@"spoof"]; }
- (void)selectUnavailableReadings { [self chooseReadingMode:@"unavailable"]; }
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [super tableView:tableView cellForRowAtIndexPath:indexPath];
    PSSpecifier *specifier = [self specifierAtIndexPath:indexPath];
    NSNumber *selected = [specifier propertyForKey:@"sgReadingModeSelected"];
    if ([specifier propertyForKey:@"iconImage"]) cell.imageView.isAccessibilityElement = NO;
    if (selected) {
        cell.accessoryType = selected.boolValue ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        NSString *count = [specifier propertyForKey:@"sgSelectedAppCount"];
        cell.detailTextLabel.text = count;
        cell.accessibilityValue = count;
        UIAccessibilityTraits traits = cell.accessibilityTraits & ~(UIAccessibilityTraitSelected | UIAccessibilityTraitNotEnabled);
        if (selected.boolValue) traits |= UIAccessibilityTraitSelected;
        if (![[specifier propertyForKey:@"enabled"] boolValue]) traits |= UIAccessibilityTraitNotEnabled;
        cell.accessibilityTraits = traits;
    }
    return cell;
}
- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        if (!self.readingPresentation) [self useReadingConfiguration:SGReadPanelConfiguration()];
        self.title = self.specifier.name;
        NSString *module = [self module];
        NSMutableArray *rows = [NSMutableArray array];
        if ([module isEqual:@"clipboard"] || [module isEqual:@"clipboardAutomatic"]) {
            module = [self addClipboardStatusToRows:rows];
            if (!module) {
                _specifiers = rows;
                return _specifiers;
            }
            [self.specifier setProperty:module forKey:@"sgModule"];
        }
        PSSpecifier *summary = SGGroup([self.readingPresentation detailForModule:module]);
        summary.identifier = @"sgReadingSummary";
        [rows addObject:summary];
        if ([module isEqual:@"clipboard"]) {
            NSArray *modes = [self.scopeKind isEqual:@"defaults"] ? @[@"allow", @"askOnFirstUse", @"askEveryTime", @"deny"] :
                @[@"inherit", @"allow", @"askOnFirstUse", @"askEveryTime", @"deny"];
            NSMutableArray *titles = [NSMutableArray arrayWithCapacity:modes.count];
            for (NSString *mode in modes) [titles addObject:SGClipboardPolicyTitle(mode)];
            PSSpecifier *details = SGGroup(@"These choices apply to recognized checks for copied links when an app first opens after installation, including links the app copied. Other reads and pasting from the menu follow system settings. By default, protection asks on the first such read each time the app runs. Switching apps keeps your answer until the app quits.");
            if (SGClipboardUsesChangeNotifications()) {
                NSString *footer = [NSString stringWithFormat:SGL(@"%1$@\n\n%2$@"),
                    [details propertyForKey:@"footerText"],
                    SGL(@"If any clipboard changes while you are deciding, this read is canceled. You’ll be asked again the next time the app checks in the same way.")];
                [details setProperty:footer forKey:@"footerText"];
            }
            [rows addObject:details];
            PSSpecifier *policy = [PSSpecifier preferenceSpecifierNamed:SGL(@"Automatic Reads") target:self
                set:@selector(setMode:specifier:) get:@selector(readMode:) detail:PSListItemsController.class cell:PSLinkListCell edit:nil];
            [policy setValues:modes titles:titles];
            [rows addObject:policy];
            _specifiers = rows;
            return _specifiers;
        }
        if ([module isEqual:@"clipboardAutomatic"]) {
            NSString *note = @"Some apps check for a copied link when first opened after installation. Blocking covers recognized checks, including links the app copied. Other reads and pasting from the menu follow system settings.";
            [self addReadingModeRows:rows inheritNote:nil originalTitle:@"Use System Behavior"
                               fixed:(SGReadingModeChoice){0}
                         unavailable:(SGReadingModeChoice){@"Block Known Automatic Reads", SGL(note), NO}];
            _specifiers = rows;
            return _specifiers;
        }
        if ([module isEqual:@"appList"]) {
            [self addAppListRows:rows];
            _specifiers = rows;
            return _specifiers;
        }
        BOOL supported = [@[@"battery", @"brightness", @"thermal", @"lowPower", @"proximity", @"orientation", @"motion", @"motionHistory", @"location", @"microphone", @"camera", @"pedometer", @"altimeter", @"activity", @"wifi", @"cellular", @"networkPath", @"research", @"photos", @"url", @"deviceInfo", @"region", @"vpn"] containsObject:module];
        if (!supported) {
            [rows addObject:SGGroup(@"Controls for this feature are not available in this release. Its readings are unchanged.")];
            _specifiers = rows;
            return _specifiers;
        }
        NSString *mode = [self readMode:nil];
        BOOL microphoneModule = [module isEqual:@"microphone"];
        BOOL photosModule = [module isEqual:@"photos"];
        NSString *footer = microphoneModule || photosModule ? nil : @"Original readings leave this feature unchanged. Fixed readings use the values you choose below.";
        if ([module isEqual:@"camera"]) footer = @"Some apps can receive a blank picture with empty face and code results. Camera previews and photos may not work with this setting.";
        if ([module isEqual:@"brightness"]) footer = @"With Fixed Readings, apps using a supported method read the main screen brightness you choose. Adjust the actual brightness in Control Center or Display & Brightness.";
        if ([module isEqual:@"location"]) {
            NSString *mode = [self displayedRule][@"mode"];
            if ([mode isEqual:@"unavailable"])
                footer = @"Apps do not receive a current position or compass reading. Location permissions stay the same.";
            if ([mode isEqual:@"spoof"])
                footer = @"With Fixed Readings, supported visit records show one arrival with no departure. Its location, accuracy, and arrival time stay the same until the app stops and restarts visit monitoring.";
        }
        if ([module isEqual:@"wifi"]) footer = @"Changes apply to some ways apps read network details. They do not change your Wi-Fi connection.";
        if ([module isEqual:@"cellular"]) footer = @"Hide carrier, line, and network type information. This does not turn off mobile data or change system permissions.";
        if ([module isEqual:@"networkPath"]) footer = @"Hide some connection details from apps. Apps can still check whether the network is available.";
        if ([module isEqual:@"research"]) footer = @"With Empty Records selected, supported research features return no records and do not start recording. System permissions stay unchanged.";
        if ([module isEqual:@"deviceInfo"]) footer = @"Choose the basic device details an app receives. This does not change the device or system itself.";
        if ([module isEqual:@"region"]) footer = @"Fixed Region uses the region you enter to set the preferred language. Neutral Region reports English (US), UTC, and the Gregorian calendar.";
        if ([module isEqual:@"vpn"]) footer = @"Choose the VPN status apps read. This setting leaves your connection as it is. Apps can still check for a VPN in other ways.";
        if ([module isEqual:@"url"]) footer = @"Link rules cover supported links to other apps, including App Store product links. Apps can still show a product page in their own window.";
        BOOL recordedMovement = [module isEqual:@"motionHistory"];
        BOOL urlModule = [module isEqual:@"url"];
        BOOL stepsModule = [module isEqual:@"pedometer"], activityModule = [module isEqual:@"activity"];
        BOOL altitudeModule = [module isEqual:@"altimeter"];
        BOOL locationModule = [module isEqual:@"location"];
        SGFitnessCapabilities fitness = {0};
        SGAltitudeCapabilities altitude = {0};
        SGLocationCapabilities location = {0};
        SGCapability stepCount = SGCapabilityPresent, modernSteps = SGCapabilityPresent;
        SGCapability fixedCapability = SGCapabilityPresent, unavailableCapability = SGCapabilityPresent;
        if (stepsModule || activityModule) {
            fitness = SGReadFitnessCapabilities();
            modernSteps = MAX(fitness.pedometer, fitness.pedometerHistory);
            stepCount = MAX(modernSteps, MAX(fitness.legacySteps, fitness.legacyStepsHistory));
            fixedCapability = stepsModule ? MAX(stepCount, fitness.pedometerEvents) : MAX(fitness.activity, fitness.activityHistory);
        } else if (altitudeModule) {
            altitude = SGReadAltitudeCapabilities();
            fixedCapability = MAX(altitude.relativeAltitude, MAX(altitude.pressure, altitude.absoluteAltitude));
        } else if (locationModule) {
            location = SGReadLocationCapabilities();
            fixedCapability = MAX(MAX(location.coordinates, location.altitude), MAX(location.accuracy, location.heading));
            if (fixedCapability == SGCapabilityAbsent) unavailableCapability = SGCapabilityAbsent;
        } else if ([module isEqual:@"wifi"]) {
            SGWiFiCapabilities wifi = SGReadWiFiCapabilities();
            fixedCapability = wifi.fixedData;
            unavailableCapability = wifi.hideDetails;
        } else if ([module isEqual:@"cellular"]) {
            unavailableCapability = SGReadCellularCapability();
        } else if ([module isEqual:@"networkPath"]) {
            unavailableCapability = SGReadNetworkPathCapability();
        } else if (photosModule) {
            fixedCapability = SGReadLimitedPhotosCapability();
        } else if ([module isEqual:@"vpn"]) {
            fixedCapability = unavailableCapability = SGReadVPNCapability();
        }
        if ([@[@"thermal", @"lowPower"] containsObject:module]) footer = @"Fixed readings only change the state apps see. They do not change device temperature, performance, or Low Power Mode. Apps may still be notified when the real state changes.";
        NSString *inheritedURLMode = urlModule && [mode isEqual:@"inherit"] ? [self displayedRule][@"mode"] : nil;
        BOOL canEditFixedRecords = YES;
        if (recordedMovement) {
            [rows addObject:SGGroup(@"Fixed Records uses your current values for periods the app requested. When requests can be saved, Empty Records also remembers them. Requests cover up to 12 hours and are kept for up to three days or until the device restarts.")];
            canEditFixedRecords = [self addRecordedModeRows:rows];
        } else {
            [rows addObject:SGGroup(footer)];
            NSString *fixedTitle = microphoneModule ? @"Silence" : ([module isEqual:@"camera"] ? @"Blank Picture" : @"Fixed Readings");
            NSString *unavailableTitle = nil;
            if ([@[@"cellular", @"networkPath"] containsObject:module]) {
                fixedTitle = nil;
                unavailableTitle = [module isEqual:@"networkPath"] ? @"Hide Connection Type" : @"Hide Details";
            } else if ([module isEqual:@"research"]) {
                fixedTitle = nil;
                unavailableTitle = @"Empty Records";
            } else if ([module isEqual:@"url"]) {
                fixedTitle = @"Control Links";
                unavailableTitle = @"Block All Links";
            } else if (photosModule) {
                fixedTitle = @"Report Full Access";
            } else if ([module isEqual:@"deviceInfo"]) {
                fixedTitle = @"Fixed Details";
                unavailableTitle = @"Hide Details";
            } else if ([module isEqual:@"region"]) {
                fixedTitle = @"Fixed Region";
                unavailableTitle = @"Neutral Region";
            } else if ([module isEqual:@"vpn"]) {
                fixedTitle = @"Fixed Status";
                unavailableTitle = @"Report Off";
            } else if ([@[@"battery", @"proximity", @"orientation", @"location"] containsObject:module]) {
                unavailableTitle = @"No Readings";
            } else if ([module isEqual:@"wifi"]) {
                unavailableTitle = @"No Network Details";
            }
            NSString *fixedNote = SGFixedReadingAvailabilityNote(fixedCapability);
            NSString *fixedDetail = nil;
            if (photosModule) {
                fixedNote = @"When Photos access is limited, the app sees Full Access and can still read only the photos and videos you selected.";
                fixedDetail = SGReadingAvailabilityNote(fixedCapability);
            } else if (microphoneModule) {
                fixedNote = @"Turning on Silence may end an ongoing recording. Apps that record and play sound together may pause both. Other apps may receive silent audio.";
                fixedDetail = SGScreenSharingSilenceNote();
            } else if ([module isEqual:@"vpn"])
                fixedNote = SGReadingAvailabilityNote(fixedCapability);
            if (stepsModule && SGCapabilityDisablesControl(stepCount) && fitness.pedometerEvents == SGCapabilityPresent)
                fixedNote = @"On this device, this setting can only block pause and resume updates from step tracking.";
            NSString *unavailableNote = SGReadingAvailabilityNote(unavailableCapability);
            if (fixedNote || unavailableNote) {
                NSString *fixedDescription = fixedNote ? SGL(fixedNote) : nil;
                if (fixedDetail) fixedDescription = [fixedDescription stringByAppendingFormat:@"\n\n%@", SGL(fixedDetail)];
                [self addReadingModeRows:rows inheritNote:nil originalTitle:nil
                                   fixed:(SGReadingModeChoice){fixedTitle, fixedDescription, SGCapabilityDisablesControl(fixedCapability)}
                             unavailable:(SGReadingModeChoice){unavailableTitle, unavailableNote ? SGL(unavailableNote) : nil, SGCapabilityDisablesControl(unavailableCapability)}];
            } else {
                NSMutableArray *modes = [NSMutableArray array], *titles = [NSMutableArray array];
                if (![[self scopeKind] isEqual:@"defaults"]) {
                    [modes addObject:@"inherit"]; [titles addObject:SGL(@"Use Defaults")];
                }
                [modes addObject:@"native"]; [titles addObject:SGL(@"Original Readings")];
                if (fixedTitle) { [modes addObject:@"spoof"]; [titles addObject:SGL(fixedTitle)]; }
                if (unavailableTitle) { [modes addObject:@"unavailable"]; [titles addObject:SGL(unavailableTitle)]; }
                PSSpecifier *readings = [PSSpecifier preferenceSpecifierNamed:SGL(@"Readings") target:self set:@selector(setMode:specifier:) get:@selector(readMode:) detail:PSListItemsController.class cell:PSLinkListCell edit:nil];
                [readings setValues:modes titles:titles];
                UIImage *image = SGReadingModeImage(module, mode, CGSizeMake(26, 26));
                if (image) [readings setProperty:image forKey:@"iconImage"];
                [rows addObject:readings];
            }
        }
        if ([[self.specifier propertyForKey:@"sgCapability"] isEqual:@(SGCapabilityUnconfirmed)]) {
            NSString *note = @"Reverie could not confirm support for changing these readings.";
            if ([module isEqual:@"research"])
                note = @"Reverie could not confirm which research reading methods this device offers.";
            if ([module isEqual:@"thermal"])
                note = @"Reverie could not confirm support for all heat readings. Some camera readings also use this setting.";
            [rows addObject:SGGroup(note)];
        }
        if ([module isEqual:@"motion"] && SGReadMotionCapability() != SGCapabilityPresent) {
            [rows addObject:SGGroup(@"Reverie could not confirm which movement readings can use the angles set here.")];
        } else if ([module isEqual:@"microphone"] && SGReadMicrophoneCapability() != SGCapabilityPresent) {
            [rows addObject:SGGroup(@"Reverie could not confirm support for the main microphone reading methods.")];
        } else if ([module isEqual:@"camera"] && SGReadCameraCapability() != SGCapabilityPresent) {
            [rows addObject:SGGroup(@"Reverie could not confirm support for the main photo reading methods.")];
        }
        if (urlModule) {
            SGCapability cards = SGReadStoreRecommendationCapability();
            NSString *note = @"Settings could not confirm whether apps can show App Store recommendation cards on this device.";
            if (cards == SGCapabilityPresent)
                note = @"On an App Store recommendation card, Open can launch an installed app directly. Settings cannot confirm which product links on the card will follow your rules.";
            else if (cards == SGCapabilityAbsent)
                note = @"App Store recommendation cards are unavailable on this device.";
            [rows addObject:SGGroup(note)];
        }
        if ([self.readingPresentation.configuration count] && [[self displayedRule][@"mode"] isEqual:@"unavailable"]) {
            if ([module isEqual:@"battery"]) [rows addObject:SGGroup(@"When this preset applies, supported battery readings have no charge level or charging state.")];
            if ([module isEqual:@"proximity"]) [rows addObject:SGGroup(@"When this preset applies, supported proximity readings report monitoring off.")];
        }
        if ([module isEqual:@"camera"]) {
            SGCapability graph = SGReadCaptureGraphCapability();
            NSString * const videoNotes[] = {
                [SGCapabilityAbsent] = @"This system lacks a video capture feature needed for black frames.",
                [SGCapabilityIncompatible] = @"Reverie cannot provide black frames through standard video capture on this system.",
                [SGCapabilityUnconfirmed] = @"Reverie could not confirm support for black frames in standard video capture.",
            };
            if (graph != SGCapabilityPresent) [rows addObject:SGGroup(videoNotes[graph])];
            SGCameraInterfaceCapabilities camera = SGReadCameraInterfaceCapabilities();
            NSString * const pickerNotes[] = {
                [SGCapabilityAbsent] = @"The built-in photo and video screen is unavailable.",
                [SGCapabilityIncompatible] = @"Reverie cannot cancel the built-in photo and video screen on this system.",
                [SGCapabilityUnconfirmed] = @"Reverie could not confirm support for cancelling the built-in photo and video screen.",
                [SGCapabilityPresent] = @"The built-in photo and video screen cancels when opened with Blank Picture.",
            };
            NSString * const scannerNotes[] = {
                [SGCapabilityAbsent] = @"The built-in document scanner is unavailable.",
                [SGCapabilityIncompatible] = @"Reverie cannot cancel newly opened document scans on this system.",
                [SGCapabilityUnconfirmed] = @"Reverie could not confirm cancellation when opening a document scan.",
                [SGCapabilityPresent] = @"New document scans cancel when opened with Blank Picture.",
            };
            [rows addObject:SGGroup(pickerNotes[camera.systemPicker])];
            [rows addObject:SGGroup(camera.documentScannerUsesDefaultFactory ?
                @"Prepared to cancel new document scans opened through the default system scanner." : scannerNotes[camera.documentScanner])];
            NSString * const arNotes[] = {
                [SGCapabilityAbsent] = @"This system lacks a feature needed to keep blank pictures coming in AR apps.",
                [SGCapabilityIncompatible] = @"Reverie cannot provide both ongoing blank pictures and a fixed position in AR apps on this system.",
                [SGCapabilityUnconfirmed] = @"Reverie could not confirm whether AR apps can keep receiving blank pictures and a fixed position.",
                [SGCapabilityPresent] = @"With Blank Picture, supported AR apps keep receiving blank pictures at a fixed position and use the angles set under Movement. The camera can stay on.",
            };
            [rows addObject:SGGroup(arNotes[SGReadARWorldTrackingCapability()])];
        }
        BOOL movement = [module isEqual:@"motion"];
        if (movement || [mode isEqual:@"spoof"] || [inheritedURLMode isEqual:@"spoof"]) {
            [rows addObject:SGGroup(nil)];
            if ([module isEqual:@"battery"]) {
                [self addNumber:rows title:@"Battery Level (%)" key:@"level" minimum:0 maximum:100 scale:100];
                [self addChoice:rows title:@"Charging State" key:@"state" values:@[@1,@2,@3] titles:@[@"Unplugged",@"Charging",@"Full"]];
            } else if ([module isEqual:@"brightness"]) {
                [self addNumber:rows title:@"Brightness (%)" key:@"level" minimum:0 maximum:100 scale:100];
            } else if ([module isEqual:@"thermal"]) {
                [self addChoice:rows title:@"Heat Level" key:@"state" values:@[@0,@1,@2,@3] titles:@[@"Normal",@"Warm",@"Hot",@"Overheated"]];
            } else if ([module isEqual:@"lowPower"]) {
                [self addSwitch:rows title:@"Low Power Mode" key:@"enabled"];
            } else if ([module isEqual:@"proximity"]) {
                [self addChoice:rows title:@"Object Position" key:@"near" values:@[@NO,@YES] titles:@[@"Always Far",@"Always Near"]];
            } else if ([module isEqual:@"orientation"]) {
                [self addChoice:rows title:@"Orientation" key:@"value" values:@[@1,@2,@3,@4,@5,@6] titles:@[@"Portrait",@"Upside Down",@"Landscape Left",@"Landscape Right",@"Face Up",@"Face Down"]];
            } else if (movement) {
                BOOL inherited = [mode isEqual:@"inherit"];
                if (movement) [rows addObject:SGGroup(inherited ?
                    @"Angles follow your defaults. Choose Original Readings or Fixed Readings to set separate angles." :
                    @"Set the angles for fixed movement and for supported AR apps using Blank Picture. Enter degrees.")];
                NSUInteger firstAngle = rows.count;
                [self addNumber:rows title:@"Turn" key:@"yaw" minimum:-180 maximum:180 scale:1];
                [self addNumber:rows title:@"Tilt Forward" key:@"pitch" minimum:-90 maximum:90 scale:1];
                [self addNumber:rows title:@"Tilt Sideways" key:@"roll" minimum:-180 maximum:180 scale:1];
                if (inherited)
                    for (NSUInteger i = firstAngle; i < rows.count; i++)
                        [(PSSpecifier *)rows[i] setProperty:@NO forKey:@"enabled"];
            } else if (urlModule) {
                BOOL inherited = [mode isEqual:@"inherit"];
                NSUInteger firstURLField = rows.count;
                [rows addObject:SGGroup(@"Detection and opening use separate rules. A blocked detection returns no, while an allowed detection does not grant permission to open the link.")];
                [self addChoice:rows title:@"Detection Default" key:@"probeDefaultAction"
                          values:@[@"block", @"allow"] titles:@[@"Block", @"Allow"]];
                [self addURLSchemes:rows title:@"Detection Allowed Link Types" key:@"probeAllowedSchemes"];
                [self addURLSchemes:rows title:@"Detection Blocked Link Types" key:@"probeBlockedSchemes"];
                [rows addObject:SGGroup(@"Blocked link types take priority. With Ask, a link stays in the webpage if Reverie cannot tell whether it will open another app. Requests that cannot wait for confirmation are blocked.")];
                [self addChoice:rows title:@"Other Links" key:@"defaultAction"
                          values:@[@"block", @"allow", @"ask"] titles:@[@"Block", @"Allow", @"Ask"]];
                [self addSwitch:rows title:@"Ask Every Time" key:@"askEveryTime"];
                [self addURLSchemes:rows title:@"Allowed Link Types" key:@"allowedSchemes"];
                [self addURLSchemes:rows title:@"Blocked Link Types" key:@"blockedSchemes"];
                if (inherited)
                    for (NSUInteger i = firstURLField; i < rows.count; i++)
                        [(PSSpecifier *)rows[i] setProperty:@NO forKey:@"enabled"];
            } else if ([module isEqual:@"deviceInfo"]) {
                [self addText:rows title:@"Device Name" key:@"name"];
                [self addText:rows title:@"Model" key:@"model"];
                [self addText:rows title:@"System Name" key:@"systemName"];
                [self addText:rows title:@"System Version" key:@"systemVersion"];
                [self addText:rows title:@"Localized Model" key:@"localizedModel"];
                [self addText:rows title:@"Vendor Identifier" key:@"vendorID"];
            } else if ([module isEqual:@"region"]) {
                [self addText:rows title:@"Locale" key:@"locale"];
                [self addText:rows title:@"Time Zone" key:@"timeZone"];
                [self addText:rows title:@"Calendar" key:@"calendar"];
            } else if ([module isEqual:@"vpn"]) {
                [self addSwitch:rows title:@"Connected" key:@"connected"];
                if (SGCapabilityDisablesControl(fixedCapability))
                    [(PSSpecifier *)rows.lastObject setProperty:@NO forKey:@"enabled"];
            } else if ([module isEqual:@"motionHistory"]) {
                NSUInteger firstAxisField = rows.count;
                [self addNumber:rows title:@"X Axis (g)" key:@"x" minimum:-INFINITY maximum:INFINITY scale:1];
                [self addNumber:rows title:@"Y Axis (g)" key:@"y" minimum:-INFINITY maximum:INFINITY scale:1];
                [self addNumber:rows title:@"Z Axis (g)" key:@"z" minimum:-INFINITY maximum:INFINITY scale:1];
                if (!canEditFixedRecords)
                    for (NSUInteger i = firstAxisField; i < rows.count; i++)
                        [(PSSpecifier *)rows[i] setProperty:@NO forKey:@"enabled"];
            } else if (locationModule) {
                const struct {
                    NSString *__unsafe_unretained title;
                    NSString *__unsafe_unretained key;
                    double minimum, maximum;
                    SGCapability capability;
                } fields[] = {
                    {@"Latitude", @"latitude", -90, 90, location.coordinates},
                    {@"Longitude", @"longitude", -180, 180, location.coordinates},
                    {@"Altitude (m)", @"altitude", -INFINITY, INFINITY, location.altitude},
                    {@"Accuracy (m)", @"accuracy", 0, INFINITY, location.accuracy},
                    {@"Direction (°)", @"heading", 0, 360, location.heading},
                };
                SGCapability previous = SGCapabilityPresent;
                for (NSUInteger i = 0; i < sizeof(fields) / sizeof(*fields); i++) {
                    SGCapability capability = fields[i].capability;
                    if (capability != previous)
                        [rows addObject:SGGroup(SGFixedReadingAvailabilityNote(capability))];
                    [self addNumber:rows title:fields[i].title key:fields[i].key
                            minimum:fields[i].minimum maximum:fields[i].maximum scale:1];
                    PSSpecifier *field = rows.lastObject;
                    if ([fields[i].key isEqual:@"heading"]) [field setProperty:@YES forKey:@"sgMaximumExclusive"];
                    if (SGCapabilityDisablesControl(capability)) [field setProperty:@NO forKey:@"enabled"];
                    previous = capability;
                }
                if (!SGCapabilityDisablesControl(location.heading))
                    [rows addObject:SGGroup(@"North is 0°, east is 90°, south is 180°, and west is 270°.")];
                else [rows addObject:SGGroup(nil)];
                PSSpecifier *preset = [PSSpecifier preferenceSpecifierNamed:SGL(@"Use White House Location") target:self set:NULL get:NULL detail:nil cell:PSButtonCell edit:nil];
                preset.buttonAction = @selector(useLocationPreset);
                if (SGCapabilityDisablesControl(location.coordinates)) [preset setProperty:@NO forKey:@"enabled"];
                [rows addObject:preset];
            } else if (stepsModule) {
                [rows addObject:SGGroup(@"Apps receive the same totals for supported live and past readings.")];
                SGCapability live = MAX(fitness.pedometer, fitness.legacySteps);
                SGCapability history = MAX(fitness.pedometerHistory, fitness.legacyStepsHistory);
                NSString *note = SGFitnessReadingCoverageNote(live, history);
                if (note) [rows addObject:SGGroup(note)];
                NSUInteger countField = rows.count;
                [self addCount:rows title:@"Step Count" key:@"steps"];
                if (SGCapabilityDisablesControl(stepCount)) [(PSSpecifier *)rows[countField] setProperty:@NO forKey:@"enabled"];
                if (modernSteps != stepCount)
                    [rows addObject:SGGroup(SGFixedReadingAvailabilityNote(modernSteps))];
                NSUInteger firstOtherField = rows.count;
                [self addNumber:rows title:@"Distance (m)" key:@"distance" minimum:0 maximum:INFINITY scale:1];
                [self addCount:rows title:@"Floors Up" key:@"floorsAscended"];
                [self addCount:rows title:@"Floors Down" key:@"floorsDescended"];
                if (SGCapabilityDisablesControl(modernSteps))
                    for (NSUInteger i = firstOtherField; i < rows.count; i++)
                        [(PSSpecifier *)rows[i] setProperty:@NO forKey:@"enabled"];
            } else if (altitudeModule) {
                [rows addObject:SGGroup(@"The first height change is zero. Later readings use the fixed height change and air pressure. Apps that read the barometer directly also receive the fixed temperature. Absolute altitude uses its own values and is measured from sea level. Support varies by reading method.")];
                const struct {
                    NSString *__unsafe_unretained title;
                    NSString *__unsafe_unretained key;
                    SGCapability capability;
                    BOOL positive;
                } fields[] = {
                    {@"Height Change (m)", @"relativeAltitude", altitude.relativeAltitude, NO},
                    {@"Air Pressure (kPa)", @"pressure", altitude.pressure, YES},
                    {@"Barometer Temperature (°C)", @"temperature", altitude.temperature, NO},
                };
                SGCapability previous = SGCapabilityPresent;
                for (NSUInteger i = 0; i < sizeof(fields) / sizeof(*fields); i++) {
                    SGCapability capability = fields[i].capability;
                    if (capability != previous)
                        [rows addObject:SGGroup(SGFixedReadingAvailabilityNote(capability))];
                    // Direct barometer samples store temperature as a float.
                    double maximum = [fields[i].key isEqual:@"temperature"] ? FLT_MAX : INFINITY;
                    [self addNumber:rows title:fields[i].title key:fields[i].key
                            minimum:fields[i].positive ? 0 : -maximum maximum:maximum scale:1];
                    PSSpecifier *field = rows.lastObject;
                    if (fields[i].positive) [field setProperty:@YES forKey:@"sgMinimumExclusive"];
                    if (SGCapabilityDisablesControl(capability)) [field setProperty:@NO forKey:@"enabled"];
                    previous = capability;
                }
                SGCapability absolute = altitude.absoluteAltitude;
                NSString *absoluteReason = nil;
                if (absolute == SGCapabilityAbsent)
                    absoluteReason = @"This device does not offer absolute altitude readings.";
                else if (absolute == SGCapabilityIncompatible)
                    absoluteReason = @"Reverie cannot provide fixed absolute altitude for this device’s reading method.";
                else if (absolute == SGCapabilityUnconfirmed)
                    absoluteReason = @"Reverie could not confirm support for fixed absolute altitude.";
                [rows addObject:SGGroup(absoluteReason)];
                NSUInteger firstAbsoluteField = rows.count;
                [self addNumber:rows title:@"Absolute Altitude (m)" key:@"absoluteAltitude" minimum:-INFINITY maximum:INFINITY scale:1];
                [self addNumber:rows title:@"Altitude Uncertainty (m)" key:@"absoluteAccuracy" minimum:0 maximum:INFINITY scale:1];
                [self addNumber:rows title:@"Altitude Precision (m)" key:@"absolutePrecision" minimum:0 maximum:INFINITY scale:1];
                if (SGCapabilityDisablesControl(absolute))
                    for (NSUInteger i = firstAbsoluteField; i < rows.count; i++)
                        [(PSSpecifier *)rows[i] setProperty:@NO forKey:@"enabled"];
            } else if (activityModule) {
                [rows addObject:SGGroup(@"Choose the activities apps see. More than one activity can be selected.")];
                NSString *note = SGFitnessReadingCoverageNote(fitness.activity, fitness.activityHistory);
                if (note) [rows addObject:SGGroup(note)];
                NSUInteger firstActivityField = rows.count;
                [self addSwitch:rows title:@"Unknown Activity" key:@"unknown"];
                [self addSwitch:rows title:@"Still" key:@"stationary"];
                [self addSwitch:rows title:@"Walking" key:@"walking"];
                [self addSwitch:rows title:@"Running" key:@"running"];
                [self addSwitch:rows title:@"In a Vehicle" key:@"automotive"];
                [self addSwitch:rows title:@"Cycling" key:@"cycling"];
                [self addChoice:rows title:@"Confidence" key:@"confidence" values:@[@0,@1,@2] titles:@[@"Low",@"Medium",@"High"]];
                if (SGCapabilityDisablesControl(fixedCapability))
                    for (NSUInteger i = firstActivityField; i < rows.count; i++)
                        [(PSSpecifier *)rows[i] setProperty:@NO forKey:@"enabled"];
            } else if ([module isEqual:@"wifi"]) {
                NSUInteger firstNetworkField = rows.count;
                [self addText:rows title:@"Network Name" key:@"ssid"];
                [self addText:rows title:@"Access Point Address" key:@"bssid"];
                if (SGCapabilityDisablesControl(fixedCapability))
                    for (NSUInteger i = firstNetworkField; i < rows.count; i++)
                        [(PSSpecifier *)rows[i] setProperty:@NO forKey:@"enabled"];
            }
        }
        _specifiers = rows;
    }
    return _specifiers;
}
- (id)readMode:(PSSpecifier *)specifier {
    if (!self.readingPresentation.configuration) return nil;
    NSString *mode = [[self scopeKind] isEqual:@"defaults"] ? [self displayedRule][@"mode"] : [self storedRule][@"mode"] ?: @"inherit";
    if ([[self module] isEqual:@"photos"] && [mode isEqual:@"unavailable"]) return @"native";
    return mode;
}
- (void)setMode:(NSString *)value specifier:(PSSpecifier *)specifier {
    if ([self changeRule:^(NSMutableDictionary *rule) { rule[@"mode"] = value; }]) [self reloadSpecifiers];
    else [self reloadSpecifier:specifier];
}
- (void)refreshParameterRow:(PSSpecifier *)specifier {
    NSString *summary = [[self specifierForID:@"sgReadingSummary"] propertyForKey:@"footerText"];
    if (![summary isEqual:[self.readingPresentation detailForModule:self.module]]) [self reloadSpecifiers];
    else [self reloadSpecifier:specifier];
}
- (id)readText:(PSSpecifier *)specifier {
    id value = [self displayedRule][[specifier propertyForKey:@"sgParameter"]];
    if ([value isKindOfClass:NSArray.class]) return [value componentsJoinedByString:@", "];
    return value ?: @"";
}
- (void)setText:(NSString *)text specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"sgParameter"];
    if ([[specifier propertyForKey:@"sgURLSchemes"] boolValue]) {
        NSMutableArray<NSString *> *schemes = [NSMutableArray array];
        NSCharacterSet *separator = [NSCharacterSet characterSetWithCharactersInString:@",; \n\t"];
        for (NSString *part in [text componentsSeparatedByCharactersInSet:separator]) {
            NSString *scheme = part.lowercaseString;
            if (!scheme.length) continue;
            if (!SGValidURLScheme(scheme)) {
                UIAlertController *alert = [UIAlertController alertControllerWithTitle:SGL(@"Check This Value")
                                                                                 message:SGL(@"Enter valid link types separated by commas.")
                                                                          preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:SGL(@"OK") style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:alert animated:YES completion:nil];
                [self reloadSpecifier:specifier];
                return;
            }
            if ([schemes containsObject:scheme]) continue;
            [schemes addObject:scheme];
        }
        [self changeRule:^(NSMutableDictionary *rule) { rule[key] = schemes; }];
        [self refreshParameterRow:specifier];
        return;
    }
    BOOL ssid = [key isEqual:@"ssid"], bssid = [key isEqual:@"bssid"];
    BOOL vendorID = [key isEqual:@"vendorID"];
    BOOL timeZone = [key isEqual:@"timeZone"], calendar = [key isEqual:@"calendar"];
    BOOL invalidTimeZone = timeZone && (!text.length || ![NSTimeZone timeZoneWithName:text]);
    BOOL invalidCalendar = calendar && (!text.length || ![NSCalendar calendarWithIdentifier:text]);
    if ((ssid && !SGValidWiFiSSID(text)) || (bssid && !SGValidWiFiBSSID(text)) ||
        (vendorID && (text.length != 36 || ![[NSUUID alloc] initWithUUIDString:text])) ||
        invalidTimeZone || invalidCalendar ||
        (!ssid && !bssid && text.length > 128)) {
        NSString *message;
        if (ssid) {
            message = text.length ? SGL(@"The network name is too long. Try a shorter name.") : SGL(@"Enter a network name.");
        } else if (bssid) {
            message = SGL(@"Enter an address in the form 02:00:00:00:00:01.");
        } else if (vendorID) {
            message = SGL(@"Enter a UUID in the form 00000000-0000-0000-0000-000000000000.");
        } else if (invalidTimeZone) {
            message = SGL(@"Enter a time zone such as UTC or Asia/Tokyo.");
        } else if (invalidCalendar) {
            message = SGL(@"Enter a calendar such as gregorian or buddhist.");
        } else {
            message = SGL(@"Enter a shorter value.");
        }
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:SGL(@"Check This Value") message:message preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:SGL(@"OK") style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        [self reloadSpecifier:specifier];
        return;
    }
    [self changeRule:^(NSMutableDictionary *rule) { rule[key] = text; }];
    [self refreshParameterRow:specifier];
}
- (id)readNumber:(PSSpecifier *)specifier {
    NSNumber *value = [self displayedRule][[specifier propertyForKey:@"sgParameter"]];
    if (!value) return @"";
    NSNumberFormatter *formatter = [NSNumberFormatter new];
    formatter.locale = NSLocale.currentLocale;
    formatter.numberStyle = NSNumberFormatterDecimalStyle;
    formatter.usesGroupingSeparator = NO;
    formatter.maximumFractionDigits = 12;
    return [formatter stringFromNumber:@([value doubleValue] * [[specifier propertyForKey:@"sgScale"] doubleValue])];
}
- (void)setNumber:(NSString *)text specifier:(PSSpecifier *)specifier {
    NSNumberFormatter *formatter = [NSNumberFormatter new];
    formatter.locale = NSLocale.currentLocale;
    formatter.numberStyle = NSNumberFormatterDecimalStyle;
    id number = nil;
    NSRange range = NSMakeRange(0, text.length);
    NSError *parseError;
    BOOL parsed = [formatter getObjectValue:&number forString:text range:&range error:&parseError];
    double value = [number doubleValue];
    double minimum = [[specifier propertyForKey:@"sgMinimum"] doubleValue];
    double maximum = [[specifier propertyForKey:@"sgMaximum"] doubleValue];
    BOOL maximumExclusive = [[specifier propertyForKey:@"sgMaximumExclusive"] boolValue];
    BOOL minimumExclusive = [[specifier propertyForKey:@"sgMinimumExclusive"] boolValue];
    BOOL integer = [[specifier propertyForKey:@"sgInteger"] boolValue];
    if (!parsed || !number || range.length != text.length || !isfinite(value) || value < minimum || value > maximum || (maximumExclusive && value == maximum) || (minimumExclusive && value == minimum) || (integer && floor(value) != value)) {
        NSString *message;
        if (!parsed || !number || range.length != text.length || !isfinite(value)) {
            message = SGL(@"Enter a valid number.");
        } else if (maximumExclusive) {
            message = SGL(@"Enter an angle of at least 0° and less than 360°.");
        } else if (minimumExclusive) {
            message = SGL(@"Enter a number greater than zero.");
        } else if (integer && floor(value) != value) {
            message = SGL(@"Enter a whole number.");
        } else if (!isfinite(maximum)) {
            message = SGL(@"Enter zero or a positive number.");
        } else {
            message = [NSString stringWithFormat:SGL(@"Enter a number from %1$@ to %2$@."), @(minimum), @(maximum)];
        }
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:SGL(@"Check This Value") message:message preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:SGL(@"OK") style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        [self reloadSpecifier:specifier];
        return;
    }
    value /= [[specifier propertyForKey:@"sgScale"] doubleValue];
    [self changeRule:^(NSMutableDictionary *rule) { rule[[specifier propertyForKey:@"sgParameter"]] = @(value); }];
    [self refreshParameterRow:specifier];
}
- (id)readParameter:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"sgParameter"];
    NSDictionary *rule = [self displayedRule];
    if ([key isEqual:@"defaultAction"] && [rule[key] isEqual:@"ask"] && ![rule[@"prompt"] boolValue])
        return @"block";
    return rule[key];
}
- (void)setParameter:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"sgParameter"];
    [self changeRule:^(NSMutableDictionary *rule) {
        rule[key] = value;
        if ([key isEqual:@"defaultAction"] && [value isEqual:@"ask"]) rule[@"prompt"] = @YES;
    }];
    [self refreshParameterRow:specifier];
}
- (void)useLocationPreset {
    if ([self changeRule:^(NSMutableDictionary *rule) {
        rule[@"latitude"] = @38.8977;
        rule[@"longitude"] = @(-77.0365);
    }]) [self reloadSpecifiers];
}
@end

@interface SGEmptyProgramsHeader : UIStackView <PSHeaderFooterView>
@end

@implementation SGEmptyProgramsHeader
- (instancetype)initWithSpecifier:(PSSpecifier *)specifier {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    self.alignment = UIStackViewAlignmentCenter;
    self.spacing = 8;
    self.layoutMarginsRelativeArrangement = YES;
    self.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(8, 16, 8, 16);
    UIImageView *art = [[UIImageView alloc] initWithImage:SGArtworkImage(SGArtworkEmpty, CGSizeMake(64, 40))];
    art.isAccessibilityElement = NO;
    [self addArrangedSubview:art];
    [art.widthAnchor constraintEqualToConstant:64].active = YES;
    [art.heightAnchor constraintEqualToConstant:40].active = YES;
    UILabel *message = [UILabel new];
    message.text = SGL(@"No separate programs have been added.");
    message.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    message.adjustsFontForContentSizeCategory = YES;
    message.numberOfLines = 0;
    [self addArrangedSubview:message];
    return self;
}
- (CGFloat)preferredHeightForWidth:(CGFloat)width {
    return [self systemLayoutSizeFittingSize:CGSizeMake(width, UILayoutFittingCompressedSize.height)
              withHorizontalFittingPriority:UILayoutPriorityRequired verticalFittingPriority:UILayoutPriorityFittingSizeLevel].height;
}
@end

@implementation SGProcessesController
- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        self.title = SGL(@"Other Programs");
        NSMutableArray *rows = [NSMutableArray arrayWithObject:SGGroup(@"Add the full location of a program only if you need a separate exception for it.")];
        NSDictionary *configuration = SGReadPanelConfiguration();
        NSDictionary *processes = configuration[@"processes"];
        for (NSString *path in [[processes allKeys] sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
            PSSpecifier *group = SGGroup(nil);
            [group setProperty:path forKey:@"footerText"];
            [rows addObject:group];
            PSSpecifier *row = SGLink(path.lastPathComponent, SGScopeController.class);
            row.name = path.lastPathComponent;
            [row setProperty:@"processes" forKey:@"sgScope"];
            [row setProperty:path forKey:@"sgIdentifier"];
            [rows addObject:row];
        }
        PSSpecifier *actions = SGGroup(configuration ? nil : @"Settings have not been read yet.");
        if (configuration && processes.count == 0)
            [actions setProperty:NSStringFromClass(SGEmptyProgramsHeader.class) forKey:@"headerCellClass"];
        [rows addObject:actions];
        PSSpecifier *add = [PSSpecifier preferenceSpecifierNamed:SGL(@"Add Program…") target:self set:NULL get:NULL detail:nil cell:PSButtonCell edit:nil];
        add.buttonAction = @selector(addProgram);
        [rows addObject:add];
        _specifiers = rows;
    }
    return _specifiers;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadSpecifiers];
}
- (void)addProgram {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:SGL(@"Add Program") message:SGL(@"Enter the program’s full location.") preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = SGL(@"Program Location");
        field.accessibilityLabel = SGL(@"Program Location");
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:SGL(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:SGL(@"Add") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *path = alert.textFields.firstObject.text;
        NSArray *components = path.pathComponents;
        if (![path hasPrefix:@"/"] || [path isEqual:@"/"] || [components containsObject:@".."] || [components containsObject:@"."] || [path hasSuffix:@"/"]) {
            SGShowError(self, SGL(@"Enter a full program location, beginning with /."));
            return;
        }
        NSMutableDictionary *configuration = SGEditableConfiguration(self);
        if (!configuration) return;
        NSMutableDictionary *processes = configuration[@"processes"];
        if (!processes) configuration[@"processes"] = processes = [NSMutableDictionary dictionary];
        if (!processes[path]) processes[path] = [NSMutableDictionary dictionary];
        NSError *error;
        if (SGWritePanelConfiguration(configuration, &error)) {
            [self reloadSpecifiers];
            SGScopeController *detail = [SGScopeController new];
            PSSpecifier *specifier = SGLink(path.lastPathComponent, nil);
            specifier.name = path.lastPathComponent;
            [specifier setProperty:@"processes" forKey:@"sgScope"];
            [specifier setProperty:path forKey:@"sgIdentifier"];
            detail.specifier = specifier;
            [self.navigationController pushViewController:detail animated:YES];
        } else {
            SGShowError(self, SGL(@"Your changes were not saved. Please try again."));
        }
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}
@end
