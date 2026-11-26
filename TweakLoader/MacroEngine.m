#import "MacroEngine.h"
#import "MacroCore.h"
#import "AutoClicker.h"
#import <math.h>

#pragma mark - Passthrough Overlay Window

@interface LCMacroOverlayController : UIViewController
@property (nonatomic, copy, nullable) void (^onLayout)(void);
@end

@implementation LCMacroOverlayController
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (self.onLayout) self.onLayout();
}
- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAll; }
@end

@interface LCMacroOverlayWindow : UIWindow
@property (nonatomic, assign) BOOL allowsTextInput;
@end

@implementation LCMacroOverlayWindow
- (BOOL)canBecomeKeyWindow { return self.allowsTextInput; }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit == self || hit == self.rootViewController.view) return nil;
    return hit;
}
@end

#pragma mark - Interactive Visual Picker (Point / Swipe / Box)

typedef NS_ENUM(NSInteger, LCMacroPickerMode) {
    LCMacroPickerPoint = 0,
    LCMacroPickerSwipe = 1,
    LCMacroPickerBox = 2
};

@interface LCMacroVisualPickerView : UIView
@property (nonatomic, assign) LCMacroPickerMode mode;
@property (nonatomic, strong) LCMacroFrame *frameData;
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) CAShapeLayer *shapeLayer;
@property (nonatomic, strong) UILabel *instructionLabel;
@property (nonatomic, strong) UIButton *confirmBtn;
@property (nonatomic, strong) UIButton *fullScreenBtn;
@property (nonatomic, assign) BOOL allowFullScreen;
@property (nonatomic, assign) BOOL hasSelection;
@property (nonatomic, assign) CGPoint pointA;
@property (nonatomic, assign) CGPoint pointB;
@property (nonatomic, assign) BOOL hasPointA;
@property (nonatomic, assign) CGRect normalizedBox;
@property (nonatomic, copy) void (^onComplete)(BOOL confirmed, CGPoint pA, CGPoint pB, CGRect box);
@end

@implementation LCMacroVisualPickerView

- (instancetype)initWithFrame:(CGRect)frame
                    frameData:(LCMacroFrame *)frameData
                         mode:(LCMacroPickerMode)mode
                        title:(NSString *)title
              allowFullScreen:(BOOL)allowFullScreen {
    self = [super initWithFrame:frame];
    if (self) {
        _mode = mode;
        _frameData = frameData;
        _allowFullScreen = allowFullScreen;
        self.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.95];
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

        _imageView = [[UIImageView alloc] initWithImage:frameData.image];
        _imageView.contentMode = UIViewContentModeScaleAspectFit;
        _imageView.userInteractionEnabled = YES;
        [self addSubview:_imageView];

        _shapeLayer = [CAShapeLayer layer];
        _shapeLayer.strokeColor = [UIColor colorWithRed:0.15 green:0.92 blue:0.45 alpha:1.0].CGColor;
        _shapeLayer.fillColor = [UIColor colorWithRed:0.15 green:0.92 blue:0.45 alpha:0.18].CGColor;
        _shapeLayer.lineWidth = 2.5;
        [_imageView.layer addSublayer:_shapeLayer];

        UIView *topBar = [[UIView alloc] initWithFrame:CGRectZero];
        topBar.tag = 101;
        topBar.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.92];
        [self addSubview:topBar];

        _instructionLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _instructionLabel.textColor = UIColor.whiteColor;
        _instructionLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        _instructionLabel.numberOfLines = 2;
        _instructionLabel.textAlignment = NSTextAlignmentCenter;
        _instructionLabel.text = title;
        [topBar addSubview:_instructionLabel];

        UIView *bottomBar = [[UIView alloc] initWithFrame:CGRectZero];
        bottomBar.tag = 102;
        bottomBar.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.94];
        [self addSubview:bottomBar];

        UIButton *cancelBtn = [self makeBarButton:@"Hủy" color:UIColor.systemGrayColor action:@selector(handleCancel)];
        cancelBtn.tag = 201;
        [bottomBar addSubview:cancelBtn];

        if (allowFullScreen) {
            _fullScreenBtn = [self makeBarButton:@"Toàn màn hình" color:UIColor.systemOrangeColor action:@selector(handleFullScreen)];
            [bottomBar addSubview:_fullScreenBtn];
        }

        _confirmBtn = [self makeBarButton:@"Xác nhận" color:UIColor.systemGreenColor action:@selector(handleConfirm)];
        _confirmBtn.enabled = NO;
        _confirmBtn.alpha = 0.45;
        [bottomBar addSubview:_confirmBtn];

        if (mode == LCMacroPickerBox) {
            UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleBoxPan:)];
            [_imageView addGestureRecognizer:pan];
        } else {
            UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handlePointTap:)];
            [_imageView addGestureRecognizer:tap];
        }
    }
    return self;
}

- (UIButton *)makeBarButton:(NSString *)title color:(UIColor *)color action:(SEL)action {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    [btn setTitle:title forState:UIControlStateNormal];
    [btn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    btn.backgroundColor = color;
    btn.layer.cornerRadius = 8.0;
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    UIEdgeInsets safe = self.safeAreaInsets;
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat topH = safe.top + 48.0;
    CGFloat botH = safe.bottom + 58.0;

    UIView *topBar = [self viewWithTag:101];
    topBar.frame = CGRectMake(0, 0, w, topH);
    self.instructionLabel.frame = CGRectMake(12, safe.top + 4, w - 24, 40);

    UIView *bottomBar = [self viewWithTag:102];
    bottomBar.frame = CGRectMake(0, h - botH, w, botH);
    UIView *cancelBtn = [bottomBar viewWithTag:201];
    CGFloat pad = 12.0;
    CGFloat btnY = 10.0;
    CGFloat btnH = 38.0;
    if (self.allowFullScreen && self.fullScreenBtn) {
        CGFloat bw = (w - pad * 4) / 3.0;
        cancelBtn.frame = CGRectMake(pad, btnY, bw, btnH);
        self.fullScreenBtn.frame = CGRectMake(pad * 2 + bw, btnY, bw, btnH);
        self.confirmBtn.frame = CGRectMake(pad * 3 + bw * 2, btnY, bw, btnH);
    } else {
        CGFloat bw = (w - pad * 3) / 2.0;
        cancelBtn.frame = CGRectMake(pad, btnY, bw, btnH);
        self.confirmBtn.frame = CGRectMake(pad * 2 + bw, btnY, bw, btnH);
    }

    self.imageView.frame = CGRectMake(0, topH, w, MAX(40.0, h - topH - botH));
    self.shapeLayer.frame = self.imageView.bounds;
    [self redrawOverlay];
}

- (CGRect)imageDisplayRect {
    CGSize imgSz = self.frameData.image.size;
    CGSize viewSz = self.imageView.bounds.size;
    if (imgSz.width <= 0 || imgSz.height <= 0 || viewSz.width <= 0 || viewSz.height <= 0) return CGRectZero;
    CGFloat scale = MIN(viewSz.width / imgSz.width, viewSz.height / imgSz.height);
    CGFloat dw = imgSz.width * scale;
    CGFloat dh = imgSz.height * scale;
    return CGRectMake((viewSz.width - dw) * 0.5, (viewSz.height - dh) * 0.5, dw, dh);
}

- (BOOL)normalizedPointFromViewPoint:(CGPoint)pt outPoint:(CGPoint *)outPt {
    CGRect imgRect = [self imageDisplayRect];
    if (CGRectIsEmpty(imgRect)) return NO;
    CGFloat nx = (pt.x - imgRect.origin.x) / imgRect.size.width;
    CGFloat ny = (pt.y - imgRect.origin.y) / imgRect.size.height;
    nx = MAX(0.0, MIN(1.0, nx));
    ny = MAX(0.0, MIN(1.0, ny));
    if (outPt) *outPt = CGPointMake(nx, ny);
    return YES;
}

- (CGPoint)viewPointFromNormalized:(CGPoint)norm {
    CGRect imgRect = [self imageDisplayRect];
    return CGPointMake(imgRect.origin.x + norm.x * imgRect.size.width,
                       imgRect.origin.y + norm.y * imgRect.size.height);
}

- (void)handlePointTap:(UITapGestureRecognizer *)tap {
    CGPoint loc = [tap locationInView:self.imageView];
    CGPoint norm = CGPointZero;
    if (![self normalizedPointFromViewPoint:loc outPoint:&norm]) return;

    if (self.mode == LCMacroPickerPoint) {
        self.pointA = norm;
        self.hasSelection = YES;
        self.instructionLabel.text = [NSString stringWithFormat:@"Điểm chọn: (%.1f%%, %.1f%%)", norm.x * 100.0, norm.y * 100.0];
    } else if (self.mode == LCMacroPickerSwipe) {
        if (!self.hasPointA || self.hasSelection) {
            self.pointA = norm;
            self.hasPointA = YES;
            self.hasSelection = NO;
            self.instructionLabel.text = [NSString stringWithFormat:@"Điểm đầu (%.0f%%, %.0f%%) · Chạm điểm kết thúc", norm.x * 100.0, norm.y * 100.0];
        } else {
            self.pointB = norm;
            self.hasSelection = YES;
            self.instructionLabel.text = [NSString stringWithFormat:@"Vuốt (%.0f%%,%.0f%%) → (%.0f%%,%.0f%%)",
                                          self.pointA.x * 100.0, self.pointA.y * 100.0,
                                          self.pointB.x * 100.0, self.pointB.y * 100.0];
        }
    }
    self.confirmBtn.enabled = self.hasSelection;
    self.confirmBtn.alpha = self.hasSelection ? 1.0 : 0.45;
    [self redrawOverlay];
}

- (void)handleBoxPan:(UIPanGestureRecognizer *)pan {
    CGPoint loc = [pan locationInView:self.imageView];
    CGPoint norm = CGPointZero;
    if (![self normalizedPointFromViewPoint:loc outPoint:&norm]) return;

    if (pan.state == UIGestureRecognizerStateBegan) {
        self.pointA = norm;
        self.pointB = norm;
        self.hasPointA = YES;
        self.hasSelection = NO;
    } else if (pan.state == UIGestureRecognizerStateChanged || pan.state == UIGestureRecognizerStateEnded) {
        self.pointB = norm;
        CGFloat x0 = MIN(self.pointA.x, self.pointB.x);
        CGFloat y0 = MIN(self.pointA.y, self.pointB.y);
        CGFloat w = fabs(self.pointB.x - self.pointA.x);
        CGFloat h = fabs(self.pointB.y - self.pointA.y);
        self.normalizedBox = CGRectMake(x0, y0, w, h);
        NSInteger pxW = (NSInteger)llround(w * (double)self.frameData.width);
        NSInteger pxH = (NSInteger)llround(h * (double)self.frameData.height);
        self.hasSelection = (pxW >= 6 && pxH >= 6);
        self.instructionLabel.text = [NSString stringWithFormat:@"Vùng chọn: %ld×%ld px (%.0f%%×%.0f%%)",
                                      (long)pxW, (long)pxH, w * 100.0, h * 100.0];
    }
    self.confirmBtn.enabled = self.hasSelection;
    self.confirmBtn.alpha = self.hasSelection ? 1.0 : 0.45;
    [self redrawOverlay];
}

- (void)redrawOverlay {
    UIBezierPath *path = [UIBezierPath bezierPath];
    if (self.mode == LCMacroPickerPoint && self.hasSelection) {
        CGPoint p = [self viewPointFromNormalized:self.pointA];
        [path appendPath:[UIBezierPath bezierPathWithOvalInRect:CGRectMake(p.x - 14, p.y - 14, 28, 28)]];
        [path moveToPoint:CGPointMake(p.x - 20, p.y)];
        [path addLineToPoint:CGPointMake(p.x + 20, p.y)];
        [path moveToPoint:CGPointMake(p.x, p.y - 20)];
        [path addLineToPoint:CGPointMake(p.x, p.y + 20)];
    } else if (self.mode == LCMacroPickerSwipe && self.hasPointA) {
        CGPoint a = [self viewPointFromNormalized:self.pointA];
        [path appendPath:[UIBezierPath bezierPathWithOvalInRect:CGRectMake(a.x - 10, a.y - 10, 20, 20)]];
        if (self.hasSelection) {
            CGPoint b = [self viewPointFromNormalized:self.pointB];
            [path moveToPoint:a];
            [path addLineToPoint:b];
            [path appendPath:[UIBezierPath bezierPathWithOvalInRect:CGRectMake(b.x - 7, b.y - 7, 14, 14)]];
        }
    } else if (self.mode == LCMacroPickerBox && self.hasPointA) {
        CGRect imgRect = [self imageDisplayRect];
        CGRect vr = CGRectMake(
            imgRect.origin.x + self.normalizedBox.origin.x * imgRect.size.width,
            imgRect.origin.y + self.normalizedBox.origin.y * imgRect.size.height,
            self.normalizedBox.size.width * imgRect.size.width,
            self.normalizedBox.size.height * imgRect.size.height
        );
        [path appendPath:[UIBezierPath bezierPathWithRect:vr]];
    }
    self.shapeLayer.path = path.CGPath;
}

- (void)handleCancel {
    void (^cb)(BOOL, CGPoint, CGPoint, CGRect) = self.onComplete;
    [self removeFromSuperview];
    if (cb) cb(NO, CGPointZero, CGPointZero, CGRectZero);
}

- (void)handleFullScreen {
    void (^cb)(BOOL, CGPoint, CGPoint, CGRect) = self.onComplete;
    [self removeFromSuperview];
    if (cb) cb(YES, CGPointZero, CGPointZero, CGRectZero);
}

- (void)handleConfirm {
    if (!self.hasSelection) return;
    void (^cb)(BOOL, CGPoint, CGPoint, CGRect) = self.onComplete;
    CGPoint a = self.pointA, b = self.pointB;
    CGRect box = self.normalizedBox;
    [self removeFromSuperview];
    if (cb) cb(YES, a, b, box);
}

@end

#pragma mark - LCMacroEngine

@interface LCMacroEngine () <UITableViewDataSource, UITableViewDelegate>

@property (nonatomic, strong) LCMacroStore *store;
@property (nonatomic, strong) LCMacroCaptureSession *captureSession;
@property (nonatomic, strong) dispatch_queue_t visionQueue;

// Overlay UI
@property (nonatomic, strong, nullable) LCMacroOverlayWindow *overlayWindow;
@property (nonatomic, strong, nullable) UIView *pillBar;
@property (nonatomic, strong, nullable) UIButton *playBtn;
@property (nonatomic, strong, nullable) UIButton *statusBtn;
@property (nonatomic, strong, nullable) UIButton *captureBtn;
@property (nonatomic, strong, nullable) UIButton *collapseBtn;
@property (nonatomic, strong, nullable) UIButton *miniBubble;
@property (nonatomic, strong, nullable) UIView *panelBackdrop;
@property (nonatomic, strong, nullable) UIView *panelCard;
@property (nonatomic, strong, nullable) UISegmentedControl *tabControl;
@property (nonatomic, strong, nullable) UILabel *panelHeaderLabel;
@property (nonatomic, strong, nullable) UIButton *panelActionBtn;
@property (nonatomic, strong, nullable) UIButton *panelSecondaryBtn;
@property (nonatomic, strong, nullable) UITableView *tableView;
@property (nonatomic, strong, nullable) UITextView *logTextView;
@property (nonatomic, strong, nullable) UIView *matchFlashView;

// Alert / text input focus tracking
@property (nonatomic, strong, nullable) UIAlertController *inputAlert;
@property (nonatomic, weak, nullable) UIWindow *windowBeforeInput;

// Selection & Logs
@property (nonatomic, copy, nullable) NSString *selectedMacroId;
@property (nonatomic, assign) NSInteger selectedTab; // 0=Macros, 1=Steps, 2=Templates, 3=Log
@property (nonatomic, strong) NSMutableArray<NSString *> *logLines;
@property (nonatomic, strong) NSArray<NSString *> *sortedTemplateIds;

// Execution state
@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) NSUInteger runGeneration;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *runtimeVars;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *execStack;
@property (nonatomic, strong) NSDateFormatter *timeFormatter;

@end

@implementation LCMacroEngine

+ (instancetype)shared {
    static LCMacroEngine *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[LCMacroEngine alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _store = [[LCMacroStore alloc] init];
        _captureSession = [[LCMacroCaptureSession alloc] init];
        _visionQueue = dispatch_queue_create("com.icontainer.macro.vision", DISPATCH_QUEUE_SERIAL);
        _logLines = [NSMutableArray array];
        _runtimeVars = [NSMutableDictionary dictionary];
        _execStack = [NSMutableArray array];
        _timeFormatter = [NSDateFormatter new];
        _timeFormatter.dateFormat = @"HH:mm:ss";
        _selectedMacroId = _store.macros.firstObject[@"id"];
        [self rebuildSortedTemplateIds];
    }
    return self;
}

- (BOOL)isVisible {
    return self.overlayWindow != nil && !self.overlayWindow.hidden;
}

- (BOOL)isRunning {
    return self.running;
}

- (void)show {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self show]; });
        return;
    }
    if (self.overlayWindow) {
        self.overlayWindow.hidden = NO;
        [self updatePillStatus];
        return;
    }
    [self setupOverlayWindow];
    [self updatePillStatus];
}

- (void)hide {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self hide]; });
        return;
    }
    [self stopExecutionWithReason:@"Đã ẩn Visual Macro."];
    [self.captureSession stopReplayKitIfNeeded];
    [self closePanel];
    [self endInputForAlert:self.inputAlert];
    self.overlayWindow.hidden = YES;
}

- (void)toggle {
    if ([self isVisible]) {
        [self hide];
    } else {
        [self show];
    }
}

#pragma mark - Helpers & Logging

- (nullable NSMutableDictionary *)activeMacro {
    if (self.selectedMacroId.length) {
        for (NSMutableDictionary *m in self.store.macros) {
            if ([m[@"id"] isEqualToString:self.selectedMacroId]) return m;
        }
    }
    NSMutableDictionary *first = self.store.macros.firstObject;
    self.selectedMacroId = first[@"id"];
    return first;
}

- (nullable NSMutableDictionary *)macroById:(NSString *)macroId {
    if (!macroId.length) return nil;
    for (NSMutableDictionary *m in self.store.macros) {
        if ([m[@"id"] isEqualToString:macroId]) return m;
    }
    return nil;
}

- (void)rebuildSortedTemplateIds {
    NSArray<NSString *> *keys = self.store.templates.allKeys;
    self.sortedTemplateIds = [keys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSString *na = self.store.templates[a][@"name"] ?: a;
        NSString *nb = self.store.templates[b][@"name"] ?: b;
        return [na localizedCaseInsensitiveCompare:nb];
    }];
}

- (void)appendLog:(NSString *)message {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self appendLog:message]; });
        return;
    }
    NSString *line = [NSString stringWithFormat:@"[%@] %@", [self.timeFormatter stringFromDate:[NSDate date]], message];
    [self.logLines addObject:line];
    if (self.logLines.count > 160) {
        [self.logLines removeObjectsInRange:NSMakeRange(0, self.logLines.count - 160)];
    }
    if (self.selectedTab == 3 && self.panelBackdrop && !self.panelBackdrop.hidden) {
        [self refreshLogView];
    }
}

- (void)refreshLogView {
    NSMutableString *text = [NSMutableString string];
    if (self.runtimeVars.count > 0) {
        [text appendString:@"── Biến hiện tại ──\n"];
        NSArray<NSString *> *keys = [self.runtimeVars.allKeys sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *k in keys) {
            [text appendFormat:@"  %@ = %@\n", k, self.runtimeVars[k]];
        }
        [text appendString:@"\n── Nhật ký ──\n"];
    }
    for (NSString *l in self.logLines) {
        [text appendFormat:@"%@\n", l];
    }
    self.logTextView.text = text.length ? text : @"Chưa có nhật ký chạy.";
    if (self.logTextView.text.length > 0) {
        NSRange bottom = NSMakeRange(self.logTextView.text.length - 1, 1);
        [self.logTextView scrollRangeToVisible:bottom];
    }
}

#pragma mark - Overlay Setup

- (void)setupOverlayWindow {
    UIWindow *target = [LCAutoClicker.shared automationTargetWindow];
    UIWindowScene *scene = target.windowScene;
    if (!scene) {
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if ([s isKindOfClass:UIWindowScene.class] && s.activationState == UISceneActivationStateForegroundActive) {
                scene = (UIWindowScene *)s;
                break;
            }
        }
    }
    if (scene) {
        self.overlayWindow = [[LCMacroOverlayWindow alloc] initWithWindowScene:scene];
    } else {
        self.overlayWindow = [[LCMacroOverlayWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    }
    self.overlayWindow.windowLevel = UIWindowLevelAlert + 115;
    self.overlayWindow.backgroundColor = UIColor.clearColor;
    LCMacroOverlayController *vc = [LCMacroOverlayController new];
    vc.view.backgroundColor = UIColor.clearColor;
    __weak typeof(self) weakSelf = self;
    vc.onLayout = ^{
        [weakSelf layoutOverlayControls];
    };
    self.overlayWindow.rootViewController = vc;
    self.overlayWindow.hidden = NO;

    [self buildFloatingControlsInView:vc.view];
    [self buildBuilderPanelInView:vc.view];
    [self layoutOverlayControls];
}

- (void)buildFloatingControlsInView:(UIView *)root {
    self.pillBar = [[UIView alloc] initWithFrame:CGRectMake(14, 72, 236, 40)];
    self.pillBar.backgroundColor = [UIColor colorWithRed:0.09 green:0.10 blue:0.14 alpha:0.92];
    self.pillBar.layer.cornerRadius = 20.0;
    self.pillBar.layer.borderWidth = 1.0;
    self.pillBar.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.25].CGColor;
    self.pillBar.layer.shadowColor = UIColor.blackColor.CGColor;
    self.pillBar.layer.shadowOpacity = 0.45;
    self.pillBar.layer.shadowOffset = CGSizeMake(0, 2);
    self.pillBar.layer.shadowRadius = 5;

    self.playBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.playBtn.frame = CGRectMake(4, 3, 34, 34);
    [self.playBtn setTitle:@"▶" forState:UIControlStateNormal];
    self.playBtn.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    [self.playBtn setTitleColor:[UIColor colorWithRed:0.22 green:0.90 blue:0.45 alpha:1.0] forState:UIControlStateNormal];
    [self.playBtn addTarget:self action:@selector(toggleRun) forControlEvents:UIControlEventTouchUpInside];
    [self.pillBar addSubview:self.playBtn];

    self.statusBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.statusBtn.frame = CGRectMake(38, 2, 128, 36);
    self.statusBtn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    self.statusBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    self.statusBtn.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.statusBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [self.statusBtn addTarget:self action:@selector(openPanel) forControlEvents:UIControlEventTouchUpInside];
    [self.pillBar addSubview:self.statusBtn];

    self.captureBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.captureBtn.frame = CGRectMake(166, 3, 34, 34);
    [self.captureBtn setTitle:@"📷" forState:UIControlStateNormal];
    self.captureBtn.titleLabel.font = [UIFont systemFontOfSize:15];
    [self.captureBtn addTarget:self action:@selector(quickCaptureTemplate) forControlEvents:UIControlEventTouchUpInside];
    [self.pillBar addSubview:self.captureBtn];

    self.collapseBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.collapseBtn.frame = CGRectMake(200, 3, 32, 34);
    [self.collapseBtn setTitle:@"–" forState:UIControlStateNormal];
    self.collapseBtn.titleLabel.font = [UIFont boldSystemFontOfSize:18];
    [self.collapseBtn setTitleColor:[UIColor colorWithWhite:0.75 alpha:1.0] forState:UIControlStateNormal];
    [self.collapseBtn addTarget:self action:@selector(collapsePill) forControlEvents:UIControlEventTouchUpInside];
    [self.pillBar addSubview:self.collapseBtn];

    UIPanGestureRecognizer *pillPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleFloatingPan:)];
    [self.pillBar addGestureRecognizer:pillPan];
    [root addSubview:self.pillBar];

    self.miniBubble = [UIButton buttonWithType:UIButtonTypeCustom];
    self.miniBubble.frame = CGRectMake(14, 72, 44, 44);
    self.miniBubble.backgroundColor = [UIColor colorWithRed:0.12 green:0.14 blue:0.22 alpha:0.94];
    self.miniBubble.layer.cornerRadius = 22.0;
    self.miniBubble.layer.borderWidth = 1.5;
    self.miniBubble.layer.borderColor = [UIColor colorWithRed:0.35 green:0.70 blue:1.0 alpha:0.85].CGColor;
    [self.miniBubble setTitle:@"⚡" forState:UIControlStateNormal];
    self.miniBubble.titleLabel.font = [UIFont systemFontOfSize:20];
    [self.miniBubble addTarget:self action:@selector(expandPill) forControlEvents:UIControlEventTouchUpInside];
    UIPanGestureRecognizer *bubblePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleFloatingPan:)];
    [self.miniBubble addGestureRecognizer:bubblePan];
    self.miniBubble.hidden = YES;
    [root addSubview:self.miniBubble];
}

- (void)buildBuilderPanelInView:(UIView *)root {
    self.panelBackdrop = [[UIView alloc] initWithFrame:root.bounds];
    self.panelBackdrop.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    self.panelBackdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.panelBackdrop.hidden = YES;
    [root addSubview:self.panelBackdrop];

    self.panelCard = [[UIView alloc] initWithFrame:CGRectZero];
    self.panelCard.backgroundColor = [UIColor colorWithRed:0.10 green:0.11 blue:0.14 alpha:0.97];
    self.panelCard.layer.cornerRadius = 14.0;
    self.panelCard.layer.borderWidth = 1.0;
    self.panelCard.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    self.panelCard.clipsToBounds = YES;
    [self.panelBackdrop addSubview:self.panelCard];

    self.panelHeaderLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.panelHeaderLabel.textColor = UIColor.whiteColor;
    self.panelHeaderLabel.font = [UIFont boldSystemFontOfSize:15];
    self.panelHeaderLabel.text = @"⚡ Visual Macro";
    [self.panelCard addSubview:self.panelHeaderLabel];

    UIButton *hideAllBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    hideAllBtn.tag = 301;
    [hideAllBtn setTitle:@"Tắt" forState:UIControlStateNormal];
    [hideAllBtn setTitleColor:UIColor.systemRedColor forState:UIControlStateNormal];
    hideAllBtn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    [hideAllBtn addTarget:self action:@selector(hide) forControlEvents:UIControlEventTouchUpInside];
    [self.panelCard addSubview:hideAllBtn];

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    closeBtn.tag = 302;
    [closeBtn setTitle:@"Đóng" forState:UIControlStateNormal];
    [closeBtn setTitleColor:UIColor.systemBlueColor forState:UIControlStateNormal];
    closeBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    [closeBtn addTarget:self action:@selector(closePanel) forControlEvents:UIControlEventTouchUpInside];
    [self.panelCard addSubview:closeBtn];

    self.tabControl = [[UISegmentedControl alloc] initWithItems:@[@"Kịch bản", @"Các bước", @"Ảnh mẫu", @"Nhật ký"]];
    self.tabControl.selectedSegmentIndex = 0;
    [self.tabControl addTarget:self action:@selector(handleTabChanged) forControlEvents:UIControlEventValueChanged];
    [self.panelCard addSubview:self.tabControl];

    self.panelActionBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.panelActionBtn.backgroundColor = [UIColor colorWithRed:0.15 green:0.48 blue:0.95 alpha:1.0];
    [self.panelActionBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    self.panelActionBtn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    self.panelActionBtn.layer.cornerRadius = 8.0;
    [self.panelActionBtn addTarget:self action:@selector(handlePrimaryPanelAction) forControlEvents:UIControlEventTouchUpInside];
    [self.panelCard addSubview:self.panelActionBtn];

    self.panelSecondaryBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.panelSecondaryBtn.backgroundColor = [UIColor colorWithWhite:0.22 alpha:1.0];
    [self.panelSecondaryBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    self.panelSecondaryBtn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    self.panelSecondaryBtn.layer.cornerRadius = 8.0;
    [self.panelSecondaryBtn addTarget:self action:@selector(handleSecondaryPanelAction) forControlEvents:UIControlEventTouchUpInside];
    [self.panelCard addSubview:self.panelSecondaryBtn];

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.tableView.backgroundColor = UIColor.clearColor;
    self.tableView.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.rowHeight = 56.0;
    [self.panelCard addSubview:self.tableView];

    self.logTextView = [[UITextView alloc] initWithFrame:CGRectZero];
    self.logTextView.backgroundColor = [UIColor colorWithWhite:0.06 alpha:1.0];
    self.logTextView.textColor = [UIColor colorWithRed:0.78 green:0.95 blue:0.82 alpha:1.0];
    self.logTextView.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.logTextView.editable = NO;
    self.logTextView.layer.cornerRadius = 8.0;
    self.logTextView.hidden = YES;
    [self.panelCard addSubview:self.logTextView];
}

- (void)layoutOverlayControls {
    UIView *root = self.overlayWindow.rootViewController.view;
    if (!root || CGRectIsEmpty(root.bounds)) return;
    [self keepViewInBounds:self.pillBar];
    [self keepViewInBounds:self.miniBubble];

    CGRect bounds = root.bounds;
    UIEdgeInsets safe = root.safeAreaInsets;
    CGFloat maxW = MIN(460.0, bounds.size.width - 20.0);
    CGFloat maxH = MIN(620.0, bounds.size.height - safe.top - safe.bottom - 24.0);
    self.panelCard.frame = CGRectMake(
        (bounds.size.width - maxW) * 0.5,
        safe.top + (bounds.size.height - safe.top - safe.bottom - maxH) * 0.5,
        maxW, maxH
    );

    CGFloat cw = self.panelCard.bounds.size.width;
    CGFloat ch = self.panelCard.bounds.size.height;
    self.panelHeaderLabel.frame = CGRectMake(14, 10, cw - 128, 28);
    [self.panelCard viewWithTag:301].frame = CGRectMake(cw - 110, 10, 44, 28);
    [self.panelCard viewWithTag:302].frame = CGRectMake(cw - 62, 10, 52, 28);
    self.tabControl.frame = CGRectMake(12, 44, cw - 24, 30);

    CGFloat btnY = 82.0;
    CGFloat btnW = (cw - 32.0) * 0.5;
    self.panelActionBtn.frame = CGRectMake(12, btnY, btnW, 34);
    self.panelSecondaryBtn.frame = CGRectMake(20 + btnW, btnY, btnW, 34);

    CGRect contentFrame = CGRectMake(8, 124, cw - 16, MAX(60.0, ch - 132));
    self.tableView.frame = contentFrame;
    self.logTextView.frame = CGRectInset(contentFrame, 4, 4);
}

- (void)keepViewInBounds:(UIView *)view {
    if (!view || !view.superview) return;
    CGRect bounds = view.superview.bounds;
    if (CGRectIsEmpty(bounds)) return;
    CGFloat hw = view.frame.size.width * 0.5;
    CGFloat hh = view.frame.size.height * 0.5;
    CGFloat minX = CGRectGetMinX(bounds) + hw + 4;
    CGFloat maxX = CGRectGetMaxX(bounds) - hw - 4;
    CGFloat minY = CGRectGetMinY(bounds) + hh + 24;
    CGFloat maxY = CGRectGetMaxY(bounds) - hh - 12;
    if (minX > maxX) minX = maxX = CGRectGetMidX(bounds);
    if (minY > maxY) minY = maxY = CGRectGetMidY(bounds);
    view.center = CGPointMake(MAX(minX, MIN(maxX, view.center.x)), MAX(minY, MIN(maxY, view.center.y)));
}

- (void)handleFloatingPan:(UIPanGestureRecognizer *)pan {
    UIView *root = self.overlayWindow.rootViewController.view;
    CGPoint t = [pan translationInView:root];
    pan.view.center = CGPointMake(pan.view.center.x + t.x, pan.view.center.y + t.y);
    [self keepViewInBounds:pan.view];
    [pan setTranslation:CGPointZero inView:root];
}

- (void)collapsePill {
    self.pillBar.hidden = YES;
    self.miniBubble.center = self.pillBar.center;
    self.miniBubble.hidden = NO;
    [self keepViewInBounds:self.miniBubble];
}

- (void)expandPill {
    self.miniBubble.hidden = YES;
    self.pillBar.center = self.miniBubble.center;
    self.pillBar.hidden = NO;
    [self keepViewInBounds:self.pillBar];
}

- (void)openPanel {
    if (self.running) {
        [self stopExecutionWithReason:@"Tạm dừng để mở bảng chỉnh sửa."];
    }
    self.panelBackdrop.hidden = NO;
    [self refreshPanelUI];
}

- (void)closePanel {
    self.panelBackdrop.hidden = YES;
    [self updatePillStatus];
}

- (void)updatePillStatus {
    NSDictionary *macro = [self activeMacro];
    if (self.running) {
        [self.playBtn setTitle:@"⏹" forState:UIControlStateNormal];
        [self.playBtn setTitleColor:UIColor.systemRedColor forState:UIControlStateNormal];
        NSDictionary *top = self.execStack.lastObject;
        NSInteger step = top ? [top[@"stepIndex"] integerValue] + 1 : 1;
        NSInteger total = [top[@"actions"] count];
        NSInteger loop = top ? [top[@"loopIteration"] integerValue] : 1;
        [self.statusBtn setTitle:[NSString stringWithFormat:@"B%ld/%ld · V%ld", (long)step, (long)MAX(1, total), (long)loop]
                        forState:UIControlStateNormal];
    } else {
        [self.playBtn setTitle:@"▶" forState:UIControlStateNormal];
        [self.playBtn setTitleColor:[UIColor colorWithRed:0.22 green:0.90 blue:0.45 alpha:1.0] forState:UIControlStateNormal];
        NSString *name = macro[@"name"] ?: @"Chưa có macro";
        [self.statusBtn setTitle:[NSString stringWithFormat:@"⚡ %@", name] forState:UIControlStateNormal];
    }
}

- (void)refreshPanelUI {
    self.selectedTab = self.tabControl.selectedSegmentIndex;
    NSDictionary *macro = [self activeMacro];
    self.panelHeaderLabel.text = macro
        ? [NSString stringWithFormat:@"⚡ %@", macro[@"name"] ?: @"Macro"]
        : @"⚡ Visual Macro";

    self.tableView.hidden = (self.selectedTab == 3);
    self.logTextView.hidden = (self.selectedTab != 3);

    if (self.selectedTab == 0) {
        [self.panelActionBtn setTitle:@"+ Kịch bản mới" forState:UIControlStateNormal];
        [self.panelSecondaryBtn setTitle:@"Nhập JSON" forState:UIControlStateNormal];
    } else if (self.selectedTab == 1) {
        [self.panelActionBtn setTitle:@"+ Thêm bước" forState:UIControlStateNormal];
        NSInteger lc = [macro[@"loopCount"] integerValue];
        NSString *loopLbl = lc > 0 ? [NSString stringWithFormat:@"Lặp: %ld vòng", (long)lc] : @"Lặp: Vô hạn";
        [self.panelSecondaryBtn setTitle:loopLbl forState:UIControlStateNormal];
    } else if (self.selectedTab == 2) {
        [self.panelActionBtn setTitle:@"+ Chụp ảnh mẫu" forState:UIControlStateNormal];
        [self.panelSecondaryBtn setTitle:@"Thử đọc OCR" forState:UIControlStateNormal];
        [self rebuildSortedTemplateIds];
    } else {
        [self.panelActionBtn setTitle:@"Sao chép log" forState:UIControlStateNormal];
        [self.panelSecondaryBtn setTitle:@"Xóa log" forState:UIControlStateNormal];
        [self refreshLogView];
    }
    [self.tableView reloadData];
    [self updatePillStatus];
}

- (void)handleTabChanged {
    [self refreshPanelUI];
}

#pragma mark - Alert & Keyboard Focus Management

- (void)presentAlert:(UIAlertController *)alert {
    LCMacroOverlayWindow *overlay = self.overlayWindow;
    UIViewController *presenter = overlay.rootViewController;
    if (!overlay || overlay.hidden || !presenter) return;

    if (alert.popoverPresentationController) {
        alert.popoverPresentationController.sourceView = self.panelCard.hidden ? self.pillBar : self.panelCard;
        alert.popoverPresentationController.sourceRect = CGRectMake(20, 20, 40, 40);
    }

    if (presenter.presentedViewController) {
        [self endInputForAlert:self.inputAlert];
        [presenter dismissViewControllerAnimated:NO completion:^{
            [self presentAlert:alert];
        }];
        return;
    }

    UITextField *firstInput = alert.textFields.firstObject;
    if (firstInput) {
        self.windowBeforeInput = [LCAutoClicker.shared automationTargetWindow];
        self.inputAlert = alert;
        overlay.allowsTextInput = YES;
        [overlay makeKeyWindow];
    }
    [presenter presentViewController:alert animated:YES completion:^{
        if (self.inputAlert == alert && !overlay.hidden && firstInput.window == overlay) {
            if (!overlay.isKeyWindow) [overlay makeKeyWindow];
            [firstInput becomeFirstResponder];
        }
    }];
}

- (void)endInputForAlert:(nullable UIAlertController *)alert {
    if (!alert || alert != self.inputAlert) return;
    LCMacroOverlayWindow *overlay = self.overlayWindow;
    BOOL restoreKey = overlay.isKeyWindow;
    [alert.viewIfLoaded endEditing:YES];
    UIWindow *prev = self.windowBeforeInput;
    self.inputAlert = nil;
    self.windowBeforeInput = nil;
    overlay.allowsTextInput = NO;
    if (!restoreKey) return;
    if (!prev || prev.hidden || prev.windowScene != overlay.windowScene) {
        prev = [LCAutoClicker.shared automationTargetWindow];
    }
    if (prev && prev.canBecomeKeyWindow) {
        if (!prev.isKeyWindow) [prev makeKeyWindow];
    } else if (overlay.isKeyWindow) {
        [overlay resignKeyWindow];
    }
}

- (void)showMessage:(NSString *)title body:(NSString *)body {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:body preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
    [self presentAlert:a];
}

- (void)promptTextWithTitle:(NSString *)title
                    message:(nullable NSString *)message
               defaultValue:(NSString *)defaultValue
                placeholder:(NSString *)placeholder
                   keyboard:(UIKeyboardType)keyboard
                 completion:(void (^)(NSString * _Nullable value))completion {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = defaultValue;
        tf.placeholder = placeholder;
        tf.keyboardType = keyboard;
    }];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"Lưu" style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
        NSString *val = weakAlert.textFields.firstObject.text ?: @"";
        [self endInputForAlert:weakAlert];
        if (completion) completion(val);
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:^(UIAlertAction *act) {
        [self endInputForAlert:weakAlert];
        if (completion) completion(nil);
    }]];
    [self presentAlert:alert];
}

#pragma mark - Panel Actions

- (void)handlePrimaryPanelAction {
    if (self.selectedTab == 0) {
        [self promptTextWithTitle:@"Tạo kịch bản mới"
                          message:@"Nhập tên macro:"
                     defaultValue:[NSString stringWithFormat:@"Macro %lu", (unsigned long)self.store.macros.count + 1]
                      placeholder:@"Ví dụ: Tự nhận thưởng"
                         keyboard:UIKeyboardTypeDefault
                       completion:^(NSString *value) {
            if (!value.length) return;
            NSMutableDictionary *m = [LCMacroStore newDefaultMacroWithName:value];
            [self.store.macros addObject:m];
            [self.store saveMacros:nil];
            self.selectedMacroId = m[@"id"];
            self.tabControl.selectedSegmentIndex = 1;
            [self refreshPanelUI];
        }];
    } else if (self.selectedTab == 1) {
        if (![self activeMacro]) {
            NSMutableDictionary *m = [LCMacroStore newDefaultMacroWithName:@"Macro 1"];
            [self.store.macros addObject:m];
            [self.store saveMacros:nil];
            self.selectedMacroId = m[@"id"];
        }
        [self showAddStepMenu];
    } else if (self.selectedTab == 2) {
        [self quickCaptureTemplate];
    } else if (self.selectedTab == 3) {
        UIPasteboard.generalPasteboard.string = self.logTextView.text ?: @"";
        [self showMessage:@"Đã sao chép" body:@"Đã sao chép nhật ký chạy vào bộ nhớ tạm."];
    }
}

- (void)handleSecondaryPanelAction {
    if (self.selectedTab == 0) {
        NSString *clip = UIPasteboard.generalPasteboard.string ?: @"";
        if (!clip.length) {
            [self showMessage:@"Bộ nhớ tạm trống" body:@"Hãy sao chép chuỗi JSON macro trước rồi bấm Nhập JSON."];
            return;
        }
        NSError *err = nil;
        NSMutableDictionary *imported = [self.store importMacroFromJSONString:clip error:&err];
        if (!imported) {
            [self showMessage:@"Nhập thất bại" body:err.localizedDescription ?: @"JSON không hợp lệ."];
            return;
        }
        self.selectedMacroId = imported[@"id"];
        [self rebuildSortedTemplateIds];
        [self refreshPanelUI];
        [self showMessage:@"Nhập thành công" body:[NSString stringWithFormat:@"Đã nhập kịch bản \"%@\".", imported[@"name"]]];
    } else if (self.selectedTab == 1) {
        [self editActiveMacroLoopConfig];
    } else if (self.selectedTab == 2) {
        [self testLiveOCR];
    } else if (self.selectedTab == 3) {
        [self.logLines removeAllObjects];
        [self refreshLogView];
    }
}

#pragma mark - Visual Capture & Pickers

- (void)captureScreenForVisualPickerWithMode:(LCMacroPickerMode)mode
                                       title:(NSString *)title
                             allowFullScreen:(BOOL)allowFullScreen
                                  completion:(void (^)(LCMacroFrame * _Nullable frame, BOOL confirmed, CGPoint pA, CGPoint pB, CGRect box))completion {
    BOOL panelWasOpen = !self.panelBackdrop.hidden;
    self.panelBackdrop.hidden = YES;
    self.pillBar.hidden = YES;
    self.miniBubble.hidden = YES;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(80 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        UIWindow *target = [LCAutoClicker.shared automationTargetWindow];
        [self.captureSession captureFrameFromWindow:target completion:^(LCMacroFrame *frame, NSString *errMsg) {
            if (!frame) {
                self.pillBar.hidden = NO;
                self.panelBackdrop.hidden = !panelWasOpen;
                [self showMessage:@"Chụp màn hình thất bại" body:errMsg ?: @"Không lấy được ảnh game."];
                if (completion) completion(nil, NO, CGPointZero, CGPointZero, CGRectZero);
                return;
            }
            UIView *root = self.overlayWindow.rootViewController.view;
            LCMacroVisualPickerView *picker = [[LCMacroVisualPickerView alloc] initWithFrame:root.bounds
                                                                                   frameData:frame
                                                                                        mode:mode
                                                                                       title:title
                                                                             allowFullScreen:allowFullScreen];
            picker.onComplete = ^(BOOL confirmed, CGPoint pA, CGPoint pB, CGRect box) {
                self.pillBar.hidden = NO;
                self.panelBackdrop.hidden = !panelWasOpen;
                if (completion) completion(frame, confirmed, pA, pB, box);
            };
            [root addSubview:picker];
        }];
    });
}

- (void)quickCaptureTemplate {
    [self captureScreenForVisualPickerWithMode:LCMacroPickerBox
                                         title:@"Kéo vẽ khung quanh nút/biểu tượng cần nhận diện"
                               allowFullScreen:NO
                                    completion:^(LCMacroFrame *frame, BOOL confirmed, CGPoint pA, CGPoint pB, CGRect box) {
        if (!confirmed || !frame || CGRectIsEmpty(box)) return;
        UIImage *cropped = [LCMacroVision cropImage:frame.image normalizedRect:box];
        if (!cropped) {
            [self showMessage:@"Lỗi cắt ảnh" body:@"Vùng chọn quá nhỏ."];
            return;
        }
        [self promptTextWithTitle:@"Lưu ảnh mẫu"
                          message:[NSString stringWithFormat:@"Cỡ ảnh cắt: %ld×%ld px. Đặt tên mẫu:",
                                   (long)CGImageGetWidth(cropped.CGImage), (long)CGImageGetHeight(cropped.CGImage)]
                     defaultValue:[NSString stringWithFormat:@"Mẫu %lu", (unsigned long)self.store.templates.count + 1]
                      placeholder:@"Ví dụ: Nút Nhận"
                         keyboard:UIKeyboardTypeDefault
                       completion:^(NSString *name) {
            if (!name.length) return;
            NSError *err = nil;
            NSMutableDictionary *meta = [self.store saveTemplateImage:cropped
                                                                 name:name
                                                            threshold:0.84f
                                                         captureWidth:frame.width
                                                        captureHeight:frame.height
                                                                error:&err];
            if (!meta) {
                [self showMessage:@"Lưu mẫu thất bại" body:err.localizedDescription ?: @"Không ghi được tệp PNG."];
                return;
            }
            [self rebuildSortedTemplateIds];
            [self appendLog:[NSString stringWithFormat:@"Đã lưu ảnh mẫu [%@] (%ld×%ld)", name,
                             (long)[meta[@"width"] integerValue], (long)[meta[@"height"] integerValue]]];
            if (!self.panelBackdrop.hidden) [self refreshPanelUI];
        }];
    }];
}

- (void)testTemplateLive:(NSString *)templateId {
    NSDictionary *meta = self.store.templates[templateId];
    if (!meta) return;
    NSInteger tw = 0, th = 0;
    NSData *tmplRGBA = [self.store rgbaDataForTemplateId:templateId outWidth:&tw outHeight:&th];
    if (!tmplRGBA) {
        [self showMessage:@"Thiếu ảnh PNG" body:@"Không đọc được file ảnh của mẫu này."];
        return;
    }
    BOOL panelWasOpen = !self.panelBackdrop.hidden;
    self.panelBackdrop.hidden = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(80 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        UIWindow *target = [LCAutoClicker.shared automationTargetWindow];
        [self.captureSession captureFrameFromWindow:target completion:^(LCMacroFrame *frame, NSString *errMsg) {
            if (!frame) {
                self.panelBackdrop.hidden = !panelWasOpen;
                [self showMessage:@"Không chụp được game" body:errMsg ?: @"Thử lại."];
                return;
            }
            float threshold = [meta[@"threshold"] floatValue];
            if (threshold <= 0.1f) threshold = 0.84f;
            NSInteger capW = [meta[@"captureWidth"] integerValue];
            NSInteger capH = [meta[@"captureHeight"] integerValue];
            dispatch_async(self.visionQueue, ^{
                NSArray<LCMacroTemplateMatch *> *hits = [LCMacroVision findTemplateData:tmplRGBA
                                                                                  width:tw height:th
                                                                           captureWidth:capW captureHeight:capH
                                                                                inFrame:frame
                                                                       normalizedRegion:CGRectZero
                                                                              threshold:threshold
                                                                             maxResults:5
                                                                              sortOrder:LCMSortByScore];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (hits.count > 0) {
                        LCMacroTemplateMatch *best = hits.firstObject;
                        [self appendLog:[NSString stringWithFormat:@"Test [%@]: thấy %lu vị trí, cao nhất %.0f%% tại (%.0f%%,%.0f%%)",
                                         meta[@"name"], (unsigned long)hits.count, best.score * 100.0,
                                         CGRectGetMidX(best.normalizedRect) * 100.0, CGRectGetMidY(best.normalizedRect) * 100.0]];
                        [self flashNormalizedRect:best.normalizedRect
                                            label:[NSString stringWithFormat:@"%@ %.0f%%", meta[@"name"], best.score * 100.0]
                                       completion:^{
                            self.panelBackdrop.hidden = !panelWasOpen;
                        }];
                    } else {
                        self.panelBackdrop.hidden = !panelWasOpen;
                        [self appendLog:[NSString stringWithFormat:@"Test [%@]: không tìm thấy (ngưỡng %.0f%%)", meta[@"name"], threshold * 100.0]];
                        [self showMessage:@"Không tìm thấy" body:[NSString stringWithFormat:@"Không thấy \"%@\" ở ngưỡng %.0f%%. Thử hạ ngưỡng xuống 75-80%% nếu giao diện có hiệu ứng.", meta[@"name"], threshold * 100.0]];
                    }
                });
            });
        }];
    });
}

- (void)testLiveOCR {
    [self captureScreenForVisualPickerWithMode:LCMacroPickerBox
                                         title:@"Kéo chọn vùng đọc chữ OCR (hoặc bấm Toàn màn hình)"
                               allowFullScreen:YES
                                    completion:^(LCMacroFrame *frame, BOOL confirmed, CGPoint pA, CGPoint pB, CGRect box) {
        if (!confirmed || !frame) return;
        dispatch_async(self.visionQueue, ^{
            NSError *err = nil;
            NSArray<LCMacroOCRHit *> *hits = [LCMacroVision recognizeTextInFrame:frame normalizedRegion:box error:&err];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!hits) {
                    [self showMessage:@"OCR lỗi" body:err.localizedDescription ?: @"Không đọc được chữ."];
                    return;
                }
                NSMutableArray<NSString *> *texts = [NSMutableArray array];
                for (LCMacroOCRHit *h in hits) {
                    [texts addObject:[NSString stringWithFormat:@"• %@ (%.0f%%)", h.text, h.confidence * 100.0]];
                }
                NSString *joined = texts.count ? [texts componentsJoinedByString:@"\n"] : @"(Không thấy chữ nào)";
                [self appendLog:[NSString stringWithFormat:@"OCR test: %lu dòng", (unsigned long)hits.count]];
                [self showMessage:@"Kết quả đọc chữ (Vision OCR)" body:joined];
            });
        });
    }];
}

- (void)flashNormalizedRect:(CGRect)normRect label:(NSString *)label completion:(nullable void (^)(void))completion {
    [self.matchFlashView removeFromSuperview];
    UIView *root = self.overlayWindow.rootViewController.view;
    UIWindow *target = [LCAutoClicker.shared automationTargetWindow];
    CGRect baseBounds = target ? [root convertRect:target.bounds fromView:target] : root.bounds;
    CGRect rect = CGRectMake(
        baseBounds.origin.x + normRect.origin.x * baseBounds.size.width,
        baseBounds.origin.y + normRect.origin.y * baseBounds.size.height,
        MAX(20.0, normRect.size.width * baseBounds.size.width),
        MAX(20.0, normRect.size.height * baseBounds.size.height)
    );
    UIView *box = [[UIView alloc] initWithFrame:rect];
    box.userInteractionEnabled = NO;
    box.layer.borderColor = [UIColor colorWithRed:0.15 green:0.95 blue:0.45 alpha:1.0].CGColor;
    box.layer.borderWidth = 3.0;
    box.backgroundColor = [UIColor colorWithRed:0.15 green:0.95 blue:0.45 alpha:0.20];

    UILabel *tag = [[UILabel alloc] initWithFrame:CGRectMake(0, -22, MAX(110, rect.size.width), 20)];
    tag.backgroundColor = [UIColor colorWithRed:0.05 green:0.45 blue:0.20 alpha:0.92];
    tag.textColor = UIColor.whiteColor;
    tag.font = [UIFont boldSystemFontOfSize:11];
    tag.text = [NSString stringWithFormat:@" %@ ", label];
    tag.layer.cornerRadius = 4.0;
    tag.clipsToBounds = YES;
    [box addSubview:tag];

    [root addSubview:box];
    self.matchFlashView = box;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1800 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        if (self.matchFlashView == box) {
            [box removeFromSuperview];
            self.matchFlashView = nil;
        }
        if (completion) completion();
    });
}

#pragma mark - Step Creation & Editing

- (void)showAddStepMenu {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Thêm bước mới"
                                                                   message:@"Chọn loại hành động:"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    void (^add)(NSString *, NSString *) = ^(NSString *title, NSString *type) {
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [weakSelf createStepOfType:type];
        }]];
    };
    add(@"👆 Chạm tọa độ (chọn trên màn hình)", @"tap");
    add(@"👉 Vuốt A → B (chọn trên màn hình)", @"swipe");
    add(@"🖼 Tìm ảnh mẫu & Chạm", @"tapTemplate");
    add(@"🔎 Tìm ảnh mẫu → lưu tọa độ", @"findTemplate");
    add(@"🔤 Tìm chữ OCR & Chạm", @"tapText");
    add(@"📖 Đọc chữ OCR → lưu biến", @"readText");
    add(@"⏱ Chờ (Wait ms)", @"wait");
    add(@"🧮 Đặt / tính biến (SetVariable)", @"setVariable");
    add(@"🔁 Bắt đầu vòng lặp (LoopStart)", @"loopStart");
    add(@"🔚 Kết thúc vòng lặp (LoopEnd)", @"loopEnd");
    add(@"🌐 Gọi HTTP / Webhook (Telegram...)", @"httpRequest");
    add(@"📂 Gọi kịch bản con (RunMacro)", @"runMacro");
    add(@"🛑 Dừng kịch bản (EndMacro)", @"endMacro");
    [sheet addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:nil]];
    [self presentAlert:sheet];
}

- (void)appendStep:(NSMutableDictionary *)step {
    NSMutableDictionary *macro = [self activeMacro];
    if (!macro) return;
    NSMutableArray *actions = macro[@"actions"];
    if (![actions isKindOfClass:NSMutableArray.class]) {
        actions = [NSMutableArray array];
        macro[@"actions"] = actions;
    }
    [actions addObject:step];
    [self.store saveMacros:nil];
    [self refreshPanelUI];
}

- (void)createStepOfType:(NSString *)type {
    NSMutableDictionary *step = [LCMacroStore newStepWithType:type];

    if ([type isEqualToString:@"tap"]) {
        [self captureScreenForVisualPickerWithMode:LCMacroPickerPoint
                                             title:@"Chạm vào vị trí muốn click trên màn hình game"
                                   allowFullScreen:NO
                                        completion:^(LCMacroFrame *frame, BOOL confirmed, CGPoint pA, CGPoint pB, CGRect box) {
            if (!confirmed) return;
            step[@"x"] = @(pA.x);
            step[@"y"] = @(pA.y);
            [self appendStep:step];
        }];
        return;
    }

    if ([type isEqualToString:@"swipe"]) {
        [self captureScreenForVisualPickerWithMode:LCMacroPickerSwipe
                                             title:@"Chạm điểm ĐẦU rồi chạm điểm CUỐI đường vuốt"
                                   allowFullScreen:NO
                                        completion:^(LCMacroFrame *frame, BOOL confirmed, CGPoint pA, CGPoint pB, CGRect box) {
            if (!confirmed) return;
            step[@"fromX"] = @(pA.x);
            step[@"fromY"] = @(pA.y);
            step[@"toX"] = @(pB.x);
            step[@"toY"] = @(pB.y);
            [self appendStep:step];
        }];
        return;
    }

    if ([type isEqualToString:@"tapTemplate"] || [type isEqualToString:@"findTemplate"]) {
        [self pickTemplateWithTitle:@"Chọn ảnh mẫu cần tìm" completion:^(NSString *tid) {
            if (!tid.length) return;
            step[@"templateId"] = tid;
            [self appendStep:step];
        }];
        return;
    }

    if ([type isEqualToString:@"tapText"]) {
        [self promptTextWithTitle:@"Tìm chữ OCR & Chạm"
                          message:@"Nhập chữ cần tìm (tự bỏ dấu tiếng Việt):"
                     defaultValue:@""
                      placeholder:@"Ví dụ: Nhận thưởng"
                         keyboard:UIKeyboardTypeDefault
                       completion:^(NSString *val) {
            if (!val.length) return;
            step[@"text"] = val;
            [self appendStep:step];
        }];
        return;
    }

    if ([type isEqualToString:@"readText"]) {
        [self captureScreenForVisualPickerWithMode:LCMacroPickerBox
                                             title:@"Kéo chọn vùng đọc chữ OCR (hoặc Toàn màn hình)"
                                   allowFullScreen:YES
                                        completion:^(LCMacroFrame *frame, BOOL confirmed, CGPoint pA, CGPoint pB, CGRect box) {
            if (!confirmed) return;
            step[@"region"] = [LCMacroStore dictionaryFromRect:box];
            [self promptTextWithTitle:@"Tên biến lưu chữ đọc được"
                              message:nil
                         defaultValue:@"ocr"
                          placeholder:@"ocr"
                             keyboard:UIKeyboardTypeDefault
                           completion:^(NSString *varName) {
                if (!varName.length) return;
                step[@"variableName"] = varName;
                [self appendStep:step];
            }];
        }];
        return;
    }

    if ([type isEqualToString:@"wait"]) {
        [self promptTextWithTitle:@"Thời gian chờ (ms)"
                          message:@"1000 ms = 1 giây:"
                     defaultValue:@"1000"
                      placeholder:@"1000"
                         keyboard:UIKeyboardTypeNumberPad
                       completion:^(NSString *val) {
            if (!val.length) return;
            step[@"durationMs"] = @(MAX(10, val.integerValue));
            [self appendStep:step];
        }];
        return;
    }

    if ([type isEqualToString:@"setVariable"]) {
        [self editSetVariableStep:step isNew:YES];
        return;
    }

    if ([type isEqualToString:@"loopStart"]) {
        [self promptTextWithTitle:@"Số lần lặp (0 = vô hạn)"
                          message:@"Nhớ thêm bước LoopEnd sau nhóm bước cần lặp:"
                     defaultValue:@"5"
                      placeholder:@"5"
                         keyboard:UIKeyboardTypeNumberPad
                       completion:^(NSString *val) {
            if (!val.length) return;
            step[@"maxCount"] = @(MAX(0, val.integerValue));
            [self appendStep:step];
        }];
        return;
    }

    if ([type isEqualToString:@"runMacro"]) {
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Chọn kịch bản con" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
        for (NSDictionary *m in self.store.macros) {
            if ([m[@"id"] isEqualToString:self.selectedMacroId]) continue;
            [sheet addAction:[UIAlertAction actionWithTitle:m[@"name"] ?: @"Macro" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                step[@"macroId"] = m[@"id"];
                [self appendStep:step];
            }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:nil]];
        [self presentAlert:sheet];
        return;
    }

    if ([type isEqualToString:@"httpRequest"]) {
        [self promptTextWithTitle:@"URL HTTP Request"
                          message:@"Hỗ trợ chèn biến ${tenBien} trong URL:"
                     defaultValue:@"https://"
                      placeholder:@"https://api.telegram.org/..."
                         keyboard:UIKeyboardTypeURL
                       completion:^(NSString *val) {
            if (!val.length) return;
            step[@"url"] = val;
            [self appendStep:step];
        }];
        return;
    }

    // loopEnd / endMacro
    [self appendStep:step];
}

- (void)pickTemplateWithTitle:(NSString *)title completion:(void (^)(NSString * _Nullable templateId))completion {
    [self rebuildSortedTemplateIds];
    if (self.sortedTemplateIds.count == 0) {
        [self showMessage:@"Chưa có ảnh mẫu" body:@"Vào tab Ảnh mẫu (hoặc bấm nút 📷) để chụp ít nhất 1 ảnh mẫu trước."];
        if (completion) completion(nil);
        return;
    }
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:title message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *tid in self.sortedTemplateIds) {
        NSDictionary *meta = self.store.templates[tid];
        NSString *label = [NSString stringWithFormat:@"%@ (%.0f%%)", meta[@"name"] ?: tid, [meta[@"threshold"] floatValue] * 100.0];
        [sheet addAction:[UIAlertAction actionWithTitle:label style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            if (completion) completion(tid);
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
        if (completion) completion(nil);
    }]];
    [self presentAlert:sheet];
}

- (void)editSetVariableStep:(NSMutableDictionary *)step isNew:(BOOL)isNew {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Đặt / Tính toán biến"
                                                                   message:@"Phép toán: set, append, add, sub, mul, div"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"Tên biến (vd: count)";
        tf.text = step[@"variableName"] ?: @"count";
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"Phép toán (set / add / sub / append)";
        tf.text = step[@"operation"] ?: @"set";
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"Giá trị (vd: 1 hoặc ${ocr})";
        tf.text = step[@"value"] ?: @"0";
    }];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"Lưu" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSArray<UITextField *> *tfs = weakAlert.textFields;
        NSString *vName = tfs.count > 0 ? (tfs[0].text ?: @"") : @"";
        NSString *op = tfs.count > 1 ? (tfs[1].text.lowercaseString ?: @"set") : @"set";
        NSString *val = tfs.count > 2 ? (tfs[2].text ?: @"") : @"";
        [self endInputForAlert:weakAlert];
        if (!vName.length) return;
        step[@"variableName"] = vName;
        step[@"operation"] = op.length ? op : @"set";
        step[@"value"] = val;
        if (isNew) [self appendStep:step];
        else { [self.store saveMacros:nil]; [self refreshPanelUI]; }
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
        [self endInputForAlert:weakAlert];
    }]];
    [self presentAlert:alert];
}

- (void)showStepOptionsAtIndex:(NSInteger)index {
    NSMutableDictionary *macro = [self activeMacro];
    NSMutableArray *actions = macro[@"actions"];
    if (index < 0 || index >= (NSInteger)actions.count) return;
    NSMutableDictionary *step = actions[index];
    NSString *type = step[@"type"] ?: @"";

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Bước %ld", (long)index + 1]
                                                                   message:[LCMacroStore summaryForStep:step templates:self.store.templates]
                                                            preferredStyle:UIAlertControllerStyleActionSheet];

    if ([type isEqualToString:@"tap"]) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"📍 Chọn lại điểm chạm" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self captureScreenForVisualPickerWithMode:LCMacroPickerPoint title:@"Chạm vị trí mới" allowFullScreen:NO
                                            completion:^(LCMacroFrame *f, BOOL ok, CGPoint pA, CGPoint pB, CGRect box) {
                if (!ok) return;
                step[@"x"] = @(pA.x); step[@"y"] = @(pA.y); step[@"coordVar"] = @"";
                [self.store saveMacros:nil]; [self refreshPanelUI];
            }];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"🎯 Chạm theo biến tọa độ (coordVar)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self promptTextWithTitle:@"Tên biến tọa độ" message:@"Để trống để dùng tọa độ cố định:"
                         defaultValue:step[@"coordVar"] ?: @"" placeholder:@"pos" keyboard:UIKeyboardTypeDefault completion:^(NSString *v) {
                if (!v) return;
                step[@"coordVar"] = v;
                [self.store saveMacros:nil]; [self refreshPanelUI];
            }];
        }]];
    } else if ([type isEqualToString:@"swipe"]) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"👉 Chọn lại đường vuốt" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self captureScreenForVisualPickerWithMode:LCMacroPickerSwipe title:@"Chạm điểm đầu → điểm cuối" allowFullScreen:NO
                                            completion:^(LCMacroFrame *f, BOOL ok, CGPoint pA, CGPoint pB, CGRect box) {
                if (!ok) return;
                step[@"fromX"] = @(pA.x); step[@"fromY"] = @(pA.y); step[@"toX"] = @(pB.x); step[@"toY"] = @(pB.y);
                [self.store saveMacros:nil]; [self refreshPanelUI];
            }];
        }]];
    } else if ([type isEqualToString:@"tapTemplate"] || [type isEqualToString:@"findTemplate"]) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"🖼 Đổi ảnh mẫu" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self pickTemplateWithTitle:@"Chọn ảnh mẫu" completion:^(NSString *tid) {
                if (!tid.length) return;
                step[@"templateId"] = tid;
                [self.store saveMacros:nil]; [self refreshPanelUI];
            }];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"📐 Giới hạn vùng tìm (ROI)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self captureScreenForVisualPickerWithMode:LCMacroPickerBox title:@"Kéo chọn vùng tìm ảnh (hoặc Toàn màn hình)" allowFullScreen:YES
                                            completion:^(LCMacroFrame *f, BOOL ok, CGPoint pA, CGPoint pB, CGRect box) {
                if (!ok) return;
                step[@"region"] = [LCMacroStore dictionaryFromRect:box];
                [self.store saveMacros:nil]; [self refreshPanelUI];
            }];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"⏳ Thời gian chờ tìm (%ld ms)", (long)[step[@"timeoutMs"] integerValue]]
                                                  style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self promptTextWithTitle:@"Timeout tìm ảnh (ms)" message:@"0 = kiểm tra 1 lần:"
                         defaultValue:[NSString stringWithFormat:@"%ld", (long)[step[@"timeoutMs"] integerValue]]
                          placeholder:@"3000" keyboard:UIKeyboardTypeNumberPad completion:^(NSString *v) {
                if (!v.length) return;
                step[@"timeoutMs"] = @(MAX(0, v.integerValue));
                [self.store saveMacros:nil]; [self refreshPanelUI];
            }];
        }]];
    } else if ([type isEqualToString:@"tapText"]) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"✏️ Đổi chữ cần tìm" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self promptTextWithTitle:@"Chữ cần tìm" message:nil defaultValue:step[@"text"] ?: @"" placeholder:@"Chữ"
                             keyboard:UIKeyboardTypeDefault completion:^(NSString *v) {
                if (!v.length) return;
                step[@"text"] = v;
                [self.store saveMacros:nil]; [self refreshPanelUI];
            }];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"📐 Giới hạn vùng tìm OCR" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self captureScreenForVisualPickerWithMode:LCMacroPickerBox title:@"Kéo chọn vùng tìm chữ (hoặc Toàn màn hình)" allowFullScreen:YES
                                            completion:^(LCMacroFrame *f, BOOL ok, CGPoint pA, CGPoint pB, CGRect box) {
                if (!ok) return;
                step[@"region"] = [LCMacroStore dictionaryFromRect:box];
                [self.store saveMacros:nil]; [self refreshPanelUI];
            }];
        }]];
    } else if ([type isEqualToString:@"wait"]) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"⏱ Sửa thời gian chờ (ms)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self promptTextWithTitle:@"Chờ (ms)" message:nil defaultValue:[NSString stringWithFormat:@"%ld", (long)[step[@"durationMs"] integerValue]]
                          placeholder:@"1000" keyboard:UIKeyboardTypeNumberPad completion:^(NSString *v) {
                if (!v.length) return;
                step[@"durationMs"] = @(MAX(10, v.integerValue));
                [self.store saveMacros:nil]; [self refreshPanelUI];
            }];
        }]];
    } else if ([type isEqualToString:@"setVariable"]) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"✏️ Sửa phép toán biến" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self editSetVariableStep:step isNew:NO];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"🔀 Gán / sửa điều kiện (IF)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self editConditionForStep:step];
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"⏲ Delay sau bước (%ld ms)", (long)[step[@"postDelayMs"] integerValue]]
                                              style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self promptTextWithTitle:@"Delay sau bước (ms)" message:nil
                     defaultValue:[NSString stringWithFormat:@"%ld", (long)[step[@"postDelayMs"] integerValue]]
                      placeholder:@"250" keyboard:UIKeyboardTypeNumberPad completion:^(NSString *v) {
            if (!v.length) return;
            step[@"postDelayMs"] = @(MAX(0, v.integerValue));
            [self.store saveMacros:nil]; [self refreshPanelUI];
        }];
    }]];

    if (index > 0) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"⬆️ Di chuyển lên" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [actions exchangeObjectAtIndex:(NSUInteger)index withObjectAtIndex:(NSUInteger)(index - 1)];
            [self.store saveMacros:nil]; [self refreshPanelUI];
        }]];
    }
    if (index + 1 < (NSInteger)actions.count) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"⬇️ Di chuyển xuống" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [actions exchangeObjectAtIndex:(NSUInteger)index withObjectAtIndex:(NSUInteger)(index + 1)];
            [self.store saveMacros:nil]; [self refreshPanelUI];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"🗑 Xóa bước" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [actions removeObjectAtIndex:(NSUInteger)index];
        [self.store saveMacros:nil]; [self refreshPanelUI];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:nil]];
    [self presentAlert:sheet];
}

- (void)editConditionForStep:(NSMutableDictionary *)step {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Điều kiện thực thi bước"
                                                                   message:[LCMacroStore summaryForCondition:step[@"condition"] templates:self.store.templates]
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Không có điều kiện (luôn chạy)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [step removeObjectForKey:@"condition"];
        [self.store saveMacros:nil]; [self refreshPanelUI];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Nếu THẤY ảnh mẫu → chạy" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self pickTemplateWithTitle:@"Chọn ảnh mẫu điều kiện" completion:^(NSString *tid) {
            if (!tid.length) return;
            step[@"condition"] = [@{@"type": @"templateVisible", @"templateId": tid, @"invert": @NO, @"onFalse": @"skip"} mutableCopy];
            [self.store saveMacros:nil]; [self refreshPanelUI];
        }];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Nếu KHÔNG thấy ảnh mẫu → chạy" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self pickTemplateWithTitle:@"Chọn ảnh mẫu điều kiện" completion:^(NSString *tid) {
            if (!tid.length) return;
            step[@"condition"] = [@{@"type": @"templateVisible", @"templateId": tid, @"invert": @YES, @"onFalse": @"skip"} mutableCopy];
            [self.store saveMacros:nil]; [self refreshPanelUI];
        }];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Nếu THẤY chữ OCR → chạy" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self promptTextWithTitle:@"Chữ điều kiện" message:nil defaultValue:@"" placeholder:@"Ví dụ: Hoàn thành"
                         keyboard:UIKeyboardTypeDefault completion:^(NSString *v) {
            if (!v.length) return;
            step[@"condition"] = [@{@"type": @"textVisible", @"text": v, @"ignoreDiacritics": @YES, @"invert": @NO, @"onFalse": @"skip"} mutableCopy];
            [self.store saveMacros:nil]; [self refreshPanelUI];
        }];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"So sánh biến (IF var op value)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        UIAlertController *al = [UIAlertController alertControllerWithTitle:@"Điều kiện biến"
                                                                    message:@"Toán tử: ==, !=, contains, >, >=, <, <="
                                                             preferredStyle:UIAlertControllerStyleAlert];
        NSDictionary *cur = [step[@"condition"] isKindOfClass:NSDictionary.class] ? step[@"condition"] : @{};
        [al addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = @"Tên biến"; tf.text = cur[@"variableName"] ?: @"count"; }];
        [al addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = @"Toán tử (==, !=, <, >)"; tf.text = cur[@"operator"] ?: @"=="; }];
        [al addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = @"Giá trị đích"; tf.text = cur[@"targetValue"] ?: @"0"; }];
        __weak UIAlertController *weakAl = al;
        [al addAction:[UIAlertAction actionWithTitle:@"Lưu" style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
            NSString *vn = weakAl.textFields[0].text ?: @"";
            NSString *op = weakAl.textFields[1].text ?: @"==";
            NSString *tv = weakAl.textFields[2].text ?: @"";
            [self endInputForAlert:weakAl];
            if (!vn.length) return;
            step[@"condition"] = [@{@"type": @"checkVariable", @"variableName": vn, @"operator": op, @"targetValue": tv, @"invert": @NO, @"onFalse": @"skip"} mutableCopy];
            [self.store saveMacros:nil]; [self refreshPanelUI];
        }]];
        [al addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:^(UIAlertAction *act) {
            [self endInputForAlert:weakAl];
        }]];
        [self presentAlert:al];
    }]];
    if ([step[@"condition"] isKindOfClass:NSMutableDictionary.class]) {
        NSMutableDictionary *cond = step[@"condition"];
        [sheet addAction:[UIAlertAction actionWithTitle:@"Khi SAI: Bỏ qua bước / Thoát lặp / Dừng" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            NSString *cur = cond[@"onFalse"] ?: @"skip";
            cond[@"onFalse"] = [cur isEqualToString:@"skip"] ? @"breakLoop" : ([cur isEqualToString:@"breakLoop"] ? @"stop" : @"skip");
            [self.store saveMacros:nil]; [self refreshPanelUI];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:nil]];
    [self presentAlert:sheet];
}

- (void)editActiveMacroLoopConfig {
    NSMutableDictionary *macro = [self activeMacro];
    if (!macro) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Cấu hình vòng lặp kịch bản"
                                                                   message:@"Số vòng = 0 nghĩa là lặp vô hạn đến khi bấm Dừng."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"Số vòng (0 = vô hạn)";
        tf.keyboardType = UIKeyboardTypeNumberPad;
        tf.text = [NSString stringWithFormat:@"%ld", (long)[macro[@"loopCount"] integerValue]];
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"Nghỉ giữa các vòng (ms)";
        tf.keyboardType = UIKeyboardTypeNumberPad;
        tf.text = [NSString stringWithFormat:@"%ld", (long)[macro[@"loopDelayMs"] integerValue]];
    }];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"Lưu" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSInteger lc = MAX(0, weakAlert.textFields[0].text.integerValue);
        NSInteger ld = MAX(0, weakAlert.textFields[1].text.integerValue);
        [self endInputForAlert:weakAlert];
        macro[@"loopCount"] = @(lc);
        macro[@"loopDelayMs"] = @(ld);
        [self.store saveMacros:nil];
        [self refreshPanelUI];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
        [self endInputForAlert:weakAlert];
    }]];
    [self presentAlert:alert];
}

#pragma mark - UITableViewDataSource / Delegate

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (self.selectedTab == 0) return (NSInteger)self.store.macros.count;
    if (self.selectedTab == 1) {
        NSArray *acts = [self activeMacro][@"actions"];
        return [acts isKindOfClass:NSArray.class] ? (NSInteger)acts.count : 0;
    }
    if (self.selectedTab == 2) return (NSInteger)self.sortedTemplateIds.count;
    return 0;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *reuse = @"LCMacroCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:reuse];
        cell.backgroundColor = UIColor.clearColor;
        cell.textLabel.textColor = UIColor.whiteColor;
        cell.textLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
        cell.detailTextLabel.font = [UIFont systemFontOfSize:11];
    }
    cell.imageView.image = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;

    if (self.selectedTab == 0) {
        NSDictionary *m = self.store.macros[(NSUInteger)indexPath.row];
        BOOL active = [m[@"id"] isEqualToString:self.selectedMacroId];
        cell.textLabel.text = [NSString stringWithFormat:@"%@%@", active ? @"✓ " : @"", m[@"name"] ?: @"Macro"];
        NSArray *acts = [m[@"actions"] isKindOfClass:NSArray.class] ? m[@"actions"] : @[];
        NSInteger lc = [m[@"loopCount"] integerValue];
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu bước · %@",
                                     (unsigned long)acts.count, lc > 0 ? [NSString stringWithFormat:@"%ld vòng", (long)lc] : @"vô hạn"];
        cell.accessoryType = active ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryDisclosureIndicator;
    } else if (self.selectedTab == 1) {
        NSArray *acts = [self activeMacro][@"actions"];
        NSDictionary *step = acts[(NSUInteger)indexPath.row];
        cell.textLabel.text = [NSString stringWithFormat:@"%ld. %@", (long)indexPath.row + 1,
                               [LCMacroStore summaryForStep:step templates:self.store.templates]];
        NSString *cond = [LCMacroStore summaryForCondition:step[@"condition"] templates:self.store.templates];
        NSInteger postMs = [step[@"postDelayMs"] integerValue];
        if (cond.length) {
            cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · nghỉ %ldms", cond, (long)postMs];
        } else {
            cell.detailTextLabel.text = [NSString stringWithFormat:@"Nghỉ sau bước: %ld ms", (long)postMs];
        }
    } else if (self.selectedTab == 2) {
        NSString *tid = self.sortedTemplateIds[(NSUInteger)indexPath.row];
        NSDictionary *meta = self.store.templates[tid];
        cell.textLabel.text = meta[@"name"] ?: tid;
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%ld×%ld px · Ngưỡng %.0f%%",
                                     (long)[meta[@"width"] integerValue], (long)[meta[@"height"] integerValue],
                                     [meta[@"threshold"] floatValue] * 100.0];
        cell.imageView.image = [self.store imageForTemplateId:tid];
        cell.imageView.contentMode = UIViewContentModeScaleAspectFit;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.selectedTab == 0) {
        NSMutableDictionary *m = self.store.macros[(NSUInteger)indexPath.row];
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:m[@"name"] ?: @"Macro"
                                                                       message:nil
                                                                preferredStyle:UIAlertControllerStyleActionSheet];
        [sheet addAction:[UIAlertAction actionWithTitle:@"✓ Chọn & sửa các bước" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            self.selectedMacroId = m[@"id"];
            self.tabControl.selectedSegmentIndex = 1;
            [self refreshPanelUI];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"▶ Chạy ngay kịch bản này" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            self.selectedMacroId = m[@"id"];
            [self closePanel];
            [self startExecution];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"✏️ Đổi tên" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self promptTextWithTitle:@"Đổi tên kịch bản" message:nil defaultValue:m[@"name"] ?: @"" placeholder:@"Tên"
                             keyboard:UIKeyboardTypeDefault completion:^(NSString *v) {
                if (!v.length) return;
                m[@"name"] = v;
                [self.store saveMacros:nil]; [self refreshPanelUI];
            }];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"📤 Xuất JSON (Copy kèm ảnh mẫu)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            NSError *err = nil;
            NSString *json = [self.store exportMacroAsJSON:m error:&err];
            if (!json) {
                [self showMessage:@"Xuất lỗi" body:err.localizedDescription ?: @"Không xuất được JSON."];
                return;
            }
            UIPasteboard.generalPasteboard.string = json;
            [self showMessage:@"Đã sao chép JSON" body:@"Đã copy kịch bản kèm ảnh mẫu base64 vào bộ nhớ tạm."];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"🗑 Xóa kịch bản" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            [self.store.macros removeObjectAtIndex:(NSUInteger)indexPath.row];
            [self.store saveMacros:nil];
            if ([self.selectedMacroId isEqualToString:m[@"id"]]) self.selectedMacroId = self.store.macros.firstObject[@"id"];
            [self refreshPanelUI];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:nil]];
        [self presentAlert:sheet];
    } else if (self.selectedTab == 1) {
        [self showStepOptionsAtIndex:indexPath.row];
    } else if (self.selectedTab == 2) {
        NSString *tid = self.sortedTemplateIds[(NSUInteger)indexPath.row];
        NSMutableDictionary *meta = self.store.templates[tid];
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:meta[@"name"] ?: tid
                                                                       message:nil
                                                                preferredStyle:UIAlertControllerStyleActionSheet];
        [sheet addAction:[UIAlertAction actionWithTitle:@"🎯 Thử nhận diện trên màn hình" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self testTemplateLive:tid];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"🎚 Đổi ngưỡng khớp (%.0f%%)", [meta[@"threshold"] floatValue] * 100.0]
                                                  style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self promptTextWithTitle:@"Ngưỡng khớp (%)" message:@"Nhập từ 55 đến 99 (mặc định 84):"
                         defaultValue:[NSString stringWithFormat:@"%.0f", [meta[@"threshold"] floatValue] * 100.0]
                          placeholder:@"84" keyboard:UIKeyboardTypeNumberPad completion:^(NSString *v) {
                if (!v.length) return;
                float pct = MAX(55.0f, MIN(99.0f, v.floatValue));
                meta[@"threshold"] = @(pct / 100.0f);
                [self.store saveTemplates:nil]; [self refreshPanelUI];
            }];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"✏️ Đổi tên ảnh mẫu" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self promptTextWithTitle:@"Đổi tên mẫu" message:nil defaultValue:meta[@"name"] ?: @"" placeholder:@"Tên"
                             keyboard:UIKeyboardTypeDefault completion:^(NSString *v) {
                if (!v.length) return;
                meta[@"name"] = v;
                [self.store saveTemplates:nil]; [self rebuildSortedTemplateIds]; [self refreshPanelUI];
            }];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"🗑 Xóa ảnh mẫu" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            [self.store deleteTemplateWithId:tid];
            [self rebuildSortedTemplateIds];
            [self refreshPanelUI];
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:nil]];
        [self presentAlert:sheet];
    }
}

#pragma mark - Execution Engine

- (void)toggleRun {
    if (self.running) {
        [self stopExecutionWithReason:@"Người dùng bấm dừng."];
    } else {
        [self startExecution];
    }
}

- (void)startExecution {
    NSMutableDictionary *macro = [self activeMacro];
    NSArray *actions = [macro[@"actions"] isKindOfClass:NSArray.class] ? macro[@"actions"] : nil;
    if (!macro || actions.count == 0) {
        [self openPanel];
        [self showMessage:@"Chưa có bước nào" body:@"Hãy tạo kịch bản và thêm ít nhất 1 bước trước khi chạy."];
        return;
    }

    self.panelBackdrop.hidden = YES;
    self.runGeneration++;
    self.running = YES;
    [self.runtimeVars removeAllObjects];
    [self.execStack removeAllObjects];
    [LCAutoClicker.shared setExternalAutomationActive:YES];

    [self pushExecutionFrameForMacro:macro];
    [self appendLog:[NSString stringWithFormat:@"▶ Bắt đầu [%@] (%lu bước)", macro[@"name"] ?: @"Macro", (unsigned long)actions.count]];
    [self updatePillStatus];

    NSUInteger gen = self.runGeneration;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self runNextStepForGeneration:gen];
    });
}

- (void)pushExecutionFrameForMacro:(NSDictionary *)macro {
    NSArray *actions = [macro[@"actions"] isKindOfClass:NSArray.class] ? macro[@"actions"] : @[];
    NSMutableDictionary *frame = [@{
        @"macro": macro,
        @"actions": actions,
        @"stepIndex": @0,
        @"loopIteration": @1,
        @"loopStack": [NSMutableArray array]
    } mutableCopy];
    [self.execStack addObject:frame];
}

- (void)stopExecutionWithReason:(NSString *)reason {
    BOOL wasRunning = self.running;
    self.runGeneration++;
    self.running = NO;
    [self.execStack removeAllObjects];
    if (wasRunning) {
        [LCAutoClicker.shared setExternalAutomationActive:NO];
        if (reason.length) [self appendLog:[NSString stringWithFormat:@"⏹ %@", reason]];
    }
    [self updatePillStatus];
}

- (BOOL)isAliveForGeneration:(NSUInteger)gen {
    return self.running && gen == self.runGeneration && self.overlayWindow && !self.overlayWindow.hidden;
}

- (void)runNextStepForGeneration:(NSUInteger)gen {
    if (![self isAliveForGeneration:gen]) return;

    while (self.execStack.count > 0) {
        NSMutableDictionary *frame = self.execStack.lastObject;
        NSArray *actions = frame[@"actions"];
        NSInteger idx = [frame[@"stepIndex"] integerValue];
        if (idx < (NSInteger)actions.count) break;

        // Reached end of this macro's actions; check macro-level loopCount.
        NSDictionary *macro = frame[@"macro"];
        NSInteger loopCount = [macro[@"loopCount"] integerValue];
        NSInteger iter = [frame[@"loopIteration"] integerValue];
        BOOL isTopLevel = (self.execStack.count == 1);
        if (isTopLevel && (loopCount == 0 || iter < loopCount)) {
            frame[@"stepIndex"] = @0;
            frame[@"loopIteration"] = @(iter + 1);
            [frame[@"loopStack"] removeAllObjects];
            NSInteger loopDelay = MAX(0, [macro[@"loopDelayMs"] integerValue]);
            [self updatePillStatus];
            if (loopDelay > 0) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(loopDelay * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    [self runNextStepForGeneration:gen];
                });
                return;
            }
            break;
        }
        [self.execStack removeLastObject];
    }

    if (self.execStack.count == 0) {
        [self stopExecutionWithReason:@"Hoàn thành kịch bản."];
        return;
    }

    NSMutableDictionary *frame = self.execStack.lastObject;
    NSArray *actions = frame[@"actions"];
    NSInteger idx = [frame[@"stepIndex"] integerValue];
    NSDictionary *step = actions[(NSUInteger)idx];
    [self updatePillStatus];

    NSInteger preDelay = MAX(0, [step[@"delayMs"] integerValue]);
    void (^beginStep)(void) = ^{
        if (![self isAliveForGeneration:gen]) return;
        [self evaluateCondition:step[@"condition"] generation:gen completion:^(BOOL passed) {
            if (![self isAliveForGeneration:gen]) return;
            if (!passed) {
                NSDictionary *cond = step[@"condition"];
                NSString *onFalse = [cond[@"onFalse"] isKindOfClass:NSString.class] ? cond[@"onFalse"] : @"skip";
                [self appendLog:[NSString stringWithFormat:@"B%ld điều kiện sai (%@)", (long)idx + 1, onFalse]];
                if ([onFalse isEqualToString:@"stop"]) {
                    [self stopExecutionWithReason:@"Dừng theo điều kiện."];
                    return;
                }
                if ([onFalse isEqualToString:@"breakLoop"]) {
                    [self breakEnclosingLoopInFrame:frame fromIndex:idx];
                } else {
                    frame[@"stepIndex"] = @(idx + 1);
                }
                dispatch_async(dispatch_get_main_queue(), ^{ [self runNextStepForGeneration:gen]; });
                return;
            }
            [self executeStep:step inFrame:frame atIndex:idx generation:gen];
        }];
    };

    if (preDelay > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(preDelay * NSEC_PER_MSEC)), dispatch_get_main_queue(), beginStep);
    } else {
        beginStep();
    }
}

- (void)breakEnclosingLoopInFrame:(NSMutableDictionary *)frame fromIndex:(NSInteger)idx {
    NSMutableArray *loopStack = frame[@"loopStack"];
    NSArray *actions = frame[@"actions"];
    if (loopStack.count > 0) [loopStack removeLastObject];
    NSInteger depth = 0;
    for (NSInteger i = idx + 1; i < (NSInteger)actions.count; i++) {
        NSString *t = actions[(NSUInteger)i][@"type"];
        if ([t isEqualToString:@"loopStart"]) depth++;
        else if ([t isEqualToString:@"loopEnd"]) {
            if (depth == 0) {
                frame[@"stepIndex"] = @(i + 1);
                return;
            }
            depth--;
        }
    }
    frame[@"stepIndex"] = @((NSInteger)actions.count);
}

- (void)finishStepInFrame:(NSMutableDictionary *)frame nextIndex:(NSInteger)nextIdx step:(NSDictionary *)step generation:(NSUInteger)gen {
    if (![self isAliveForGeneration:gen]) return;
    frame[@"stepIndex"] = @(nextIdx);
    NSInteger postDelay = MAX(0, [step[@"postDelayMs"] integerValue]);
    if (postDelay > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(postDelay * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            [self runNextStepForGeneration:gen];
        });
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self runNextStepForGeneration:gen];
        });
    }
}

- (void)evaluateCondition:(nullable NSDictionary *)cond generation:(NSUInteger)gen completion:(void (^)(BOOL passed))completion {
    if (![cond isKindOfClass:NSDictionary.class]) { completion(YES); return; }
    NSString *type = [cond[@"type"] isKindOfClass:NSString.class] ? cond[@"type"] : @"none";
    if (!type.length || [type isEqualToString:@"none"]) { completion(YES); return; }
    BOOL invert = [cond[@"invert"] boolValue];

    if ([type isEqualToString:@"checkVariable"]) {
        NSString *vn = cond[@"variableName"] ?: @"";
        NSString *op = cond[@"operator"] ?: @"==";
        NSString *tv = [LCMacroStore interpolateString:(cond[@"targetValue"] ?: @"") variables:self.runtimeVars];
        BOOL ok = [LCMacroStore evaluateVariable:(self.runtimeVars[vn] ?: @"") operatorName:op target:tv];
        completion(invert ? !ok : ok);
        return;
    }

    if ([type isEqualToString:@"templateVisible"]) {
        NSString *tid = cond[@"templateId"] ?: @"";
        CGRect roi = [LCMacroStore rectFromDictionary:cond[@"region"]];
        float th = [cond[@"threshold"] floatValue];
        [self findTemplateId:tid threshold:th region:roi timeoutMs:0 generation:gen completion:^(LCMacroTemplateMatch *match) {
            BOOL ok = (match != nil);
            completion(invert ? !ok : ok);
        }];
        return;
    }

    if ([type isEqualToString:@"textVisible"]) {
        NSString *target = [LCMacroStore interpolateString:(cond[@"text"] ?: @"") variables:self.runtimeVars];
        CGRect roi = [LCMacroStore rectFromDictionary:cond[@"region"]];
        BOOL ign = cond[@"ignoreDiacritics"] ? [cond[@"ignoreDiacritics"] boolValue] : YES;
        BOOL cs = [cond[@"caseSensitive"] boolValue];
        [self findText:target region:roi ignoreDiacritics:ign caseSensitive:cs timeoutMs:0 generation:gen completion:^(LCMacroOCRHit *hit) {
            BOOL ok = (hit != nil);
            completion(invert ? !ok : ok);
        }];
        return;
    }

    completion(YES);
}

- (void)executeStep:(NSDictionary *)step inFrame:(NSMutableDictionary *)frame atIndex:(NSInteger)idx generation:(NSUInteger)gen {
    NSString *type = [step[@"type"] isKindOfClass:NSString.class] ? step[@"type"] : @"";
    UIWindow *targetWindow = [LCAutoClicker.shared automationTargetWindow];

    if ([type isEqualToString:@"wait"]) {
        NSInteger ms = MAX(10, [step[@"durationMs"] integerValue]);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ms * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
        });
        return;
    }

    if ([type isEqualToString:@"tap"]) {
        CGPoint norm = CGPointMake([step[@"x"] doubleValue], [step[@"y"] doubleValue]);
        NSString *coordVar = [step[@"coordVar"] isKindOfClass:NSString.class] ? step[@"coordVar"] : @"";
        if (coordVar.length) {
            NSArray<NSString *> *parts = [(self.runtimeVars[coordVar] ?: @"") componentsSeparatedByString:@","];
            if (parts.count == 2) {
                norm = CGPointMake(parts[0].doubleValue, parts[1].doubleValue);
            } else {
                [self appendLog:[NSString stringWithFormat:@"B%ld bỏ qua: biến tọa độ $%@ trống", (long)idx + 1, coordVar]];
                [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
                return;
            }
        }
        [self tapNormalizedPoint:norm inWindow:targetWindow generation:gen completion:^(NSError *err) {
            if (err) [self appendLog:[NSString stringWithFormat:@"B%ld tap lỗi: %@", (long)idx + 1, err.localizedDescription]];
            [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
        }];
        return;
    }

    if ([type isEqualToString:@"swipe"]) {
        if (!targetWindow) {
            [self appendLog:[NSString stringWithFormat:@"B%ld không tìm thấy cửa sổ game.", (long)idx + 1]];
            [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
            return;
        }
        CGRect b = targetWindow.bounds;
        CGPoint p0 = CGPointMake(b.origin.x + [step[@"fromX"] doubleValue] * b.size.width,
                                 b.origin.y + [step[@"fromY"] doubleValue] * b.size.height);
        CGPoint p1 = CGPointMake(b.origin.x + [step[@"toX"] doubleValue] * b.size.width,
                                 b.origin.y + [step[@"toY"] doubleValue] * b.size.height);
        NSTimeInterval dur = MAX(0.2, [step[@"durationMs"] doubleValue] / 1000.0);
        [LCAutoClicker.shared dragInWindow:targetWindow from:p0 to:p1 duration:dur shouldCancel:^BOOL {
            return ![self isAliveForGeneration:gen];
        } completion:^(NSError *error) {
            if (error) [self appendLog:[NSString stringWithFormat:@"B%ld vuốt lỗi: %@", (long)idx + 1, error.localizedDescription]];
            [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
        }];
        return;
    }

    if ([type isEqualToString:@"tapTemplate"] || [type isEqualToString:@"findTemplate"]) {
        NSString *tid = step[@"templateId"] ?: @"";
        float th = [step[@"threshold"] floatValue];
        CGRect roi = [LCMacroStore rectFromDictionary:step[@"region"]];
        NSInteger timeout = MAX(0, [step[@"timeoutMs"] integerValue]);
        BOOL isTap = [type isEqualToString:@"tapTemplate"];
        [self findTemplateId:tid threshold:th region:roi timeoutMs:timeout generation:gen completion:^(LCMacroTemplateMatch *match) {
            if (![self isAliveForGeneration:gen]) return;
            NSString *saveVar = isTap ? (step[@"saveVar"] ?: @"") : (step[@"variableName"] ?: @"");
            if (!match) {
                if (saveVar.length) self.runtimeVars[saveVar] = @"";
                [self appendLog:[NSString stringWithFormat:@"B%ld không thấy mẫu [%@]", (long)idx + 1, self.store.templates[tid][@"name"] ?: tid]];
                [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
                return;
            }
            CGPoint pt = CGPointMake(
                MAX(0.0, MIN(1.0, CGRectGetMidX(match.normalizedRect) + [step[@"offsetX"] doubleValue])),
                MAX(0.0, MIN(1.0, CGRectGetMidY(match.normalizedRect) + [step[@"offsetY"] doubleValue]))
            );
            if (saveVar.length) {
                self.runtimeVars[saveVar] = [NSString stringWithFormat:@"%.4f,%.4f", pt.x, pt.y];
            }
            [self appendLog:[NSString stringWithFormat:@"B%ld thấy [%@] %.0f%% tại (%.0f%%,%.0f%%)",
                             (long)idx + 1, self.store.templates[tid][@"name"] ?: tid, match.score * 100.0, pt.x * 100.0, pt.y * 100.0]];
            if (!isTap) {
                [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
                return;
            }
            UIWindow *win = [LCAutoClicker.shared automationTargetWindow];
            [self tapNormalizedPoint:pt inWindow:win generation:gen completion:^(NSError *err) {
                if (err) [self appendLog:[NSString stringWithFormat:@"B%ld tap mẫu lỗi: %@", (long)idx + 1, err.localizedDescription]];
                [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
            }];
        }];
        return;
    }

    if ([type isEqualToString:@"tapText"]) {
        NSString *needle = [LCMacroStore interpolateString:(step[@"text"] ?: @"") variables:self.runtimeVars];
        CGRect roi = [LCMacroStore rectFromDictionary:step[@"region"]];
        NSInteger timeout = MAX(0, [step[@"timeoutMs"] integerValue]);
        BOOL ign = step[@"ignoreDiacritics"] ? [step[@"ignoreDiacritics"] boolValue] : YES;
        BOOL cs = [step[@"caseSensitive"] boolValue];
        [self findText:needle region:roi ignoreDiacritics:ign caseSensitive:cs timeoutMs:timeout generation:gen completion:^(LCMacroOCRHit *hit) {
            if (![self isAliveForGeneration:gen]) return;
            NSString *saveVar = step[@"saveVar"] ?: @"";
            if (!hit) {
                if (saveVar.length) self.runtimeVars[saveVar] = @"";
                [self appendLog:[NSString stringWithFormat:@"B%ld không thấy chữ \"%@\"", (long)idx + 1, needle]];
                [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
                return;
            }
            CGPoint pt = CGPointMake(CGRectGetMidX(hit.normalizedRect), CGRectGetMidY(hit.normalizedRect));
            if (saveVar.length) self.runtimeVars[saveVar] = [NSString stringWithFormat:@"%.4f,%.4f", pt.x, pt.y];
            [self appendLog:[NSString stringWithFormat:@"B%ld thấy chữ \"%@\" tại (%.0f%%,%.0f%%)",
                             (long)idx + 1, hit.text, pt.x * 100.0, pt.y * 100.0]];
            UIWindow *win = [LCAutoClicker.shared automationTargetWindow];
            [self tapNormalizedPoint:pt inWindow:win generation:gen completion:^(NSError *err) {
                [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
            }];
        }];
        return;
    }

    if ([type isEqualToString:@"readText"]) {
        CGRect roi = [LCMacroStore rectFromDictionary:step[@"region"]];
        NSString *varName = step[@"variableName"] ?: @"ocr";
        [self.captureSession captureFrameFromWindow:targetWindow completion:^(LCMacroFrame *captured, NSString *errMsg) {
            if (![self isAliveForGeneration:gen]) return;
            if (!captured) {
                [self appendLog:[NSString stringWithFormat:@"B%ld chụp OCR lỗi: %@", (long)idx + 1, errMsg ?: @""]];
                [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
                return;
            }
            dispatch_async(self.visionQueue, ^{
                NSError *ocrErr = nil;
                NSArray<LCMacroOCRHit *> *hits = [LCMacroVision recognizeTextInFrame:captured normalizedRegion:roi error:&ocrErr];
                NSMutableArray<NSString *> *parts = [NSMutableArray array];
                for (LCMacroOCRHit *h in hits ?: @[]) [parts addObject:h.text];
                NSString *joined = [parts componentsJoinedByString:@" "];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (![self isAliveForGeneration:gen]) return;
                    self.runtimeVars[varName] = joined;
                    [self appendLog:[NSString stringWithFormat:@"B%ld OCR $%@ = \"%@\"", (long)idx + 1, varName, joined]];
                    [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
                });
            });
        }];
        return;
    }

    if ([type isEqualToString:@"setVariable"]) {
        NSString *vn = step[@"variableName"] ?: @"";
        NSString *op = [step[@"operation"] isKindOfClass:NSString.class] ? step[@"operation"] : @"set";
        NSString *rawVal = [LCMacroStore interpolateString:(step[@"value"] ?: @"") variables:self.runtimeVars];
        if (vn.length) {
            NSString *cur = self.runtimeVars[vn] ?: @"";
            if ([op isEqualToString:@"append"]) {
                self.runtimeVars[vn] = [cur stringByAppendingString:rawVal];
            } else if ([op isEqualToString:@"add"] || [op isEqualToString:@"sub"] || [op isEqualToString:@"mul"] || [op isEqualToString:@"div"]) {
                double a = cur.doubleValue;
                double b = rawVal.doubleValue;
                double res = a;
                if ([op isEqualToString:@"add"]) res = a + b;
                else if ([op isEqualToString:@"sub"]) res = a - b;
                else if ([op isEqualToString:@"mul"]) res = a * b;
                else if ([op isEqualToString:@"div"]) res = (fabs(b) > 1e-9) ? (a / b) : a;
                self.runtimeVars[vn] = (fabs(res - round(res)) < 1e-6)
                    ? [NSString stringWithFormat:@"%.0f", round(res)]
                    : [NSString stringWithFormat:@"%.4f", res];
            } else {
                self.runtimeVars[vn] = rawVal;
            }
            [self appendLog:[NSString stringWithFormat:@"B%ld $%@ = %@", (long)idx + 1, vn, self.runtimeVars[vn]]];
        }
        [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
        return;
    }

    if ([type isEqualToString:@"loopStart"]) {
        NSInteger maxC = MAX(0, [step[@"maxCount"] integerValue]);
        NSMutableArray *loopStack = frame[@"loopStack"];
        [loopStack addObject:[@{@"startIndex": @(idx), @"remaining": @(maxC == 0 ? -1 : maxC - 1)} mutableCopy]];
        [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
        return;
    }

    if ([type isEqualToString:@"loopEnd"]) {
        NSMutableArray *loopStack = frame[@"loopStack"];
        NSMutableDictionary *topLoop = loopStack.lastObject;
        if (topLoop) {
            NSInteger rem = [topLoop[@"remaining"] integerValue];
            if (rem == -1 || rem > 0) {
                if (rem > 0) topLoop[@"remaining"] = @(rem - 1);
                NSInteger startIdx = [topLoop[@"startIndex"] integerValue];
                [self finishStepInFrame:frame nextIndex:startIdx + 1 step:step generation:gen];
                return;
            }
            [loopStack removeLastObject];
        }
        [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
        return;
    }

    if ([type isEqualToString:@"runMacro"]) {
        NSString *subId = step[@"macroId"] ?: @"";
        NSDictionary *sub = [self macroById:subId];
        frame[@"stepIndex"] = @(idx + 1);
        if (sub && self.execStack.count < 8) {
            [self appendLog:[NSString stringWithFormat:@"B%ld gọi [%@]", (long)idx + 1, sub[@"name"] ?: subId]];
            [self pushExecutionFrameForMacro:sub];
        } else {
            [self appendLog:[NSString stringWithFormat:@"B%ld bỏ qua RunMacro (không thấy hoặc lồng quá sâu)", (long)idx + 1]];
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [self runNextStepForGeneration:gen]; });
        return;
    }

    if ([type isEqualToString:@"httpRequest"]) {
        NSString *urlStr = [LCMacroStore interpolateString:(step[@"url"] ?: @"") variables:self.runtimeVars];
        NSURL *url = [NSURL URLWithString:urlStr];
        if (!url || !url.scheme.length) {
            [self appendLog:[NSString stringWithFormat:@"B%ld URL không hợp lệ: %@", (long)idx + 1, urlStr]];
            [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
            return;
        }
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:10.0];
        NSString *methodStr = [step[@"method"] isKindOfClass:NSString.class] ? (NSString *)step[@"method"] : nil;
        req.HTTPMethod = methodStr.length ? methodStr : @"GET";
        NSString *bodyStr = [LCMacroStore interpolateString:(step[@"body"] ?: @"") variables:self.runtimeVars];
        if (bodyStr.length && ![req.HTTPMethod isEqualToString:@"GET"]) {
            req.HTTPBody = [bodyStr dataUsingEncoding:NSUTF8StringEncoding];
            [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        }
        NSString *saveVar = step[@"saveVar"] ?: @"";
        [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (![self isAliveForGeneration:gen]) return;
                if (err) {
                    [self appendLog:[NSString stringWithFormat:@"B%ld HTTP lỗi: %@", (long)idx + 1, err.localizedDescription]];
                } else {
                    NSString *respText = data ? ([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"") : @"";
                    if (saveVar.length) self.runtimeVars[saveVar] = respText;
                    NSInteger code = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
                    [self appendLog:[NSString stringWithFormat:@"B%ld HTTP %ld (%lu bytes)", (long)idx + 1, (long)code, (unsigned long)data.length]];
                }
                [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
            });
        }] resume];
        return;
    }

    if ([type isEqualToString:@"endMacro"]) {
        [self.execStack removeLastObject];
        if (self.execStack.count == 0) {
            [self stopExecutionWithReason:@"Gặp bước EndMacro."];
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{ [self runNextStepForGeneration:gen]; });
        }
        return;
    }

    [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
}

#pragma mark - Vision Polling & Touch Helpers

- (void)tapNormalizedPoint:(CGPoint)norm
                  inWindow:(nullable UIWindow *)window
                generation:(NSUInteger)gen
                completion:(void (^)(NSError * _Nullable error))completion {
    if (!window) {
        completion([NSError errorWithDomain:@"LCMacro" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Không tìm thấy cửa sổ game."}]);
        return;
    }
    CGRect b = window.bounds;
    CGPoint pt = CGPointMake(
        b.origin.x + MAX(0.002, MIN(0.998, norm.x)) * b.size.width,
        b.origin.y + MAX(0.002, MIN(0.998, norm.y)) * b.size.height
    );
    [LCAutoClicker.shared tapInWindow:window point:pt shouldCancel:^BOOL {
        return ![self isAliveForGeneration:gen];
    } completion:completion];
}

- (void)findTemplateId:(NSString *)templateId
             threshold:(float)overrideThreshold
                region:(CGRect)region
             timeoutMs:(NSInteger)timeoutMs
            generation:(NSUInteger)gen
            completion:(void (^)(LCMacroTemplateMatch * _Nullable match))completion {
    NSDictionary *meta = self.store.templates[templateId];
    NSInteger tw = 0, th = 0;
    NSData *tmplRGBA = meta ? [self.store rgbaDataForTemplateId:templateId outWidth:&tw outHeight:&th] : nil;
    if (!tmplRGBA) {
        completion(nil);
        return;
    }
    float threshold = overrideThreshold > 0.1f ? overrideThreshold : [meta[@"threshold"] floatValue];
    if (threshold <= 0.1f) threshold = 0.84f;
    NSInteger capW = [meta[@"captureWidth"] integerValue];
    NSInteger capH = [meta[@"captureHeight"] integerValue];
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + MAX(0.0, (double)timeoutMs / 1000.0);

    [self pollTemplateRGBA:tmplRGBA width:tw height:th captureW:capW captureH:capH
                 threshold:threshold region:region deadline:deadline generation:gen completion:completion];
}

- (void)pollTemplateRGBA:(NSData *)tmplRGBA
                   width:(NSInteger)tw
                  height:(NSInteger)th
                captureW:(NSInteger)capW
                captureH:(NSInteger)capH
               threshold:(float)threshold
                  region:(CGRect)region
                deadline:(NSTimeInterval)deadline
              generation:(NSUInteger)gen
              completion:(void (^)(LCMacroTemplateMatch * _Nullable match))completion {
    if (![self isAliveForGeneration:gen]) { completion(nil); return; }
    UIWindow *target = [LCAutoClicker.shared automationTargetWindow];
    [self.captureSession captureFrameFromWindow:target completion:^(LCMacroFrame *captured, NSString *errMsg) {
        if (![self isAliveForGeneration:gen]) { completion(nil); return; }
        if (!captured) {
            if (NSProcessInfo.processInfo.systemUptime >= deadline) { completion(nil); return; }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(220 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                [self pollTemplateRGBA:tmplRGBA width:tw height:th captureW:capW captureH:capH
                             threshold:threshold region:region deadline:deadline generation:gen completion:completion];
            });
            return;
        }
        dispatch_async(self.visionQueue, ^{
            NSArray<LCMacroTemplateMatch *> *hits = [LCMacroVision findTemplateData:tmplRGBA
                                                                              width:tw height:th
                                                                       captureWidth:capW captureHeight:capH
                                                                            inFrame:captured
                                                                   normalizedRegion:region
                                                                          threshold:threshold
                                                                         maxResults:1
                                                                          sortOrder:LCMSortByScore];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (![self isAliveForGeneration:gen]) { completion(nil); return; }
                if (hits.firstObject) {
                    completion(hits.firstObject);
                    return;
                }
                if (NSProcessInfo.processInfo.systemUptime >= deadline) {
                    completion(nil);
                    return;
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(220 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    [self pollTemplateRGBA:tmplRGBA width:tw height:th captureW:capW captureH:capH
                                 threshold:threshold region:region deadline:deadline generation:gen completion:completion];
                });
            });
        });
    }];
}

- (void)findText:(NSString *)targetText
          region:(CGRect)region
ignoreDiacritics:(BOOL)ignoreDiacritics
   caseSensitive:(BOOL)caseSensitive
       timeoutMs:(NSInteger)timeoutMs
      generation:(NSUInteger)gen
      completion:(void (^)(LCMacroOCRHit * _Nullable hit))completion {
    NSString *foldedNeedle = [LCMacroVision foldText:targetText ignoreDiacritics:ignoreDiacritics caseSensitive:caseSensitive];
    if (!foldedNeedle.length) { completion(nil); return; }
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + MAX(0.0, (double)timeoutMs / 1000.0);
    [self pollTextNeedle:foldedNeedle region:region ignoreDiacritics:ignoreDiacritics
           caseSensitive:caseSensitive deadline:deadline generation:gen completion:completion];
}

- (void)pollTextNeedle:(NSString *)foldedNeedle
                region:(CGRect)region
      ignoreDiacritics:(BOOL)ignoreDiacritics
         caseSensitive:(BOOL)caseSensitive
              deadline:(NSTimeInterval)deadline
            generation:(NSUInteger)gen
            completion:(void (^)(LCMacroOCRHit * _Nullable hit))completion {
    if (![self isAliveForGeneration:gen]) { completion(nil); return; }
    UIWindow *target = [LCAutoClicker.shared automationTargetWindow];
    [self.captureSession captureFrameFromWindow:target completion:^(LCMacroFrame *captured, NSString *errMsg) {
        if (![self isAliveForGeneration:gen]) { completion(nil); return; }
        if (!captured) {
            if (NSProcessInfo.processInfo.systemUptime >= deadline) { completion(nil); return; }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(280 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                [self pollTextNeedle:foldedNeedle region:region ignoreDiacritics:ignoreDiacritics
                       caseSensitive:caseSensitive deadline:deadline generation:gen completion:completion];
            });
            return;
        }
        dispatch_async(self.visionQueue, ^{
            NSArray<LCMacroOCRHit *> *hits = [LCMacroVision recognizeTextInFrame:captured normalizedRegion:region error:nil];
            LCMacroOCRHit *matched = nil;
            for (LCMacroOCRHit *h in hits ?: @[]) {
                NSString *hay = [LCMacroVision foldText:h.text ignoreDiacritics:ignoreDiacritics caseSensitive:caseSensitive];
                if ([hay rangeOfString:foldedNeedle].location != NSNotFound) {
                    matched = h;
                    break;
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (![self isAliveForGeneration:gen]) { completion(nil); return; }
                if (matched) { completion(matched); return; }
                if (NSProcessInfo.processInfo.systemUptime >= deadline) { completion(nil); return; }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(280 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    [self pollTextNeedle:foldedNeedle region:region ignoreDiacritics:ignoreDiacritics
                           caseSensitive:caseSensitive deadline:deadline generation:gen completion:completion];
                });
            });
        });
    }];
}

@end
