#import "TapSyncControlsView.h"
#import "TapSyncCoordinator.h"
#import "PerformanceMonitor.h"
#import "../../LiveContainer/Localization.h"
#import "../../LiveContainer/utils.h"
#include <math.h>

@interface LCTapSyncControlsView ()
@property(nonatomic) UIVisualEffectView *background;
@property(nonatomic) UIView *divider;
@property(nonatomic) UIButton *toggleButton, *settingsButton;
@property(nonatomic) UIPanGestureRecognizer *pan;
@property(nonatomic) CGRect placementBounds, availableBounds;
@property(nonatomic) UIEdgeInsets placementInsets;
@property(nonatomic) CGPoint dragStartCenter;
@property(nonatomic) BOOL dragging, landscape, dragLandscape;
@property(nonatomic, copy) NSString *lastAnnouncedInterruption;
- (void)updateBorderColor;
@end

@implementation LCTapSyncControlsView
+ (BOOL)prefersCompactControlsForSmallestWindowSize:(CGSize)size {
    if (!(size.width > 0) || !(size.height > 0) || !isfinite(size.width) || !isfinite(size.height)) {
        return UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone;
    }
    return MIN(size.width, size.height) < 600;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.layer.cornerRadius = 22;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.layer.shadowColor = UIColor.blackColor.CGColor;
        self.layer.shadowOpacity = 0.18;
        self.layer.shadowRadius = 10;
        self.layer.shadowOffset = CGSizeMake(0, 3);
        _background = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial]];
        _background.userInteractionEnabled = NO;
        _background.layer.cornerRadius = 22;
        _background.layer.cornerCurve = kCACornerCurveContinuous;
        _background.layer.borderWidth = 0.5;
        _background.layer.borderColor = [UIColor.separatorColor colorWithAlphaComponent:0.45].CGColor;
        _background.clipsToBounds = YES;
        [self addSubview:_background];
        _divider = [UIView new];
        _divider.userInteractionEnabled = NO;
        _divider.backgroundColor = [UIColor.separatorColor colorWithAlphaComponent:0.35];
        [self addSubview:_divider];
        _toggleButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [_toggleButton addTarget:self action:@selector(toggleSync) forControlEvents:UIControlEventTouchUpInside];
        _toggleButton.titleLabel.adjustsFontForContentSizeCategory = YES;
        [self addSubview:_toggleButton];
        _settingsButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [_settingsButton addTarget:self action:@selector(openSettings) forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:_settingsButton];
        _pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(moveControls:)];
        _pan.maximumNumberOfTouches = 1;
        _pan.cancelsTouchesInView = YES;
        [self addGestureRecognizer:_pan];
        // Icons keep a fixed size over the game. At accessibility text sizes,
        // a long press shows the enlarged icon and its name instead. Holding
        // still selects this; moving first still drags the controls.
        [self addInteraction:[UILargeContentViewerInteraction new]];
        for (UIButton *button in @[_toggleButton, _settingsButton]) {
            button.showsLargeContentViewer = YES;
            button.scalesLargeContentImage = YES;
        }
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(contentSizeChanged:)
                                                   name:UIContentSizeCategoryDidChangeNotification object:nil];
        if (@available(iOS 17.0, *)) {
            [self registerForTraitChanges:@[UITraitUserInterfaceStyle.class] withAction:@selector(updateBorderColor)];
        }
        [self updateBorderColor];
        [self refresh];
    }
    return self;
}
- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; }
- (void)updateBorderColor {
    self.background.layer.borderColor = [UIColor.separatorColor colorWithAlphaComponent:0.45].CGColor;
}
- (void)contentSizeChanged:(NSNotification *)note { [self refresh]; }
- (void)toggleSync {
    if (self.showsPerformance) { if (self.configure) self.configure(); return; }
    LCTapSyncCoordinator *sync = LCTapSyncCoordinator.shared;
    if (sync.active || sync.starting || sync.recovering) [sync pause];
    else [sync start];
}
- (void)openSettings {
    if (self.showsPerformance) LCPerformanceMonitor.shared.enabled = NO;
    else if (self.configure) self.configure();
}
- (NSString *)positionKey {
    if (self.showsPerformance) return self.landscape ? @"LCPerformanceControlsLandscapePosition" : @"LCPerformanceControlsPortraitPosition";
    return self.landscape ? @"LCTapSyncControlsLandscapePosition" : @"LCTapSyncControlsPortraitPosition";
}
- (void)setShowsPerformance:(BOOL)showsPerformance { _showsPerformance = showsPerformance; [self refresh]; }
- (void)setSmallestSyncedWindowSize:(CGSize)size {
    if (CGSizeEqualToSize(size, _smallestSyncedWindowSize)) return;
    _smallestSyncedWindowSize = size;
    [self refresh];
}
- (void)refresh {
    if (self.showsPerformance) { [self refreshPerformance]; [self refreshPlacementActions]; return; }
    LCTapSyncCoordinator *sync = LCTapSyncCoordinator.shared;
    NSNumber *compactPreference = [NSUserDefaults.lcSharedDefaults objectForKey:@"LCTapSyncCompactControls"];
    BOOL compact = compactPreference ? compactPreference.boolValue :
        [LCTapSyncControlsView prefersCompactControlsForSmallestWindowSize:self.smallestSyncedWindowSize];
    BOOL running = sync.active || sync.starting || sync.recovering;
    BOOL interrupted = sync.hasInterruption;
    NSString *title = sync.recovering ? @"lc.tapSync.paused".loc : [NSString localizedStringWithFormat:(running ? @"lc.tapSync.overlayActive" : @"lc.tapSync.overlayResume").loc,
        (long)sync.targetContainers.count];
    UIButtonConfiguration *configuration = UIButtonConfiguration.tintedButtonConfiguration;
    configuration.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    configuration.baseBackgroundColor = running ? UIColor.systemOrangeColor : interrupted ? UIColor.systemYellowColor : UIColor.systemBlueColor;
    configuration.baseForegroundColor = UIColor.labelColor;
    NSString *symbol = sync.starting || sync.recovering ? @"hourglass" : sync.active ? @"pause.fill" :
        interrupted ? @"exclamationmark.triangle.fill" : @"play.fill";
    configuration.image = [UIImage systemImageNamed:symbol withConfiguration:
        [UIImageSymbolConfiguration configurationWithPointSize:19 weight:UIImageSymbolWeightMedium]];
    configuration.imagePadding = 7;
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(8, 12, 8, 12);
    NSString *actionTitle = sync.starting ? @"lc.tapSync.starting".loc : title;
    configuration.title = compact ? nil : actionTitle;
    NSMutableArray *affected = [NSMutableArray array];
    for (NSString *container in sync.interruptedContainers) {
        [affected addObject:[NSString stringWithFormat:@"#%lu", (unsigned long)[sync windowNumberForContainer:container]]];
    }
    NSString *status = affected.count ? [NSString stringWithFormat:@"%@ · %@", [affected componentsJoinedByString:@", "], sync.statusKey.loc] : sync.statusKey.loc;
    // Keep long reasons in setup and VoiceOver, so an interruption never grows
    // the floating control across a small game window.
    configuration.subtitle = nil;
    configuration.titleLineBreakMode = NSLineBreakByTruncatingTail;
    configuration.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *attributes) {
        NSMutableDictionary *result = attributes.mutableCopy;
        result[NSFontAttributeName] = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        return result;
    };
    self.toggleButton.configuration = configuration;
    self.toggleButton.accessibilityLabel = (running ? @"lc.tapSync.pause" : @"lc.tapSync.resume").loc;
    self.toggleButton.accessibilityValue = [NSString stringWithFormat:@"%@. %@", title, status];
    self.toggleButton.accessibilityHint = @"lc.tapSync.dragControls".loc;
    self.toggleButton.largeContentTitle = actionTitle;
    self.toggleButton.largeContentImage = configuration.image;
    UIButtonConfiguration *settings = UIButtonConfiguration.plainButtonConfiguration;
    settings.image = [UIImage systemImageNamed:@"gearshape" withConfiguration:
        [UIImageSymbolConfiguration configurationWithPointSize:19 weight:UIImageSymbolWeightMedium]];
    settings.baseForegroundColor = UIColor.labelColor;
    self.settingsButton.configuration = settings;
    self.settingsButton.accessibilityLabel = @"lc.tapSync.configure".loc;
    self.settingsButton.accessibilityValue = interrupted || sync.recovering ? status : nil;
    self.settingsButton.largeContentTitle = self.settingsButton.accessibilityLabel;
    self.settingsButton.largeContentImage = settings.image;
    if (interrupted && ![self.lastAnnouncedInterruption isEqualToString:status]) {
        self.lastAnnouncedInterruption = status;
        if (self.window) UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, status);
    } else if (!interrupted) self.lastAnnouncedInterruption = nil;
    [self refreshPlacementActions];
}
- (void)refreshPlacementActions {
    __weak typeof(self) weakSelf = self;
    NSMutableArray *actions = [NSMutableArray array];
    NSArray<NSString *> *keys = @[@"lc.tapSync.moveTopLeft", @"lc.tapSync.moveTopRight", @"lc.tapSync.moveBottomLeft", @"lc.tapSync.moveBottomRight"];
    for (NSUInteger index = 0; index < keys.count; index++) {
        BOOL right = index % 2 != 0;
        CGFloat fraction = index >= 2 ? 1 : 0;
        [actions addObject:[[UIAccessibilityCustomAction alloc] initWithName:keys[index].loc actionHandler:^BOOL(UIAccessibilityCustomAction *action) {
            [weakSelf dockRight:right fraction:fraction];
            return YES;
        }]];
    }
    self.toggleButton.accessibilityCustomActions = actions;
    if (self.superview) [self placeInBounds:self.placementBounds safeAreaInsets:self.placementInsets];
}
- (void)refreshPerformance {
    LCPerformanceMonitor *monitor = LCPerformanceMonitor.shared;
    NSDictionary *sample = monitor.snapshot, *sync = sample[@"sync"];
    NSString *(^number)(id) = ^NSString *(id value) { return value ? [NSString localizedStringWithFormat:@"%.0f", [value doubleValue]] : @"—"; };
    UIButtonConfiguration *configuration = UIButtonConfiguration.plainButtonConfiguration;
    configuration.baseForegroundColor = UIColor.labelColor;
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(8, 12, 8, 4);
    configuration.title = [NSString localizedStringWithFormat:@"lc.performance.overlayTotals".loc,
        number(sample[@"totalCPU"]), number(sample[@"totalMemoryMiB"])];
    NSArray<NSString *> *thermalKeys = @[@"lc.performance.thermal.nominal", @"lc.performance.thermal.fair", @"lc.performance.thermal.serious", @"lc.performance.thermal.critical"];
    NSInteger thermal = [sample[@"thermalState"] integerValue];
    NSString *state = sample[@"thermalState"] && thermal >= 0 && thermal < (NSInteger)thermalKeys.count ? thermalKeys[thermal].loc : @"lc.performance.waiting".loc;
    configuration.subtitle = monitor.sampling ? [NSString localizedStringWithFormat:@"lc.performance.overlayResponse".loc,
        number(sync[@"responseP95Ms"]), state] : @"lc.performance.suspended".loc;
    configuration.titleLineBreakMode = NSLineBreakByTruncatingTail;
    configuration.subtitleLineBreakMode = NSLineBreakByTruncatingTail;
    configuration.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *attributes) {
        NSMutableDictionary *result = attributes.mutableCopy;
        UIFont *base = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightMedium];
        result[NSFontAttributeName] = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleFootnote] scaledFontForFont:base];
        return result;
    };
    configuration.subtitleTextAttributesTransformer = ^NSDictionary *(NSDictionary *attributes) {
        NSMutableDictionary *result = attributes.mutableCopy;
        UIFont *base = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightRegular];
        result[NSFontAttributeName] = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption2] scaledFontForFont:base];
        return result;
    };
    self.toggleButton.configuration = configuration;
    self.toggleButton.accessibilityLabel = @"lc.performance.title".loc;
    self.toggleButton.accessibilityValue = [NSString stringWithFormat:@"%@. %@", configuration.title, configuration.subtitle];
    self.toggleButton.accessibilityHint = @"lc.tapSync.dragControls".loc;
    self.toggleButton.largeContentTitle = self.toggleButton.accessibilityValue;
    self.toggleButton.largeContentImage = nil;
    UIButtonConfiguration *close = UIButtonConfiguration.plainButtonConfiguration;
    close.image = [UIImage systemImageNamed:@"xmark.circle" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:20]];
    close.baseForegroundColor = UIColor.secondaryLabelColor;
    self.settingsButton.configuration = close;
    self.settingsButton.accessibilityLabel = @"lc.performance.stop".loc;
    self.settingsButton.largeContentTitle = self.settingsButton.accessibilityLabel;
    self.settingsButton.largeContentImage = close.image;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    [self updateBorderColor];
    self.background.frame = self.bounds;
    CGFloat settingsWidth = 44;
    CGFloat toggleWidth = MAX(0, self.bounds.size.width - settingsWidth);
    self.toggleButton.frame = CGRectMake(0, 0, toggleWidth, self.bounds.size.height);
    self.divider.frame = CGRectMake(toggleWidth, 10, 0.5, MAX(0, self.bounds.size.height - 20));
    self.settingsButton.frame = CGRectMake(toggleWidth, 0, settingsWidth, self.bounds.size.height);
    self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:22].CGPath;
}
- (void)placeInBounds:(CGRect)bounds safeAreaInsets:(UIEdgeInsets)insets {
    if (CGRectIsEmpty(bounds)) return;
    self.placementBounds = bounds;
    self.placementInsets = insets;
    self.availableBounds = CGRectInset(UIEdgeInsetsInsetRect(bounds, insets), 8, 8);
    // Match the grid and Dock: the host's shape, not the scene orientation,
    // selects the saved position. They differ in Split View and Stage Manager.
    self.landscape = bounds.size.width > bounds.size.height;
    if (self.dragging && self.landscape != self.dragLandscape) {
        self.dragging = NO;
        self.pan.enabled = NO;
        self.pan.enabled = YES;
    }
    CGFloat width = MIN(320, MAX(88, self.availableBounds.size.width));
    CGSize buttonSize = [self.toggleButton sizeThatFits:CGSizeMake(width - 44, CGFLOAT_MAX)];
    CGSize size = CGSizeMake(MIN(width, MAX(88, buttonSize.width + 44)), MAX(44, buttonSize.height));
    if (self.dragging && self.landscape == self.dragLandscape) {
        self.bounds = (CGRect){CGPointZero, size};
        [self clampPosition];
        return;
    }
    NSDictionary *saved = [NSUserDefaults.lcSharedDefaults dictionaryForKey:self.positionKey];
    BOOL right = saved[@"edge"] ? ![saved[@"edge"] isEqual:@"left"] : !self.showsPerformance;
    double fraction = [saved[@"fraction"] isKindOfClass:NSNumber.class] ? [saved[@"fraction"] doubleValue] : self.showsPerformance ? 1 : 0;
    if (!isfinite(fraction)) fraction = 0;
    CGFloat x = right ? CGRectGetMaxX(self.availableBounds) - size.width : CGRectGetMinX(self.availableBounds);
    CGFloat y = CGRectGetMinY(self.availableBounds) + MAX(0, self.availableBounds.size.height - size.height) * MAX(0, MIN(1, fraction));
    self.frame = (CGRect){CGPointMake(x, y), size};
}
- (void)clampPosition {
    CGRect frame = self.frame;
    frame.origin.x = MAX(CGRectGetMinX(self.availableBounds), MIN(frame.origin.x, CGRectGetMaxX(self.availableBounds) - frame.size.width));
    frame.origin.y = MAX(CGRectGetMinY(self.availableBounds), MIN(frame.origin.y, CGRectGetMaxY(self.availableBounds) - frame.size.height));
    self.frame = frame;
}
- (void)dockRight:(BOOL)right fraction:(CGFloat)fraction {
    [NSUserDefaults.lcSharedDefaults setObject:@{@"edge": right ? @"right" : @"left", @"fraction": @(MAX(0, MIN(1, fraction)))}
                                       forKey:self.positionKey];
    [UIView animateWithDuration:UIAccessibilityIsReduceMotionEnabled() ? 0 : 0.2 animations:^{
        [self placeInBounds:self.placementBounds safeAreaInsets:self.placementInsets];
        [self layoutIfNeeded];
    }];
}
- (void)moveControls:(UIPanGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        self.dragging = YES;
        self.dragLandscape = self.landscape;
        self.dragStartCenter = self.center;
    }
    if (gesture.state == UIGestureRecognizerStateBegan || gesture.state == UIGestureRecognizerStateChanged) {
        if (self.dragLandscape != self.landscape) return;
        CGPoint translation = [gesture translationInView:self.superview];
        self.center = CGPointMake(self.dragStartCenter.x + translation.x, self.dragStartCenter.y + translation.y);
        [self clampPosition];
    } else if (gesture.state == UIGestureRecognizerStateEnded) {
        self.dragging = NO;
        if (self.dragLandscape == self.landscape) {
            CGPoint translation = [gesture translationInView:self.superview];
            self.center = CGPointMake(self.dragStartCenter.x + translation.x, self.dragStartCenter.y + translation.y);
            [self clampPosition];
            CGFloat height = self.availableBounds.size.height - self.bounds.size.height;
            CGFloat fraction = height > 0 ? (self.frame.origin.y - self.availableBounds.origin.y) / height : 0;
            [self dockRight:self.center.x >= CGRectGetMidX(self.availableBounds) fraction:fraction];
        } else [self placeInBounds:self.placementBounds safeAreaInsets:self.placementInsets];
    } else if (gesture.state == UIGestureRecognizerStateCancelled || gesture.state == UIGestureRecognizerStateFailed) {
        self.dragging = NO;
        [self placeInBounds:self.placementBounds safeAreaInsets:self.placementInsets];
    }
}
@end
