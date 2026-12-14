#import "SGCheckController.h"
#import "SGCheckNavigation.h"
#import "SGDashboardGraphic.h"
#import "SGProbe.h"
#import "../Shared/SGArtwork.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMotion/CoreMotion.h>

typedef NS_ENUM(NSInteger, SGCard) {
    SGCardPose, SGCardCompass, SGCardRotation, SGCardAcceleration, SGCardField, SGCardSound,
    SGCardCamera, SGCardDepth, SGCardLocation, SGCardHeight, SGCardSteps, SGCardNetwork,
    SGCardBattery, SGCardBrightness, SGCardCount, SGCardNoMedia = -1,
};

static NSString *SGL(NSString *key) { return NSLocalizedString(key, nil); }

static UIColor *SGInkColor(uint32_t light, uint32_t dark) {
    UIColor *(^color)(uint32_t) = ^UIColor *(uint32_t rgb) {
        return [UIColor colorWithRed:((rgb >> 16) & 255) / 255.0
                               green:((rgb >> 8) & 255) / 255.0 blue:(rgb & 255) / 255.0 alpha:1];
    };
    if (@available(iOS 13.0, *)) {
        return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
            return color(traits.userInterfaceStyle == UIUserInterfaceStyleDark ? dark : light);
        }];
    }
    return color(light);
}

typedef struct { CGFloat x, width, gap, unit; } SGGrid;

static SGGrid SGGridMake(CGFloat x, CGFloat width, CGFloat gap) {
    return (SGGrid){x, width, gap, (width - 11 * gap) / 12.0};
}

static CGRect SGGridFrame(SGGrid grid, NSInteger column, NSInteger span, CGFloat y, CGFloat height) {
    return CGRectMake(round(grid.x + column * (grid.unit + grid.gap)), y,
                      round(span * grid.unit + (span - 1) * grid.gap), height);
}

static CGFloat SGRow(SGGrid grid, CGFloat proportion) {
    return MAX(46, round(grid.width * proportion));
}

@interface SGDashboardLayout : UICollectionViewLayout
@property (nonatomic) SGCard mediaCard;
@property (nonatomic) CGFloat mediaAspectRatio;
@end

@implementation SGDashboardLayout {
    NSArray<UICollectionViewLayoutAttributes *> *_attributes;
    CGSize _contentSize;
}
- (void)prepareLayout {
    [super prepareLayout];
    CGSize viewport = self.collectionView.bounds.size;
    if (viewport.width <= 14) return;
    const CGFloat margin = 7, gap = 5;
    BOOL wide = viewport.width >= 600 && viewport.width > viewport.height;
    CGFloat width = MIN(viewport.width - 2 * margin, wide ? 880 : 490);
    CGFloat x = floor((viewport.width - width) / 2);
    CGFloat leftWidth = wide ? floor((width - gap) * 0.47) : width;
    SGGrid left = SGGridMake(x, leftWidth, gap);
    SGGrid right = wide ? SGGridMake(x + leftWidth + gap, width - leftWidth - gap, gap) : left;
    CGRect frames[SGCardCount];
    CGFloat y = margin;
    CGFloat compass = SGRow(left, .22), rotation = SGRow(left, .21);
    frames[SGCardPose] = SGGridFrame(left, 0, 7, y, compass + gap + rotation);
    frames[SGCardCompass] = SGGridFrame(left, 7, 5, y, compass);
    frames[SGCardRotation] = SGGridFrame(left, 7, 5, y + compass + gap, rotation);
    y += compass + rotation + 2 * gap;
    CGFloat mediaY = y;
    if (wide) y = margin;

    CGFloat h = SGRow(right, .23);
    frames[SGCardAcceleration] = SGGridFrame(right, 0, 4, y, h);
    frames[SGCardField] = SGGridFrame(right, 4, 3, y, h);
    frames[SGCardSound] = SGGridFrame(right, 7, 5, y, h);
    y += h + gap;

    if (self.mediaCard != SGCardNoMedia) {
        CGFloat mediaWidth = SGGridFrame(wide ? left : right, 0, wide ? 12 : 8, 0, 0).size.width;
        CGFloat maxHeight = SGRow(wide ? left : right, .47);
        CGFloat mediaHeight = self.mediaAspectRatio > 0 ?
            MIN(maxHeight, MAX(115, round(mediaWidth / self.mediaAspectRatio))) : maxHeight;
        if (wide) {
            frames[self.mediaCard] = SGGridFrame(left, 0, 12, mediaY, mediaHeight);
            h = SGRow(right, .24);
            frames[SGCardLocation] = SGGridFrame(right, 0, 8, y, h);
            frames[SGCardHeight] = SGGridFrame(right, 8, 4, y, h);
            y += h + gap;
            h = SGRow(right, .18);
            frames[SGCardSteps] = SGGridFrame(right, 0, 6, y, h);
            frames[SGCardNetwork] = SGGridFrame(right, 6, 6, y, h);
        } else {
            frames[self.mediaCard] = SGGridFrame(right, 0, 8, y, mediaHeight);
            frames[SGCardLocation] = SGGridFrame(right, 8, 4, y, mediaHeight);
            y += mediaHeight + gap;
            h = SGRow(right, .18);
            frames[SGCardHeight] = SGGridFrame(right, 0, 4, y, h);
            frames[SGCardSteps] = SGGridFrame(right, 4, 4, y, h);
            frames[SGCardNetwork] = SGGridFrame(right, 8, 4, y, h);
        }
    } else {
        h = SGRow(right, .24);
        frames[SGCardLocation] = SGGridFrame(right, 0, 7, y, h);
        frames[SGCardHeight] = SGGridFrame(right, 7, 5, y, h);
        y += h + gap;
        h = SGRow(right, .18);
        frames[SGCardSteps] = SGGridFrame(right, 0, 6, y, h);
        frames[SGCardNetwork] = SGGridFrame(right, 6, 6, y, h);
    }

    y += h + gap;
    h = SGRow(right, .15);
    frames[SGCardBattery] = SGGridFrame(right, 0, 3, y, h);
    frames[SGCardBrightness] = SGGridFrame(right, 3, 3, y, h);
    if (self.mediaCard == SGCardNoMedia) {
        frames[SGCardCamera] = SGGridFrame(right, 6, 3, y, h);
        frames[SGCardDepth] = SGGridFrame(right, 9, 3, y, h);
    } else {
        SGCard inactive = self.mediaCard == SGCardCamera ? SGCardDepth : SGCardCamera;
        frames[inactive] = SGGridFrame(right, 6, 6, y, h);
    }

    NSMutableArray *attributes = [NSMutableArray arrayWithCapacity:SGCardCount];
    CGFloat bottom = 0;
    for (NSInteger index = 0; index < SGCardCount; index++) {
        UICollectionViewLayoutAttributes *item = [UICollectionViewLayoutAttributes
            layoutAttributesForCellWithIndexPath:[NSIndexPath indexPathForItem:index inSection:0]];
        item.frame = frames[index];
        bottom = MAX(bottom, CGRectGetMaxY(item.frame));
        [attributes addObject:item];
    }
    _attributes = [attributes copy];
    _contentSize = CGSizeMake(viewport.width, bottom + margin);
}
- (CGSize)collectionViewContentSize { return _contentSize; }
- (BOOL)shouldInvalidateLayoutForBoundsChange:(CGRect)newBounds {
    return !CGSizeEqualToSize(newBounds.size, self.collectionView.bounds.size);
}
- (UICollectionViewLayoutAttributes *)layoutAttributesForItemAtIndexPath:(NSIndexPath *)indexPath {
    return _attributes[indexPath.item];
}
- (NSArray<UICollectionViewLayoutAttributes *> *)layoutAttributesForElementsInRect:(CGRect)rect {
    NSMutableArray *visible = [NSMutableArray array];
    for (UICollectionViewLayoutAttributes *item in _attributes) {
        if (CGRectIntersectsRect(rect, item.frame)) [visible addObject:item];
    }
    return visible;
}
@end

@interface SGDashboardCameraView : UIView
@end
@implementation SGDashboardCameraView
+ (Class)layerClass { return AVCaptureVideoPreviewLayer.class; }
@end

@interface SGDashboardCell : UICollectionViewCell <UIGestureRecognizerDelegate>
@property (nonatomic, copy) void (^activate)(void);
@property (nonatomic, copy) void (^stop)(void);
@property (nonatomic, copy) void (^rotate)(CGFloat);
- (void)setInstrumentView:(UIView *)view;
- (void)setStatus:(NSString *)status artwork:(UIImage *)artwork actionable:(BOOL)actionable;
@end

@implementation SGDashboardCell {
    __weak UIView *_instrumentView;
    UIStackView *_status;
    UILabel *_label;
    UIImageView *_artwork;
    UIButton *_stopButton;
    UIPanGestureRecognizer *_orbit;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.contentView.backgroundColor = SGInkColor(0xfcf6ed, 0x302540);
    self.contentView.layer.cornerRadius = 10;
    self.contentView.clipsToBounds = YES;
    self.contentView.layer.borderWidth = 1.0 / UIScreen.mainScreen.scale;
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    self.contentView.layer.borderColor = SGInkColor(0xdcd0ca, 0x4d3f60).CGColor;

    _label = [UILabel new];
    _label.font = [UIFontMetrics.defaultMetrics scaledFontForFont:[UIFont systemFontOfSize:12 weight:UIFontWeightSemibold]
                                                maximumPointSize:17];
    _label.textAlignment = NSTextAlignmentCenter;
    _label.numberOfLines = 0;
    _label.adjustsFontSizeToFitWidth = YES;
    _label.minimumScaleFactor = .75;
    _artwork = [UIImageView new];
    _artwork.hidden = YES;
    _artwork.contentMode = UIViewContentModeScaleAspectFit;
    NSLayoutConstraint *artworkWidth = [_artwork.widthAnchor constraintEqualToConstant:25];
    artworkWidth.priority = UILayoutPriorityRequired - 1;
    artworkWidth.active = YES;
    [_artwork.heightAnchor constraintEqualToConstant:25].active = YES;
    _status = [[UIStackView alloc] initWithArrangedSubviews:@[_artwork, _label]];
    _status.axis = UILayoutConstraintAxisHorizontal;
    _status.alignment = UIStackViewAlignmentCenter;
    _status.layoutMargins = UIEdgeInsetsMake(2, 3, 2, 3);
    _status.layoutMarginsRelativeArrangement = YES;
    _status.layer.cornerRadius = 5;
    _status.clipsToBounds = YES;
    _status.spacing = 3;
    _status.userInteractionEnabled = NO;
    _status.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:_status];
    [NSLayoutConstraint activateConstraints:@[
        [_status.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.contentView.leadingAnchor constant:4],
        [_status.trailingAnchor constraintLessThanOrEqualToAnchor:self.contentView.trailingAnchor constant:-4],
        [_status.topAnchor constraintGreaterThanOrEqualToAnchor:self.contentView.topAnchor constant:2],
        [_status.bottomAnchor constraintLessThanOrEqualToAnchor:self.contentView.bottomAnchor constant:-2],
        [_status.centerXAnchor constraintEqualToAnchor:self.contentView.centerXAnchor],
        [_status.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
    ]];

    _stopButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UILabel *stopMark = [UILabel new];
    stopMark.text = @"■";
    stopMark.textAlignment = NSTextAlignmentCenter;
    stopMark.font = [UIFont systemFontOfSize:11];
    stopMark.textColor = SGInkColor(0x332448, 0xfff1db);
    stopMark.backgroundColor = SGInkColor(0xf1e9e1, 0x211a30);
    stopMark.layer.cornerRadius = 12;
    stopMark.clipsToBounds = YES;
    stopMark.frame = CGRectMake(10, 10, 24, 24);
    [_stopButton addSubview:stopMark];
    [_stopButton addTarget:self action:@selector(stopReading) forControlEvents:UIControlEventTouchUpInside];
    _stopButton.hidden = YES;
    [self.contentView addSubview:_stopButton];
    _orbit = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(orbit:)];
    _orbit.delegate = self;
    [self.contentView addGestureRecognizer:_orbit];
    return self;
}
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    UIColor *border = SGInkColor(0xdcd0ca, 0x4d3f60);
    if (@available(iOS 13.0, *)) border = [border resolvedColorWithTraitCollection:self.traitCollection];
    self.contentView.layer.borderColor = border.CGColor;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.contentView.bounds;
    _stopButton.frame = CGRectMake(CGRectGetWidth(bounds) - 44, CGRectGetHeight(bounds) - 44, 44, 44);
}
- (void)setInstrumentView:(UIView *)view {
    if (_instrumentView == view && view.superview == self.contentView) return;
    if (_instrumentView.superview == self.contentView) [_instrumentView removeFromSuperview];
    _instrumentView = view;
    if (!view) return;
    view.frame = self.contentView.bounds;
    view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    view.userInteractionEnabled = NO;
    [self.contentView insertSubview:view atIndex:0];
}
- (void)setStatus:(NSString *)status artwork:(UIImage *)artwork actionable:(BOOL)actionable {
    _status.hidden = status == nil;
    _artwork.hidden = artwork == nil;
    _artwork.image = artwork;
    _label.text = status;
    _label.textColor = actionable ? SGInkColor(0x8d405e, 0xffc186) : SGInkColor(0x6b5269, 0xc7b8d0);
    UIColor *backdrop = _instrumentView && status ? SGInkColor(0xf1e9e1, 0x211a30) : UIColor.clearColor;
    _status.backgroundColor = backdrop;
    _label.backgroundColor = backdrop;
    _stopButton.hidden = self.stop == nil;
}
- (void)prepareForReuse {
    [super prepareForReuse];
    [self setInstrumentView:nil];
    self.activate = nil;
    self.stop = nil;
    self.rotate = nil;
    self.accessibilityCustomActions = nil;
    [self setStatus:nil artwork:nil actionable:NO];
}
- (void)stopReading { if (self.stop) self.stop(); }
- (BOOL)accessibilityActivate {
    if (!self.activate) return NO;
    self.activate();
    return YES;
}
- (BOOL)accessibilityStopReading { [self stopReading]; return YES; }
- (BOOL)accessibilityTurnLeft { if (self.rotate) self.rotate(-10); return YES; }
- (BOOL)accessibilityTurnRight { if (self.rotate) self.rotate(10); return YES; }
- (BOOL)gestureRecognizerShouldBegin:(UIPanGestureRecognizer *)gesture {
    CGPoint velocity = [gesture velocityInView:self];
    return self.rotate && fabs(velocity.x) > fabs(velocity.y);
}
- (void)orbit:(UIPanGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateChanged || !self.rotate) return;
    self.rotate([gesture translationInView:self].x * .65);
    [gesture setTranslation:CGPointZero inView:self];
}
@end

@interface SGDashboardInstrument : NSObject
@property (nonatomic, strong) SGProbe *probe;
@property (nonatomic, strong) SGDashboardGraphic *graphic;
@property (nonatomic, copy) NSDictionary *example;
@property (nonatomic, copy) NSDictionary<NSString *, id> *sample;
@property (nonatomic, copy) NSString *diagnosticError;
@property (nonatomic, copy) NSString *error;
@property (nonatomic) SGProbePresentationPermission permission;
@property (nonatomic) BOOL available;
@property (nonatomic) BOOL started;
@property (nonatomic) BOOL requesting;
@property (nonatomic) BOOL receivedUpdate;
@end

@implementation SGDashboardInstrument
@end

static BOOL SGIsMedia(SGCard card) { return card == SGCardCamera || card == SGCardDepth; }

static BOOL SGStartsOnTap(SGCard card) {
    return SGIsMedia(card) || card == SGCardSound || card == SGCardSteps || card == SGCardHeight;
}

static BOOL SGStartCanRequestPermission(SGCard card) {
    return card == SGCardSteps || card == SGCardHeight;
}

@interface SGCheckController () <UICollectionViewDataSource, UICollectionViewDelegate>
@end

@implementation SGCheckController {
    UICollectionView *_dashboard;
    SGDashboardLayout *_layout;
    NSArray<SGDashboardInstrument *> *_instruments;
    SGDashboardCameraView *_preview;
    UIImage *_cameraPermissionArtwork;
    UIImage *_cameraIdleArtwork;
    UIBarButtonItem *_connectionItem;
    UIColor *_legacyBarColor;
    BOOL _visible;
    BOOL _foreground;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = SGL(@"Reverie Check");
    self.view.backgroundColor = SGInkColor(0xf1e9e1, 0x211a30);
    [self configureNavigation];

    _layout = [SGDashboardLayout new];
    _layout.mediaCard = SGCardNoMedia;
    _dashboard = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:_layout];
    _dashboard.translatesAutoresizingMaskIntoConstraints = NO;
    _dashboard.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    _dashboard.backgroundColor = self.view.backgroundColor;
    _dashboard.dataSource = self;
    _dashboard.delegate = self;
    [_dashboard registerClass:SGDashboardCell.class forCellWithReuseIdentifier:@"Instrument"];
    [self.view addSubview:_dashboard];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_dashboard.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [_dashboard.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [_dashboard.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [_dashboard.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
    ]];

    _preview = [SGDashboardCameraView new];
    _preview.backgroundColor = UIColor.blackColor;
    [self previewLayer].videoGravity = AVLayerVideoGravityResizeAspect;
    _cameraPermissionArtwork = SGArtworkImage(SGArtworkPermission, CGSizeMake(48, 48));
    _cameraIdleArtwork = SGArtworkImage(SGArtworkSensorCard, CGSizeMake(60, 36));
    [self createInstruments];

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(enteredBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [center addObserver:self selector:@selector(becameActive) name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(refreshConnection) name:@"SGConfigurationDidChange" object:nil];
}
- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; }
- (AVCaptureVideoPreviewLayer *)previewLayer { return (AVCaptureVideoPreviewLayer *)_preview.layer; }
- (void)configureNavigation {
    UIColor *ink = SGInkColor(0x332448, 0xfff1db);
    UIColor *accent = SGInkColor(0x8d405e, 0xffc186);
    UILabel *title = [UILabel new];
    title.text = self.title;
    title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    title.textColor = ink;
    UIImageView *mark = [[UIImageView alloc] initWithImage:SGArtworkImage(SGArtworkMark, CGSizeMake(25, 25))];
    UIStackView *wordmark = [[UIStackView alloc] initWithArrangedSubviews:@[mark, title]];
    wordmark.alignment = UIStackViewAlignmentCenter;
    wordmark.spacing = 5;
    self.navigationItem.titleView = wordmark;
    self.navigationItem.backBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:SGL(@"Home") style:UIBarButtonItemStylePlain target:nil action:nil];

    _connectionItem = [[UIBarButtonItem alloc] initWithTitle:nil style:UIBarButtonItemStylePlain
                                                       target:self action:@selector(showConnection)];
    UIBarButtonItem *catalog = [[UIBarButtonItem alloc] initWithTitle:SGL(@"All checks") style:UIBarButtonItemStylePlain
                                                               target:self action:@selector(showCatalog)];
    for (UIBarButtonItem *item in @[_connectionItem, catalog]) {
        item.tintColor = accent;
        [item setTitleTextAttributes:@{NSFontAttributeName:[UIFont systemFontOfSize:14 weight:UIFontWeightSemibold]}
                            forState:UIControlStateNormal];
    }
    self.navigationItem.leftBarButtonItem = _connectionItem;
    self.navigationItem.rightBarButtonItem = catalog;
    if (@available(iOS 13.0, *)) {
        UINavigationBarAppearance *appearance = [UINavigationBarAppearance new];
        [appearance configureWithOpaqueBackground];
        appearance.backgroundColor = self.view.backgroundColor;
        appearance.shadowColor = SGInkColor(0xdcd0ca, 0x4d3f60);
        self.navigationItem.standardAppearance = appearance;
        self.navigationItem.compactAppearance = appearance;
        self.navigationItem.scrollEdgeAppearance = appearance;
    }
}
- (void)createInstruments {
    NSArray<NSString *> *identifiers = @[@"motion", @"heading", @"gyro", @"accel", @"magnetic", @"engine",
        @"camera-preview", @"camera-depth", @"location", @"altitude", @"steps", @"network", @"battery", @"brightness"];
    NSMutableDictionary *examples = [NSMutableDictionary dictionary];
    for (NSDictionary *example in SGProbeCatalog()) examples[example[@"id"]] = example;
    CMMotionManager *motion = [CMMotionManager new];
    NSMutableArray *instruments = [NSMutableArray arrayWithCapacity:identifiers.count];
    __weak typeof(self) weakSelf = self;
    for (NSString *identifier in identifiers) {
        SGCard card = instruments.count;
        SGDashboardInstrument *instrument = [SGDashboardInstrument new];
        instrument.example = examples[identifier];
        instrument.probe = [[SGProbe alloc] initWithIdentifier:identifier];
        if (card == SGCardCamera) instrument.probe.cameraPreviewLayer = [self previewLayer];
        else instrument.graphic = [[SGDashboardGraphic alloc] initWithIdentifier:identifier];
        if (card == SGCardPose || card == SGCardRotation || card == SGCardAcceleration || card == SGCardField) {
            instrument.probe.presentationMotionManager = motion;
        }
        instrument.probe.presentationUpdated = ^(NSDictionary<NSString *, id> *sample) {
            [weakSelf receivedSample:sample forCard:card];
        };
        instrument.probe.updated = ^(NSDictionary<NSString *, NSString *> *values) {
            [weakSelf updatedProbe:values forCard:card];
        };
        [instruments addObject:instrument];
    }
    _instruments = [instruments copy];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (@available(iOS 13.0, *)) {
    } else {
        _legacyBarColor = self.navigationController.navigationBar.barTintColor;
        self.navigationController.navigationBar.barTintColor = self.view.backgroundColor;
    }
    [self refreshConnection];
    [self refreshInstruments];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    _visible = YES;
    [self becameActive];
}
- (void)viewWillDisappear:(BOOL)animated {
    _visible = NO;
    [self enteredBackground];
    if (@available(iOS 13.0, *)) {
    } else {
        self.navigationController.navigationBar.barTintColor = _legacyBarColor;
    }
    [super viewWillDisappear:animated];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self updateCameraOrientation];
}
- (void)updateCameraOrientation {
    AVCaptureConnection *connection = [self previewLayer].connection;
    if (!connection.isVideoOrientationSupported) return;
    UIInterfaceOrientation orientation = UIInterfaceOrientationUnknown;
    if (@available(iOS 13.0, *)) orientation = self.view.window.windowScene.interfaceOrientation;
    // Reverie Check still uses the application lifecycle, so a window can
    // lack a scene even on systems that provide the scene API.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (orientation == UIInterfaceOrientationUnknown) orientation = UIApplication.sharedApplication.statusBarOrientation;
#pragma clang diagnostic pop
    if (orientation != UIInterfaceOrientationUnknown && connection.videoOrientation != (AVCaptureVideoOrientation)orientation) {
        connection.videoOrientation = (AVCaptureVideoOrientation)orientation;
    }
}
- (void)refreshConnection {
    _connectionItem.title = SGCheckConnectionTitle();
    _connectionItem.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", SGL(@"Connection"), _connectionItem.title];
}
- (void)showConnection { [self.navigationController pushViewController:SGMakeConnection() animated:YES]; }
- (void)showCatalog { [self.navigationController pushViewController:SGMakeCheckCatalog() animated:YES]; }

- (void)becameActive {
    if (!_visible || UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) return;
    _foreground = YES;
    [self refreshConnection];
    [self refreshInstruments];
    for (SGCard card = 0; card < SGCardCount; card++) {
        SGDashboardInstrument *instrument = _instruments[card];
        if (instrument.requesting) [self finishPermissionForCard:card];
        if (!SGStartsOnTap(card) && !instrument.started) [self startCard:card fromUser:NO];
    }
}
- (void)enteredBackground {
    if (!_foreground) return;
    _foreground = NO;
    for (SGCard card = 0; card < SGCardCount; card++) [self stopCard:card];
}
- (void)refreshInstruments {
    for (SGCard card = 0; card < SGCardCount; card++) {
        SGDashboardInstrument *instrument = _instruments[card];
        instrument.available = instrument.probe.presentationAvailable;
        instrument.permission = instrument.probe.presentationPermission;
        [self updateCellForCard:card];
    }
}
- (void)startCard:(SGCard)card fromUser:(BOOL)fromUser {
    SGDashboardInstrument *instrument = _instruments[card];
    if (!_foreground || !instrument.available || instrument.probe.running) return;
    SGProbePresentationPermission permission = instrument.permission;
    BOOL implicit = fromUser && SGStartCanRequestPermission(card) && permission == SGProbePresentationPermissionNotDetermined;
    if (permission != SGProbePresentationPermissionAuthorized && permission != SGProbePresentationPermissionNotRequired && !implicit) return;

    if (SGIsMedia(card)) [self stopCard:card == SGCardCamera ? SGCardDepth : SGCardCamera];
    instrument.started = YES;
    instrument.receivedUpdate = NO;
    instrument.diagnosticError = nil;
    instrument.error = nil;
    [instrument.probe start];
    [self updateCellForCard:card];
}
- (void)stopCard:(SGCard)card {
    SGDashboardInstrument *instrument = _instruments[card];
    instrument.requesting = NO;
    instrument.started = NO;
    instrument.receivedUpdate = NO;
    instrument.error = nil;
    instrument.diagnosticError = nil;
    if (instrument.probe.canStop) [instrument.probe stop];
    [self receivedSample:nil forCard:card];
}
- (void)finishPermissionForCard:(SGCard)card {
    SGDashboardInstrument *instrument = _instruments[card];
    if (!instrument.requesting || instrument.permission == SGProbePresentationPermissionNotDetermined) return;
    instrument.requesting = NO;
    [self startCard:card fromUser:YES];
}
- (void)updatedProbe:(NSDictionary<NSString *, NSString *> *)values forCard:(SGCard)card {
    if (!_foreground) return;
    SGDashboardInstrument *instrument = _instruments[card];
    if (instrument.requesting || (SGStartCanRequestPermission(card) && instrument.started)) {
        instrument.permission = instrument.probe.presentationPermission;
        if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) [self finishPermissionForCard:card];
    }
    NSString *error = values[@"Error"];
    if (instrument.started && error && ![instrument.diagnosticError isEqualToString:error]) {
        instrument.diagnosticError = error;
        instrument.error = error;
        [self receivedSample:nil forCard:card];
    }
    if (!instrument.probe.running && instrument.sample) [self receivedSample:nil forCard:card];
    [self updateCellForCard:card];
}
- (void)receivedSample:(NSDictionary<NSString *, id> *)sample forCard:(SGCard)card {
    SGDashboardInstrument *instrument = _instruments[card];
    if (sample && (!_foreground || !instrument.started)) return;
    BOOL alreadyPresented = instrument.receivedUpdate && !instrument.error &&
        (sample == instrument.sample || [sample isEqualToDictionary:instrument.sample]);
    if (instrument.started) instrument.receivedUpdate = YES;
    if (alreadyPresented) return;
    if (sample) instrument.error = nil;
    instrument.sample = sample;
    [instrument.graphic displaySample:sample];
    if (card == SGCardCamera && sample) [self updateCameraOrientation];
    if (SGIsMedia(card)) [self updateMediaLayout];
    [self updateCellForCard:card];
}
- (void)updateMediaLayout {
    NSDictionary *camera = _instruments[SGCardCamera].sample;
    NSDictionary *depth = _instruments[SGCardDepth].sample;
    SGCard card = [camera[@"attached"] boolValue] ? SGCardCamera : depth ? SGCardDepth : SGCardNoMedia;
    // Keep a live view in place during a missing frame. Only a stopped check folds it away.
    if (card == SGCardNoMedia && _layout.mediaCard != SGCardNoMedia && _instruments[_layout.mediaCard].probe.running) return;
    CGFloat width = card == SGCardCamera ? [camera[@"width"] doubleValue] : 0;
    CGFloat height = card == SGCardCamera ? [camera[@"height"] doubleValue] : 0;
    CGFloat aspect = width > 0 && height > 0 ? width / height : 0;
    if (_layout.mediaCard == card && _layout.mediaAspectRatio == aspect) return;
    _layout.mediaCard = card;
    _layout.mediaAspectRatio = aspect;
    [_layout invalidateLayout];
}
- (void)activateCard:(SGCard)card {
    SGDashboardInstrument *instrument = _instruments[card];
    instrument.permission = instrument.probe.presentationPermission;
    if (instrument.available && instrument.permission == SGProbePresentationPermissionDenied) {
        [UIApplication.sharedApplication openURL:[NSURL URLWithString:UIApplicationOpenSettingsURLString] options:@{} completionHandler:nil];
        return;
    }
    if (instrument.available && !instrument.started && instrument.permission == SGProbePresentationPermissionNotDetermined &&
        !SGStartCanRequestPermission(card)) {
        if (!instrument.requesting) {
            instrument.requesting = YES;
            [self updateCellForCard:card];
            [instrument.probe requestPermission];
        }
        return;
    }
    if (instrument.available && SGStartsOnTap(card) && !instrument.probe.running &&
        instrument.permission != SGProbePresentationPermissionRestricted) {
        [self startCard:card fromUser:YES];
        return;
    }
    [self.navigationController pushViewController:SGMakeCheckDetail(instrument.example) animated:YES];
}

- (void)updateCellForCard:(SGCard)card {
    SGDashboardCell *cell = (SGDashboardCell *)[_dashboard cellForItemAtIndexPath:[NSIndexPath indexPathForItem:card inSection:0]];
    if (cell) [self configureCell:cell forCard:card];
}
- (void)configureCell:(SGDashboardCell *)cell forCard:(SGCard)card {
    SGDashboardInstrument *instrument = _instruments[card];
    NSString *name = SGL(@[@"Attitude", @"Compass", @"Rotation rate", @"Acceleration", @"Magnetic field", @"Microphone",
                            @"Camera", @"Depth", @"Location", @"Relative altitude", @"Steps", @"Network", @"Battery", @"Brightness"][card]);
    NSString *status = nil, *hint = SGL(@"Opens this check.");
    UIImage *artwork = nil;
    BOOL actionable = NO;
    BOOL camera = card == SGCardCamera;
    BOOL attached = camera && [instrument.sample[@"attached"] boolValue];
    BOOL showStop = (SGIsMedia(card) || card == SGCardSound) && instrument.started && instrument.probe.running;
    if (!instrument.available) {
        status = [NSString stringWithFormat:@"%@\n%@", name, SGL(@"Unavailable")];
    } else if (instrument.permission == SGProbePresentationPermissionDenied) {
        status = SGL(@"Access denied");
        hint = SGL(@"Opens this app in Settings.");
        artwork = camera ? _cameraPermissionArtwork : nil;
        actionable = YES;
    } else if (instrument.permission == SGProbePresentationPermissionRestricted) {
        status = SGL(@"Access restricted");
        artwork = camera ? _cameraPermissionArtwork : nil;
    } else if (instrument.permission == SGProbePresentationPermissionNotDetermined && !instrument.started) {
        status = instrument.requesting ? SGL(@"Waiting for permission") :
            [NSString stringWithFormat:SGL(@"Enable %@"), name];
        hint = SGL(@"Requests system permission.");
        artwork = camera ? _cameraPermissionArtwork : nil;
        actionable = !instrument.requesting;
    } else if (!instrument.probe.running && SGStartsOnTap(card)) {
        status = [NSString stringWithFormat:SGL(instrument.error ? @"Retry %@" : @"Start %@"), name];
        hint = SGL(instrument.error ? @"Restarts this check." : @"Starts this check.");
        artwork = camera && !instrument.error ? _cameraIdleArtwork : nil;
        actionable = YES;
    } else if (!instrument.sample) {
        NSString *state = instrument.error ? @"Reading failed" : instrument.receivedUpdate ? @"No readings" : @"Waiting for reading";
        status = [NSString stringWithFormat:@"%@\n%@", name, SGL(state)];
    } else if (attached && ![instrument.sample[@"previewing"] boolValue]) {
        status = SGL(@"Video not confirmed");
    }

    __weak typeof(self) weakSelf = self;
    cell.activate = ^{ [weakSelf activateCard:card]; };
    if (showStop) cell.stop = ^{ [weakSelf stopCard:card]; };
    else cell.stop = nil;
    BOOL depth = card == SGCardDepth && instrument.sample != nil;
    __weak SGDashboardGraphic *graphic = instrument.graphic;
    if (depth) cell.rotate = ^(CGFloat degrees) { [graphic rotateDepthBy:degrees]; };
    else cell.rotate = nil;
    NSMutableArray *actions = [NSMutableArray array];
    if (showStop) [actions addObject:[[UIAccessibilityCustomAction alloc] initWithName:SGL(@"Stop")
                                                                              target:cell selector:@selector(accessibilityStopReading)]];
    if (depth) {
        [actions addObject:[[UIAccessibilityCustomAction alloc] initWithName:SGL(@"Turn depth left")
                                                                     target:cell selector:@selector(accessibilityTurnLeft)]];
        [actions addObject:[[UIAccessibilityCustomAction alloc] initWithName:SGL(@"Turn depth right")
                                                                     target:cell selector:@selector(accessibilityTurnRight)]];
    }
    cell.accessibilityCustomActions = actions;
    cell.accessibilityLabel = SGL(instrument.example[@"title"]);
    NSString *value = instrument.error ?: status ?: instrument.graphic.readingDescription;
    cell.accessibilityValue = value ?: (attached ? SGL(@"Camera preview attached") : nil);
    cell.accessibilityHint = hint;
    [cell setInstrumentView:camera ? (attached ? _preview : nil) : (instrument.sample ? instrument.graphic : nil)];
    [cell setStatus:status artwork:artwork actionable:actionable];
}
- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section { return _instruments.count; }
- (__kindof UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    SGDashboardCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"Instrument" forIndexPath:indexPath];
    [self configureCell:cell forCard:indexPath.item];
    return cell;
}
- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    [collectionView deselectItemAtIndexPath:indexPath animated:NO];
    [self activateCard:indexPath.item];
}
@end
