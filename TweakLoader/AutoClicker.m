//
//  AutoClicker.m
//  TweakLoader
//
//  Created on 2026/11/17.
//

#import "AutoClicker.h"
#import <objc/runtime.h>

#define STOP_MODE_INFINITE 0
#define STOP_MODE_TIMER 1
#define STOP_MODE_CYCLES 2

#pragma mark - Passthrough Window

@interface LCPassthroughWindow : UIWindow
@end

@implementation LCPassthroughWindow

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hitView = [super hitTest:point withEvent:event];
    if (hitView == self || hitView == self.rootViewController.view) {
        return nil; // Cho phép chạm xuyên qua lớp overlay vào game/app bên dưới
    }
    return hitView;
}

@end

#pragma mark - Target Marker

@interface LCTargetMarker : UIView
@property (nonatomic, assign) NSInteger index;
@property (nonatomic, assign) NSInteger intervalMs;
@property (nonatomic, strong) UILabel *label;
- (instancetype)initWithIndex:(NSInteger)index point:(CGPoint)point interval:(NSInteger)interval;
- (void)setActive:(BOOL)active;
- (CGPoint)centerInWindow;
@end

@implementation LCTargetMarker

- (instancetype)initWithIndex:(NSInteger)index point:(CGPoint)point interval:(NSInteger)interval {
    CGFloat size = 36.0;
    self = [super initWithFrame:CGRectMake(point.x - size / 2.0, point.y - size / 2.0, size, size)];
    if (self) {
        _index = index;
        _intervalMs = interval;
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
    CGFloat halfW = self.bounds.size.width / 2.0;
    CGFloat halfH = self.bounds.size.height / 2.0;
    newCenter.x = MAX(halfW, MIN(bounds.size.width - halfW, newCenter.x));
    newCenter.y = MAX(halfH + 20, MIN(bounds.size.height - halfH - 20, newCenter.y));

    self.center = newCenter;
    [pan setTranslation:CGPointZero inView:superview];
}

- (void)setActive:(BOOL)active {
    if (active) {
        self.backgroundColor = [UIColor colorWithRed:1.0 green:0.23 blue:0.19 alpha:0.9]; // Đỏ khi đang click
        self.transform = CGAffineTransformMakeScale(1.15, 1.15);
    } else {
        self.backgroundColor = [UIColor colorWithRed:0.0 green:0.48 blue:1.0 alpha:0.85]; // Xanh khi nghỉ
        self.transform = CGAffineTransformIdentity;
    }
}

- (CGPoint)centerInWindow {
    return self.center;
}

@end

#pragma mark - LCAutoClicker Implementation

@interface LCAutoClicker ()

@property (nonatomic, strong) LCPassthroughWindow *overlayWindow;
@property (nonatomic, strong) UIView *toolbarView;
@property (nonatomic, strong) UIButton *playBtn;
@property (nonatomic, strong) UIButton *miniBubbleBtn;
@property (nonatomic, strong) NSMutableArray<LCTargetMarker *> *targets;

@property (nonatomic, assign) BOOL isPlaying;
@property (nonatomic, assign) BOOL targetsHidden;
@property (nonatomic, assign) NSInteger currentTargetIndex;
@property (nonatomic, assign) NSInteger completedCycles;
@property (nonatomic, assign) NSTimeInterval startTime;

// Settings
@property (nonatomic, assign) NSInteger defaultIntervalMs;
@property (nonatomic, assign) NSInteger stopMode;
@property (nonatomic, assign) NSInteger timerSeconds;
@property (nonatomic, assign) NSInteger targetCycles;

@property (nonatomic, assign) BOOL isScheduled;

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
    if (self.overlayWindow) {
        self.overlayWindow.hidden = NO;
        return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        UIScreen *screen = [UIScreen mainScreen];
        UIWindowScene *activeScene = nil;
        if (@available(iOS 13.0, *)) {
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
        self.overlayWindow.rootViewController = [UIViewController new];
        self.overlayWindow.rootViewController.view.backgroundColor = [UIColor clearColor];
        [self.overlayWindow makeKeyAndVisible];

        [self setupMiniBubble];
        [self setupToolbar];

        // Khởi tạo điểm ngắm đầu tiên
        if (self.targets.count == 0) {
            [self addTarget];
        }
    });
}

- (void)hideAutoClicker {
    [self pauseClicking];
    self.overlayWindow.hidden = YES;
}

#pragma mark - Setup Toolbar & Floating Bubble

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
    [addBtn setTitle:@"+" forState:UIControlStateNormal];
    addBtn.titleLabel.font = [UIFont boldSystemFontOfSize:22];
    [addBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [addBtn addTarget:self action:@selector(addTarget) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:addBtn];

    // 3. Remove Target (-)
    UIButton *removeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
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
    [gearBtn setTitle:@"⚙" forState:UIControlStateNormal];
    gearBtn.titleLabel.font = [UIFont systemFontOfSize:18];
    [gearBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [gearBtn addTarget:self action:@selector(showSettingsDialog) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:gearBtn];

    // 6. Minimize (Close to bubble)
    UIButton *minBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [minBtn setTitle:@"✕" forState:UIControlStateNormal];
    minBtn.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    [minBtn setTitleColor:[UIColor colorWithWhite:0.7 alpha:1.0] forState:UIControlStateNormal];
    [minBtn addTarget:self action:@selector(minimizeToolbar) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:minBtn];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleToolbarPan:)];
    [self.toolbarView addGestureRecognizer:pan];

    [self.overlayWindow addSubview:self.toolbarView];
}

- (void)handleToolbarPan:(UIPanGestureRecognizer *)pan {
    CGPoint trans = [pan translationInView:self.overlayWindow];
    CGPoint newCenter = CGPointMake(self.toolbarView.center.x + trans.x, self.toolbarView.center.y + trans.y);

    CGRect bounds = self.overlayWindow.bounds;
    CGFloat halfW = self.toolbarView.bounds.size.width / 2.0;
    CGFloat halfH = self.toolbarView.bounds.size.height / 2.0;
    newCenter.x = MAX(halfW, MIN(bounds.size.width - halfW, newCenter.x));
    newCenter.y = MAX(halfH + 30, MIN(bounds.size.height - halfH - 30, newCenter.y));

    self.toolbarView.center = newCenter;
    [pan setTranslation:CGPointZero inView:self.overlayWindow];
}

- (void)minimizeToolbar {
    self.toolbarView.hidden = YES;
    self.miniBubbleBtn.center = self.toolbarView.center;
    self.miniBubbleBtn.hidden = NO;
}

- (void)expandToolbar {
    self.miniBubbleBtn.hidden = YES;
    self.toolbarView.center = self.miniBubbleBtn.center;
    self.toolbarView.hidden = NO;
}

#pragma mark - Targets Management

- (void)addTarget {
    NSInteger newIndex = self.targets.count + 1;
    CGFloat screenW = self.overlayWindow.bounds.size.width;
    CGFloat screenH = self.overlayWindow.bounds.size.height;
    CGPoint p = CGPointMake(screenW / 2.0 + (newIndex - 1) * 20.0, screenH / 2.0 + (newIndex - 1) * 30.0);

    LCTargetMarker *marker = [[LCTargetMarker alloc] initWithIndex:newIndex point:p interval:self.defaultIntervalMs];
    
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleMarkerTap:)];
    [marker addGestureRecognizer:tap];

    [self.targets addObject:marker];
    marker.hidden = self.targetsHidden;
    [self.overlayWindow addSubview:marker];
}

- (void)removeTarget {
    if (self.targets.count <= 1) return;
    LCTargetMarker *last = [self.targets lastObject];
    [last removeFromSuperview];
    [self.targets removeLastObject];
}

- (void)toggleTargetsVisibility {
    self.targetsHidden = !self.targetsHidden;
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

    UIAlertAction *saveOne = [UIAlertAction actionWithTitle:@"Lưu điểm này" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        NSInteger val = [alert.textFields.firstObject.text integerValue];
        if (val >= 10) {
            marker.intervalMs = val;
        }
    }];

    UIAlertAction *saveAll = [UIAlertAction actionWithTitle:@"Áp dụng tất cả" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        NSInteger val = [alert.textFields.firstObject.text integerValue];
        if (val >= 10) {
            self.defaultIntervalMs = val;
            for (LCTargetMarker *m in self.targets) {
                m.intervalMs = val;
            }
        }
    }];

    UIAlertAction *cancel = [UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:nil];

    [alert addAction:saveOne];
    if (self.targets.count > 1) {
        [alert addAction:saveAll];
    }
    [alert addAction:cancel];

    [self.overlayWindow.rootViewController presentViewController:alert animated:YES completion:nil];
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
    if (self.targets.count == 0) return;

    self.isPlaying = YES;
    self.currentTargetIndex = 0;
    self.completedCycles = 0;
    self.startTime = [NSDate timeIntervalSinceReferenceDate];

    [self.playBtn setTitle:@"⏸" forState:UIControlStateNormal];
    [self.playBtn setTitleColor:[UIColor colorWithRed:1.0 green:0.25 blue:0.25 alpha:1.0] forState:UIControlStateNormal];

    [self runClickLoop];
}

- (void)pauseClicking {
    self.isPlaying = NO;
    self.isScheduled = NO;

    [self.playBtn setTitle:@"▶" forState:UIControlStateNormal];
    [self.playBtn setTitleColor:[UIColor colorWithRed:0.2 green:0.85 blue:0.4 alpha:1.0] forState:UIControlStateNormal];

    for (LCTargetMarker *m in self.targets) {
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
    CGPoint tapPoint = [target centerInWindow];

    // Hiệu ứng nhấp nháy marker
    [target setActive:YES];

    [self performTapAtPoint:tapPoint completion:^{
        [target setActive:NO];
        if (!self.isPlaying) return;

        self.currentTargetIndex++;
        if (self.currentTargetIndex % self.targets.count == 0) {
            self.completedCycles++;
        }

        NSInteger delayMs = MAX(20, target.intervalMs);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delayMs * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            [self runClickLoop];
        });
    }];
}

- (UIWindow *)findAppKeyWindow {
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w != self.overlayWindow && !w.hidden && w.alpha > 0.01) {
            return w;
        }
    }
    return UIApplication.sharedApplication.keyWindow;
}

- (void)performTapAtPoint:(CGPoint)point completion:(void(^)(void))completion {
    UIWindow *keyWindow = [self findAppKeyWindow];
    if (!keyWindow) {
        if (completion) completion();
        return;
    }

    UIView *targetView = [keyWindow hitTest:point withEvent:nil];
    if (!targetView) {
        targetView = keyWindow;
    }

    // 1. Nếu là UIControl thông thường (UIButton, UISwitch, v.v.)
    if ([targetView isKindOfClass:[UIControl class]]) {
        [(UIControl *)targetView sendActionsForControlEvents:UIControlEventTouchUpInside];
    }

    // 2. Gửi sự kiện cảm ứng (touchesBegan & touchesEnded) cho Game Engine (Unity, Metal, Unreal, Web)
    UITouch *touch = [[NSClassFromString(@"UITouch") alloc] init];
    @try {
        [touch setValue:@(point.x) forKey:@"_locationInWindow.x"];
        [touch setValue:@(point.y) forKey:@"_locationInWindow.y"];
        [touch setValue:@(1) forKey:@"_tapCount"];
        [touch setValue:@(0) forKey:@"_phase"]; // UITouchPhaseBegan
        [touch setValue:keyWindow forKey:@"_window"];
        [touch setValue:targetView forKey:@"_view"];
    } @catch (NSException *e) {}

    UIEvent *event = [[NSClassFromString(@"UIEvent") alloc] init];

    if ([targetView respondsToSelector:@selector(touchesBegan:withEvent:)]) {
        [targetView touchesBegan:[NSSet setWithObject:touch] withEvent:event];
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        @try {
            [touch setValue:@(3) forKey:@"_phase"]; // UITouchPhaseEnded
        } @catch (NSException *e) {}

        if ([targetView respondsToSelector:@selector(touchesEnded:withEvent:)]) {
            [targetView touchesEnded:[NSSet setWithObject:touch] withEvent:event];
        }
        if (completion) {
            completion();
        }
    });
}

#pragma mark - Settings Dialog

- (void)showSettingsDialog {
    if (self.isPlaying) [self pauseClicking];

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Cài đặt Auto Clicker"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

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

    [self.overlayWindow.rootViewController presentViewController:alert animated:YES completion:nil];
}

- (void)promptDefaultInterval {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Khoảng cách Click (ms)"
                                                                   message:@"Đặt tốc độ mặc định cho các điểm click:"
                                                            preferredStyle:UIAlertControllerStyleAlert];

    [alert addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull textField) {
        textField.keyboardType = UIKeyboardTypeNumberPad;
        textField.text = [NSString stringWithFormat:@"%ld", (long)self.defaultIntervalMs];
    }];

    [alert addAction:[UIAlertAction actionWithTitle:@"Lưu" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        NSInteger val = [alert.textFields.firstObject.text integerValue];
        if (val >= 10) {
            self.defaultIntervalMs = val;
            for (LCTargetMarker *m in self.targets) {
                m.intervalMs = val;
            }
        }
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:nil]];

    [self.overlayWindow.rootViewController presentViewController:alert animated:YES completion:nil];
}

- (void)promptStopMode {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Điều kiện Dừng"
                                                                   message:@"Chọn điều kiện tự động dừng click:"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

    [alert addAction:[UIAlertAction actionWithTitle:@"1. Vô hạn (Chạy đến khi bấm dừng)" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        self.stopMode = STOP_MODE_INFINITE;
    }]];

    [alert addAction:[UIAlertAction actionWithTitle:@"2. Hẹn giờ (ví dụ: 5 phút)" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        self.stopMode = STOP_MODE_TIMER;
        [self promptTimerValue];
    }]];

    [alert addAction:[UIAlertAction actionWithTitle:@"3. Số vòng lặp chu kỳ (ví dụ: 50 vòng)" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        self.stopMode = STOP_MODE_CYCLES;
        [self promptCyclesValue];
    }]];

    [alert addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:nil]];

    if (alert.popoverPresentationController) {
        alert.popoverPresentationController.sourceView = self.toolbarView;
        alert.popoverPresentationController.sourceRect = self.toolbarView.bounds;
    }

    [self.overlayWindow.rootViewController presentViewController:alert animated:YES completion:nil];
}

- (void)promptTimerValue {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Thời gian chạy (giây)"
                                                                   message:@"Nhập số giây muốn tự động dừng (vd: 300 = 5 phút):"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull textField) {
        textField.keyboardType = UIKeyboardTypeNumberPad;
        textField.text = [NSString stringWithFormat:@"%ld", (long)self.timerSeconds];
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Lưu" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        NSInteger val = [alert.textFields.firstObject.text integerValue];
        if (val > 0) self.timerSeconds = val;
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:nil]];
    [self.overlayWindow.rootViewController presentViewController:alert animated:YES completion:nil];
}

- (void)promptCyclesValue {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Số vòng lặp (chu kỳ)"
                                                                   message:@"Nhập số vòng muốn chạy qua tất cả điểm ngắm:"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull textField) {
        textField.keyboardType = UIKeyboardTypeNumberPad;
        textField.text = [NSString stringWithFormat:@"%ld", (long)self.targetCycles];
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Lưu" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        NSInteger val = [alert.textFields.firstObject.text integerValue];
        if (val > 0) self.targetCycles = val;
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:nil]];
    [self.overlayWindow.rootViewController presentViewController:alert animated:YES completion:nil];
}

@end
