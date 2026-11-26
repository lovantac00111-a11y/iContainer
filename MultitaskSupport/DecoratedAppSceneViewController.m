#import "DecoratedAppSceneViewController.h"
#import "ResizeHandleView.h"
#import "LiveContainerSwiftUI-Swift.h"
#import "AppSceneViewController.h"
#import "UIKitPrivate+MultitaskSupport.h"
#import "PiPManager.h"
#import "VirtualWindowsHostView.h"
#import "../LiveContainer/Localization.h"
#import "utils.h"
#import "../LiveContainer/AutoClickerNotification.h"
#import <notify.h>
#import <math.h>

// Optional portrait 9:20 content; window controls sit outside the game area.
static const CGFloat LCWindowContentAspectRatio = 9.0 / 20.0;
static const CGFloat LCWindowBarHeight = 32.0;
static const CGFloat LCWindowButtonPointSize = 13.0;

static BOOL LCWindowLocks9x20(void) {
    return [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskLock9x20"];
}

static CGSize LCWindowSizeForWidth(CGFloat width, CGSize availableSize, CGFloat barHeight) {
    CGFloat maximumWidth = MIN(availableSize.width,
                               MAX(0, availableSize.height - barHeight) * LCWindowContentAspectRatio);
    CGFloat contentWidth = MIN(MAX(50, width), MAX(0, maximumWidth));
    return CGSizeMake(contentWidth, contentWidth / LCWindowContentAspectRatio + barHeight);
}

@interface DecoratedAppSceneViewController()
@property(nonatomic) NSArray* activatedVerticalConstraints;
@property(nonatomic) NSString* dataUUID;
@property(nonatomic) int pid;
@property(nonatomic) CGRect originalFrame;
@property(nonatomic) UIButton *maximizeButton;
@property(nonatomic) NSArray<UIButton *> *windowButtons;
@property(nonatomic) UIView *windowControlsView;
@property(nonatomic) UIButton *windowTitleButton;
@property(nonatomic) CGFloat windowControlScale;
@property(nonatomic) BOOL controlsShowMaximized;
@property(nonatomic) bool isAppTerminationRequested;
@property(nonatomic, strong) NSUserDefaults *windowSettingsDefaults;
- (UIButton *)windowButtonWithSymbol:(NSString *)symbol color:(UIColor *)color action:(SEL)action;
- (void)updateWindowControls;
- (void)toggleMacroEngine;
- (CGRect)availableWindowFrame;
- (CGRect)fullscreenWindowFrame;
@end

@implementation DecoratedAppSceneViewController
- (instancetype)initWindowName:(NSString*)windowName bundleId:(NSString*)bundleId dataUUID:(NSString*)dataUUID rootVC:(UIViewController*)rootVC {
    self = [super initWithNibName:nil bundle:nil];
    self.view = [[UIStackView alloc] initWithFrame:self.view.frame];
    [MultitaskDockManager.shared.windowHostingView addSubview:self.view];
    [rootVC addChildViewController:self];
    
    _dataUUID = dataUUID;
    _scaleRatio = 1.0;
    _isMaximized = [NSUserDefaults.lcUserDefaults boolForKey:@"LCLaunchMultitaskMaximized"];
    _appSceneVC = [[AppSceneViewController alloc] initWithBundleId:bundleId dataUUID:dataUUID delegate:self];
    self.title = windowName;
    [self setupDecoratedView];
    
    [MultitaskDockManager.shared addRunningApp:windowName appUUID:dataUUID view:self.view];
    
    __weak typeof(self) weakSelf = self;
    NSArray *menuItems = @[
        [UIAction actionWithTitle:@"lc.multitask.copyPid".loc image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil handler:^(UIAction * _Nonnull action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            UIPasteboard.generalPasteboard.string = @(strongSelf.appSceneVC.pid).stringValue;
        }],
        [UIAction actionWithTitle:@"Visual Macro" image:[UIImage systemImageNamed:@"bolt.fill"] identifier:nil handler:^(UIAction * _Nonnull action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf toggleMacroEngine];
        }],
        [UIAction actionWithTitle:@"lc.multitask.enablePip".loc image:[UIImage systemImageNamed:@"pip.enter"] identifier:nil handler:^(UIAction * _Nonnull action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            if ([PiPManager.shared isPiPWithVC:strongSelf.appSceneVC]) {
                [PiPManager.shared stopPiP];
            } else {
                [PiPManager.shared startPiPWithVC:strongSelf.appSceneVC];
            }
        }]
    ];
    

    UIDeferredMenuElement *windowMenu = [UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
        if(!weakSelf.appSceneVC.isAppRunning) {
            completion(@[]);
        } else {
            completion(menuItems);
        }
    }];
    self.windowTitleButton.menu = [UIMenu menuWithTitle:windowName children:@[windowMenu]];
    self.windowTitleButton.showsMenuAsPrimaryAction = YES;
    
    UIButton *minimizeButton = [self windowButtonWithSymbol:@"minus.circle" color:UIColor.systemYellowColor action:@selector(minimizeWindow)];
    
    NSString *maximizeImageName = _isMaximized ? @"arrow.down.right.and.arrow.up.left.circle" : @"arrow.up.left.and.arrow.down.right.circle";
    self.maximizeButton = [self windowButtonWithSymbol:maximizeImageName color:UIColor.systemGreenColor action:@selector(maximizeWindow)];

    UIButton *closeButton = [self windowButtonWithSymbol:@"xmark.circle" color:UIColor.systemRedColor action:@selector(closeWindow)];

    UIButton *autoClickerButton = [self windowButtonWithSymbol:@"hand.tap" color:UIColor.systemBlueColor action:@selector(toggleAutoClicker)];
    autoClickerButton.accessibilityLabel = @"lc.multitask.toggleAutoClicker".loc;

    UIButton *xepGachButton = [self windowButtonWithSymbol:@"square.grid.3x3" color:UIColor.systemPurpleColor action:@selector(toggleXepGach)];
    xepGachButton.accessibilityLabel = @"Xếp Gạch";
    UIButton *triPeaksButton = [self windowButtonWithSymbol:@"suit.spade" color:UIColor.systemOrangeColor action:@selector(toggleTriPeaks)];
    triPeaksButton.accessibilityLabel = @"Giải bài TriPeaks";
    UIButton *symbolSortButton = [self windowButtonWithSymbol:@"testtube.2" color:UIColor.systemTealColor action:@selector(toggleSymbolSort)];
    symbolSortButton.accessibilityLabel = @"Xếp ống theo hình";
    UIButton *tripleMatchButton = [self windowButtonWithSymbol:@"square.stack.3d.up" color:UIColor.systemPinkColor action:@selector(toggleTripleMatch)];
    tripleMatchButton.accessibilityLabel = @"Gom 3";
    self.windowButtons = @[closeButton, self.maximizeButton, minimizeButton, autoClickerButton, xepGachButton, triPeaksButton, symbolSortButton, tripleMatchButton];

    [self updateWindowControls];

    return self;
}

- (void)toggleAutoClicker {
    int pid = self.appSceneVC.pid;
    if (pid > 0 && self.appSceneVC.isAppRunning) {
        notify_post(LCAutoClickerToggleNotificationName(pid).UTF8String);
    }
}

- (void)toggleMacroEngine {
    int pid = self.appSceneVC.pid;
    if (pid > 0 && self.appSceneVC.isAppRunning) {
        notify_post(LCMacroEngineToggleNotificationName(pid).UTF8String);
    }
}

- (void)toggleXepGach {
    if (self.appSceneVC.pid > 0 && self.appSceneVC.isAppRunning) {
        notify_post(LCXepGachToggleNotificationName(self.appSceneVC.pid).UTF8String);
    }
}

- (void)toggleTriPeaks {
    if (self.appSceneVC.pid > 0 && self.appSceneVC.isAppRunning) {
        notify_post(LCTriPeaksToggleNotificationName(self.appSceneVC.pid).UTF8String);
    }
}
- (void)toggleSymbolSort {
    if(self.appSceneVC.isAppRunning) notify_post(LCSymbolSortToggleNotificationName(self.appSceneVC.pid).UTF8String);
}
- (void)toggleTripleMatch {
    if(self.appSceneVC.isAppRunning) notify_post(LCTripleMatchToggleNotificationName(self.appSceneVC.pid).UTF8String);
}

- (UIButton *)windowButtonWithSymbol:(NSString *)symbol color:(UIColor *)color action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.tintColor = color;
    button.backgroundColor = UIColor.tertiarySystemFillColor;
    button.layer.cornerRadius = LCWindowBarHeight / 2.0;
    button.clipsToBounds = YES;
    [button setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self.windowControlsView addSubview:button];
    return button;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self updateWindowControls];
    [MultitaskDockManager.shared.windowHostingView refreshFullscreenAppearance];
}

- (void)updateWindowControls {
    if (self.windowButtons.count == 0 || self.view.bounds.size.width <= 0) return;
    self.windowControlsView.frame = self.navigationBar.bounds;
    [self.navigationBar bringSubviewToFront:self.windowControlsView];
    CGFloat scale = MIN(1.0, self.view.bounds.size.width / 352.0);
    if (fabs(scale - self.windowControlScale) >= 0.0001 || self.controlsShowMaximized != self.isMaximized) {
        self.windowControlScale = scale;
        self.controlsShowMaximized = self.isMaximized;
        UIImageConfiguration *configuration = [UIImageSymbolConfiguration configurationWithPointSize:LCWindowButtonPointSize * scale weight:UIImageSymbolWeightMedium];
        NSArray<NSString *> *symbols = @[@"xmark.circle",
            self.isMaximized ? @"arrow.down.right.and.arrow.up.left.circle" : @"arrow.up.left.and.arrow.down.right.circle",
            @"minus.circle", @"hand.tap", @"square.grid.3x3", @"suit.spade", @"testtube.2", @"square.stack.3d.up"];
        for (NSUInteger index = 0; index < self.windowButtons.count; index++) {
            UIButton *button = self.windowButtons[index];
            button.layer.cornerRadius = LCWindowBarHeight * scale / 2.0;
            [button setImage:[[UIImage systemImageNamed:symbols[index]] imageWithConfiguration:configuration] forState:UIControlStateNormal];
        }
        self.windowTitleButton.titleLabel.font = [UIFont systemFontOfSize:12.0 * scale weight:UIFontWeightSemibold];
    }
    // Lay out the entire row ourselves so UIKit cannot move custom views into
    // an overflow menu that cannot represent their touch handlers.
    CGFloat width = self.windowControlsView.bounds.size.width;
    CGFloat height = self.windowControlsView.bounds.size.height;
    CGFloat size = LCWindowBarHeight * scale;
    CGFloat gap = 4.0 * scale;
    CGFloat margin = 4.0 * scale;
    CGFloat groupWidth = self.windowButtons.count * size + (self.windowButtons.count - 1) * gap;
    BOOL bottomBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
    for (NSUInteger index = 0; index < self.windowButtons.count; index++) {
        CGFloat x = bottomBar ? margin + index * (size + gap) : width - margin - size - index * (size + gap);
        self.windowButtons[index].frame = CGRectMake(x, (height - size) / 2.0, size, size);
    }
    CGFloat titleX = bottomBar ? margin + groupWidth + gap : margin;
    self.windowTitleButton.frame = CGRectMake(titleX, 0, MAX(0, width - groupWidth - 2 * margin - gap), height);
}

- (void)setupDecoratedView {
    CGFloat navBarHeight = LCWindowBarHeight;
    CGRect availableFrame = [self availableWindowFrame];
    CGRect frame = CGRectZero;
    frame.size = LCWindowSizeForWidth(320, availableFrame.size, navBarHeight);
    if (!LCWindowLocks9x20()) {
        BOOL landscape = UIInterfaceOrientationIsLandscape(self.view.window.windowScene.interfaceOrientation);
        frame.size = CGSizeMake(MIN(landscape ? 480 : 320, availableFrame.size.width),
                                MIN((landscape ? 320 : 480) + navBarHeight, availableFrame.size.height));
    }
    CGPoint rootViewCenter = CGPointMake(CGRectGetMidX(availableFrame), CGRectGetMidY(availableFrame));
    frame.origin = CGPointMake(rootViewCenter.x - frame.size.width / 2, rootViewCenter.y - frame.size.height / 2);
    
    if(_isMaximized) {
        CGRect maxFrame = [self availableWindowFrame];
        // save origin as normalized coordinates
        frame.origin.x /= maxFrame.size.width;
        frame.origin.y /= maxFrame.size.height;
        self.originalFrame = frame;
    } else {
        self.view.frame = frame;
    }
    
    // Navigation bar
    UINavigationBar *navigationBar = [[UINavigationBar alloc] initWithFrame:CGRectMake(0, 0, self.view.frame.size.width, navBarHeight)];
    navigationBar.prefersLargeTitles = NO;
    navigationBar.titleTextAttributes = @{NSFontAttributeName: [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold]};
    navigationBar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    // Leave navigation items empty: their automatic overflow hides custom controls.
    UINavigationItem *navigationItem = [[UINavigationItem alloc] initWithTitle:@""];
    navigationBar.items = @[navigationItem];
    
    self.view.axis = UILayoutConstraintAxisVertical;
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.view.layer.cornerRadius = 10;
    self.view.layer.masksToBounds = YES;

    self.navigationBar = navigationBar;
    self.navigationItem = navigationBar.items.firstObject;
    self.windowControlsView = [[UIView alloc] initWithFrame:navigationBar.bounds];
    self.windowControlsView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [navigationBar addSubview:self.windowControlsView];
    self.windowTitleButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.windowTitleButton setTitle:self.title forState:UIControlStateNormal];
    [self.windowTitleButton setTitleColor:UIColor.labelColor forState:UIControlStateNormal];
    self.windowTitleButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    self.windowTitleButton.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.windowControlsView addSubview:self.windowTitleButton];
    if (!self.navigationBar.superview) {
        [self.view addArrangedSubview:self.navigationBar];
    }
    
    CGRect contentFrame = CGRectMake(0, 0, self.view.frame.size.width, self.view.frame.size.height - navBarHeight);
    UIView *fixedPositionContentView = [[UIView alloc] initWithFrame:contentFrame];
    fixedPositionContentView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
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
    CGFloat resizeHandleSize = 44.0;
    self.resizeHandle = [[ResizeHandleView alloc] initWithFrame:CGRectMake(self.view.frame.size.width - resizeHandleSize, self.view.frame.size.height - resizeHandleSize, resizeHandleSize, resizeHandleSize)];
    self.resizeHandle.alpha = _isMaximized ? 0.0 : 1.0;
    [self.resizeHandle addGestureRecognizer:resizeGesture];
    [self.view addSubview:self.resizeHandle];
    
    self.view.layer.borderWidth = _isMaximized ? 0.0 : 1.0;
    self.view.layer.borderColor = UIColor.secondarySystemBackgroundColor.CGColor;
    
    [self addChildViewController:_appSceneVC];
    [self.view insertSubview:_appSceneVC.view atIndex:0];
    _appSceneVC.view.translatesAutoresizingMaskIntoConstraints = NO;
    
    [self updateVerticalConstraints];
    [NSLayoutConstraint activateConstraints:@[
        [_appSceneVC.view.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_appSceneVC.view.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor]
    ]];
    
    
    NSUserDefaults *defaults = NSUserDefaults.lcSharedDefaults;

    [defaults addObserver:self forKeyPath:@"LCMultitaskBottomWindowBar" options:NSKeyValueObservingOptionNew context:NULL];
    [defaults addObserver:self forKeyPath:@"LCMultitaskLock9x20" options:NSKeyValueObservingOptionNew context:NULL];
    self.windowSettingsDefaults = defaults;
    [self updateOriginalFrame];
}

- (void)dealloc {
    [_windowSettingsDefaults removeObserver:self forKeyPath:@"LCMultitaskBottomWindowBar"];
    [_windowSettingsDefaults removeObserver:self forKeyPath:@"LCMultitaskLock9x20"];
}


- (void)closeWindow {
    _isAppTerminationRequested = true;
    if([_appSceneVC isAppRunning]) {
        [_appSceneVC terminate];
    } else {
        [self appSceneVCAppDidExit:self.appSceneVC];
    }
}

- (void)minimizeWindow {
    if (self.view.hidden) return;
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self.view.alpha = 0;
        [MultitaskDockManager.shared.windowHostingView refreshFullscreenAppearance];
        self.view.transform = CGAffineTransformMakeScale(0.1, 0.1);
    } completion:^(BOOL finished) {
        if (!finished) return;
        self.view.hidden = YES;
        self.view.transform = CGAffineTransformIdentity;
        [self.view.superview sendSubviewToBack:self.view];
    }];
}

- (void)minimizeWindowPiP {
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self.view.alpha = 0;
        [MultitaskDockManager.shared.windowHostingView refreshFullscreenAppearance];
    } completion:^(BOOL finished) {
        self.view.hidden = YES;
    }];
}

- (void)unminimizeWindowPiP {
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self.view.hidden = NO;
        self.view.alpha = 1;
        [MultitaskDockManager.shared.windowHostingView refreshFullscreenAppearance];
    } completion:nil];
}

- (void)maximizeWindow {
    void (^updateSettingsBlock)(UIMutableApplicationSceneSettings *settings);
    
    [self.view layoutIfNeeded];
    if (self.isMaximized) {
        updateSettingsBlock = ^(UIMutableApplicationSceneSettings *settings) {
            [self updateWindowedFrameWithSettings:settings];
        };
        CGRect maxFrame = [self availableWindowFrame];
        CGRect newFrame = CGRectMake(self.originalFrame.origin.x * maxFrame.size.width, self.originalFrame.origin.y * maxFrame.size.height, self.originalFrame.size.width, self.originalFrame.size.height);
        [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
            self.view.frame = newFrame;
            self.view.layer.borderWidth = 1;
            self.view.layer.cornerRadius = 10;
            self.resizeHandle.alpha = 1;
            
            [self.appSceneVC updateSettingsWithBlock:updateSettingsBlock];
            
            [self.view layoutIfNeeded];
        } completion:^(BOOL finished) {
            self.isMaximized = NO;
            [self updateVerticalConstraints];
            [MultitaskDockManager.shared.windowHostingView refreshFullscreenAppearance];
            [self updateWindowControls];
        }];
    } else {
        updateSettingsBlock = ^(UIMutableApplicationSceneSettings *settings) {
            [self updateMaximizedFrameWithSettings:settings];
        };
        [self updateOriginalFrame];
        [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
            self.isMaximized = YES;
            [MultitaskDockManager.shared.windowHostingView refreshFullscreenAppearance];
            [self updateVerticalConstraints];
            
            self.view.layer.borderWidth = 0;
            self.view.layer.cornerRadius = 0;
            self.resizeHandle.alpha = 0;
            
            [self.appSceneVC updateSettingsWithBlock:updateSettingsBlock];
            
            [self.view layoutIfNeeded];
        } completion:^(BOOL finished) {
            [self updateWindowControls];
        }];
    }
}

- (void)appSceneVCAppDidExit:(AppSceneViewController*)vc {
    BOOL skipTerminationScreen = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCSkipTerminatedScreen"];
    BOOL isManual = _isAppTerminationRequested;
    if(isManual || skipTerminationScreen) {
        
        MultitaskDockManager *dock = [MultitaskDockManager shared];
        [dock removeRunningApp:self.dataUUID];
        
        self.view.layer.masksToBounds = NO;
        [self willMoveToParentViewController:nil];
        [UIView transitionWithView:self.view duration:0.4 options:UIViewAnimationOptionTransitionCurlUp animations:^{
            self.view.hidden = YES;
        } completion:^(BOOL b){
            [self.view removeFromSuperview];
            [self removeFromParentViewController];
        }];
        
        if(skipTerminationScreen) {
            [MultitaskRelaunchManager scheduleRelaunchIfNeededWithBundleId:self.appSceneVC.bundleId dataUUID:self.dataUUID isManualTermination:isManual];
        }
    } else {
        UILabel *label = [[UILabel alloc] initWithFrame:self.view.bounds];
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        label.lineBreakMode = NSLineBreakByWordWrapping;
        label.numberOfLines = 0;
        label.text = NSLocalizedString(@"lc.multitaskAppWindow.appTerminated", @"");
        label.textAlignment = NSTextAlignmentCenter;
        [self.view insertSubview:label atIndex:0];
    }
}

- (void)appSceneVC:(AppSceneViewController*)vc didInitializeWithError:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if(error) {
            [vc appTerminationCleanUp];
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"lc.common.error".loc message:error.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"lc.common.ok".loc style:UIAlertActionStyleCancel handler:nil]];
            [alert addAction:[UIAlertAction actionWithTitle:@"lc.common.copy".loc style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
                UIPasteboard.generalPasteboard.string = error.localizedDescription;
            }]];
            [self presentViewController:alert animated:YES completion:nil];
        } else {
            self.pid = vc.pid;
            [self updateOriginalFrame];
            if (self.pidAvailableHandler) {
                self.pidAvailableHandler(@(self.pid), nil);
            }
        }
    });
}

- (void)appSceneVCWillActivateScene:(AppSceneViewController *)vc {
    // Set up initial settings such as frame, safe area, etc
    [self appSceneVC:vc didUpdateFromSettings:vc.presenter.scene.settings.mutableCopy transitionContext:nil lifecycleActionType:0];
}

- (void)appSceneVC:(AppSceneViewController*)vc didUpdateFromSettings:(UIMutableApplicationSceneSettings *)baseSettings transitionContext:(id)newContext lifecycleActionType:(uint32_t)actionType {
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
        CGFloat barHeight = self.navigationBar.hidden ? 0 : self.navigationBar.frame.size.height / MAX(self.scaleRatio, 0.001);
        CGRect newFrame = CGRectMake(0, 0, self.view.bounds.size.width, self.view.bounds.size.height - barHeight);
        
        if(UIInterfaceOrientationIsLandscape(baseSettings.interfaceOrientation)) {
            settings.frame = CGRectMake(0, 0, newFrame.size.height, newFrame.size.width);
        } else {
            settings.frame = CGRectMake(0, 0, newFrame.size.width, newFrame.size.height);
        }
    }];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if ([keyPath isEqualToString:@"LCMultitaskLock9x20"]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
                if (self.isMaximized) {
                    [self updateMaximizedFrameWithSettings:settings];
                } else {
                    [self updateOriginalFrame];
                    [self updateWindowedFrameWithSettings:settings];
                    [self updateOriginalFrame];
                }
            }];
            [self.view setNeedsLayout];
            [self updateWindowControls];
        });
        return;
    }
    if (![keyPath isEqualToString:@"LCMultitaskBottomWindowBar"]) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    BOOL bottomWindowBar = [change[NSKeyValueChangeNewKey] boolValue];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf.view layoutIfNeeded];
        [UIView animateWithDuration:0.3 animations:^{
            if(bottomWindowBar) {
                [strongSelf.view addArrangedSubview:strongSelf.navigationBar];
            } else {
                [strongSelf.view insertArrangedSubview:strongSelf.navigationBar atIndex:0];
            }
            
            [strongSelf updateVerticalConstraints];
            [strongSelf updateWindowControls];
            
            if(strongSelf->_isMaximized) {
                [strongSelf.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
                    [strongSelf updateMaximizedFrameWithSettings:settings];
                }];
            }
            [strongSelf.view layoutIfNeeded];
        }];
    });
}

- (void)moveWindow:(UIPanGestureRecognizer*)sender {
    if(_isMaximized) return;
    
    CGPoint point = [sender translationInView:self.view];
    [sender setTranslation:CGPointZero inView:self.view];

    self.view.center = CGPointMake(self.view.center.x + point.x, self.view.center.y + point.y);
    [self updateOriginalFrame];
}

- (void)resizeWindow:(UIPanGestureRecognizer*)sender {
    if(_isMaximized) return;
    
    CGPoint point = [sender translationInView:self.view];
    [sender setTranslation:CGPointZero inView:self.view];

    CGRect frame = self.view.frame;
    if (LCWindowLocks9x20()) {
        // Project both drag axes onto the fixed-ratio resize direction.
        CGFloat ratio = LCWindowContentAspectRatio;
        CGFloat widthDelta = (point.x * ratio * ratio + point.y * ratio) / (ratio * ratio + 1);
        CGRect availableFrame = [self availableWindowFrame];
        frame.size = LCWindowSizeForWidth(frame.size.width + widthDelta,
                                         availableFrame.size, LCWindowBarHeight);
    } else {
        frame.size.width = MAX(50, frame.size.width + point.x);
        frame.size.height = MAX(50, frame.size.height + point.y);
    }
    self.view.frame = frame;
    [self updateOriginalFrame];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    // FIXME: how to bring view to front when touching the passthrough view?
    [self.view.superview bringSubviewToFront:self.view];
}

- (void)updateVerticalConstraints {
    [self.view layoutIfNeeded];
    [UIView animateWithDuration:0.3 animations:^{
        BOOL bottomWindowBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
        BOOL hideWindowBar = MultitaskDockManager.shared.isCollapsed && self.isMaximized;
        CGFloat navBarHeight = hideWindowBar ? 0 : LCWindowBarHeight;
        self.navigationBar.alpha = hideWindowBar ? 0 : 1;
        self.navigationBar.hidden = hideWindowBar;
        
        // Update safe area insets
        if(self.isMaximized) {
            self.appSceneVC.shouldSkipDebounceOnce = YES;
            __weak typeof(self) weakSelf = self;
            [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
                [weakSelf updateMaximizedFrameWithSettings:settings];
            }];
        }
        
        [NSLayoutConstraint deactivateConstraints:self.activatedVerticalConstraints];
        if(bottomWindowBar) {
            self.activatedVerticalConstraints = @[
                [self.appSceneVC.view.topAnchor constraintEqualToAnchor:self.view.topAnchor],
                [self.appSceneVC.view.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:-navBarHeight],
                [self.navigationBar.heightAnchor constraintEqualToConstant:navBarHeight]
            ];
        } else {
            self.activatedVerticalConstraints = @[
                [self.appSceneVC.view.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:navBarHeight],
                [self.appSceneVC.view.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
                [self.navigationBar.heightAnchor constraintEqualToConstant:navBarHeight]
            ];
        }
        [NSLayoutConstraint activateConstraints:self.activatedVerticalConstraints];

        [self.view layoutIfNeeded];
    }];
}

- (CGRect)availableWindowFrame {
    UIView *host = self.view.superview;
    if (!host) return CGRectZero;
    UIWindow *window = host.window;
    if (!window) return UIEdgeInsetsInsetRect(host.bounds, host.safeAreaInsets);
    // Frames of guest windows are in the hosting view's coordinates, not screen
    // coordinates. Reserve the actual status bar/notch/home-indicator space;
    // games using custom rendering may ignore scene peripheryInsets entirely.
    CGRect safeBounds = UIEdgeInsetsInsetRect(window.bounds, window.safeAreaInsets);
    CGRect available = CGRectIntersection(host.bounds, [host convertRect:safeBounds fromView:window]);
    return CGRectIsNull(available) ? CGRectZero : available;
}

- (void)updateMaximizedFrameWithSettings:(UIMutableApplicationSceneSettings *)settings {
    CGRect maxFrame = [self fullscreenWindowFrame];
    if (CGRectIsEmpty(maxFrame)) return;
    // Maximizing always fills the display. Aspect locking is for floating
    // windows; it must not leave side margins in fullscreen mode.
    settings.peripheryInsets = UIEdgeInsetsZero;
    settings.safeAreaInsetsPortrait = UIEdgeInsetsZero;
    self.view.frame = maxFrame;
    self.view.layer.cornerRadius = 0;
}

- (CGRect)fullscreenWindowFrame {
    UIView *host = self.view.superview;
    if (!host) return CGRectZero;
    UIWindow *window = host.window;
    // The hosting view can be offset by SwiftUI's safe area. Convert the full
    // window bounds rather than intersecting with its safe area or host bounds.
    return window ? [host convertRect:window.bounds fromView:window] : host.bounds;
}

- (void)updateWindowedFrameWithSettings:(UIMutableApplicationSceneSettings *)settings {
    CGRect maxFrame = [self availableWindowFrame];
    if (CGRectIsEmpty(maxFrame)) return;
    settings.peripheryInsets = UIEdgeInsetsZero;
    settings.safeAreaInsetsPortrait = UIEdgeInsetsZero;
    
    CGRect newFrame = CGRectMake(self.originalFrame.origin.x * maxFrame.size.width, self.originalFrame.origin.y * maxFrame.size.height, self.originalFrame.size.width, self.originalFrame.size.height);
    CGPoint center = self.view.center;
    CGRect frame = CGRectZero;
    if (LCWindowLocks9x20()) {
        frame.size = LCWindowSizeForWidth(newFrame.size.width, maxFrame.size, LCWindowBarHeight);
    } else {
        frame.size = CGSizeMake(MIN(newFrame.size.width, maxFrame.size.width),
                                MIN(newFrame.size.height, maxFrame.size.height));
    }
    CGFloat oobOffset = MAX(30, frame.size.width - 30);
    frame.origin.x = MAX(maxFrame.origin.x - oobOffset, MIN(CGRectGetMaxX(maxFrame) - frame.size.width + oobOffset, center.x - frame.size.width / 2));
    frame.origin.y = MAX(maxFrame.origin.y, MIN(center.y - frame.size.height / 2, CGRectGetMaxY(maxFrame) - frame.size.height));
    [UIView animateWithDuration:0.3 animations:^{
        self.view.frame = frame;
    }];
}

- (void)updateOriginalFrame {
    if(_isMaximized) return;
    CGRect maxFrame = [self availableWindowFrame];
    if (CGRectIsEmpty(maxFrame)) return;
    // save origin as normalized coordinates
    self.originalFrame = CGRectMake(self.view.frame.origin.x / maxFrame.size.width, self.view.frame.origin.y / maxFrame.size.height, self.view.frame.size.width, self.view.frame.size.height);
}

@end
