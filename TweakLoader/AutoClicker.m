//
//  AutoClicker.m
//  TweakLoader
//
//  Created on 2026/11/17.
//

#import "AutoClicker.h"
#import "MacroEngine.h"
#import <objc/runtime.h>
#import <math.h>
#import <stdlib.h>
#import <string.h>

#define STOP_MODE_INFINITE 0
#define STOP_MODE_TIMER 1
#define STOP_MODE_CYCLES 2

#pragma mark - Passthrough Window & Overlay View Controller

@interface LCOverlayViewController : UIViewController
@end

@implementation LCOverlayViewController

- (BOOL)shouldAutorotate {
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskAll;
}

- (BOOL)prefersStatusBarHidden {
    return NO;
}

@end

@interface LCPassthroughWindow : UIWindow
@property (nonatomic, copy) void (^layoutHandler)(void);
@property (nonatomic, assign) BOOL allowsTextInput;
@end

@implementation LCPassthroughWindow

- (void)layoutSubviews {
    [super layoutSubviews];
    if (self.layoutHandler) self.layoutHandler();
}

- (BOOL)canBecomeKeyWindow {
    return self.allowsTextInput;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hitView = [super hitTest:point withEvent:event];
    if (hitView == self || hitView == self.rootViewController.view) {
        return nil; // Cho phép chạm xuyên qua lớp overlay vào game/app bên dưới
    }
    return hitView;
}

@end

static UIWindow *LCContentWindow(NSArray<UIWindow *> *windows, UIWindow *overlay) {
    UIWindow *fallback = nil;
    for (UIWindow *window in windows) {
        if (window == overlay || window.hidden || window.alpha <= 0.01 ||
            window.windowLevel != UIWindowLevelNormal || !window.rootViewController ||
            CGRectIsEmpty(window.bounds)) continue;
        if (window.isKeyWindow) return window;
        if (!fallback) fallback = window;
    }
    return fallback;
}

@interface LCSyntheticTouch : UITouch
@property (nonatomic, strong) UIWindow *lcWindow;
@property (nonatomic, strong) UIView *lcView;
@property (nonatomic, assign) CGPoint lcLocation;
@property (nonatomic, assign) CGPoint lcPreviousLocation;
@property (nonatomic, assign) UITouchPhase lcPhase;
@property (nonatomic, assign) NSTimeInterval lcTimestamp;
@property (nonatomic, assign) NSUInteger lcTapCount;
@end

@implementation LCSyntheticTouch
- (UIWindow *)window { return self.lcWindow; }
- (UIView *)view { return self.lcView; }
- (UITouchPhase)phase { return self.lcPhase; }
- (NSTimeInterval)timestamp { return self.lcTimestamp; }
- (NSUInteger)tapCount { return self.lcTapCount; }
- (UITouchType)type { return UITouchTypeDirect; }
- (CGPoint)locationInView:(UIView *)view {
    if (!view) return self.lcLocation;
    return self.lcWindow ? [self.lcWindow convertPoint:self.lcLocation toView:view] : self.lcLocation;
}
- (CGPoint)previousLocationInView:(UIView *)view {
    if (!view) return self.lcPreviousLocation;
    return self.lcWindow ? [self.lcWindow convertPoint:self.lcPreviousLocation toView:view] : self.lcPreviousLocation;
}
- (CGPoint)preciseLocationInView:(UIView *)view {
    return [self locationInView:view];
}
- (CGPoint)precisePreviousLocationInView:(UIView *)view {
    return [self previousLocationInView:view];
}
@end

#pragma mark - Target Marker

@interface LCTargetMarker : UIView
@property (nonatomic, assign) NSInteger index;
@property (nonatomic, assign) NSInteger intervalMs;
@property (nonatomic, strong) UILabel *label;
@property (nonatomic, assign) CGPoint normalizedPosition;
@property (nonatomic, assign) CGFloat displayScale;
@property (nonatomic, assign) BOOL active;
- (instancetype)initWithIndex:(NSInteger)index point:(CGPoint)point interval:(NSInteger)interval;
- (void)setActive:(BOOL)active;
- (CGPoint)centerInWindow;
- (void)capturePosition;
- (void)updatePositionForBounds;
- (void)updateDisplayTransform;
@end

@implementation LCTargetMarker

- (instancetype)initWithIndex:(NSInteger)index point:(CGPoint)point interval:(NSInteger)interval {
    CGFloat size = 36.0;
    self = [super initWithFrame:CGRectMake(point.x - size / 2.0, point.y - size / 2.0, size, size)];
    if (self) {
        _index = index;
        _intervalMs = interval;
        _displayScale = 1.0;
        self.backgroundColor = [UIColor colorWithRed:0.0 green:0.48 blue:1.0 alpha:0.85];
        self.layer.cornerRadius = size / 2.0;
        self.layer.borderWidth = 2.0;
        self.layer.borderColor = [UIColor whiteColor].CGColor;
        self.layer.shadowColor = [UIColor blackColor].CGColor;
        self.layer.shadowOpacity = 0.4;
        self.layer.shadowOffset = CGSizeMake(0, 2);
        self.layer.shadowRadius = 3;

        _label = [[UILabel alloc] initWithFrame:self.bounds];
        _label.text = [NSString stringWithFormat:@"%ld", (long)index];
        _label.textColor = [UIColor whiteColor];
        _label.font = [UIFont boldSystemFontOfSize:15];
        _label.textAlignment = NSTextAlignmentCenter;
        [self addSubview:_label];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        [self addGestureRecognizer:pan];
    }
    return self;
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    UIView *superview = self.superview;
    if (!superview) return;
    CGPoint translation = [pan translationInView:superview];
    CGPoint newCenter = CGPointMake(self.center.x + translation.x, self.center.y + translation.y);

    // Giữ marker trong màn hình
    CGRect bounds = superview.bounds;
    CGFloat halfW = self.bounds.size.width * self.displayScale / 2.0;
    CGFloat halfH = self.bounds.size.height * self.displayScale / 2.0;
    newCenter.x = MAX(CGRectGetMinX(bounds) + halfW, MIN(CGRectGetMaxX(bounds) - halfW, newCenter.x));
    CGFloat margin = 20.0 * self.displayScale;
    newCenter.y = MAX(CGRectGetMinY(bounds) + halfH + margin, MIN(CGRectGetMaxY(bounds) - halfH - margin, newCenter.y));

    self.center = newCenter;
    [self capturePosition];
    [pan setTranslation:CGPointZero inView:superview];
}

- (void)capturePosition {
    CGRect bounds = self.superview.bounds;
    if (!self.superview || CGRectIsEmpty(bounds)) return;
    self.normalizedPosition = CGPointMake((self.center.x - bounds.origin.x) / bounds.size.width,
                                          (self.center.y - bounds.origin.y) / bounds.size.height);
}

- (void)updatePositionForBounds {
    CGRect bounds = self.superview.bounds;
    if (!self.superview || CGRectIsEmpty(bounds)) return;
    // Keep the logical target independent of the temporary marker animation/size.
    self.center = CGPointMake(bounds.origin.x + self.normalizedPosition.x * bounds.size.width,
                              bounds.origin.y + self.normalizedPosition.y * bounds.size.height);
}

- (void)setActive:(BOOL)active {
    _active = active;
    if (active) {
        self.backgroundColor = [UIColor colorWithRed:1.0 green:0.23 blue:0.19 alpha:0.9]; // Đỏ khi đang click
    } else {
        self.backgroundColor = [UIColor colorWithRed:0.0 green:0.48 blue:1.0 alpha:0.85]; // Xanh khi nghỉ
    }
    [self updateDisplayTransform];
}

- (void)setDisplayScale:(CGFloat)displayScale {
    _displayScale = displayScale;
    [self updateDisplayTransform];
}

- (void)updateDisplayTransform {
    CGFloat scale = self.displayScale * (self.active ? 1.15 : 1.0);
    self.transform = CGAffineTransformMakeScale(scale, scale);
}

- (CGPoint)centerInWindow {
    CGPoint localCenter = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
    return [self convertPoint:localCenter toView:self.window];
}

@end

#pragma mark - LCAutoClicker Implementation

@interface LCAutoClicker ()

@property (nonatomic, strong) LCPassthroughWindow *overlayWindow;
@property (nonatomic, strong) UIView *toolbarView;
@property (nonatomic, strong) UIButton *playBtn;
@property (nonatomic, strong) UIButton *miniBubbleBtn;
@property (nonatomic, strong) UIButton *addTargetBtn;
@property (nonatomic, strong) UIButton *removeTargetBtn;
@property (nonatomic, strong) UIButton *settingsBtn;
@property (nonatomic, strong) UIButton *minimizeBtn;
@property (nonatomic, strong) NSMutableArray<LCTargetMarker *> *targets;
@property (nonatomic, strong) UIAlertController *inputAlert;
@property (nonatomic, weak) UIWindow *windowBeforeInput;
@property (nonatomic, assign) NSUInteger overlayAlertGeneration;

@property (nonatomic, assign) BOOL isPlaying;
@property (nonatomic, assign) BOOL externalAutomationActive;
@property (nonatomic, assign) BOOL externalOverlayWasVisible;
@property (nonatomic, assign) BOOL targetsHidden;
@property (nonatomic, assign) NSInteger currentTargetIndex;
@property (nonatomic, assign) NSInteger completedCycles;
@property (nonatomic, assign) NSTimeInterval startTime;

// Settings
@property (nonatomic, assign) NSInteger defaultIntervalMs;
@property (nonatomic, assign) NSInteger stopMode;
@property (nonatomic, assign) NSInteger timerSeconds;
@property (nonatomic, assign) NSInteger targetCycles;

@property (nonatomic, assign) NSUInteger playbackGeneration;
@property (nonatomic, assign) CGRect lastOverlayBounds;
@property (nonatomic, assign) CGSize referenceOverlaySize;
@property (nonatomic, assign) CGFloat overlayScale;

- (void)updateOverlayLayout;
- (void)keepControlInBounds:(UIView *)view;
- (void)updateToolbarControls;
- (void)appendTargetAtPosition:(CGPoint)position interval:(NSInteger)interval;
- (NSURL *)configurationURL;
- (void)saveConfiguration;
- (void)loadConfiguration;
- (void)showConfigurationMessage:(NSString *)message;
- (void)presentOverlayAlert:(UIAlertController *)alert;
- (void)endInputForAlert:(UIAlertController *)alert;
- (void)dismissOverlayAlert;
- (UIWindow *)findAppKeyWindow;
- (void)performTapAtPoint:(CGPoint)point generation:(NSUInteger)generation completion:(void (^)(BOOL tapped))completion;
- (void)reportTouchFailure:(NSString *)reason;
- (UIAlertAction *)inputActionForAlert:(UIAlertController *)alert title:(NSString *)title
    style:(UIAlertActionStyle)style handler:(void (^)(NSString *text))handler;

@end

@implementation LCAutoClicker

+ (instancetype)shared {
    static LCAutoClicker *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[LCAutoClicker alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _targets = [NSMutableArray new];
        _defaultIntervalMs = 200;
        _stopMode = STOP_MODE_INFINITE;
        _timerSeconds = 300;
        _targetCycles = 10;
        _isPlaying = NO;
        _targetsHidden = NO;
    }
    return self;
}

- (void)showAutoClicker {
    if (self.externalAutomationActive) return;
    if (self.overlayWindow) {
        self.overlayWindow.hidden = NO;
        return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.externalAutomationActive || self.overlayWindow) return;
        UIScreen *screen = [UIScreen mainScreen];
        UIWindowScene *activeScene = [self findAppKeyWindow].windowScene;
        if (!activeScene) {
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                if ([scene isKindOfClass:[UIWindowScene class]] && scene.activationState == UISceneActivationStateForegroundActive) {
                    activeScene = (UIWindowScene *)scene;
                    break;
                }
            }
        }

        if (activeScene) {
            self.overlayWindow = [[LCPassthroughWindow alloc] initWithWindowScene:activeScene];
        } else {
            self.overlayWindow = [[LCPassthroughWindow alloc] initWithFrame:screen.bounds];
        }

        self.overlayWindow.windowLevel = UIWindowLevelAlert + 100;
        self.overlayWindow.backgroundColor = [UIColor clearColor];
        self.overlayWindow.rootViewController = [LCOverlayViewController new];
        self.overlayWindow.rootViewController.view.backgroundColor = [UIColor clearColor];
        self.referenceOverlaySize = (activeScene ? activeScene.screen : screen).bounds.size;
        self.lastOverlayBounds = CGRectZero;
        __weak typeof(self) weakSelf = self;
        self.overlayWindow.layoutHandler = ^{
            [weakSelf updateOverlayLayout];
        };
        self.overlayWindow.hidden = NO;

        [self setupMiniBubble];
        [self setupToolbar];

        // Controls may have been created after the window's first layout pass.
        self.lastOverlayBounds = CGRectZero;
        [self updateOverlayLayout];
    });
}

- (void)hideAutoClicker {
    [self pauseClicking];
    [self dismissOverlayAlert];
    self.overlayWindow.hidden = YES;
}

- (void)toggleAutoClicker {
    if (self.overlayWindow && !self.overlayWindow.hidden) {
        [self hideAutoClicker];
    } else {
        [self showAutoClicker];
    }
}

#pragma mark - Setup Toolbar & Floating Bubble

- (void)updateOverlayLayout {
    CGRect bounds = self.overlayWindow.bounds;
    if (CGRectIsEmpty(bounds) || CGRectEqualToRect(bounds, self.lastOverlayBounds)) return;
    CGRect previousBounds = self.lastOverlayBounds;
    self.lastOverlayBounds = bounds;
    // Compare short/long edges so rotating a full-size window does not shrink the UI.
    CGFloat referenceShort = MIN(self.referenceOverlaySize.width, self.referenceOverlaySize.height);
    CGFloat referenceLong = MAX(self.referenceOverlaySize.width, self.referenceOverlaySize.height);
    self.overlayScale = referenceShort > 0 && referenceLong > 0
        ? MIN(1.0, MIN(MIN(bounds.size.width, bounds.size.height) / referenceShort,
                       MAX(bounds.size.width, bounds.size.height) / referenceLong)) : 1.0;
    for (LCTargetMarker *marker in self.targets) {
        marker.displayScale = self.overlayScale;
        [marker updatePositionForBounds];
    }

    // Keep the controls reachable after shrinking the guest window.
    NSMutableArray<UIView *> *controls = [NSMutableArray array];
    if (self.toolbarView) [controls addObject:self.toolbarView];
    if (self.miniBubbleBtn) [controls addObject:self.miniBubbleBtn];
    for (UIView *view in controls) {
        view.transform = CGAffineTransformMakeScale(self.overlayScale, self.overlayScale);
        if (!CGRectIsEmpty(previousBounds)) {
            view.center = CGPointMake(bounds.origin.x + (view.center.x - previousBounds.origin.x) * bounds.size.width / previousBounds.size.width,
                                      bounds.origin.y + (view.center.y - previousBounds.origin.y) * bounds.size.height / previousBounds.size.height);
        }
        [self keepControlInBounds:view];
    }
}

- (void)keepControlInBounds:(UIView *)view {
    CGRect bounds = self.overlayWindow.bounds;
    CGFloat halfW = MIN(view.frame.size.width, bounds.size.width) / 2.0;
    CGFloat halfH = MIN(view.frame.size.height, bounds.size.height) / 2.0;
    view.center = CGPointMake(MAX(CGRectGetMinX(bounds) + halfW, MIN(CGRectGetMaxX(bounds) - halfW, view.center.x)),
                              MAX(CGRectGetMinY(bounds) + halfH, MIN(CGRectGetMaxY(bounds) - halfH, view.center.y)));
}

- (void)setupMiniBubble {
    CGFloat size = 44.0;
    self.miniBubbleBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    self.miniBubbleBtn.frame = CGRectMake(16, 120, size, size);
    self.miniBubbleBtn.backgroundColor = [UIColor colorWithRed:0.1 green:0.1 blue:0.12 alpha:0.9];
    self.miniBubbleBtn.layer.cornerRadius = size / 2.0;
    self.miniBubbleBtn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.4].CGColor;
    self.miniBubbleBtn.layer.borderWidth = 1.5;
    self.miniBubbleBtn.layer.shadowColor = [UIColor blackColor].CGColor;
    self.miniBubbleBtn.layer.shadowOpacity = 0.5;
    self.miniBubbleBtn.layer.shadowOffset = CGSizeMake(0, 2);
    self.miniBubbleBtn.layer.shadowRadius = 4;
    [self.miniBubbleBtn setTitle:@"👆" forState:UIControlStateNormal];
    self.miniBubbleBtn.titleLabel.font = [UIFont systemFontOfSize:20];
    [self.miniBubbleBtn addTarget:self action:@selector(expandToolbar) forControlEvents:UIControlEventTouchUpInside];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleBubblePan:)];
    [self.miniBubbleBtn addGestureRecognizer:pan];

    self.miniBubbleBtn.hidden = YES; // Mặc định hiển thị thanh toolbar trước
    [self.overlayWindow addSubview:self.miniBubbleBtn];
}

- (void)handleBubblePan:(UIPanGestureRecognizer *)pan {
    CGPoint trans = [pan translationInView:self.overlayWindow];
    pan.view.center = CGPointMake(pan.view.center.x + trans.x, pan.view.center.y + trans.y);
    [self keepControlInBounds:pan.view];
    [pan setTranslation:CGPointZero inView:self.overlayWindow];
}

- (void)setupToolbar {
    CGFloat barW = 44.0;
    CGFloat barH = 260.0;
    self.toolbarView = [[UIView alloc] initWithFrame:CGRectMake(16, 120, barW, barH)];
    self.toolbarView.backgroundColor = [UIColor colorWithRed:0.12 green:0.12 blue:0.15 alpha:0.92];
    self.toolbarView.layer.cornerRadius = 22.0;
    self.toolbarView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.25].CGColor;
    self.toolbarView.layer.borderWidth = 1.0;
    self.toolbarView.layer.shadowColor = [UIColor blackColor].CGColor;
    self.toolbarView.layer.shadowOpacity = 0.45;
    self.toolbarView.layer.shadowOffset = CGSizeMake(0, 3);
    self.toolbarView.layer.shadowRadius = 6;
    self.toolbarView.clipsToBounds = YES;

    // Stack dọc chứa các nút điều khiển
    UIStackView *stack = [[UIStackView alloc] initWithFrame:self.toolbarView.bounds];
    stack.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.distribution = UIStackViewDistributionFillEqually;
    stack.alignment = UIStackViewAlignmentCenter;
    [self.toolbarView addSubview:stack];

    // 1. Play / Pause
    self.playBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.playBtn setTitle:@"▶" forState:UIControlStateNormal];
    self.playBtn.titleLabel.font = [UIFont boldSystemFontOfSize:18];
    [self.playBtn setTitleColor:[UIColor colorWithRed:0.2 green:0.85 blue:0.4 alpha:1.0] forState:UIControlStateNormal];
    [self.playBtn addTarget:self action:@selector(togglePlay) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:self.playBtn];

    // 2. Add Target (+)
    UIButton *addBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.addTargetBtn = addBtn;
    [addBtn setTitle:@"+" forState:UIControlStateNormal];
    addBtn.titleLabel.font = [UIFont boldSystemFontOfSize:22];
    [addBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [addBtn addTarget:self action:@selector(addTarget) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:addBtn];

    // 3. Remove Target (-)
    UIButton *removeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.removeTargetBtn = removeBtn;
    [removeBtn setTitle:@"−" forState:UIControlStateNormal];
    removeBtn.titleLabel.font = [UIFont boldSystemFontOfSize:22];
    [removeBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [removeBtn addTarget:self action:@selector(removeTarget) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:removeBtn];

    // 4. Toggle Visibility (Eye)
    UIButton *eyeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [eyeBtn setTitle:@"👁" forState:UIControlStateNormal];
    eyeBtn.titleLabel.font = [UIFont systemFontOfSize:16];
    [eyeBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [eyeBtn addTarget:self action:@selector(toggleTargetsVisibility) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:eyeBtn];

    // 5. Settings (Gear)
    UIButton *gearBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.settingsBtn = gearBtn;
    [gearBtn setTitle:@"⚙" forState:UIControlStateNormal];
    gearBtn.titleLabel.font = [UIFont systemFontOfSize:18];
    [gearBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [gearBtn addTarget:self action:@selector(showSettingsDialog) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:gearBtn];

    // 6. Minimize (Close to bubble)
    UIButton *minBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.minimizeBtn = minBtn;
    [minBtn setTitle:@"✕" forState:UIControlStateNormal];
    minBtn.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    [minBtn setTitleColor:[UIColor colorWithWhite:0.7 alpha:1.0] forState:UIControlStateNormal];
    [minBtn addTarget:self action:@selector(minimizeToolbar) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:minBtn];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleToolbarPan:)];
    [self.toolbarView addGestureRecognizer:pan];

    [self.overlayWindow addSubview:self.toolbarView];
    [self updateToolbarControls];
}

- (void)updateToolbarControls {
    if (!self.toolbarView) return;
    self.playBtn.enabled = self.targets.count > 0;
    self.addTargetBtn.hidden = self.isPlaying || self.targetsHidden;
    self.removeTargetBtn.hidden = self.isPlaying || self.targetsHidden;
    self.settingsBtn.hidden = self.isPlaying;
    self.minimizeBtn.hidden = self.isPlaying;

    // Keep Pause and visibility available while playing, with the same button size.
    NSInteger visibleButtonCount = self.isPlaying ? 2 : (self.targetsHidden ? 4 : 6);
    self.toolbarView.bounds = CGRectMake(0, 0, 44.0, 260.0 * visibleButtonCount / 6.0);
    [self.toolbarView layoutIfNeeded];
    [self keepControlInBounds:self.toolbarView];
}

- (void)handleToolbarPan:(UIPanGestureRecognizer *)pan {
    CGPoint trans = [pan translationInView:self.overlayWindow];
    CGPoint newCenter = CGPointMake(self.toolbarView.center.x + trans.x, self.toolbarView.center.y + trans.y);

    self.toolbarView.center = newCenter;
    [self keepControlInBounds:self.toolbarView];
    [pan setTranslation:CGPointZero inView:self.overlayWindow];
}

- (void)minimizeToolbar {
    self.toolbarView.hidden = YES;
    self.miniBubbleBtn.center = self.toolbarView.center;
    self.miniBubbleBtn.hidden = NO;
    [self keepControlInBounds:self.miniBubbleBtn];
}

- (void)expandToolbar {
    self.miniBubbleBtn.hidden = YES;
    self.toolbarView.center = self.miniBubbleBtn.center;
    self.toolbarView.hidden = NO;
    [self keepControlInBounds:self.toolbarView];
}

#pragma mark - Targets Management

- (void)addTarget {
    NSInteger newIndex = self.targets.count + 1;
    CGFloat screenW = self.overlayWindow.bounds.size.width;
    CGFloat screenH = self.overlayWindow.bounds.size.height;
    CGPoint p = CGPointMake(screenW / 2.0 + (newIndex - 1) * 20.0, screenH / 2.0 + (newIndex - 1) * 30.0);
    if (screenW <= 0 || screenH <= 0) return;
    [self appendTargetAtPosition:CGPointMake(p.x / screenW, p.y / screenH) interval:self.defaultIntervalMs];
    [self updateToolbarControls];
}

- (void)appendTargetAtPosition:(CGPoint)position interval:(NSInteger)interval {
    LCTargetMarker *marker = [[LCTargetMarker alloc] initWithIndex:self.targets.count + 1 point:CGPointZero interval:interval];
    marker.displayScale = self.overlayScale > 0 ? self.overlayScale : 1.0;
    
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleMarkerTap:)];
    [marker addGestureRecognizer:tap];

    [self.targets addObject:marker];
    marker.hidden = self.targetsHidden;
    [self.overlayWindow addSubview:marker];
    marker.normalizedPosition = CGPointMake(MAX(0, MIN(1, position.x)), MAX(0, MIN(1, position.y)));
    [marker updatePositionForBounds];
}

- (void)removeTarget {
    if (self.targets.count == 0) return;
    LCTargetMarker *last = [self.targets lastObject];
    [last removeFromSuperview];
    [self.targets removeLastObject];
    [self updateToolbarControls];
}

- (void)toggleTargetsVisibility {
    self.targetsHidden = !self.targetsHidden;
    [self updateToolbarControls];
    for (LCTargetMarker *marker in self.targets) {
        marker.hidden = self.targetsHidden;
    }
}

- (void)handleMarkerTap:(UITapGestureRecognizer *)tap {
    LCTargetMarker *marker = (LCTargetMarker *)tap.view;
    if (!marker) return;

    if (self.isPlaying) [self pauseClicking];

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Điểm ngắm %ld", (long)marker.index]
                                                                   message:@"Cài đặt tốc độ click cho điểm này (mili-giây):"
                                                            preferredStyle:UIAlertControllerStyleAlert];

    [alert addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull textField) {
        textField.keyboardType = UIKeyboardTypeNumberPad;
        textField.text = [NSString stringWithFormat:@"%ld", (long)marker.intervalMs];
        textField.placeholder = @"Khoảng cách ms (vd: 200)";
    }];

    UIAlertAction *saveOne = [self inputActionForAlert:alert title:@"Lưu điểm này" style:UIAlertActionStyleDefault handler:^(NSString *text) {
        NSInteger val = text.integerValue;
        if (val >= 10) {
            marker.intervalMs = val;
        }
    }];

    UIAlertAction *saveAll = [self inputActionForAlert:alert title:@"Áp dụng tất cả" style:UIAlertActionStyleDefault handler:^(NSString *text) {
        NSInteger val = text.integerValue;
        if (val >= 10) {
            self.defaultIntervalMs = val;
            for (LCTargetMarker *m in self.targets) {
                m.intervalMs = val;
            }
        }
    }];

    UIAlertAction *cancel = [self inputActionForAlert:alert title:@"Hủy" style:UIAlertActionStyleCancel handler:nil];

    [alert addAction:saveOne];
    if (self.targets.count > 1) {
        [alert addAction:saveAll];
    }
    [alert addAction:cancel];

    [self presentOverlayAlert:alert];
}

#pragma mark - Play / Pause Control

- (void)togglePlay {
    if (self.isPlaying) {
        [self pauseClicking];
    } else {
        [self startClicking];
    }
}

- (void)startClicking {
    if (self.externalAutomationActive) return;
    if (self.inputAlert) {
        if (self.overlayWindow.rootViewController.presentedViewController == self.inputAlert) return;
        [self endInputForAlert:self.inputAlert];
    }
    if (self.targets.count == 0) return;

    self.playbackGeneration++;
    self.isPlaying = YES;
    self.currentTargetIndex = 0;
    self.completedCycles = 0;
    self.startTime = [NSDate timeIntervalSinceReferenceDate];
    for (LCTargetMarker *marker in self.targets) marker.userInteractionEnabled = NO;

    [self.playBtn setTitle:@"⏸" forState:UIControlStateNormal];
    [self.playBtn setTitleColor:[UIColor colorWithRed:1.0 green:0.25 blue:0.25 alpha:1.0] forState:UIControlStateNormal];
    [self updateToolbarControls];

    // Let UIKit finish delivering the physical Start touch before synthesizing a tap.
    NSUInteger generation = self.playbackGeneration;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.isPlaying && generation == self.playbackGeneration) [self runClickLoop];
    });
}

- (void)pauseClicking {
    self.isPlaying = NO;
    self.playbackGeneration++;

    [self.playBtn setTitle:@"▶" forState:UIControlStateNormal];
    [self.playBtn setTitleColor:[UIColor colorWithRed:0.2 green:0.85 blue:0.4 alpha:1.0] forState:UIControlStateNormal];
    [self updateToolbarControls];

    for (LCTargetMarker *m in self.targets) {
        m.userInteractionEnabled = YES;
        [m setActive:NO];
    }
}

#pragma mark - Click Loop & Touch Simulation

- (void)runClickLoop {
    if (!self.isPlaying || self.targets.count == 0) return;

    // Kiểm tra điều kiện dừng (Stop mode)
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (self.stopMode == STOP_MODE_TIMER) {
        if (now - self.startTime >= self.timerSeconds) {
            [self pauseClicking];
            return;
        }
    } else if (self.stopMode == STOP_MODE_CYCLES) {
        if (self.completedCycles >= self.targetCycles) {
            [self pauseClicking];
            return;
        }
    }

    NSInteger idx = self.currentTargetIndex % self.targets.count;
    LCTargetMarker *target = self.targets[idx];
    [self.overlayWindow layoutIfNeeded];
    [self updateOverlayLayout];
    CGPoint tapPoint = [target centerInWindow];

    // Hiệu ứng nhấp nháy marker
    [target setActive:YES];

    NSUInteger generation = self.playbackGeneration;
    [self performTapAtPoint:tapPoint generation:generation completion:^(BOOL tapped) {
        if (!self.isPlaying || generation != self.playbackGeneration) return;
        [target setActive:NO];

        if (tapped) {
            self.currentTargetIndex++;
            if (self.currentTargetIndex % self.targets.count == 0) self.completedCycles++;
        }

        if (self.stopMode == STOP_MODE_CYCLES && self.completedCycles >= self.targetCycles) {
            [self pauseClicking];
            return;
        }
        if (self.stopMode == STOP_MODE_TIMER &&
            [NSDate timeIntervalSinceReferenceDate] - self.startTime >= self.timerSeconds) {
            [self pauseClicking];
            return;
        }

        NSInteger delayMs = MAX(10, target.intervalMs);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delayMs * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            if (self.isPlaying && generation == self.playbackGeneration) {
                [self runClickLoop];
            }
        });
    }];
}

#pragma mark - Touch Synthesis Helpers

static BOOL LCIvarHasCGPointEncoding(Ivar ivar) {
    const char *encoding = ivar ? ivar_getTypeEncoding(ivar) : NULL;
    if (!encoding) return NO;
    if (strcmp(encoding, @encode(CGPoint)) == 0) return YES;
    if (strncmp(encoding, "{CGPoint=", 9) != 0) return NO;
    NSUInteger size = 0;
    @try {
        NSGetSizeAndAlignment(encoding, &size, NULL);
    } @catch (NSException *ignored) {
        return NO;
    }
    return size == sizeof(CGPoint);
}

static BOOL LCIvarHasNSIntegerEncoding(Ivar ivar) {
    const char *encoding = ivar ? ivar_getTypeEncoding(ivar) : NULL;
    if (!encoding) return NO;
    char code = encoding[0];
    if (code != 'q' && code != 'Q' && code != 'l' && code != 'L' && code != 'i' && code != 'I') return NO;
    NSUInteger size = 0;
    @try {
        NSGetSizeAndAlignment(encoding, &size, NULL);
    } @catch (NSException *ignored) {
        return NO;
    }
    return size == sizeof(NSInteger);
}

static UIView *LCFindRawTouchView(UIView *startView) {
    IMP baseBegan = [UIResponder instanceMethodForSelector:@selector(touchesBegan:withEvent:)];
    IMP baseMoved = [UIResponder instanceMethodForSelector:@selector(touchesMoved:withEvent:)];
    IMP baseEnded = [UIResponder instanceMethodForSelector:@selector(touchesEnded:withEvent:)];
    UIView *cur = startView;
    while (cur && ![cur isKindOfClass:UIWindow.class]) {
        if (![cur isKindOfClass:UIControl.class] && ![cur isKindOfClass:UIScrollView.class]) {
            BOOL hasBegan = [cur methodForSelector:@selector(touchesBegan:withEvent:)] != baseBegan;
            BOOL hasMoved = [cur methodForSelector:@selector(touchesMoved:withEvent:)] != baseMoved;
            BOOL hasEnded = [cur methodForSelector:@selector(touchesEnded:withEvent:)] != baseEnded;
            if (hasBegan && hasMoved && hasEnded) {
                return cur;
            }
        }
        cur = cur.superview;
    }
    return nil;
}

static uint32_t LCNextSyntheticTouchIdentifier(void) {
    static uint32_t nextId = 0x1000;
    nextId++;
    if (nextId == 0 || nextId > 0x7FFFFFFF) nextId = 0x1001;
    return nextId;
}

static void LCSetEventTimestamp(UIEvent *event, NSTimeInterval timestamp) {
    if (!event) return;
    SEL tsSel = NSSelectorFromString(@"_setTimestamp:");
    if ([event respondsToSelector:tsSel]) {
        void (*imp)(id, SEL, NSTimeInterval) = (void (*)(id, SEL, NSTimeInterval))[event methodForSelector:tsSel];
        if (imp) imp(event, tsSel, timestamp);
    }
}

static void LCSetTouchLocation(UITouch *touch, CGPoint pointInWindow, UIWindow *window, UIView *view) {
    NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;
    
    // 1. Set timestamp: try _setTimestamp: then setTimestamp:
    SEL setTimeSel = NSSelectorFromString(@"_setTimestamp:");
    if (![touch respondsToSelector:setTimeSel]) setTimeSel = NSSelectorFromString(@"setTimestamp:");
    if ([touch respondsToSelector:setTimeSel]) {
        void (*imp)(id, SEL, NSTimeInterval) = (void (*)(id, SEL, NSTimeInterval))[touch methodForSelector:setTimeSel];
        if (imp) imp(touch, setTimeSel, now);
    }
    
    // 2. Set tap count: try _setTapCount: then setTapCount:
    SEL setTapSel = NSSelectorFromString(@"_setTapCount:");
    if (![touch respondsToSelector:setTapSel]) setTapSel = NSSelectorFromString(@"setTapCount:");
    if ([touch respondsToSelector:setTapSel]) {
        void (*imp)(id, SEL, NSUInteger) = (void (*)(id, SEL, NSUInteger))[touch methodForSelector:setTapSel];
        if (imp) imp(touch, setTapSel, 1);
    }

    // 2b. Assign a non-zero touch identifier and mark as first touch for view so
    // UIKit gesture recognizers and game engines (Unity/Cocos2d) track drag moves reliably.
    SEL setIdSel = NSSelectorFromString(@"_setTouchIdentifier:");
    if ([touch respondsToSelector:setIdSel]) {
        void (*imp)(id, SEL, unsigned int) = (void (*)(id, SEL, unsigned int))[touch methodForSelector:setIdSel];
        if (imp) imp(touch, setIdSel, LCNextSyntheticTouchIdentifier());
    }
    SEL firstTouchSel = NSSelectorFromString(@"_setIsFirstTouchForView:");
    if ([touch respondsToSelector:firstTouchSel]) {
        void (*imp)(id, SEL, BOOL) = (void (*)(id, SEL, BOOL))[touch methodForSelector:firstTouchSel];
        if (imp) imp(touch, firstTouchSel, YES);
    }
    
    // 3. Set window: try _setWindow: then setWindow:
    BOOL setWinHandled = NO;
    SEL setWinSel = NSSelectorFromString(@"_setWindow:");
    if (![touch respondsToSelector:setWinSel]) setWinSel = NSSelectorFromString(@"setWindow:");
    if ([touch respondsToSelector:setWinSel]) {
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        [touch performSelector:setWinSel withObject:window];
        #pragma clang diagnostic pop
        setWinHandled = YES;
    }
    
    // 4. Set view: try _setView: then setView:
    BOOL setViewHandled = NO;
    SEL setViewSel = NSSelectorFromString(@"_setView:");
    if (![touch respondsToSelector:setViewSel]) setViewSel = NSSelectorFromString(@"setView:");
    if ([touch respondsToSelector:setViewSel]) {
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        [touch performSelector:setViewSel withObject:view];
        #pragma clang diagnostic pop
        setViewHandled = YES;
    }
    
    BOOL setLocHandled = NO;
    SEL setLocSel = NSSelectorFromString(@"_setLocationInWindow:resetPrevious:");
    if ([touch respondsToSelector:setLocSel]) {
        void (*imp)(id, SEL, CGPoint, BOOL) = (void (*)(id, SEL, CGPoint, BOOL))[touch methodForSelector:setLocSel];
        if (imp) {
            imp(touch, setLocSel, pointInWindow, YES);
            setLocHandled = YES;
        }
    }
    
    // Fall back to ivar writes only when the private setter is absent, verifying
    // runtime type encodings so OS layout changes cannot corrupt adjacent fields.
    Class touchCls = [touch class];
    if (!setLocHandled) {
        const char *pointIvars[] = {"_point", "_locationInWindow", "_previousPoint", "_previousLocationInWindow"};
        for (int i = 0; i < 4; i++) {
            Ivar ivar = class_getInstanceVariable(touchCls, pointIvars[i]);
            if (LCIvarHasCGPointEncoding(ivar)) {
                ptrdiff_t offset = ivar_getOffset(ivar);
                *(CGPoint *)((uint8_t *)(__bridge void *)touch + offset) = pointInWindow;
            }
        }
    }
    if (!setWinHandled) {
        Ivar winIvar = class_getInstanceVariable(touchCls, "_window");
        const char *enc = winIvar ? ivar_getTypeEncoding(winIvar) : NULL;
        if (enc && enc[0] == '@') object_setIvar(touch, winIvar, window);
    }
    if (!setViewHandled) {
        Ivar viewIvar = class_getInstanceVariable(touchCls, "_view");
        const char *enc = viewIvar ? ivar_getTypeEncoding(viewIvar) : NULL;
        if (enc && enc[0] == '@') object_setIvar(touch, viewIvar, view);
    }
}

static void LCSetTouchPhase(UITouch *touch, UITouchPhase phase) {
    SEL phaseSelector = NSSelectorFromString(@"_setPhase:");
    if (![touch respondsToSelector:phaseSelector]) phaseSelector = NSSelectorFromString(@"setPhase:");
    if ([touch respondsToSelector:phaseSelector]) {
        ((void (*)(id, SEL, UITouchPhase))[touch methodForSelector:phaseSelector])(touch, phaseSelector, phase);
    } else {
        Ivar phaseIvar = class_getInstanceVariable([touch class], "_phase");
        if (LCIvarHasNSIntegerEncoding(phaseIvar)) {
            ptrdiff_t offset = ivar_getOffset(phaseIvar);
            *(NSInteger *)((uint8_t *)(__bridge void *)touch + offset) = phase;
        }
    }
    
    SEL timestampSelector = NSSelectorFromString(@"_setTimestamp:");
    if (![touch respondsToSelector:timestampSelector]) timestampSelector = NSSelectorFromString(@"setTimestamp:");
    if ([touch respondsToSelector:timestampSelector]) {
        ((void (*)(id, SEL, NSTimeInterval))[touch methodForSelector:timestampSelector])(
            touch, timestampSelector, NSProcessInfo.processInfo.systemUptime);
    }
}

static BOOL LCEventHasActiveOtherTouches(UIEvent *event, UITouch *syntheticTouch) {
    for (UITouch *existing in [event allTouches]) {
        if (existing == syntheticTouch) continue;
        UITouchPhase phase = existing.phase;
        if (phase == UITouchPhaseBegan || phase == UITouchPhaseMoved || phase == UITouchPhaseStationary) {
            return YES;
        }
    }
    return NO;
}

static void LCRemoveTouchFromEvent(UIEvent *event, UITouch *touch) {
    if (!event || !touch) return;
    SEL removeTouchSel = NSSelectorFromString(@"_removeTouch:");
    if ([event respondsToSelector:removeTouchSel]) {
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        [event performSelector:removeTouchSel withObject:touch];
        #pragma clang diagnostic pop
        return;
    }
    if (!LCEventHasActiveOtherTouches(event, touch)) {
        SEL clearTouchesSel = NSSelectorFromString(@"_clearTouches");
        if ([event respondsToSelector:clearTouchesSel]) {
            #pragma clang diagnostic push
            #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            [event performSelector:clearTouchesSel];
            #pragma clang diagnostic pop
        }
    }
}

static UIEvent *LCPrepareTouchesEvent(UITouch *touch, BOOL isBegan) {
    UIEvent *event = nil;
    SEL touchesEventSel = NSSelectorFromString(@"_touchesEvent");
    if ([UIApplication.sharedApplication respondsToSelector:touchesEventSel]) {
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        event = [UIApplication.sharedApplication performSelector:touchesEventSel];
        #pragma clang diagnostic pop
    }
    
    if (!event) {
        Class eventClass = NSClassFromString(@"UITouchesEvent") ?: NSClassFromString(@"UIEvent");
        event = [[eventClass alloc] init];
    }

    NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;
    LCSetEventTimestamp(event, now);

    // During a drag (Moved/Stationary/Ended/Cancelled), NEVER call _clearTouches while
    // this touch is already tracked in the shared UITouchesEvent; wiping it detaches
    // gesture recognizers and resets UIKit touch-delivery state mid-gesture.
    BOOL alreadyTracked = [[event allTouches] containsObject:touch];
    if (!isBegan && alreadyTracked) {
        return event;
    }
    
    // Do not wipe active physical touches (e.g. tapping Pause or dragging UI)
    // from UIKit's shared _touchesEvent singleton.
    if (!LCEventHasActiveOtherTouches(event, touch)) {
        SEL clearTouchesSel = NSSelectorFromString(@"_clearTouches");
        if ([event respondsToSelector:clearTouchesSel]) {
            #pragma clang diagnostic push
            #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            [event performSelector:clearTouchesSel];
            #pragma clang diagnostic pop
        }
    } else if (alreadyTracked) {
        LCRemoveTouchFromEvent(event, touch);
    }
    
    SEL addTouchSel = NSSelectorFromString(@"_addTouch:forDelayedDelivery:");
    if ([event respondsToSelector:addTouchSel]) {
        void (*imp)(id, SEL, id, BOOL) = (void (*)(id, SEL, id, BOOL))[event methodForSelector:addTouchSel];
        if (imp) {
            imp(event, addTouchSel, touch, NO);
        }
    } else {
        SEL addTouchSimpleSel = NSSelectorFromString(@"_addTouch:");
        if ([event respondsToSelector:addTouchSimpleSel]) {
            #pragma clang diagnostic push
            #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            [event performSelector:addTouchSimpleSel withObject:touch];
            #pragma clang diagnostic pop
        }
    }
    
    if (![[event allTouches] containsObject:touch]) {
        [NSException raise:@"LCAutoClickerTouchError"
                    format:@"Không thể thêm thao tác chạm vào sự kiện UIKit."];
    }
    return event;
}

static UIEvent *LCCreateTouchesEventWithTouch(UITouch *touch) {
    return LCPrepareTouchesEvent(touch, touch.phase == UITouchPhaseBegan);
}

- (UIWindow *)findAppKeyWindow {
    UIWindowScene *overlayScene = self.overlayWindow.windowScene;
    if (overlayScene) return LCContentWindow(overlayScene.windows, self.overlayWindow);

    UIWindow *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] || scene.activationState != UISceneActivationStateForegroundActive) continue;
        UIWindow *window = LCContentWindow(((UIWindowScene *)scene).windows, self.overlayWindow);
        if (window.isKeyWindow) return window;
        if (!fallback) fallback = window;
    }
    return fallback ?: LCContentWindow(UIApplication.sharedApplication.windows, self.overlayWindow);
}

- (void)performTapAtPoint:(CGPoint)point generation:(NSUInteger)generation completion:(void (^)(BOOL tapped))completion {
    UIWindow *window = [self findAppKeyWindow];
    if (!window) {
        [self reportTouchFailure:@"Không tìm thấy cửa sổ game để gửi thao tác chạm."];
        return;
    }

    CGRect bounds = window.bounds;
    CGPoint windowPoint = [window convertPoint:point fromWindow:self.overlayWindow];
    [self tapInWindow:window point:windowPoint shouldCancel:^BOOL {
        return !self.isPlaying || self.playbackGeneration != generation || self.overlayWindow.hidden;
    } completion:^(NSError *error) {
        if (!self.isPlaying || self.playbackGeneration != generation) return;
        if (error && (window.hidden || !CGRectEqualToRect(window.bounds, bounds))) {
            // Keep this target pending while the game window resizes or is replaced.
            completion(NO);
            return;
        }
        if (error) {
            [self reportTouchFailure:error.localizedDescription];
            return;
        }
        completion(YES);
    }];
}

- (UIWindow *)automationTargetWindow { return [self findAppKeyWindow]; }

- (void)setExternalAutomationActive:(BOOL)active {
    if (_externalAutomationActive == active) return;
    _externalAutomationActive = active;
    if (active) {
        self.externalOverlayWasVisible = self.overlayWindow && !self.overlayWindow.hidden;
        [self pauseClicking];
        [self dismissOverlayAlert];
        self.overlayWindow.hidden = YES;
    } else if (self.externalOverlayWasVisible) {
        self.overlayWindow.hidden = NO;
        self.externalOverlayWasVisible = NO;
    }
}

- (void)tapInWindow:(UIWindow *)window point:(CGPoint)point shouldCancel:(BOOL (^)(void))shouldCancel
         completion:(void (^)(NSError *error))completion {
    NSAssert(NSThread.isMainThread, @"Synthetic input must run on the main thread");
    if(!window || window.hidden || shouldCancel() || !CGRectContainsPoint(window.bounds,point)) {
        completion([NSError errorWithDomain:@"TriPeaks" code:1 userInfo:@{NSLocalizedDescriptionKey:@"Đã dừng hoặc điểm bấm nằm ngoài game."}]); return;
    }
    UIView *view=[window hitTest:point withEvent:nil] ?: window;
    UITouch *touch=[UITouch new]; CGRect bounds=window.bounds;
    @try {
        LCSetTouchLocation(touch,point,window,view);
        LCSetTouchPhase(touch,UITouchPhaseBegan);
        [UIApplication.sharedApplication sendEvent:LCCreateTouchesEventWithTouch(touch)];
    } @catch(NSException *exception) {
        @try {
            LCSetTouchPhase(touch,UITouchPhaseCancelled);
            UIEvent *cancelEvent = LCCreateTouchesEventWithTouch(touch);
            [UIApplication.sharedApplication sendEvent:cancelEvent];
            LCRemoveTouchFromEvent(cancelEvent, touch);
        } @catch(NSException *ignored) {}
        completion([NSError errorWithDomain:@"TriPeaks" code:2 userInfo:@{NSLocalizedDescriptionKey:exception.reason ?: @"Không gửi được thao tác bấm."}]); return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,60*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        BOOL cancelled=shouldCancel() || window.hidden || !CGRectEqualToRect(window.bounds,bounds);
        NSError *error=nil;
        @try {
            LCSetTouchPhase(touch,cancelled ? UITouchPhaseCancelled : UITouchPhaseEnded);
            UIEvent *endEvent = LCCreateTouchesEventWithTouch(touch);
            [UIApplication.sharedApplication sendEvent:endEvent];
            LCRemoveTouchFromEvent(endEvent, touch);
            if(cancelled) error=[NSError errorWithDomain:@"TriPeaks" code:3 userInfo:@{NSLocalizedDescriptionKey:@"Đã hủy thao tác bấm."}];
        } @catch(NSException *exception) {
            @try {
                LCSetTouchPhase(touch,UITouchPhaseCancelled);
                UIEvent *cancelEvent = LCCreateTouchesEventWithTouch(touch);
                [UIApplication.sharedApplication sendEvent:cancelEvent];
                LCRemoveTouchFromEvent(cancelEvent, touch);
            } @catch(NSException *ignored) {}
            error=[NSError errorWithDomain:@"TriPeaks" code:4 userInfo:@{NSLocalizedDescriptionKey:exception.reason ?: @"Không kết thúc được thao tác bấm."}];
        }
        completion(error);
    });
}

- (void)dragInWindow:(UIWindow *)window from:(CGPoint)start to:(CGPoint)end
           duration:(NSTimeInterval)duration shouldCancel:(BOOL (^)(void))shouldCancel
         completion:(void (^)(NSError *error))completion {
    NSAssert(NSThread.isMainThread, @"Synthetic input must run on the main thread");
    if (!window || window.hidden || shouldCancel() || !CGRectContainsPoint(window.bounds, start) || !CGRectContainsPoint(window.bounds, end)) {
        completion([NSError errorWithDomain:@"XepGach" code:1 userInfo:@{NSLocalizedDescriptionKey:@"Điểm kéo nằm ngoài cửa sổ game."}]);
        return;
    }
    UIView *hitView = [window hitTest:start withEvent:nil] ?: window;
    UIView *rawTarget = LCFindRawTouchView(hitView);
    UIView *target = rawTarget ?: hitView;

    if (rawTarget) {
        // Game engine view (Cocos2d CCEAGLView / Unity / Metal) handles raw UIResponder touches.
        // Deliver directly via LCSyntheticTouch so public locationInView: always advances cleanly
        // and private iOS UIKit UITouchesEvent move filtering can never drop touchesMoved:.
        LCSyntheticTouch *touch = [[LCSyntheticTouch alloc] init];
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        touch.lcWindow = window;
        touch.lcView = rawTarget;
        touch.lcLocation = start;
        touch.lcPreviousLocation = start;
        touch.lcPhase = UITouchPhaseBegan;
        touch.lcTimestamp = now;
        touch.lcTapCount = 1;
        LCSetTouchLocation(touch, start, window, rawTarget);
        LCSetTouchPhase(touch, UITouchPhaseBegan);

        UIEvent *beganEvent = nil;
        @try {
            @try { beganEvent = LCPrepareTouchesEvent(touch, YES); } @catch (NSException *ignored) { beganEvent = nil; }
            [rawTarget touchesBegan:[NSSet setWithObject:touch] withEvent:beganEvent];
        } @catch (NSException *exception) {
            @try {
                touch.lcPhase = UITouchPhaseCancelled;
                touch.lcTimestamp = NSProcessInfo.processInfo.systemUptime;
                [rawTarget touchesCancelled:[NSSet setWithObject:touch] withEvent:beganEvent];
                LCRemoveTouchFromEvent(beganEvent, touch);
            } @catch (NSException *ignored) {}
            completion([NSError errorWithDomain:@"XepGach" code:2 userInfo:@{NSLocalizedDescriptionKey:exception.reason ?: @"Không gửi được thao tác kéo."}]);
            return;
        }

        CGRect originalBounds = window.bounds;
        NSTimeInterval began = NSProcessInfo.processInfo.systemUptime;
        NSTimeInterval pickupHold = 0.05;
        NSTimeInterval moveDuration = MAX(.2, duration);
        NSTimeInterval settleDuration = 0.09;
        __block BOOL arrivedAtEnd = NO;
        NSTimer *dragTimer = [NSTimer timerWithTimeInterval:1.0/60.0 repeats:YES block:^(NSTimer *timer) {
            BOOL cancelled = shouldCancel() || window.hidden || !CGRectEqualToRect(window.bounds, originalBounds);
            NSTimeInterval ts = NSProcessInfo.processInfo.systemUptime;
            NSTimeInterval elapsed = ts - began;
            if (!cancelled && elapsed < pickupHold) return;
            double rawT = MIN(1.0, MAX(0.0, (elapsed - pickupHold) / moveDuration));
            double t = 1.0 - (1.0 - rawT) * (1.0 - rawT);
            BOOL finished = elapsed >= (pickupHold + moveDuration + settleDuration);
            if (!cancelled && !finished && rawT >= 1.0 && arrivedAtEnd) return;
            CGPoint point = (rawT >= 1.0) ? end : CGPointMake(start.x+(end.x-start.x)*t, start.y+(end.y-start.y)*t);
            if (rawT >= 1.0) arrivedAtEnd = YES;
            @try {
                touch.lcPreviousLocation = touch.lcLocation;
                touch.lcLocation = point;
                touch.lcPhase = cancelled ? UITouchPhaseCancelled : (finished ? UITouchPhaseEnded : UITouchPhaseMoved);
                touch.lcTimestamp = ts;
                SEL locSel = NSSelectorFromString(@"_setLocationInWindow:resetPrevious:");
                if ([touch respondsToSelector:locSel]) {
                    ((void (*)(id, SEL, CGPoint, BOOL))[touch methodForSelector:locSel])(touch, locSel, point, NO);
                }
                LCSetTouchPhase(touch, touch.lcPhase);
                UIEvent *ev = nil;
                @try { ev = LCPrepareTouchesEvent(touch, NO); } @catch (NSException *ignored) { ev = nil; }
                NSSet<UITouch *> *set = [NSSet setWithObject:touch];
                if (cancelled) {
                    [rawTarget touchesCancelled:set withEvent:ev];
                } else if (finished) {
                    [rawTarget touchesEnded:set withEvent:ev];
                } else {
                    [rawTarget touchesMoved:set withEvent:ev];
                }
                if (cancelled || finished) {
                    LCRemoveTouchFromEvent(ev, touch);
                    [timer invalidate];
                    completion(cancelled ? [NSError errorWithDomain:@"XepGach" code:3 userInfo:@{NSLocalizedDescriptionKey:@"Đã dừng kéo hoặc cửa sổ game thay đổi."}] : nil);
                }
            } @catch (NSException *exception) {
                [timer invalidate];
                @try {
                    touch.lcPhase = UITouchPhaseCancelled;
                    touch.lcTimestamp = NSProcessInfo.processInfo.systemUptime;
                    UIEvent *cancelEvent = nil;
                    @try { cancelEvent = LCPrepareTouchesEvent(touch, NO); } @catch (NSException *ignored) { cancelEvent = nil; }
                    [rawTarget touchesCancelled:[NSSet setWithObject:touch] withEvent:cancelEvent];
                    LCRemoveTouchFromEvent(cancelEvent, touch);
                } @catch (NSException *ignored) {}
                completion([NSError errorWithDomain:@"XepGach" code:4 userInfo:@{NSLocalizedDescriptionKey:exception.reason ?: @"Kéo thất bại."}]);
            }
        }];
        [[NSRunLoop mainRunLoop] addTimer:dragTimer forMode:NSRunLoopCommonModes];
        return;
    }

    UITouch *touch = [UITouch new];
    @try {
        LCSetTouchLocation(touch, start, window, target);
        LCSetTouchPhase(touch, UITouchPhaseBegan);
        [UIApplication.sharedApplication sendEvent:LCCreateTouchesEventWithTouch(touch)];
    } @catch (NSException *exception) {
        @try {
            LCSetTouchPhase(touch, UITouchPhaseCancelled);
            UIEvent *cancelEvent = LCCreateTouchesEventWithTouch(touch);
            [UIApplication.sharedApplication sendEvent:cancelEvent];
            LCRemoveTouchFromEvent(cancelEvent, touch);
        } @catch (NSException *ignored) {}
        completion([NSError errorWithDomain:@"XepGach" code:2 userInfo:@{NSLocalizedDescriptionKey:exception.reason ?: @"Không gửi được thao tác kéo."}]);
        return;
    }
    CGRect originalBounds = window.bounds;
    NSTimeInterval began = NSProcessInfo.processInfo.systemUptime;
    // Brief pickup hold after Began so the game lifts the piece before movement begins,
    // smooth ease-out travel to destination, then brief settle hold before release.
    NSTimeInterval pickupHold = 0.05;
    NSTimeInterval moveDuration = MAX(.2, duration);
    NSTimeInterval settleDuration = 0.09;
    __block BOOL arrivedAtEnd = NO;
    NSTimer *dragTimer = [NSTimer timerWithTimeInterval:1.0/60.0 repeats:YES block:^(NSTimer *timer) {
        BOOL cancelled = shouldCancel() || window.hidden || !CGRectEqualToRect(window.bounds, originalBounds);
        NSTimeInterval elapsed = NSProcessInfo.processInfo.systemUptime - began;
        if (!cancelled && elapsed < pickupHold) {
            return;
        }
        double rawT = MIN(1.0, MAX(0.0, (elapsed - pickupHold) / moveDuration));
        // Gentle ease-out keeps initial pickup responsive and slows near target cell for clean grid snap.
        double t = 1.0 - (1.0 - rawT) * (1.0 - rawT);
        BOOL finished = elapsed >= (pickupHold + moveDuration + settleDuration);
        if (!cancelled && !finished && rawT >= 1.0 && arrivedAtEnd) {
            // Holding stationary at destination before sending UITouchPhaseEnded.
            return;
        }
        CGPoint point = (rawT >= 1.0) ? end : CGPointMake(start.x+(end.x-start.x)*t, start.y+(end.y-start.y)*t);
        if (rawT >= 1.0) arrivedAtEnd = YES;
        @try {
            SEL selector = NSSelectorFromString(@"_setLocationInWindow:resetPrevious:");
            if (![touch respondsToSelector:selector])
                [NSException raise:@"XepGachTouch" format:@"iOS không hỗ trợ cập nhật vị trí kéo."];
            ((void (*)(id, SEL, CGPoint, BOOL))[touch methodForSelector:selector])(touch,selector,point,NO);
            LCSetTouchPhase(touch, cancelled ? UITouchPhaseCancelled : (finished ? UITouchPhaseEnded : UITouchPhaseMoved));
            UIEvent *moveEvent = LCPrepareTouchesEvent(touch, NO);
            [UIApplication.sharedApplication sendEvent:moveEvent];
            if (cancelled || finished) {
                LCRemoveTouchFromEvent(moveEvent, touch);
                [timer invalidate];
                completion(cancelled ? [NSError errorWithDomain:@"XepGach" code:3 userInfo:@{NSLocalizedDescriptionKey:@"Đã dừng kéo hoặc cửa sổ game thay đổi."}] : nil);
            }
        } @catch (NSException *exception) {
            [timer invalidate];
            @try {
                LCSetTouchPhase(touch, UITouchPhaseCancelled);
                UIEvent *cancelEvent = LCCreateTouchesEventWithTouch(touch);
                [UIApplication.sharedApplication sendEvent:cancelEvent];
                LCRemoveTouchFromEvent(cancelEvent, touch);
            } @catch (NSException *ignored) {}
            completion([NSError errorWithDomain:@"XepGach" code:4 userInfo:@{NSLocalizedDescriptionKey:exception.reason ?: @"Kéo thất bại."}]);
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:dragTimer forMode:NSRunLoopCommonModes];
}

- (void)reportTouchFailure:(NSString *)reason {
    [self pauseClicking];
    NSLog(@"[AutoClicker] %@", reason);
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Auto Click không gửi được thao tác chạm"
        message:reason preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Đóng" style:UIAlertActionStyleCancel handler:nil]];
    [self presentOverlayAlert:alert];
}

#pragma mark - Saved Configuration

- (NSURL *)configurationURL {
    // HOME is set to the guest data container by LCBootstrap, including LiveProcess.
    const char *guestHome = getenv("HOME");
    NSString *home = guestHome ? [NSString stringWithUTF8String:guestHome] : NSHomeDirectory();
    return [NSURL fileURLWithPath:[home stringByAppendingPathComponent:@"Library/Application Support/iContainer/AutoClicker.plist"]];
}

- (void)showConfigurationMessage:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Cấu hình Auto Click"
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Đóng" style:UIAlertActionStyleCancel handler:nil]];
    [self presentOverlayAlert:alert];
}

- (void)saveConfiguration {
    [self.overlayWindow layoutIfNeeded];
    [self updateOverlayLayout];
    NSMutableArray *targets = [NSMutableArray array];
    for (LCTargetMarker *marker in self.targets) {
        CGPoint position = marker.normalizedPosition;
        [targets addObject:@{@"x": @(position.x), @"y": @(position.y), @"intervalMs": @(marker.intervalMs)}];
    }
    NSDictionary *config = @{
        @"version": @1, @"targets": targets,
        @"defaultIntervalMs": @(self.defaultIntervalMs), @"stopMode": @(self.stopMode),
        @"timerSeconds": @(self.timerSeconds), @"targetCycles": @(self.targetCycles),
        @"targetsHidden": @(self.targetsHidden)
    };
    NSError *error = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:config format:NSPropertyListBinaryFormat_v1_0 options:0 error:&error];
    NSURL *url = [self configurationURL];
    BOOL saved = data && [NSFileManager.defaultManager createDirectoryAtURL:url.URLByDeletingLastPathComponent
        withIntermediateDirectories:YES attributes:nil error:&error]
        && [data writeToURL:url options:NSDataWritingAtomic error:&error];
    [self showConfigurationMessage:saved ? @"Đã lưu cấu hình cho container này. Dùng ‘Tải cấu hình đã lưu’ để sử dụng lại."
        : (error.localizedDescription ?: @"Không thể lưu cấu hình.")];
}

- (void)loadConfiguration {
    NSError *error = nil;
    NSData *data = [NSData dataWithContentsOfURL:[self configurationURL] options:0 error:&error];
    if (!data) {
        [self showConfigurationMessage:error.code == NSFileReadNoSuchFileError
            ? @"Container này chưa có cấu hình đã lưu." : (error.localizedDescription ?: @"Không thể đọc cấu hình.")];
        return;
    }
    id config = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:&error];
    BOOL valid = [config isKindOfClass:NSDictionary.class];
    for (NSString *key in @[@"version", @"defaultIntervalMs", @"stopMode", @"timerSeconds", @"targetCycles", @"targetsHidden"]) {
        if (!valid || ![config[key] isKindOfClass:NSNumber.class]) {
            valid = NO;
            break;
        }
    }
    if (valid) {
        valid = [config[@"version"] integerValue] == 1 && [config[@"targets"] isKindOfClass:NSArray.class]
            && [config[@"defaultIntervalMs"] integerValue] >= 10
            && [config[@"stopMode"] integerValue] >= STOP_MODE_INFINITE && [config[@"stopMode"] integerValue] <= STOP_MODE_CYCLES
            && [config[@"timerSeconds"] integerValue] > 0 && [config[@"targetCycles"] integerValue] > 0;
    }
    if (valid) {
        for (id target in config[@"targets"]) {
            if (![target isKindOfClass:NSDictionary.class] || ![target[@"x"] isKindOfClass:NSNumber.class]
                || ![target[@"y"] isKindOfClass:NSNumber.class] || ![target[@"intervalMs"] isKindOfClass:NSNumber.class]) {
                valid = NO;
                break;
            }
            double x = [target[@"x"] doubleValue], y = [target[@"y"] doubleValue];
            if (!isfinite(x) || !isfinite(y) || x < 0 || x > 1 || y < 0 || y > 1 || [target[@"intervalMs"] integerValue] < 10) {
                valid = NO;
                break;
            }
        }
    }
    if (!valid) {
        [self showConfigurationMessage:@"Cấu hình không hợp lệ hoặc không được hỗ trợ. Các điểm hiện tại được giữ nguyên."];
        return;
    }

    [self pauseClicking];
    for (LCTargetMarker *marker in self.targets) [marker removeFromSuperview];
    [self.targets removeAllObjects];
    self.defaultIntervalMs = [config[@"defaultIntervalMs"] integerValue];
    self.stopMode = [config[@"stopMode"] integerValue];
    self.timerSeconds = [config[@"timerSeconds"] integerValue];
    self.targetCycles = [config[@"targetCycles"] integerValue];
    self.targetsHidden = [config[@"targetsHidden"] boolValue];
    for (NSDictionary *target in config[@"targets"]) {
        [self appendTargetAtPosition:CGPointMake([target[@"x"] doubleValue], [target[@"y"] doubleValue])
                           interval:[target[@"intervalMs"] integerValue]];
    }
    [self updateToolbarControls];
    [self showConfigurationMessage:@"Đã tải cấu hình. Bấm Start để chạy."];
}

#pragma mark - Settings Dialog

- (void)presentOverlayAlert:(UIAlertController *)alert {
    LCPassthroughWindow *overlay = self.overlayWindow;
    UIViewController *presenter = overlay.rootViewController;
    if (!overlay || overlay.hidden || self.externalAutomationActive || !presenter.viewIfLoaded.window) return;

    UIViewController *shown = presenter.presentedViewController;
    if (shown) {
        NSUInteger generation = self.overlayAlertGeneration;
        void (^showNext)(void) = ^{
            if (self.overlayAlertGeneration == generation) [self presentOverlayAlert:alert];
        };
        if (shown.isBeingDismissed &&
            [shown.transitionCoordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
                dispatch_async(dispatch_get_main_queue(), showNext);
            }]) return;
        [self endInputForAlert:self.inputAlert];
        [presenter dismissViewControllerAnimated:YES completion:showNext];
        return;
    }

    [self endInputForAlert:self.inputAlert];
    UITextField *input = alert.textFields.firstObject;
    if (input) {
        self.windowBeforeInput = [self findAppKeyWindow];
        self.inputAlert = alert;
        overlay.allowsTextInput = YES;
        [overlay makeKeyWindow];
    }
    // UIKit owns the presentation delegate for alerts. Restore focus from
    // the alert actions and from our explicit dismissal paths.
    [presenter presentViewController:alert animated:YES completion:^{
        if (self.inputAlert == alert && !overlay.hidden && input.window == overlay) {
            if (!overlay.isKeyWindow) [overlay makeKeyWindow];
            [input becomeFirstResponder];
        }
    }];
}

- (void)endInputForAlert:(UIAlertController *)alert {
    if (!alert || alert != self.inputAlert) return;
    LCPassthroughWindow *overlay = self.overlayWindow;
    BOOL restoreKeyWindow = overlay.isKeyWindow;
    [alert.viewIfLoaded endEditing:YES];
    UIWindow *window = self.windowBeforeInput;
    self.inputAlert = nil;
    self.windowBeforeInput = nil;
    overlay.allowsTextInput = NO;
    if (!restoreKeyWindow) return;
    if (!window || window.hidden || window.windowScene != overlay.windowScene) window = [self findAppKeyWindow];
    if (window && window.canBecomeKeyWindow) {
        if (!window.isKeyWindow) [window makeKeyWindow];
    } else if (overlay.isKeyWindow) {
        [overlay resignKeyWindow];
    }
}

- (void)dismissOverlayAlert {
    self.overlayAlertGeneration++;
    [self endInputForAlert:self.inputAlert];
    UIViewController *presenter = self.overlayWindow.rootViewController;
    if (presenter.presentedViewController) [presenter dismissViewControllerAnimated:NO completion:nil];
}

- (UIAlertAction *)inputActionForAlert:(UIAlertController *)alert title:(NSString *)title
    style:(UIAlertActionStyle)style handler:(void (^)(NSString *text))handler {
    __weak UIAlertController *weakAlert = alert;
    return [UIAlertAction actionWithTitle:title style:style handler:^(UIAlertAction *action) {
        UIAlertController *current = weakAlert;
        if (!current || current != self.inputAlert) return;
        NSString *text = current.textFields.firstObject.text ?: @"";
        [self endInputForAlert:current];
        if (handler) handler(text);
    }];
}

- (void)showSettingsDialog {
    if (self.isPlaying) [self pauseClicking];

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Cài đặt Auto Clicker"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

    [alert addAction:[UIAlertAction actionWithTitle:@"⚡ Visual Macro (Ảnh mẫu / OCR / Kịch bản)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self minimizeToolbar];
        [LCMacroEngine.shared show];
    }]];

    [alert addAction:[UIAlertAction actionWithTitle:@"Lưu cấu hình" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self saveConfiguration];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Tải cấu hình đã lưu" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self loadConfiguration];
    }]];

    // Chỉnh tốc độ mặc định
    [alert addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"⏱ Tốc độ click: %ld ms", (long)self.defaultIntervalMs]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        [self promptDefaultInterval];
    }]];

    // Chế độ dừng
    NSString *stopModeTitle = @"🛑 Chế độ dừng: Vô hạn (Bấm thủ công)";
    if (self.stopMode == STOP_MODE_TIMER) {
        stopModeTitle = [NSString stringWithFormat:@"🛑 Chế độ dừng: Hẹn giờ (%ld giây)", (long)self.timerSeconds];
    } else if (self.stopMode == STOP_MODE_CYCLES) {
        stopModeTitle = [NSString stringWithFormat:@"🛑 Chế độ dừng: Sau %ld vòng", (long)self.targetCycles];
    }

    [alert addAction:[UIAlertAction actionWithTitle:stopModeTitle
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        [self promptStopMode];
    }]];

    [alert addAction:[UIAlertAction actionWithTitle:@"Đóng" style:UIAlertActionStyleCancel handler:nil]];

    // Hỗ trợ iPad popover
    if (alert.popoverPresentationController) {
        alert.popoverPresentationController.sourceView = self.toolbarView;
        alert.popoverPresentationController.sourceRect = self.toolbarView.bounds;
    }

    [self presentOverlayAlert:alert];
}

- (void)promptDefaultInterval {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Khoảng cách Click (ms)"
                                                                   message:@"Đặt tốc độ mặc định cho các điểm click:"
                                                            preferredStyle:UIAlertControllerStyleAlert];

    [alert addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull textField) {
        textField.keyboardType = UIKeyboardTypeNumberPad;
        textField.text = [NSString stringWithFormat:@"%ld", (long)self.defaultIntervalMs];
    }];

    [alert addAction:[self inputActionForAlert:alert title:@"Lưu" style:UIAlertActionStyleDefault handler:^(NSString *text) {
        NSInteger val = text.integerValue;
        if (val >= 10) {
            self.defaultIntervalMs = val;
            for (LCTargetMarker *m in self.targets) {
                m.intervalMs = val;
            }
        }
    }]];
    [alert addAction:[self inputActionForAlert:alert title:@"Hủy" style:UIAlertActionStyleCancel handler:nil]];

    [self presentOverlayAlert:alert];
}

- (void)promptStopMode {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Điều kiện Dừng"
                                                                   message:@"Chọn điều kiện tự động dừng click:"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

    [alert addAction:[UIAlertAction actionWithTitle:@"1. Vô hạn (Chạy đến khi bấm dừng)" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        self.stopMode = STOP_MODE_INFINITE;
    }]];

    [alert addAction:[UIAlertAction actionWithTitle:@"2. Hẹn giờ (ví dụ: 5 phút)" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        [self promptTimerValue];
    }]];

    [alert addAction:[UIAlertAction actionWithTitle:@"3. Số vòng lặp chu kỳ (ví dụ: 50 vòng)" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        [self promptCyclesValue];
    }]];

    [alert addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:nil]];

    if (alert.popoverPresentationController) {
        alert.popoverPresentationController.sourceView = self.toolbarView;
        alert.popoverPresentationController.sourceRect = self.toolbarView.bounds;
    }

    [self presentOverlayAlert:alert];
}

- (void)promptTimerValue {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Thời gian chạy (giây)"
                                                                   message:@"Nhập số giây muốn tự động dừng (vd: 300 = 5 phút):"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull textField) {
        textField.keyboardType = UIKeyboardTypeNumberPad;
        textField.text = [NSString stringWithFormat:@"%ld", (long)self.timerSeconds];
    }];
    [alert addAction:[self inputActionForAlert:alert title:@"Lưu" style:UIAlertActionStyleDefault handler:^(NSString *text) {
        NSInteger val = text.integerValue;
        if (val > 0) {
            self.timerSeconds = val;
            self.stopMode = STOP_MODE_TIMER;
        }
    }]];
    [alert addAction:[self inputActionForAlert:alert title:@"Hủy" style:UIAlertActionStyleCancel handler:nil]];
    [self presentOverlayAlert:alert];
}

- (void)promptCyclesValue {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Số vòng lặp (chu kỳ)"
                                                                   message:@"Nhập số vòng muốn chạy qua tất cả điểm ngắm:"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull textField) {
        textField.keyboardType = UIKeyboardTypeNumberPad;
        textField.text = [NSString stringWithFormat:@"%ld", (long)self.targetCycles];
    }];
    [alert addAction:[self inputActionForAlert:alert title:@"Lưu" style:UIAlertActionStyleDefault handler:^(NSString *text) {
        NSInteger val = text.integerValue;
        if (val > 0) {
            self.targetCycles = val;
            self.stopMode = STOP_MODE_CYCLES;
        }
    }]];
    [alert addAction:[self inputActionForAlert:alert title:@"Hủy" style:UIAlertActionStyleCancel handler:nil]];
    [self presentOverlayAlert:alert];
}

@end
