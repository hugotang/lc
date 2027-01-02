#import "DecoratedAppSceneViewController.h"
#import "TapSyncCoordinator.h"
#import "ResizeHandleView.h"
#import "LiveContainerSwiftUI-Swift.h"
#import "AppSceneViewController.h"
#import "UIKitPrivate+MultitaskSupport.h"
#import "PiPManager.h"
#import "VirtualWindowsHostView.h"
#import "WindowChromeLayout.h"
#import "WindowContentGeometry.h"
#import "../../LiveContainer/Localization.h"
#import "../../LiveContainer/Tweaks/LocationUI.h"
#import "../../LiveContainer/LCSharedUtils.h"
#import "utils.h"

@interface DecoratedAppSceneViewController()
@property(nonatomic) LCWindowChromeLayout *chromeLayout;
@property(nonatomic) BOOL observingChromeDefaults;
@property(nonatomic) NSString* dataUUID;
@property(nonatomic) MultitaskRelaunchManager *relaunchManager;
@property(nonatomic) int pid;
@property(nonatomic) CGRect originalFrame;
@property(nonatomic) UIBarButtonItem *maximizeButton;
@property(nonatomic) bool isAppTerminationRequested;
@property(nonatomic, readwrite) BOOL isAppTerminated;
@property(nonatomic) BOOL windowRemoved;
@property(nonatomic, readwrite) LCWindowMinimization *windowMinimization;
@property(nonatomic) UIEdgeInsets lastGridSafeAreaInsets;
@property(nonatomic) id locationPreferenceObserver;
@property(nonatomic) BOOL lastLocationShortcut;
- (void)updateGridSafeAreaWithSettings:(UIMutableApplicationSceneSettings *)settings;
@end

@implementation DecoratedAppSceneViewController
- (instancetype)initWindowName:(NSString*)windowName bundleId:(NSString*)bundleId dataUUID:(NSString*)dataUUID rootVC:(UIViewController*)rootVC {
    self = [super initWithNibName:nil bundle:nil];
    self.view = [[UIStackView alloc] initWithFrame:self.view.frame];
    [MultitaskDockManager.shared ensureWindowHostingViewAttachedTo:rootVC];
    [MultitaskDockManager.shared.windowHostingView addSubview:self.view];
    [rootVC addChildViewController:self];
    
    _dataUUID = dataUUID;
    _relaunchManager = [[MultitaskRelaunchManager alloc] initWithBundleId:bundleId dataUUID:dataUUID];
    _scaleRatio = 1.0;
    _isMaximized = [NSUserDefaults.lcUserDefaults boolForKey:@"LCLaunchMultitaskMaximized"] &&
                   !MultitaskDockManager.shared.windowHostingView.automaticallyTilesWindows;
    _appSceneVC = [[AppSceneViewController alloc] initWithBundleId:bundleId dataUUID:dataUUID delegate:self deferLaunch:YES];
    self.title = windowName;
    [self setupDecoratedView];
    
    [MultitaskDockManager.shared addRunningApp:windowName appUUID:dataUUID view:self.view];
    
    __weak typeof(self) weakSelf = self;
    self.windowMinimization = [[LCWindowMinimization alloc] initWithView:self.view availability:^BOOL {
        typeof(self) controller = weakSelf;
        return controller && !controller.isAppTerminated && !controller.isAppTerminationRequested &&
            controller.appSceneVC.isAppRunning && !controller.appSceneVC.shouldIgnoreSceneUpdates &&
            ![PiPManager hasSessionForVC:controller.appSceneVC];
    }];
    [self.navigationItem setTitleMenuProvider:^UIMenu *(NSArray<UIMenuElement *> *suggestedActions){
        typeof(self) controller = weakSelf;
        if(!controller.appSceneVC.isAppRunning) {
            return [UIMenu menuWithTitle:NSLocalizedString(@"lc.multitaskAppWindow.appTerminated", nil) children:@[]];
        } else {
            UIAction *copyPID = [UIAction actionWithTitle:@"lc.multitask.copyPid".loc image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil handler:^(UIAction *action) {
                UIPasteboard.generalPasteboard.string = @(weakSelf.appSceneVC.pid).stringValue;
            }];
            UIAction *copyGeometry = [UIAction actionWithTitle:@"lc.multitask.copyWindowGeometry".loc image:[UIImage systemImageNamed:@"rectangle.and.text.magnifyingglass"] identifier:nil handler:^(UIAction *action) {
                [weakSelf.appSceneVC copyWindowGeometryDiagnostics];
            }];
            NSArray *menuItems = @[
                [UIAction actionWithTitle:@"lc.multitask.enablePip".loc image:[UIImage systemImageNamed:@"pip.enter"] identifier:nil handler:^(UIAction *action) {
                    [weakSelf togglePictureInPicture];
                }],
                [UICustomViewMenuElement elementWithViewProvider:^UIView *(UICustomViewMenuElement *element) {
                    return [weakSelf scaleSliderViewWithTitle:@"lc.multitask.scale".loc min:0.5 max:2.0 value:weakSelf.scaleRatio stepInterval:0.01];
                }],
                [MultitaskTapSyncManager.shared windowMenuForContainer:controller.appSceneVC.dataUUID],
                [UIAction actionWithTitle:@"lc.location.title".loc image:[UIImage systemImageNamed:@"location.circle"] identifier:nil handler:^(UIAction *action) {
                    [weakSelf showLocationControls];
                }],
                [UIMenu menuWithTitle:@"lc.dock.diagnostics".loc image:[UIImage systemImageNamed:@"wrench.and.screwdriver"] identifier:nil options:0 children:@[copyPID, copyGeometry]]
            ];
            return [UIMenu menuWithTitle:[MultitaskDockManager.shared accountTitleForContainer:controller.dataUUID] children:menuItems];
        }
    }];
    
    UIImage *minimizeImage = [UIImage systemImageNamed:@"minus.circle"];
    UIImageConfiguration *minimizeConfig = [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightMedium];
    minimizeImage = [minimizeImage imageWithConfiguration:minimizeConfig];
    UIBarButtonItem *minimizeButton = [[UIBarButtonItem alloc] initWithImage:minimizeImage style:UIBarButtonItemStylePlain target:self action:@selector(minimizeWindow)];
    minimizeButton.tintColor = [UIColor systemYellowColor];
    
    NSString *maximizeImageName = _isMaximized ? @"arrow.down.right.and.arrow.up.left.circle" : @"arrow.up.left.and.arrow.down.right.circle";
    UIImage *maximizeImage = [UIImage systemImageNamed:maximizeImageName];
    UIImageConfiguration *maximizeConfig = [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightMedium];
    maximizeImage = [maximizeImage imageWithConfiguration:maximizeConfig];
    self.maximizeButton = [[UIBarButtonItem alloc] initWithImage:maximizeImage style:UIBarButtonItemStylePlain target:self action:@selector(maximizeWindow)];
    self.maximizeButton.tintColor = [UIColor systemGreenColor];
    
    UIImage *closeImage = [UIImage systemImageNamed:@"xmark.circle"];
    UIImageConfiguration *closeConfig = [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightMedium];
    closeImage = [closeImage imageWithConfiguration:closeConfig];
    UIBarButtonItem *closeButton = [[UIBarButtonItem alloc] initWithImage:closeImage style:UIBarButtonItemStylePlain target:self action:@selector(closeWindow)];
    closeButton.tintColor = [UIColor systemRedColor];
    
    NSArray *barButtonItems = @[closeButton, self.maximizeButton, minimizeButton];
    if([NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"]) {
        // resize handle overlaps the close button, so put the buttons on the left
        self.navigationItem.leftBarButtonItems = barButtonItems;
    } else {
        self.navigationItem.rightBarButtonItems = barButtonItems;
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self adjustNavigationBarButtonSpacingWithNegativeSpacing:-8.0 rightMargin:-4.0];
    });

    [MultitaskDockManager.shared.windowHostingView setNeedsGridLayout];
    // Allow the launcher to install its completion handler, then settle the
    // final content frame before starting the extension or its constructors.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.isAppTerminationRequested || self.isAppTerminated) return;
        [MultitaskDockManager.shared.windowHostingView prepareWindowForLaunch:self];
        [self.appSceneVC startApp];
    });
    return self;
}

- (void)setupDecoratedView {
    CGFloat navBarHeight = 44;
    BOOL isLandscape = UIInterfaceOrientationIsLandscape(UIApp.statusBarOrientation);
    CGRect frame = CGRectMake(0, 0, isLandscape ? 480 : 320, (isLandscape ? 320 : 480) + navBarHeight);
    CGPoint rootViewCenter = self.view.superview.center;
    frame.origin = CGPointMake(rootViewCenter.x - frame.size.width / 2, rootViewCenter.y - frame.size.height / 2);
    
    if(_isMaximized) {
        CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
        // save origin as normalized coordinates
        frame.origin.x /= maxFrame.size.width;
        frame.origin.y /= maxFrame.size.height;
        self.originalFrame = frame;
    } else {
        self.view.frame = frame;
    }
    
    // Navigation bar
    UINavigationBar *navigationBar = [[UINavigationBar alloc] initWithFrame:CGRectMake(0, 0, self.view.frame.size.width, navBarHeight)];
    navigationBar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    UINavigationItem *navigationItem = [[UINavigationItem alloc] initWithTitle:self.title];
    navigationBar.items = @[navigationItem];
    
    self.view.axis = UILayoutConstraintAxisVertical;
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.view.layer.cornerRadius = 10;
    self.view.layer.masksToBounds = YES;

    self.navigationBar = navigationBar;
    self.navigationItem = navigationBar.items.firstObject;
    self.chromeLayout = [LCWindowChromeLayout new];
    if (!self.navigationBar.superview) {
        [self.view addArrangedSubview:self.navigationBar];
    }
    
    CGRect contentFrame = CGRectMake(0, 0, self.view.frame.size.width, self.view.frame.size.height - navBarHeight);
    UIView *fixedPositionContentView = [[UIView alloc] initWithFrame:contentFrame];
    fixedPositionContentView.userInteractionEnabled = NO;
    if([NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"]) {
        [self.view insertArrangedSubview:fixedPositionContentView atIndex:0];
    } else {
        [self.view addArrangedSubview:fixedPositionContentView];
    }
    [self.view sendSubviewToBack:fixedPositionContentView];
    
    self.contentView = [[UIView alloc] initWithFrame:contentFrame];
    self.contentView.layer.anchorPoint = self.contentView.layer.position = CGPointMake(0, 0);
    self.contentView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [fixedPositionContentView addSubview:self.contentView];
    
    UIPanGestureRecognizer *moveGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(moveWindow:)];
    moveGesture.minimumNumberOfTouches = 1;
    moveGesture.maximumNumberOfTouches = 1;
    [self.navigationBar addGestureRecognizer:moveGesture];

    // Resize handle (idea stolen from Notes debugging window)
    UIPanGestureRecognizer *resizeGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(resizeWindow:)];
    resizeGesture.minimumNumberOfTouches = 1;
    resizeGesture.maximumNumberOfTouches = 1;
    self.resizeHandle = [[ResizeHandleView alloc] initWithFrame:CGRectMake(self.view.frame.size.width - navBarHeight, self.view.frame.size.height - navBarHeight, navBarHeight, navBarHeight)];
    self.resizeHandle.alpha = _isMaximized ? 0.0 : 1.0;
    [self.resizeHandle addGestureRecognizer:resizeGesture];
    [self.view addSubview:self.resizeHandle];
    
    self.view.layer.borderWidth = _isMaximized ? 0.0 : 1.0;
    self.view.layer.borderColor = UIColor.secondarySystemBackgroundColor.CGColor;
    
    [self addChildViewController:_appSceneVC];
    [self.view insertSubview:_appSceneVC.view atIndex:0];
    _appSceneVC.view.translatesAutoresizingMaskIntoConstraints = NO;
    
    [self updateVerticalConstraints];
    
    
    NSUserDefaults *defaults = NSUserDefaults.lcSharedDefaults;

    [defaults addObserver:self forKeyPath:@"LCMultitaskBottomWindowBar" options:NSKeyValueObservingOptionNew context:NULL];
    [defaults addObserver:self forKeyPath:@"LCMultitaskOverlayMode" options:NSKeyValueObservingOptionNew context:NULL];
    self.observingChromeDefaults = YES;
    [self updateOriginalFrame];
}

- (void)stopObservingWindowPreferences {
    if (self.locationPreferenceObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:self.locationPreferenceObserver];
        self.locationPreferenceObserver = nil;
    }
    if (self.observingChromeDefaults) {
        [NSUserDefaults.lcSharedDefaults removeObserver:self forKeyPath:@"LCMultitaskBottomWindowBar"];
        [NSUserDefaults.lcSharedDefaults removeObserver:self forKeyPath:@"LCMultitaskOverlayMode"];
        self.observingChromeDefaults = NO;
    }
}

- (void)dealloc {
    [self stopObservingWindowPreferences];
}

- (void)updateAccountTitle {
    NSString *title = [MultitaskDockManager.shared accountTitleForContainer:self.dataUUID];
    if (![self.navigationItem.title isEqualToString:title]) self.navigationItem.title = title;
}

- (void)showLocationControls {
    LCLocationSession *session = [self locationSession];
    if (session && self.view.window.windowScene) [LCLocationUI showControlsForSession:session inScene:self.view.window.windowScene];
}

- (void)synchronizeLocationShortcut {
    if (!self.appSceneVC.isAppRunning || self.isAppTerminated || self.isAppTerminationRequested ||
        self.view.hidden || self.windowMinimization.isMinimized || [PiPManager hasSessionForVC:self.appSceneVC]) return;
    LCLocationSession *session = [self locationSession];
    if (!session || !self.view.window.windowScene) return;
    if (!self.locationPreferenceObserver) {
        self.lastLocationShortcut = session.quickControlEnabled;
        __weak typeof(self) weakSelf = self;
        self.locationPreferenceObserver = [NSNotificationCenter.defaultCenter addObserverForName:LCLocationSessionDidChange
            object:session queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
                typeof(self) controller = weakSelf;
                if (!controller || controller.lastLocationShortcut == session.quickControlEnabled) return;
                controller.lastLocationShortcut = session.quickControlEnabled;
                if (!session.quickControlEnabled) [LCLocationUI hideControlsForSession:session];
                else [controller synchronizeLocationShortcut];
            }];
    }
    if (session.quickControlEnabled) [LCLocationUI synchronizeShortcutForSession:session inScene:self.view.window.windowScene];
}

- (LCLocationSession *)locationSession {
    bool shared = false;
    NSBundle *bundle = [LCSharedUtils findBundleWithBundleId:self.appSceneVC.bundleId isSharedAppOut:&shared];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[bundle.bundlePath stringByAppendingPathComponent:@"LCAppInfo.plist"]];
    if (!bundle || [info[@"dontInjectTweakLoader"] boolValue] || [info[@"is32bit"] boolValue]) return nil;
    NSString *title = bundle.infoDictionary[@"CFBundleDisplayName"] ?: bundle.infoDictionary[@"CFBundleName"] ?: self.title;
    return [LCLocationSession sessionForPath:bundle.bundlePath title:title];
}

- (void)hideLocationControls {
    LCLocationSession *session = [self locationSession];
    if (session) { [session stopMoving]; [LCLocationUI hideControlsForSession:session]; }
}


// Stolen from UIKitester
- (UIView *)scaleSliderViewWithTitle:(NSString *)title min:(CGFloat)minValue max:(CGFloat)maxValue value:(CGFloat)initialValue stepInterval:(CGFloat)step {
    UIView *containerView = [[UIView alloc] init];
    containerView.translatesAutoresizingMaskIntoConstraints = NO;
    containerView.exclusiveTouch = YES;

    UIStackView *stackView = [[UIStackView alloc] init];
    stackView.axis = UILayoutConstraintAxisVertical;
    stackView.spacing = 0.0;
    stackView.translatesAutoresizingMaskIntoConstraints = NO;
    [containerView addSubview:stackView];
    
    [NSLayoutConstraint activateConstraints:@[
        [stackView.topAnchor constraintEqualToAnchor:containerView.topAnchor constant:10.0],
        [stackView.bottomAnchor constraintEqualToAnchor:containerView.bottomAnchor constant:-8.0],
        [stackView.leadingAnchor constraintEqualToAnchor:containerView.leadingAnchor constant:16.0],
        [stackView.trailingAnchor constraintEqualToAnchor:containerView.trailingAnchor constant:-16.0]
    ]];
    
    UILabel *label = [[UILabel alloc] init];
    label.text = title;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.font = [UIFont boldSystemFontOfSize:12.0];
    [stackView addArrangedSubview:label];
    
    _UIPrototypingMenuSlider *slider = [[_UIPrototypingMenuSlider alloc] init];
    slider.minimumValue = minValue;
    slider.maximumValue = maxValue;
    slider.value = initialValue;
    slider.stepSize = step;
    
    NSLayoutConstraint *sliderHeight = [slider.heightAnchor constraintEqualToConstant:40.0];
    sliderHeight.active = YES;
    
    [stackView addArrangedSubview:slider];
    
    [slider addTarget:self action:@selector(scaleSliderChanged:) forControlEvents:UIControlEventValueChanged];
    
    return containerView;
}

- (void)scaleSliderChanged:(_UIPrototypingMenuSlider *)slider {
    [self updateContentScale:slider.value];
}

- (void)updateContentScale:(CGFloat)scale {
    if (scale != self.scaleRatio) [LCTapSyncCoordinator.shared pauseForChangeToContainer:self.appSceneVC.dataUUID];
    self.scaleRatio = MIN(2.0, MAX(0.5, scale));
    self.appSceneVC.scaleRatio = _scaleRatio;
    if(self.appSceneVC.usesHostingControllerAPI) {
        self.appSceneVC.contentView.transform = CGAffineTransformMakeScale(_scaleRatio, _scaleRatio);
    } else {
        self.appSceneVC.contentView.layer.sublayerTransform = CATransform3DMakeScale(_scaleRatio, _scaleRatio, 1.0);
    }
    __weak typeof(self) weakSelf = self;
    [self.appSceneVC updateFrameWithSettingsBlock:^(UIMutableApplicationSceneSettings *settings) {
        if(weakSelf.isMaximized) {
            [weakSelf updateMaximizedSafeAreaWithSettings:settings];
        } else if (weakSelf.isInGridLayout) {
            [weakSelf updateGridSafeAreaWithSettings:settings];
        } else {
            // it seems some apps don't honor these settings so we don't cover the top of the app
            settings.peripheryInsets = UIEdgeInsetsZero;
            settings.safeAreaInsetsPortrait = UIEdgeInsetsZero;
        }
    }];
}

- (void)closeWindow {
    [self hideLocationControls];
    [LCTapSyncCoordinator.shared pauseForChangeToContainer:self.appSceneVC.dataUUID];
    [MultitaskDockManager.shared.windowHostingView finishGridEditing];
    _isAppTerminationRequested = true;
    [self.windowMinimization invalidate];
    [MultitaskDockManager.shared gridLayoutDidChange];
    if([_appSceneVC isAppRunning]) {
        [_appSceneVC terminate];
    } else {
        [self appSceneVCAppDidExit:self.appSceneVC];
    }
}

- (void)togglePictureInPicture {
    [self hideLocationControls];
    [LCTapSyncCoordinator.shared pauseForChangeToContainer:self.appSceneVC.dataUUID];
    [MultitaskDockManager.shared.windowHostingView finishGridEditing];
    if ([PiPManager.shared isPiPWithVC:self.appSceneVC]) {
        [PiPManager.shared stopPiP];
    } else {
        [PiPManager.shared startPiPWithVC:self.appSceneVC];
    }
}

- (void)minimizeWindow {
    if (self.view.hidden || self.windowMinimization.isMinimized || self.isAppTerminationRequested ||
        self.appSceneVC.shouldIgnoreSceneUpdates || [PiPManager hasSessionForVC:self.appSceneVC]) return;
    [self hideLocationControls];
    [LCTapSyncCoordinator.shared pauseForChangeToContainer:self.appSceneVC.dataUUID];
    [MultitaskDockManager.shared.windowHostingView finishGridEditing];
    [self.windowMinimization minimize];
    [MultitaskDockManager.shared.windowHostingView updateFullscreenStatusBar];
    [MultitaskDockManager.shared gridLayoutDidChange];
}

- (void)prepareForWindowRestore {
    [self.windowMinimization invalidate];
    [MultitaskDockManager.shared gridLayoutDidChange];
    dispatch_async(dispatch_get_main_queue(), ^{ [self synchronizeLocationShortcut]; });
}

- (void)minimizeWindowPiP {
    [self hideLocationControls];
    [self prepareForWindowRestore];
    [LCTapSyncCoordinator.shared pauseForChangeToContainer:self.appSceneVC.dataUUID];
    [MultitaskDockManager.shared.windowHostingView finishGridEditing];
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self.view.alpha = 0;
    } completion:^(BOOL finished) {
        if (!finished) return;
        self.view.hidden = YES;
        [self.view.superview setNeedsLayout];
    }];
}

- (void)unminimizeWindowPiP {
    [self prepareForWindowRestore];
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self.view.hidden = NO;
        self.view.alpha = 1;
    } completion:^(BOOL finished) {
        [self.view.superview setNeedsLayout];
        [self synchronizeLocationShortcut];
    }];
}

- (void)updateMaximizeButtonImage {
    NSString *imageName = self.isMaximized ? @"arrow.down.right.and.arrow.up.left.circle" : @"arrow.up.left.and.arrow.down.right.circle";
    UIImageConfiguration *configuration = [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightMedium];
    self.maximizeButton.image = [[UIImage systemImageNamed:imageName] imageWithConfiguration:configuration];
}

- (void)applyGridFrame:(CGRect)frame {
    [self applyGridFrame:frame updateSceneImmediately:NO];
}

- (void)applyGridFrame:(CGRect)frame updateSceneImmediately:(BOOL)immediate {
    [MultitaskDockManager.shared.windowHostingView forgetKeyboardFrameForWindow:self.view];
    BOOL changedPresentation = !self.isInGridLayout || self.isMaximized;
    if (!changedPresentation && !immediate && CGRectEqualToRect(self.view.frame, frame) &&
        UIEdgeInsetsEqualToEdgeInsets(self.lastGridSafeAreaInsets, self.appSceneVC.view.safeAreaInsets) &&
        CGAffineTransformIsIdentity(self.view.transform)) return;
    self.isMaximized = NO;
    self.isInGridLayout = YES;
    self.view.transform = CGAffineTransformIdentity;
    self.view.frame = frame;
    // Interactive divider movement must not rebuild constraints or start a chrome animation every frame.
    if (changedPresentation) {
        [self updateVerticalConstraints];
        [self updateMaximizeButtonImage];
    }
    [self updateOriginalFrame];
    [self.view layoutIfNeeded];
    self.lastGridSafeAreaInsets = self.appSceneVC.view.safeAreaInsets;
    if (immediate) self.appSceneVC.shouldSkipDebounceOnce = YES;
    [self.appSceneVC updateFrameWithSettingsBlock:^(UIMutableApplicationSceneSettings *settings) {
        [self updateGridSafeAreaWithSettings:settings];
    }];
}

- (void)updateGridSafeAreaWithSettings:(UIMutableApplicationSceneSettings *)settings {
    // On iOS 18+, UIKitHooks forwards the hosting view's parent safe area.
    // The legacy presenter needs those insets explicitly, in guest coordinates.
    if (self.appSceneVC.usesHostingControllerAPI) return;
    UIEdgeInsets insets = self.appSceneVC.view.safeAreaInsets;
    CGFloat scale = self.scaleRatio > 0 ? self.scaleRatio : 1;
    insets = UIEdgeInsetsMake(insets.top / scale, insets.left / scale,
                             insets.bottom / scale, insets.right / scale);
    settings.peripheryInsets = insets;
    UIInterfaceOrientation orientation = self.view.window.windowScene.interfaceOrientation;
    settings.safeAreaInsetsPortrait = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad ?
        insets : LCUIEdgeInsetsRotateToOrientation(insets, orientation);
}

- (void)maximizeWindow {
    [LCTapSyncCoordinator.shared pauseForChangeToContainer:self.appSceneVC.dataUUID];
    [MultitaskDockManager.shared.windowHostingView finishGridEditing];
    void (^updateSettingsBlock)(UIMutableApplicationSceneSettings *settings);
    
    [self.view layoutIfNeeded];
    if (self.isMaximized) {
        updateSettingsBlock = ^(UIMutableApplicationSceneSettings *settings) {
            [self updateWindowedFrameWithSettings:settings];
        };
        CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
        CGRect newFrame = CGRectMake(self.originalFrame.origin.x * maxFrame.size.width, self.originalFrame.origin.y * maxFrame.size.height, self.originalFrame.size.width, self.originalFrame.size.height);
        [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
            self.isMaximized = NO;
            self.view.frame = newFrame;
            [self updateVerticalConstraints];
            
            [self.appSceneVC updateSettingsWithBlock:updateSettingsBlock];
            
            [self.view layoutIfNeeded];
        } completion:^(BOOL finished) {
            [self updateMaximizeButtonImage];
            if (finished && !self.isMaximized) {
                [MultitaskDockManager.shared.windowHostingView setNeedsGridLayout];
            }
        }];
    } else {
        updateSettingsBlock = ^(UIMutableApplicationSceneSettings *settings) {
            [self updateMaximizedFrameWithSettings:settings];
        };
        [self updateOriginalFrame];
        [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
            self.isMaximized = YES;
            [self updateVerticalConstraints];
            
            self.view.layer.borderWidth = 0;
            self.resizeHandle.alpha = 0;
            
            [self.appSceneVC updateSettingsWithBlock:updateSettingsBlock];
            
            [self.view layoutIfNeeded];
        } completion:^(BOOL finished) {
            [self updateMaximizeButtonImage];
        }];
    }
}

- (void)appSceneVCAppDidExit:(AppSceneViewController*)vc {
    BOOL wasTerminated = self.isAppTerminated;
    BOOL isManual = self.isAppTerminationRequested;
    BOOL skipTerminationScreen = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCSkipTerminatedScreen"];
    if (!wasTerminated) [self.relaunchManager didExitAllowingRestart:skipTerminationScreen && !isManual];
    self.isAppTerminated = YES;
    [self hideLocationControls];
    [self.windowMinimization invalidate];
    [MultitaskDockManager.shared gridLayoutDidChange];
    [MultitaskDockManager.shared.windowHostingView updateFullscreenStatusBar];
    if(isManual || skipTerminationScreen) {
        if (self.windowRemoved) return;
        self.windowRemoved = YES;
        [self stopObservingWindowPreferences];

        MultitaskDockManager *dock = [MultitaskDockManager shared];
        [dock removeRunningApp:self.dataUUID];

        self.view.layer.masksToBounds = NO;
        [UIView transitionWithView:self.view duration:0.4 options:UIViewAnimationOptionTransitionCurlUp animations:^{
            self.view.hidden = YES;
            [self.view.superview setNeedsLayout];
        } completion:^(BOOL b){
            [self willMoveToParentViewController:nil];
            [self.view removeFromSuperview];
            [self removeFromParentViewController];
        }];
    } else if (!wasTerminated) {
        UILabel *label = [[UILabel alloc] initWithFrame:self.view.bounds];
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        label.lineBreakMode = NSLineBreakByWordWrapping;
        label.numberOfLines = 0;
        label.text = NSLocalizedString(@"lc.multitaskAppWindow.appTerminated", @"");
        label.textAlignment = NSTextAlignmentCenter;
        label.frame = self.appSceneVC.view.bounds;
        [self.appSceneVC.view addSubview:label];
        [self updateVerticalConstraints];
    }
}

- (void)appSceneVC:(AppSceneViewController*)vc didInitializeWithError:(NSError *)error {
    if (!error) [self.relaunchManager didInitialize];
    dispatch_async(dispatch_get_main_queue(), ^{
        void (^handler)(NSNumber *, NSError *) = self.pidAvailableHandler;
        self.pidAvailableHandler = nil;
        if(error) {
            self.isAppTerminationRequested = YES;
            [vc appTerminationCleanUp];
            if (handler) {
                handler(nil, error);
                return;
            }
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"lc.common.error".loc message:error.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"lc.common.ok".loc style:UIAlertActionStyleCancel handler:nil]];
            [alert addAction:[UIAlertAction actionWithTitle:@"lc.common.copy".loc style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
                UIPasteboard.generalPasteboard.string = error.localizedDescription;
            }]];
            [self presentViewController:alert animated:YES completion:nil];
        } else {
            self.pid = vc.pid;
            [self updateOriginalFrame];
            [MultitaskDockManager.shared gridLayoutDidChange];
            [MultitaskDockManager.shared.windowHostingView updateFullscreenStatusBar];
            [self synchronizeLocationShortcut];
            if (handler) handler(@(self.pid), nil);
        }
    });
}

- (void)appSceneVCWillActivateScene:(AppSceneViewController *)vc {
    dispatch_async(dispatch_get_main_queue(), ^{ [self synchronizeLocationShortcut]; });
    // Set up initial settings such as frame, safe area, etc
    [self appSceneVC:vc didUpdateFromSettings:vc.presenter.scene.settings.mutableCopy transitionContext:nil lifecycleActionType:0];
}

- (void)appSceneVC:(AppSceneViewController*)vc didUpdateFromSettings:(UIMutableApplicationSceneSettings *)baseSettings transitionContext:(id)newContext lifecycleActionType:(uint32_t)actionType {
    [self.view layoutIfNeeded];
    [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
        settings.userInterfaceStyle = baseSettings.userInterfaceStyle;
        settings.interfaceOrientation = baseSettings.interfaceOrientation;
        settings.deviceOrientation = baseSettings.deviceOrientation;
        settings.foreground = YES;
        
        if(self.isMaximized) {
            [self updateMaximizedFrameWithSettings:settings];
        } else {
            [self updateWindowedFrameWithSettings:settings];
        }
        // Use the laid-out guest content, as the normal resize path does. The
        // decorated frame minus a scaled bar disagrees with content geometry.
        settings.frame = LCWindowContentSceneFrame((CGRect){CGPointZero, self.appSceneVC.view.bounds.size},
            self.scaleRatio, self.appSceneVC.usesHostingControllerAPI, settings.interfaceOrientation);
    }];
}

- (void)adjustNavigationBarButtonSpacingWithNegativeSpacing:(CGFloat)spacing rightMargin:(CGFloat)margin {
    if (!self.navigationBar) return;
    [self findAndAdjustButtonBarStackView:self.navigationBar withSpacing:spacing rightMargin:margin];
}

- (void)findAndAdjustButtonBarStackView:(UIView *)view withSpacing:(CGFloat)spacing rightMargin:(CGFloat)margin {
    for (UIView *subview in view.subviews) {
        if ([subview isKindOfClass:NSClassFromString(@"_UIButtonBarStackView")]) {
            if ([subview respondsToSelector:@selector(setSpacing:)]) {
                [(_UIButtonBarStackView *)subview setSpacing:spacing];
            }
            
            if (subview.superview) {
                for (NSLayoutConstraint *constraint in subview.superview.constraints) {
                    if ((constraint.firstItem == subview && constraint.firstAttribute == NSLayoutAttributeTrailing) ||
                        (constraint.secondItem == subview && constraint.secondAttribute == NSLayoutAttributeTrailing)) {
                        constraint.constant = (constraint.firstItem == subview) ? -margin : margin;
                        break;
                    }
                }
                
                [subview setNeedsLayout];
                [subview.superview setNeedsLayout];
            }
            
            return;
        }
        
        [self findAndAdjustButtonBarStackView:subview withSpacing:spacing rightMargin:margin];
    }
}


- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (object != NSUserDefaults.lcSharedDefaults ||
        ![@[@"LCMultitaskBottomWindowBar", @"LCMultitaskOverlayMode"] containsObject:keyPath]) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([keyPath isEqualToString:@"LCMultitaskBottomWindowBar"]) {
            BOOL bottomWindowBar = [NSUserDefaults.lcSharedDefaults boolForKey:keyPath];
            NSArray *buttons = self.navigationItem.leftBarButtonItems ?: self.navigationItem.rightBarButtonItems;
            self.navigationItem.leftBarButtonItems = bottomWindowBar ? buttons : nil;
            self.navigationItem.rightBarButtonItems = bottomWindowBar ? nil : buttons;
        }
        [self updateVerticalConstraints];
        [self adjustNavigationBarButtonSpacingWithNegativeSpacing:-8.0 rightMargin:-4.0];
        [self.view layoutIfNeeded];
    });
}

- (void)moveWindow:(UIPanGestureRecognizer*)sender {
    if(_isMaximized) return;
    [LCTapSyncCoordinator.shared pauseForChangeToContainer:self.appSceneVC.dataUUID];
    [self leaveGridLayoutForManualAdjustment];
    
    CGPoint point = [sender translationInView:self.view];
    [sender setTranslation:CGPointZero inView:self.view];

    self.view.center = CGPointMake(self.view.center.x + point.x, self.view.center.y + point.y);
    [MultitaskDockManager.shared.windowHostingView forgetKeyboardFrameForWindow:self.view];
    [self updateOriginalFrame];
}

- (void)resizeWindow:(UIPanGestureRecognizer*)sender {
    if(_isMaximized) return;
    [LCTapSyncCoordinator.shared pauseForChangeToContainer:self.appSceneVC.dataUUID];
    [self leaveGridLayoutForManualAdjustment];
    
    CGPoint point = [sender translationInView:self.view];
    [sender setTranslation:CGPointZero inView:self.view];

    CGRect frame = self.view.frame;
    frame.size.width = MAX(50, frame.size.width + point.x);
    frame.size.height = MAX(50, frame.size.height + point.y);
    self.view.frame = frame;
    [MultitaskDockManager.shared.windowHostingView forgetKeyboardFrameForWindow:self.view];
    [self updateOriginalFrame];
}

- (void)leaveGridLayoutForManualAdjustment {
    if (!self.isInGridLayout) return;
    [MultitaskDockManager.shared.windowHostingView finishGridEditing];
    self.isInGridLayout = NO;
    [self updateVerticalConstraints];
    [self.view.superview setNeedsLayout];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    // FIXME: how to bring view to front when touching the passthrough view?
    [self.view.superview bringSubviewToFront:self.view];
}

- (void)updateVerticalConstraints {
    [MultitaskDockManager.shared.windowHostingView updateFullscreenStatusBar];
    BOOL bottomWindowBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
    BOOL compactGrid = self.isInGridLayout && !self.isMaximized && MultitaskDockManager.shared.windowHostingView.shouldHideGridWindowBars && !self.isAppTerminated;
    BOOL hideWindowBar = compactGrid || (MultitaskDockManager.shared.isCollapsed && self.isMaximized && !self.isAppTerminated);
    BOOL overlay = self.isMaximized && [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskOverlayMode"];
    self.chromeLayout.aspectRatio = self.appSceneVC.windowAspectRatio;
    BOOL fixedAspect = self.chromeLayout.aspectRatio.width > 0;
    self.appSceneVC.view.clipsToBounds = fixedAspect;
    self.view.backgroundColor = fixedAspect ? UIColor.blackColor : UIColor.systemBackgroundColor;
    BOOL geometryChanged = [self.chromeLayout applyToContainer:self.view guest:self.appSceneVC.view bar:self.navigationBar
                                                        bottom:bottomWindowBar hidden:hideWindowBar overlay:overlay];
    self.resizeHandle.hidden = compactGrid;
    self.resizeHandle.alpha = self.isMaximized ? 0 : 1;
    self.view.layer.cornerRadius = compactGrid || overlay ? 0 : 10;
    self.view.layer.borderWidth = (compactGrid || self.isMaximized) ? 0 : 1;
    if (!hideWindowBar) [self.view bringSubviewToFront:self.navigationBar];
    if (!self.isMaximized && !compactGrid) [self.view bringSubviewToFront:self.resizeHandle];

    // Overlay visibility changes only chrome. Keep guest bounds, safe areas and pending input intact.
    if (!geometryChanged) return;
    if (!self.isAppTerminated && !self.isAppTerminationRequested) {
        [LCTapSyncCoordinator.shared pauseForChangeToContainer:self.appSceneVC.dataUUID];
    }
    if (self.isMaximized) {
        if (self.isAppTerminated) {
            [self updateMaximizedFrameWithSettings:[UIMutableApplicationSceneSettings new]];
        } else {
            __weak typeof(self) weakSelf = self;
            [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
                [weakSelf updateMaximizedFrameWithSettings:settings];
            }];
        }
    }
    [self.view layoutIfNeeded];
    if (!self.isAppTerminated) {
        self.appSceneVC.shouldSkipDebounceOnce = YES;
        __weak typeof(self) weakSelf = self;
        [self.appSceneVC updateFrameWithSettingsBlock:^(UIMutableApplicationSceneSettings *settings) {
            if (weakSelf.isMaximized) [weakSelf updateMaximizedSafeAreaWithSettings:settings];
            else if (weakSelf.isInGridLayout) [weakSelf updateGridSafeAreaWithSettings:settings];
        }];
    }
}

- (UIEdgeInsets)updateMaximizedSafeAreaWithSettings:(UIMutableApplicationSceneSettings *)settings {
    BOOL bottomWindowBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
    UIEdgeInsets safeAreaInsets = self.view.window.safeAreaInsets;
    if(self.navigationBar.hidden || self.chromeLayout.isOverlay) {
        settings.peripheryInsets = safeAreaInsets;
        safeAreaInsets = UIEdgeInsetsZero;
    } else if(bottomWindowBar) {
        // allow the control bar to overlap the bottom safe area
        safeAreaInsets.bottom = 0;
        settings.peripheryInsets = safeAreaInsets;
        safeAreaInsets.top = safeAreaInsets.left = safeAreaInsets.right = 0;
    } else {
        settings.peripheryInsets = UIEdgeInsetsMake(0, safeAreaInsets.left, safeAreaInsets.bottom, safeAreaInsets.right);
        safeAreaInsets.bottom = safeAreaInsets.left = safeAreaInsets.right = 0;
    }
    
    // Letterboxing may already put the game clear of the physical safe area.
    // Send only the insets that intersect the actual guest content.
    if (self.appSceneVC.windowAspectRatio.width > 0) {
        settings.peripheryInsets = self.appSceneVC.view.safeAreaInsets;
    }
    // scale peripheryInsets to match the scale ratio
    settings.peripheryInsets = UIEdgeInsetsMake(settings.peripheryInsets.top/_scaleRatio, settings.peripheryInsets.left/_scaleRatio, settings.peripheryInsets.bottom/_scaleRatio, settings.peripheryInsets.right/_scaleRatio);
    if(UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPad) {
        UIInterfaceOrientation currentOrientation = UIApp.statusBarOrientation;
        if(UIInterfaceOrientationIsLandscape(currentOrientation)) {
            safeAreaInsets.top = 0;
        }
        settings.safeAreaInsetsPortrait = LCUIEdgeInsetsRotateToOrientation(settings.peripheryInsets, currentOrientation);

    } else {
        settings.safeAreaInsetsPortrait = UIEdgeInsetsMake(settings.peripheryInsets.top, settings.peripheryInsets.left, settings.peripheryInsets.bottom, settings.peripheryInsets.right);
    }
    
    safeAreaInsets.bottom = 0;
    return safeAreaInsets;
}

- (void)updateMaximizedFrameWithSettings:(UIMutableApplicationSceneSettings *)settings {
    CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, [self updateMaximizedSafeAreaWithSettings:settings]);
    self.view.frame = [MultitaskDockManager.shared.windowHostingView frameByAvoidingKeyboard:maxFrame forWindow:self];
}

- (void)updateWindowedFrameWithSettings:(UIMutableApplicationSceneSettings *)settings {
    UIEdgeInsets safeAreaInsets = self.view.window.safeAreaInsets;
    CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, safeAreaInsets);
    if (self.isInGridLayout) {
        [self updateGridSafeAreaWithSettings:settings];
    } else {
        settings.peripheryInsets = UIEdgeInsetsZero;
        settings.safeAreaInsetsPortrait = UIEdgeInsetsZero;
    }

    if (MultitaskDockManager.shared.windowHostingView.maintainsGridLayout) {
        // The host lays out the grid using its bounds after rotation has finished.
        [self.view.superview setNeedsLayout];
        return;
    }
    
    CGRect newFrame = CGRectMake(self.originalFrame.origin.x * maxFrame.size.width, self.originalFrame.origin.y * maxFrame.size.height, self.originalFrame.size.width, self.originalFrame.size.height);
    CGPoint center = self.view.center;
    CGRect frame = CGRectZero;
    frame.size.width = MIN(newFrame.size.width, maxFrame.size.width);
    frame.size.height = MIN(newFrame.size.height, maxFrame.size.height);
    CGFloat oobOffset = MAX(30, frame.size.width - 30);
    frame.origin.x = MAX(maxFrame.origin.x - oobOffset, MIN(CGRectGetMaxX(maxFrame) - frame.size.width + oobOffset, center.x - frame.size.width / 2));
    frame.origin.y = MAX(maxFrame.origin.y, MIN(center.y - frame.size.height / 2, CGRectGetMaxY(maxFrame) - frame.size.height));
    frame = [MultitaskDockManager.shared.windowHostingView frameByAvoidingKeyboard:frame forWindow:self];
    [UIView animateWithDuration:0.3 animations:^{
        self.view.frame = frame;
    }];
}

- (void)updateFrameForKeyboard {
    CGRect previousFrame = self.view.frame;
    if (self.isMaximized) {
        [self updateMaximizedFrameWithSettings:[UIMutableApplicationSceneSettings new]];
    } else {
        self.view.frame = [MultitaskDockManager.shared.windowHostingView frameByAvoidingKeyboard:previousFrame forWindow:self];
    }
    if (CGRectEqualToRect(previousFrame, self.view.frame)) return;
    [self.view layoutIfNeeded];
    [self.appSceneVC updateFrameWithSettingsBlock:^(UIMutableApplicationSceneSettings *settings) {
        if (self.isMaximized) [self updateMaximizedSafeAreaWithSettings:settings];
    }];
}

- (void)updateOriginalFrame {
    if(_isMaximized) return;
    CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
    if (maxFrame.size.width <= 0 || maxFrame.size.height <= 0) return;
    CGRect frame = [MultitaskDockManager.shared.windowHostingView unobscuredFrameForWindow:self.view];
    // save origin as normalized coordinates
    self.originalFrame = CGRectMake(frame.origin.x / maxFrame.size.width, frame.origin.y / maxFrame.size.height, frame.size.width, frame.size.height);
}

@end
