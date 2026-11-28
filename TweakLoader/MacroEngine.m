#import "MacroEngine.h"
#import "MacroCore.h"
#import "AutoClicker.h"
#import <math.h>

static UIColor *LCMColorHex(uint32_t hex, CGFloat alpha) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0
                           green:((hex >> 8) & 0xFF) / 255.0
                            blue:(hex & 0xFF) / 255.0
                           alpha:alpha];
}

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

#pragma mark - Interactive Visual Picker (Point / Swipe / 4-Corner Resizable Box)

typedef NS_ENUM(NSInteger, LCMacroPickerMode) {
    LCMacroPickerPoint = 0,
    LCMacroPickerSwipe = 1,
    LCMacroPickerBox = 2
};

typedef NS_ENUM(NSInteger, LCMacroBoxDragKind) {
    LCMacroBoxDragNone = 0,
    LCMacroBoxDragCreate,
    LCMacroBoxDragMove,
    LCMacroBoxDragTL,
    LCMacroBoxDragTR,
    LCMacroBoxDragBL,
    LCMacroBoxDragBR
};

@interface LCMacroVisualPickerView : UIView
@property (nonatomic, assign) LCMacroPickerMode mode;
@property (nonatomic, strong) UIImage *displayImage;
@property (nonatomic, assign) NSInteger pixelWidth;
@property (nonatomic, assign) NSInteger pixelHeight;
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) CAShapeLayer *dimMaskLayer;
@property (nonatomic, strong) CAShapeLayer *shapeLayer;
@property (nonatomic, strong) CAShapeLayer *handlesLayer;
@property (nonatomic, strong) UILabel *instructionLabel;
@property (nonatomic, strong) UIButton *confirmBtn;
@property (nonatomic, strong, nullable) UIButton *fullScreenBtn;
@property (nonatomic, strong, nullable) UIButton *retakeBtn;
@property (nonatomic, assign) BOOL allowFullScreen;
@property (nonatomic, assign) BOOL hasSelection;
@property (nonatomic, assign) CGPoint pointA;
@property (nonatomic, assign) CGPoint pointB;
@property (nonatomic, assign) BOOL hasPointA;
@property (nonatomic, assign) CGRect normalizedBox;
@property (nonatomic, assign) LCMacroBoxDragKind dragKind;
@property (nonatomic, assign) CGPoint dragAnchorNorm;
@property (nonatomic, assign) CGRect dragInitialBox;
@property (nonatomic, copy, nullable) void (^onComplete)(BOOL confirmed, CGPoint pA, CGPoint pB, CGRect box);
@property (nonatomic, copy, nullable) void (^onRetakeRequested)(void);
@end

@implementation LCMacroVisualPickerView

- (instancetype)initWithFrame:(CGRect)frame
                        image:(UIImage *)image
                   pixelWidth:(NSInteger)pxW
                  pixelHeight:(NSInteger)pxH
                         mode:(LCMacroPickerMode)mode
                   initialBox:(CGRect)initialBox
                        title:(NSString *)title
              allowFullScreen:(BOOL)allowFullScreen
                  allowRetake:(BOOL)allowRetake {
    self = [super initWithFrame:frame];
    if (self) {
        _mode = mode;
        _displayImage = image;
        _pixelWidth = pxW > 0 ? pxW : (NSInteger)(image.size.width * image.scale);
        _pixelHeight = pxH > 0 ? pxH : (NSInteger)(image.size.height * image.scale);
        _allowFullScreen = allowFullScreen;
        self.backgroundColor = LCMColorHex(0x0B0E17, 0.96);
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

        _imageView = [[UIImageView alloc] initWithImage:image];
        _imageView.contentMode = UIViewContentModeScaleAspectFit;
        _imageView.userInteractionEnabled = YES;
        [self addSubview:_imageView];

        _dimMaskLayer = [CAShapeLayer layer];
        _dimMaskLayer.fillRule = kCAFillRuleEvenOdd;
        _dimMaskLayer.fillColor = [UIColor colorWithWhite:0.0 alpha:0.52].CGColor;
        [_imageView.layer addSublayer:_dimMaskLayer];

        _shapeLayer = [CAShapeLayer layer];
        _shapeLayer.strokeColor = LCMColorHex(0x10B981, 1.0).CGColor;
        _shapeLayer.fillColor = LCMColorHex(0x10B981, 0.10).CGColor;
        _shapeLayer.lineWidth = 2.2;
        [_imageView.layer addSublayer:_shapeLayer];

        _handlesLayer = [CAShapeLayer layer];
        _handlesLayer.strokeColor = LCMColorHex(0x10B981, 1.0).CGColor;
        _handlesLayer.fillColor = UIColor.whiteColor.CGColor;
        _handlesLayer.lineWidth = 2.5;
        [_imageView.layer addSublayer:_handlesLayer];

        UIView *topBar = [[UIView alloc] initWithFrame:CGRectZero];
        topBar.tag = 101;
        topBar.backgroundColor = LCMColorHex(0x111827, 0.95);
        [self addSubview:topBar];

        _instructionLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _instructionLabel.textColor = UIColor.whiteColor;
        _instructionLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        _instructionLabel.numberOfLines = 2;
        _instructionLabel.textAlignment = NSTextAlignmentCenter;
        _instructionLabel.text = title;
        [topBar addSubview:_instructionLabel];

        if (allowRetake) {
            _retakeBtn = [self makeBarButton:@"📷 Chụp mới" color:LCMColorHex(0x2563EB, 1.0) action:@selector(handleRetake)];
            _retakeBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
            [topBar addSubview:_retakeBtn];
        }

        UIView *bottomBar = [[UIView alloc] initWithFrame:CGRectZero];
        bottomBar.tag = 102;
        bottomBar.backgroundColor = LCMColorHex(0x111827, 0.96);
        [self addSubview:bottomBar];

        UIButton *cancelBtn = [self makeBarButton:@"Hủy" color:LCMColorHex(0x475569, 1.0) action:@selector(handleCancel)];
        cancelBtn.tag = 201;
        [bottomBar addSubview:cancelBtn];

        if (allowFullScreen) {
            _fullScreenBtn = [self makeBarButton:@"Toàn màn hình" color:LCMColorHex(0xD97706, 1.0) action:@selector(handleFullScreen)];
            [bottomBar addSubview:_fullScreenBtn];
        }

        _confirmBtn = [self makeBarButton:@"✓ Xác nhận" color:LCMColorHex(0x16A34A, 1.0) action:@selector(handleConfirm)];
        [bottomBar addSubview:_confirmBtn];

        if (mode == LCMacroPickerBox && initialBox.size.width > 0.01 && initialBox.size.height > 0.01) {
            _normalizedBox = CGRectIntersection(CGRectMake(0, 0, 1, 1), initialBox);
            _hasPointA = YES;
            _hasSelection = YES;
            [self updateBoxStatusLabel];
        } else {
            _confirmBtn.enabled = NO;
            _confirmBtn.alpha = 0.45;
        }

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
    btn.layer.cornerRadius = 10.0;
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    UIEdgeInsets safe = self.safeAreaInsets;
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat topH = safe.top + 52.0;
    CGFloat botH = safe.bottom + 62.0;

    UIView *topBar = [self viewWithTag:101];
    topBar.frame = CGRectMake(0, 0, w, topH);
    if (self.retakeBtn) {
        self.retakeBtn.frame = CGRectMake(w - 104, safe.top + 10, 94, 32);
        self.instructionLabel.frame = CGRectMake(12, safe.top + 4, w - 122, 44);
    } else {
        self.instructionLabel.frame = CGRectMake(12, safe.top + 4, w - 24, 44);
    }

    UIView *bottomBar = [self viewWithTag:102];
    bottomBar.frame = CGRectMake(0, h - botH, w, botH);
    UIView *cancelBtn = [bottomBar viewWithTag:201];
    CGFloat pad = 12.0;
    CGFloat btnY = 10.0;
    CGFloat btnH = 42.0;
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
    self.dimMaskLayer.frame = self.imageView.bounds;
    self.shapeLayer.frame = self.imageView.bounds;
    self.handlesLayer.frame = self.imageView.bounds;
    [self redrawOverlay];
}

- (CGRect)imageDisplayRect {
    CGSize imgSz = self.displayImage.size;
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
    CGFloat nx = MAX(0.0, MIN(1.0, (pt.x - imgRect.origin.x) / imgRect.size.width));
    CGFloat ny = MAX(0.0, MIN(1.0, (pt.y - imgRect.origin.y) / imgRect.size.height));
    if (outPt) *outPt = CGPointMake(nx, ny);
    return YES;
}

- (CGPoint)viewPointFromNormalized:(CGPoint)norm {
    CGRect imgRect = [self imageDisplayRect];
    return CGPointMake(imgRect.origin.x + norm.x * imgRect.size.width,
                       imgRect.origin.y + norm.y * imgRect.size.height);
}

- (CGRect)viewRectFromNormalizedBox:(CGRect)box {
    CGRect imgRect = [self imageDisplayRect];
    return CGRectMake(imgRect.origin.x + box.origin.x * imgRect.size.width,
                      imgRect.origin.y + box.origin.y * imgRect.size.height,
                      box.size.width * imgRect.size.width,
                      box.size.height * imgRect.size.height);
}

- (void)updateBoxStatusLabel {
    NSInteger pxW = (NSInteger)llround(self.normalizedBox.size.width * (double)self.pixelWidth);
    NSInteger pxH = (NSInteger)llround(self.normalizedBox.size.height * (double)self.pixelHeight);
    self.hasSelection = (pxW >= 6 && pxH >= 6);
    self.confirmBtn.enabled = self.hasSelection;
    self.confirmBtn.alpha = self.hasSelection ? 1.0 : 0.45;
    self.instructionLabel.text = [NSString stringWithFormat:@"%ld × %ld px · Kéo 4 góc để chỉnh cỡ, kéo trong khung để di chuyển",
                                  (long)pxW, (long)pxH];
}

- (void)handlePointTap:(UITapGestureRecognizer *)tap {
    CGPoint loc = [tap locationInView:self.imageView];
    CGPoint norm = CGPointZero;
    if (![self normalizedPointFromViewPoint:loc outPoint:&norm]) return;

    if (self.mode == LCMacroPickerPoint) {
        self.pointA = norm;
        self.hasSelection = YES;
        self.instructionLabel.text = [NSString stringWithFormat:@"Điểm chọn: (%.1f%%, %.1f%%) · Chạm nơi khác để đổi", norm.x * 100.0, norm.y * 100.0];
    } else if (self.mode == LCMacroPickerSwipe) {
        if (!self.hasPointA || self.hasSelection) {
            self.pointA = norm;
            self.hasPointA = YES;
            self.hasSelection = NO;
            self.instructionLabel.text = [NSString stringWithFormat:@"Điểm đầu (%.0f%%, %.0f%%) → Chạm điểm cuối", norm.x * 100.0, norm.y * 100.0];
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

static CGFloat LCMDist(CGPoint a, CGPoint b) {
    return hypot(a.x - b.x, a.y - b.y);
}

- (void)handleBoxPan:(UIPanGestureRecognizer *)pan {
    CGPoint loc = [pan locationInView:self.imageView];
    CGPoint norm = CGPointZero;
    if (![self normalizedPointFromViewPoint:loc outPoint:&norm]) return;

    if (pan.state == UIGestureRecognizerStateBegan) {
        self.dragKind = LCMacroBoxDragCreate;
        if (self.hasSelection && self.normalizedBox.size.width > 0.005) {
            CGRect vr = [self viewRectFromNormalizedBox:self.normalizedBox];
            CGPoint tl = CGPointMake(CGRectGetMinX(vr), CGRectGetMinY(vr));
            CGPoint tr = CGPointMake(CGRectGetMaxX(vr), CGRectGetMinY(vr));
            CGPoint bl = CGPointMake(CGRectGetMinX(vr), CGRectGetMaxY(vr));
            CGPoint br = CGPointMake(CGRectGetMaxX(vr), CGRectGetMaxY(vr));
            CGFloat grab = 30.0;
            if (LCMDist(loc, tl) <= grab) {
                self.dragKind = LCMacroBoxDragTL;
                self.dragAnchorNorm = CGPointMake(CGRectGetMaxX(self.normalizedBox), CGRectGetMaxY(self.normalizedBox));
            } else if (LCMDist(loc, tr) <= grab) {
                self.dragKind = LCMacroBoxDragTR;
                self.dragAnchorNorm = CGPointMake(CGRectGetMinX(self.normalizedBox), CGRectGetMaxY(self.normalizedBox));
            } else if (LCMDist(loc, bl) <= grab) {
                self.dragKind = LCMacroBoxDragBL;
                self.dragAnchorNorm = CGPointMake(CGRectGetMaxX(self.normalizedBox), CGRectGetMinY(self.normalizedBox));
            } else if (LCMDist(loc, br) <= grab) {
                self.dragKind = LCMacroBoxDragBR;
                self.dragAnchorNorm = CGPointMake(CGRectGetMinX(self.normalizedBox), CGRectGetMinY(self.normalizedBox));
            } else if (CGRectContainsPoint(CGRectInset(vr, -6, -6), loc)) {
                self.dragKind = LCMacroBoxDragMove;
                self.dragAnchorNorm = norm;
                self.dragInitialBox = self.normalizedBox;
            }
        }
        if (self.dragKind == LCMacroBoxDragCreate) {
            self.dragAnchorNorm = norm;
            self.normalizedBox = CGRectMake(norm.x, norm.y, 0, 0);
            self.hasPointA = YES;
        }
    } else if (pan.state == UIGestureRecognizerStateChanged || pan.state == UIGestureRecognizerStateEnded) {
        if (self.dragKind == LCMacroBoxDragMove) {
            CGFloat dx = norm.x - self.dragAnchorNorm.x;
            CGFloat dy = norm.y - self.dragAnchorNorm.y;
            CGFloat w = self.dragInitialBox.size.width;
            CGFloat h = self.dragInitialBox.size.height;
            CGFloat nx = MAX(0.0, MIN(1.0 - w, self.dragInitialBox.origin.x + dx));
            CGFloat ny = MAX(0.0, MIN(1.0 - h, self.dragInitialBox.origin.y + dy));
            self.normalizedBox = CGRectMake(nx, ny, w, h);
        } else {
            CGFloat x0 = MIN(self.dragAnchorNorm.x, norm.x);
            CGFloat y0 = MIN(self.dragAnchorNorm.y, norm.y);
            CGFloat w = fabs(norm.x - self.dragAnchorNorm.x);
            CGFloat h = fabs(norm.y - self.dragAnchorNorm.y);
            self.normalizedBox = CGRectMake(x0, y0, w, h);
        }
        [self updateBoxStatusLabel];
    }
    [self redrawOverlay];
}

- (void)redrawOverlay {
    UIBezierPath *path = [UIBezierPath bezierPath];
    UIBezierPath *handles = [UIBezierPath bezierPath];
    UIBezierPath *dimPath = nil;

    if (self.mode == LCMacroPickerPoint && self.hasSelection) {
        CGPoint p = [self viewPointFromNormalized:self.pointA];
        [path appendPath:[UIBezierPath bezierPathWithOvalInRect:CGRectMake(p.x - 14, p.y - 14, 28, 28)]];
        [path moveToPoint:CGPointMake(p.x - 22, p.y)];
        [path addLineToPoint:CGPointMake(p.x + 22, p.y)];
        [path moveToPoint:CGPointMake(p.x, p.y - 22)];
        [path addLineToPoint:CGPointMake(p.x, p.y + 22)];
    } else if (self.mode == LCMacroPickerSwipe && self.hasPointA) {
        CGPoint a = [self viewPointFromNormalized:self.pointA];
        [path appendPath:[UIBezierPath bezierPathWithOvalInRect:CGRectMake(a.x - 10, a.y - 10, 20, 20)]];
        if (self.hasSelection) {
            CGPoint b = [self viewPointFromNormalized:self.pointB];
            [path moveToPoint:a];
            [path addLineToPoint:b];
            [handles appendPath:[UIBezierPath bezierPathWithOvalInRect:CGRectMake(b.x - 8, b.y - 8, 16, 16)]];
        }
    } else if (self.mode == LCMacroPickerBox && self.hasPointA && self.normalizedBox.size.width > 0.002) {
        CGRect vr = [self viewRectFromNormalizedBox:self.normalizedBox];
        [path appendPath:[UIBezierPath bezierPathWithRect:vr]];

        dimPath = [UIBezierPath bezierPathWithRect:[self imageDisplayRect]];
        [dimPath appendPath:[UIBezierPath bezierPathWithRect:vr]];

        CGFloat r = 7.5;
        CGPoint corners[4] = {
            CGPointMake(CGRectGetMinX(vr), CGRectGetMinY(vr)),
            CGPointMake(CGRectGetMaxX(vr), CGRectGetMinY(vr)),
            CGPointMake(CGRectGetMinX(vr), CGRectGetMaxY(vr)),
            CGPointMake(CGRectGetMaxX(vr), CGRectGetMaxY(vr))
        };
        for (int i = 0; i < 4; i++) {
            [handles appendPath:[UIBezierPath bezierPathWithOvalInRect:CGRectMake(corners[i].x - r, corners[i].y - r, r * 2, r * 2)]];
        }
    }

    self.dimMaskLayer.path = dimPath.CGPath;
    self.shapeLayer.path = path.CGPath;
    self.handlesLayer.path = handles.CGPath;
}

- (void)handleRetake {
    void (^cb)(void) = self.onRetakeRequested;
    [self removeFromSuperview];
    if (cb) cb();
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

#pragma mark - Custom Card Cells (Macro Card, Step Card, Template Grid Card)

@interface LCMacroCardCell : UITableViewCell
@property (nonatomic, strong) UIView *cardView;
@property (nonatomic, strong) UIView *iconCircle;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *metaLabel;
@property (nonatomic, strong) UILabel *badgeLabel;
@property (nonatomic, strong) UIButton *playButton;
@property (nonatomic, strong) UIButton *moreButton;
@property (nonatomic, copy, nullable) void (^onPlayTapped)(void);
@property (nonatomic, copy, nullable) void (^onMoreTapped)(void);
@end

@implementation LCMacroCardCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        self.selectionStyle = UITableViewCellSelectionStyleNone;

        _cardView = [[UIView alloc] initWithFrame:CGRectZero];
        _cardView.backgroundColor = UIColor.whiteColor;
        _cardView.layer.cornerRadius = 14.0;
        _cardView.layer.borderWidth = 1.0;
        _cardView.layer.borderColor = LCMColorHex(0xE2E8F0, 1.0).CGColor;
        [self.contentView addSubview:_cardView];

        _iconCircle = [[UIView alloc] initWithFrame:CGRectZero];
        _iconCircle.layer.cornerRadius = 21.0;
        [_cardView addSubview:_iconCircle];

        _iconView = [[UIImageView alloc] initWithFrame:CGRectZero];
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        _iconView.tintColor = UIColor.whiteColor;
        [_iconCircle addSubview:_iconView];

        _nameLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _nameLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
        _nameLabel.textColor = LCMColorHex(0x0F172A, 1.0);
        [_cardView addSubview:_nameLabel];

        _metaLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _metaLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        _metaLabel.textColor = LCMColorHex(0x64748B, 1.0);
        [_cardView addSubview:_metaLabel];

        _badgeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _badgeLabel.font = [UIFont systemFontOfSize:10 weight:UIFontWeightBold];
        _badgeLabel.textAlignment = NSTextAlignmentCenter;
        _badgeLabel.layer.cornerRadius = 6.0;
        _badgeLabel.clipsToBounds = YES;
        [_cardView addSubview:_badgeLabel];

        _moreButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [_moreButton setImage:[UIImage systemImageNamed:@"ellipsis"] forState:UIControlStateNormal];
        _moreButton.tintColor = LCMColorHex(0x64748B, 1.0);
        [_moreButton addTarget:self action:@selector(handleMore) forControlEvents:UIControlEventTouchUpInside];
        [_cardView addSubview:_moreButton];

        _playButton = [UIButton buttonWithType:UIButtonTypeSystem];
        _playButton.backgroundColor = LCMColorHex(0x16A34A, 1.0);
        _playButton.tintColor = UIColor.whiteColor;
        _playButton.layer.cornerRadius = 19.0;
        [_playButton setImage:[UIImage systemImageNamed:@"play.fill"] forState:UIControlStateNormal];
        [_playButton addTarget:self action:@selector(handlePlay) forControlEvents:UIControlEventTouchUpInside];
        [_cardView addSubview:_playButton];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.cardView.frame = CGRectInset(self.contentView.bounds, 12, 5);
    CGFloat cw = self.cardView.bounds.size.width;
    CGFloat ch = self.cardView.bounds.size.height;
    self.iconCircle.frame = CGRectMake(12, (ch - 42) * 0.5, 42, 42);
    self.iconView.frame = CGRectMake(10, 10, 22, 22);
    self.playButton.frame = CGRectMake(cw - 48, (ch - 38) * 0.5, 38, 38);
    self.moreButton.frame = CGRectMake(cw - 84, (ch - 34) * 0.5, 32, 34);
    CGFloat textX = 64.0;
    CGFloat textW = MAX(60.0, cw - textX - 90.0);
    self.nameLabel.frame = CGRectMake(textX, 13, textW, 20);
    [self.metaLabel sizeToFit];
    CGFloat metaW = MIN(textW - 60.0, self.metaLabel.bounds.size.width);
    self.metaLabel.frame = CGRectMake(textX, 37, metaW, 17);
    self.badgeLabel.frame = CGRectMake(textX + metaW + 6, 37, 50, 17);
}

- (void)handlePlay { if (self.onPlayTapped) self.onPlayTapped(); }
- (void)handleMore { if (self.onMoreTapped) self.onMoreTapped(); }

@end

@interface LCStepCardCell : UITableViewCell
@property (nonatomic, strong) UIView *cardView;
@property (nonatomic, strong) UIView *iconBox;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subLabel;
@end

@implementation LCStepCardCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        self.selectionStyle = UITableViewCellSelectionStyleNone;

        _cardView = [[UIView alloc] initWithFrame:CGRectZero];
        _cardView.backgroundColor = UIColor.whiteColor;
        _cardView.layer.cornerRadius = 12.0;
        _cardView.layer.borderWidth = 1.0;
        _cardView.layer.borderColor = LCMColorHex(0xE2E8F0, 1.0).CGColor;
        [self.contentView addSubview:_cardView];

        _iconBox = [[UIView alloc] initWithFrame:CGRectZero];
        _iconBox.layer.cornerRadius = 10.0;
        [_cardView addSubview:_iconBox];

        _iconView = [[UIImageView alloc] initWithFrame:CGRectZero];
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        [_iconBox addSubview:_iconView];

        _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _titleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightBold];
        _titleLabel.textColor = LCMColorHex(0x0F172A, 1.0);
        [_cardView addSubview:_titleLabel];

        _subLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _subLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
        _subLabel.textColor = LCMColorHex(0x64748B, 1.0);
        [_cardView addSubview:_subLabel];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.cardView.frame = CGRectInset(self.contentView.bounds, 12, 4);
    CGFloat cw = self.cardView.bounds.size.width;
    CGFloat ch = self.cardView.bounds.size.height;
    self.iconBox.frame = CGRectMake(10, (ch - 38) * 0.5, 38, 38);
    self.iconView.frame = CGRectMake(9, 9, 20, 20);
    self.titleLabel.frame = CGRectMake(58, 10, cw - 70, 19);
    self.subLabel.frame = CGRectMake(58, 31, cw - 70, 17);
}

@end

@interface LCTemplateGridCell : UICollectionViewCell
@property (nonatomic, strong) UIView *previewBg;
@property (nonatomic, strong) UIImageView *thumbView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *badgeLabel;
@end

@implementation LCTemplateGridCell

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.contentView.backgroundColor = UIColor.whiteColor;
        self.contentView.layer.cornerRadius = 12.0;
        self.contentView.layer.borderWidth = 1.0;
        self.contentView.layer.borderColor = LCMColorHex(0xE2E8F0, 1.0).CGColor;
        self.contentView.clipsToBounds = YES;

        _previewBg = [[UIView alloc] initWithFrame:CGRectZero];
        _previewBg.backgroundColor = LCMColorHex(0xEEF2F7, 1.0);
        [self.contentView addSubview:_previewBg];

        _thumbView = [[UIImageView alloc] initWithFrame:CGRectZero];
        _thumbView.contentMode = UIViewContentModeScaleAspectFit;
        [_previewBg addSubview:_thumbView];

        _badgeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _badgeLabel.backgroundColor = LCMColorHex(0x0F172A, 0.75);
        _badgeLabel.textColor = UIColor.whiteColor;
        _badgeLabel.font = [UIFont boldSystemFontOfSize:10];
        _badgeLabel.textAlignment = NSTextAlignmentCenter;
        _badgeLabel.layer.cornerRadius = 5.0;
        _badgeLabel.clipsToBounds = YES;
        [_previewBg addSubview:_badgeLabel];

        _nameLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _nameLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        _nameLabel.textColor = LCMColorHex(0x1E293B, 1.0);
        [self.contentView addSubview:_nameLabel];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    CGFloat h = self.contentView.bounds.size.height;
    CGFloat imgH = MAX(40.0, h - 30.0);
    self.previewBg.frame = CGRectMake(0, 0, w, imgH);
    self.thumbView.frame = CGRectInset(self.previewBg.bounds, 6, 6);
    self.badgeLabel.frame = CGRectMake(w - 40, 6, 34, 18);
    self.nameLabel.frame = CGRectMake(8, imgH + 4, w - 16, 22);
}

@end

#pragma mark - LCMacroEngine

@interface LCMacroEngine () <UITableViewDataSource, UITableViewDelegate, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UITextFieldDelegate>

@property (nonatomic, strong) LCMacroStore *store;
@property (nonatomic, strong) LCMacroCaptureSession *captureSession;
@property (nonatomic, strong) dispatch_queue_t visionQueue;

// Overlay & Floating Bar
@property (nonatomic, strong, nullable) LCMacroOverlayWindow *overlayWindow;
@property (nonatomic, strong, nullable) UIView *pillBar;
@property (nonatomic, strong, nullable) UIButton *playBtn;
@property (nonatomic, strong, nullable) UIButton *statusBtn;
@property (nonatomic, strong, nullable) UIButton *captureBtn;
@property (nonatomic, strong, nullable) UIButton *collapseBtn;
@property (nonatomic, strong, nullable) UIButton *miniBubble;

// Main Builder Sheet
@property (nonatomic, strong, nullable) UIView *panelBackdrop;
@property (nonatomic, strong, nullable) UIView *panelCard;
@property (nonatomic, strong, nullable) UILabel *panelTitleLabel;
@property (nonatomic, strong, nullable) UIButton *importTopBtn;
@property (nonatomic, strong, nullable) UIView *statsRowView;
@property (nonatomic, strong, nullable) UILabel *statMacrosLabel;
@property (nonatomic, strong, nullable) UILabel *statTemplatesLabel;
@property (nonatomic, strong, nullable) UILabel *statActionsLabel;
@property (nonatomic, strong, nullable) UIView *stepsHeaderBar;
@property (nonatomic, strong, nullable) UIButton *loopConfigBtn;
@property (nonatomic, strong, nullable) UIButton *runActiveBtn;
@property (nonatomic, strong, nullable) UIView *searchBox;
@property (nonatomic, strong, nullable) UITextField *searchField;
@property (nonatomic, strong, nullable) UITableView *tableView;
@property (nonatomic, strong, nullable) UICollectionView *templateGrid;
@property (nonatomic, strong, nullable) UITextView *logTextView;
@property (nonatomic, strong, nullable) UIView *logToolbar;
@property (nonatomic, strong, nullable) UIButton *fabButton;
@property (nonatomic, strong, nullable) UIView *bottomNavBar;
@property (nonatomic, strong) NSMutableArray<UIButton *> *navButtons;

// Sub-Modals (Action Grid, Sửa hành động, & Sửa mẫu Editor)
@property (nonatomic, strong, nullable) UIView *actionGridModal;
@property (nonatomic, strong, nullable) UIView *stepEditorModal;
@property (nonatomic, strong, nullable) UIScrollView *stepEditorScroll;
@property (nonatomic, strong, nullable) NSMutableDictionary *editingStepDraft;
@property (nonatomic, assign) NSInteger editingStepIndex;
@property (nonatomic, strong, nullable) NSDictionary *copiedCondition;
@property (nonatomic, strong, nullable) UIView *templateEditorModal;
@property (nonatomic, strong, nullable) UIImageView *editorPreviewImageView;
@property (nonatomic, strong, nullable) UITextField *editorNameField;
@property (nonatomic, strong, nullable) UILabel *editorThresholdLabel;
@property (nonatomic, strong, nullable) UISlider *editorThresholdSlider;
@property (nonatomic, copy, nullable) NSString *editingTemplateId;
@property (nonatomic, strong, nullable) UIImage *editingCroppedImage;
@property (nonatomic, strong, nullable) UIImage *editingFullImage;
@property (nonatomic, assign) CGRect editingCropRect;
@property (nonatomic, assign) NSInteger editingCapW;
@property (nonatomic, assign) NSInteger editingCapH;
@property (nonatomic, assign) BOOL editingIsNew;

@property (nonatomic, strong, nullable) UIView *matchFlashView;

// Focus & State
@property (nonatomic, strong, nullable) UIAlertController *inputAlert;
@property (nonatomic, weak, nullable) UIWindow *windowBeforeInput;
@property (nonatomic, copy, nullable) NSString *selectedMacroId;
@property (nonatomic, assign) NSInteger selectedTab; // 0=Macros, 1=Steps, 2=Templates, 3=Log
@property (nonatomic, copy) NSString *searchQuery;
@property (nonatomic, strong) NSArray<NSMutableDictionary *> *filteredMacros;
@property (nonatomic, strong) NSArray<NSString *> *filteredTemplateIds;
@property (nonatomic, strong) NSMutableArray<NSString *> *logLines;

// Execution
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
        _navButtons = [NSMutableArray array];
        _searchQuery = @"";
        _timeFormatter = [NSDateFormatter new];
        _timeFormatter.dateFormat = @"HH:mm:ss";
        _selectedMacroId = _store.macros.firstObject[@"id"];
        [self rebuildFilteredData];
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
    [self stopExecutionWithReason:@"Đã đóng Visual Macro."];
    [self.captureSession stopReplayKitIfNeeded];
    [self closePanel];
    [self releaseKeyboardFocus];
    self.overlayWindow.hidden = YES;
}

- (void)toggle {
    if ([self isVisible]) [self hide];
    else [self show];
}

#pragma mark - Data Filtering & Helpers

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

- (void)rebuildFilteredData {
    NSString *q = [self.searchQuery stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!q.length) {
        self.filteredMacros = [self.store.macros copy];
    } else {
        NSMutableArray *list = [NSMutableArray array];
        for (NSMutableDictionary *m in self.store.macros) {
            NSString *name = m[@"name"] ?: @"";
            if ([name rangeOfString:q options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound) {
                [list addObject:m];
            }
        }
        self.filteredMacros = list;
    }

    NSArray<NSString *> *sortedTids = [self.store.templates.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        long long ca = [self.store.templates[a][@"createdAt"] longLongValue];
        long long cb = [self.store.templates[b][@"createdAt"] longLongValue];
        if (ca != cb) return ca > cb ? NSOrderedAscending : NSOrderedDescending;
        return [a compare:b];
    }];
    if (!q.length) {
        self.filteredTemplateIds = sortedTids;
    } else {
        NSMutableArray *tlist = [NSMutableArray array];
        for (NSString *tid in sortedTids) {
            NSString *tname = self.store.templates[tid][@"name"] ?: tid;
            if ([tname rangeOfString:q options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound) {
                [tlist addObject:tid];
            }
        }
        self.filteredTemplateIds = tlist;
    }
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
        [text appendString:@"── Biến đang lưu ──\n"];
        for (NSString *k in [self.runtimeVars.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            [text appendFormat:@"  %@ = %@\n", k, self.runtimeVars[k]];
        }
        [text appendString:@"\n── Lịch sử chạy ──\n"];
    }
    for (NSString *l in self.logLines) [text appendFormat:@"%@\n", l];
    self.logTextView.text = text.length ? text : @"Chưa có nhật ký chạy.";
    if (self.logTextView.text.length > 0) {
        [self.logTextView scrollRangeToVisible:NSMakeRange(self.logTextView.text.length - 1, 1)];
    }
}

+ (void)iconForStepType:(NSString *)type outSymbol:(NSString * _Nonnull * _Nonnull)outSym outColor:(UIColor * _Nonnull * _Nonnull)outCol {
    if ([type isEqualToString:@"tap"]) { *outSym = @"hand.tap.fill"; *outCol = LCMColorHex(0x10B981, 1.0); return; }
    if ([type isEqualToString:@"swipe"]) { *outSym = @"hand.draw.fill"; *outCol = LCMColorHex(0xF59E0B, 1.0); return; }
    if ([type isEqualToString:@"tapTemplate"]) { *outSym = @"photo.fill"; *outCol = LCMColorHex(0x3B82F6, 1.0); return; }
    if ([type isEqualToString:@"findTemplate"]) { *outSym = @"magnifyingglass"; *outCol = LCMColorHex(0x6366F1, 1.0); return; }
    if ([type isEqualToString:@"tapText"]) { *outSym = @"character.bubble.fill"; *outCol = LCMColorHex(0x0EA5E9, 1.0); return; }
    if ([type isEqualToString:@"findText"]) { *outSym = @"doc.text.magnifyingglass"; *outCol = LCMColorHex(0x06B6D4, 1.0); return; }
    if ([type isEqualToString:@"readText"]) { *outSym = @"text.viewfinder"; *outCol = LCMColorHex(0x8B5CF6, 1.0); return; }
    if ([type isEqualToString:@"wait"]) { *outSym = @"hourglass"; *outCol = LCMColorHex(0xD97706, 1.0); return; }
    if ([type isEqualToString:@"setVariable"]) { *outSym = @"pencil"; *outCol = LCMColorHex(0xEC4899, 1.0); return; }
    if ([type isEqualToString:@"loopStart"] || [type isEqualToString:@"loopEnd"]) { *outSym = @"repeat"; *outCol = LCMColorHex(0x7C3AED, 1.0); return; }
    if ([type isEqualToString:@"runMacro"]) { *outSym = @"play.fill"; *outCol = LCMColorHex(0x14B8A6, 1.0); return; }
    if ([type isEqualToString:@"httpRequest"]) { *outSym = @"network"; *outCol = LCMColorHex(0x2563EB, 1.0); return; }
    if ([type isEqualToString:@"endMacro"]) { *outSym = @"stop.fill"; *outCol = LCMColorHex(0xEF4444, 1.0); return; }
    *outSym = @"bolt.fill"; *outCol = LCMColorHex(0x64748B, 1.0);
}

#pragma mark - Overlay & Modern Card UI Setup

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
    vc.onLayout = ^{ [weakSelf layoutOverlayControls]; };
    self.overlayWindow.rootViewController = vc;
    self.overlayWindow.hidden = NO;

    [self buildFloatingControlsInView:vc.view];
    [self buildBuilderPanelInView:vc.view];
    [self layoutOverlayControls];
}

- (void)buildFloatingControlsInView:(UIView *)root {
    self.pillBar = [[UIView alloc] initWithFrame:CGRectMake(14, 72, 244, 42)];
    self.pillBar.backgroundColor = LCMColorHex(0x0F172A, 0.94);
    self.pillBar.layer.cornerRadius = 21.0;
    self.pillBar.layer.borderWidth = 1.0;
    self.pillBar.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    self.pillBar.layer.shadowColor = UIColor.blackColor.CGColor;
    self.pillBar.layer.shadowOpacity = 0.35;
    self.pillBar.layer.shadowOffset = CGSizeMake(0, 3);
    self.pillBar.layer.shadowRadius = 6;

    self.playBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.playBtn.frame = CGRectMake(5, 4, 34, 34);
    self.playBtn.backgroundColor = LCMColorHex(0x16A34A, 1.0);
    self.playBtn.tintColor = UIColor.whiteColor;
    self.playBtn.layer.cornerRadius = 17.0;
    [self.playBtn setImage:[UIImage systemImageNamed:@"play.fill"] forState:UIControlStateNormal];
    [self.playBtn addTarget:self action:@selector(toggleRun) forControlEvents:UIControlEventTouchUpInside];
    [self.pillBar addSubview:self.playBtn];

    self.statusBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.statusBtn.frame = CGRectMake(45, 3, 127, 36);
    self.statusBtn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    self.statusBtn.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightBold];
    self.statusBtn.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.statusBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [self.statusBtn addTarget:self action:@selector(openPanel) forControlEvents:UIControlEventTouchUpInside];
    [self.pillBar addSubview:self.statusBtn];

    self.captureBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.captureBtn.frame = CGRectMake(174, 4, 34, 34);
    self.captureBtn.tintColor = LCMColorHex(0x60A5FA, 1.0);
    [self.captureBtn setImage:[UIImage systemImageNamed:@"camera.viewfinder"] forState:UIControlStateNormal];
    [self.captureBtn addTarget:self action:@selector(quickCaptureTemplate) forControlEvents:UIControlEventTouchUpInside];
    [self.pillBar addSubview:self.captureBtn];

    self.collapseBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.collapseBtn.frame = CGRectMake(208, 4, 32, 34);
    self.collapseBtn.tintColor = LCMColorHex(0x94A3B8, 1.0);
    [self.collapseBtn setImage:[UIImage systemImageNamed:@"chevron.down"] forState:UIControlStateNormal];
    [self.collapseBtn addTarget:self action:@selector(collapsePill) forControlEvents:UIControlEventTouchUpInside];
    [self.pillBar addSubview:self.collapseBtn];

    UIPanGestureRecognizer *pillPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleFloatingPan:)];
    [self.pillBar addGestureRecognizer:pillPan];
    [root addSubview:self.pillBar];

    self.miniBubble = [UIButton buttonWithType:UIButtonTypeSystem];
    self.miniBubble.frame = CGRectMake(14, 72, 46, 46);
    self.miniBubble.backgroundColor = LCMColorHex(0x2563EB, 0.95);
    self.miniBubble.tintColor = UIColor.whiteColor;
    self.miniBubble.layer.cornerRadius = 23.0;
    self.miniBubble.layer.borderWidth = 2.0;
    self.miniBubble.layer.borderColor = UIColor.whiteColor.CGColor;
    [self.miniBubble setImage:[UIImage systemImageNamed:@"bolt.fill"] forState:UIControlStateNormal];
    [self.miniBubble addTarget:self action:@selector(expandPill) forControlEvents:UIControlEventTouchUpInside];
    UIPanGestureRecognizer *bubblePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleFloatingPan:)];
    [self.miniBubble addGestureRecognizer:bubblePan];
    self.miniBubble.hidden = YES;
    [root addSubview:self.miniBubble];
}

- (UIView *)makeStatCardWithIcon:(NSString *)symbol color:(UIColor *)color valueOut:(UILabel * __strong *)valOut caption:(NSString *)caption {
    UIView *card = [[UIView alloc] initWithFrame:CGRectZero];
    card.backgroundColor = UIColor.whiteColor;
    card.layer.cornerRadius = 14.0;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = LCMColorHex(0xE2E8F0, 1.0).CGColor;

    UIImageView *iv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol]];
    iv.tintColor = color;
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.tag = 11;
    [card addSubview:iv];

    UILabel *val = [[UILabel alloc] initWithFrame:CGRectZero];
    val.font = [UIFont systemFontOfSize:18 weight:UIFontWeightBold];
    val.textColor = color;
    val.textAlignment = NSTextAlignmentCenter;
    val.tag = 12;
    [card addSubview:val];
    *valOut = val;

    UILabel *cap = [[UILabel alloc] initWithFrame:CGRectZero];
    cap.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    cap.textColor = LCMColorHex(0x64748B, 1.0);
    cap.textAlignment = NSTextAlignmentCenter;
    cap.text = caption;
    cap.tag = 13;
    [card addSubview:cap];
    return card;
}

- (void)buildBuilderPanelInView:(UIView *)root {
    self.panelBackdrop = [[UIView alloc] initWithFrame:root.bounds];
    self.panelBackdrop.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.48];
    self.panelBackdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.panelBackdrop.hidden = YES;
    [root addSubview:self.panelBackdrop];

    self.panelCard = [[UIView alloc] initWithFrame:CGRectZero];
    self.panelCard.backgroundColor = LCMColorHex(0xF4F6FB, 1.0);
    self.panelCard.layer.cornerRadius = 20.0;
    self.panelCard.clipsToBounds = YES;
    [self.panelBackdrop addSubview:self.panelCard];

    // Top Header Bar (White)
    UIView *topHeader = [[UIView alloc] initWithFrame:CGRectZero];
    topHeader.tag = 400;
    topHeader.backgroundColor = UIColor.whiteColor;
    [self.panelCard addSubview:topHeader];

    self.panelTitleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.panelTitleLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightBold];
    self.panelTitleLabel.textColor = LCMColorHex(0x0F172A, 1.0);
    [topHeader addSubview:self.panelTitleLabel];

    self.importTopBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.importTopBtn setImage:[UIImage systemImageNamed:@"square.and.arrow.down"] forState:UIControlStateNormal];
    self.importTopBtn.tintColor = LCMColorHex(0x334155, 1.0);
    [self.importTopBtn addTarget:self action:@selector(handleImportJSON) forControlEvents:UIControlEventTouchUpInside];
    [topHeader addSubview:self.importTopBtn];

    UIButton *minPanelBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    minPanelBtn.tag = 401;
    [minPanelBtn setImage:[UIImage systemImageNamed:@"chevron.down.circle.fill"] forState:UIControlStateNormal];
    minPanelBtn.tintColor = LCMColorHex(0x2563EB, 1.0);
    [minPanelBtn addTarget:self action:@selector(closePanel) forControlEvents:UIControlEventTouchUpInside];
    [topHeader addSubview:minPanelBtn];

    UIButton *quitBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    quitBtn.tag = 402;
    [quitBtn setImage:[UIImage systemImageNamed:@"xmark.circle.fill"] forState:UIControlStateNormal];
    quitBtn.tintColor = LCMColorHex(0xEF4444, 1.0);
    [quitBtn addTarget:self action:@selector(hide) forControlEvents:UIControlEventTouchUpInside];
    [topHeader addSubview:quitBtn];

    // Stats Row (Tab 0)
    self.statsRowView = [[UIView alloc] initWithFrame:CGRectZero];
    UILabel *l1 = nil, *l2 = nil, *l3 = nil;
    UIView *c1 = [self makeStatCardWithIcon:@"heart.fill" color:LCMColorHex(0x2563EB, 1.0) valueOut:&l1 caption:@"Macros"];
    UIView *c2 = [self makeStatCardWithIcon:@"viewfinder" color:LCMColorHex(0x16A34A, 1.0) valueOut:&l2 caption:@"Ảnh mẫu"];
    UIView *c3 = [self makeStatCardWithIcon:@"bolt.fill" color:LCMColorHex(0x7C3AED, 1.0) valueOut:&l3 caption:@"Các bước"];
    c1.tag = 501; c2.tag = 502; c3.tag = 503;
    self.statMacrosLabel = l1; self.statTemplatesLabel = l2; self.statActionsLabel = l3;
    [self.statsRowView addSubview:c1];
    [self.statsRowView addSubview:c2];
    [self.statsRowView addSubview:c3];
    [self.panelCard addSubview:self.statsRowView];

    // Steps Sub-Header (Tab 1)
    self.stepsHeaderBar = [[UIView alloc] initWithFrame:CGRectZero];
    self.loopConfigBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.loopConfigBtn.backgroundColor = UIColor.whiteColor;
    self.loopConfigBtn.layer.cornerRadius = 10.0;
    self.loopConfigBtn.layer.borderWidth = 1.0;
    self.loopConfigBtn.layer.borderColor = LCMColorHex(0xCBD5E1, 1.0).CGColor;
    [self.loopConfigBtn setTitleColor:LCMColorHex(0x1E293B, 1.0) forState:UIControlStateNormal];
    self.loopConfigBtn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [self.loopConfigBtn addTarget:self action:@selector(editActiveMacroLoopConfig) forControlEvents:UIControlEventTouchUpInside];
    [self.stepsHeaderBar addSubview:self.loopConfigBtn];

    self.runActiveBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.runActiveBtn.backgroundColor = LCMColorHex(0x16A34A, 1.0);
    self.runActiveBtn.layer.cornerRadius = 10.0;
    [self.runActiveBtn setTitle:@"▶ Chạy ngay" forState:UIControlStateNormal];
    [self.runActiveBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    self.runActiveBtn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    [self.runActiveBtn addTarget:self action:@selector(runActiveFromPanel) forControlEvents:UIControlEventTouchUpInside];
    [self.stepsHeaderBar addSubview:self.runActiveBtn];
    [self.panelCard addSubview:self.stepsHeaderBar];

    // Search Bar (Tab 0 & Tab 2)
    self.searchBox = [[UIView alloc] initWithFrame:CGRectZero];
    self.searchBox.backgroundColor = UIColor.whiteColor;
    self.searchBox.layer.cornerRadius = 12.0;
    self.searchBox.layer.borderWidth = 1.0;
    self.searchBox.layer.borderColor = LCMColorHex(0xCBD5E1, 1.0).CGColor;

    UIImageView *mag = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"magnifyingglass"]];
    mag.tintColor = LCMColorHex(0x64748B, 1.0);
    mag.frame = CGRectMake(12, 10, 18, 18);
    [self.searchBox addSubview:mag];

    self.searchField = [[UITextField alloc] initWithFrame:CGRectZero];
    self.searchField.font = [UIFont systemFontOfSize:14];
    self.searchField.textColor = LCMColorHex(0x0F172A, 1.0);
    self.searchField.clearButtonMode = UITextFieldViewModeWhileEditing;
    self.searchField.returnKeyType = UIReturnKeyDone;
    self.searchField.delegate = self;
    [self.searchField addTarget:self action:@selector(handleSearchChanged) forControlEvents:UIControlEventEditingChanged];
    [self.searchBox addSubview:self.searchField];
    [self.panelCard addSubview:self.searchBox];

    // TableView (Tab 0 & Tab 1)
    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.tableView.backgroundColor = UIColor.clearColor;
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.contentInset = UIEdgeInsetsMake(4, 0, 74, 0);
    [self.panelCard addSubview:self.tableView];

    // CollectionView Grid (Tab 2 - Mẫu)
    UICollectionViewFlowLayout *flow = [[UICollectionViewFlowLayout alloc] init];
    flow.minimumInteritemSpacing = 10;
    flow.minimumLineSpacing = 12;
    flow.sectionInset = UIEdgeInsetsMake(6, 12, 76, 12);
    self.templateGrid = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:flow];
    self.templateGrid.backgroundColor = UIColor.clearColor;
    self.templateGrid.dataSource = self;
    self.templateGrid.delegate = self;
    [self.templateGrid registerClass:LCTemplateGridCell.class forCellWithReuseIdentifier:@"LCTemplateGridCell"];
    self.templateGrid.hidden = YES;
    [self.panelCard addSubview:self.templateGrid];

    // Log Toolbar + Log View (Tab 3)
    self.logToolbar = [[UIView alloc] initWithFrame:CGRectZero];
    UIButton *copyLogBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    copyLogBtn.tag = 601;
    copyLogBtn.backgroundColor = LCMColorHex(0x2563EB, 1.0);
    [copyLogBtn setTitle:@"Sao chép nhật ký" forState:UIControlStateNormal];
    [copyLogBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    copyLogBtn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    copyLogBtn.layer.cornerRadius = 10.0;
    [copyLogBtn addTarget:self action:@selector(copyLogs) forControlEvents:UIControlEventTouchUpInside];
    [self.logToolbar addSubview:copyLogBtn];

    UIButton *clearLogBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    clearLogBtn.tag = 602;
    clearLogBtn.backgroundColor = UIColor.whiteColor;
    clearLogBtn.layer.borderWidth = 1.0;
    clearLogBtn.layer.borderColor = LCMColorHex(0xCBD5E1, 1.0).CGColor;
    [clearLogBtn setTitle:@"Xóa nhật ký" forState:UIControlStateNormal];
    [clearLogBtn setTitleColor:LCMColorHex(0xEF4444, 1.0) forState:UIControlStateNormal];
    clearLogBtn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    clearLogBtn.layer.cornerRadius = 10.0;
    [clearLogBtn addTarget:self action:@selector(clearLogs) forControlEvents:UIControlEventTouchUpInside];
    [self.logToolbar addSubview:clearLogBtn];
    [self.panelCard addSubview:self.logToolbar];

    self.logTextView = [[UITextView alloc] initWithFrame:CGRectZero];
    self.logTextView.backgroundColor = LCMColorHex(0x0F172A, 1.0);
    self.logTextView.textColor = LCMColorHex(0xA7F3D0, 1.0);
    self.logTextView.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightRegular];
    self.logTextView.editable = NO;
    self.logTextView.layer.cornerRadius = 12.0;
    self.logTextView.textContainerInset = UIEdgeInsetsMake(10, 10, 10, 10);
    [self.panelCard addSubview:self.logTextView];

    // Floating Action Button (+ / Camera+)
    self.fabButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.fabButton.backgroundColor = LCMColorHex(0x4F46E5, 1.0);
    self.fabButton.tintColor = UIColor.whiteColor;
    self.fabButton.layer.cornerRadius = 26.0;
    self.fabButton.layer.shadowColor = LCMColorHex(0x1E1B4B, 1.0).CGColor;
    self.fabButton.layer.shadowOpacity = 0.30;
    self.fabButton.layer.shadowOffset = CGSizeMake(0, 4);
    self.fabButton.layer.shadowRadius = 8;
    [self.fabButton addTarget:self action:@selector(handleFabTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.panelCard addSubview:self.fabButton];

    // Bottom Navigation Bar (4 tabs like Screenshots 1 & 3)
    self.bottomNavBar = [[UIView alloc] initWithFrame:CGRectZero];
    self.bottomNavBar.backgroundColor = UIColor.whiteColor;
    self.bottomNavBar.layer.borderWidth = 0.5;
    self.bottomNavBar.layer.borderColor = LCMColorHex(0xCBD5E1, 1.0).CGColor;
    [self.panelCard addSubview:self.bottomNavBar];

    NSArray *tabDefs = @[
        @{@"title": @"Macro", @"icon": @"play.circle.fill"},
        @{@"title": @"Các bước", @"icon": @"list.bullet.rectangle.portrait"},
        @{@"title": @"Mẫu", @"icon": @"viewfinder"},
        @{@"title": @"Nhật ký", @"icon": @"clock.arrow.circlepath"}
    ];
    UIImageSymbolConfiguration *navSymCfg = [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightSemibold];
    [self.navButtons removeAllObjects];
    for (NSInteger i = 0; i < (NSInteger)tabDefs.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.tag = i;
        b.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightBold];
        [b setTitle:[NSString stringWithFormat:@" %@", tabDefs[(NSUInteger)i][@"title"]] forState:UIControlStateNormal];
        [b setImage:[UIImage systemImageNamed:tabDefs[(NSUInteger)i][@"icon"] withConfiguration:navSymCfg] forState:UIControlStateNormal];
        [b addTarget:self action:@selector(handleNavTabTapped:) forControlEvents:UIControlEventTouchUpInside];
        [self.bottomNavBar addSubview:b];
        [self.navButtons addObject:b];
    }
}

- (void)layoutStatCard:(UIView *)card frame:(CGRect)frame {
    card.frame = frame;
    CGFloat w = frame.size.width;
    [card viewWithTag:11].frame = CGRectMake((w - 16) * 0.5, 8, 16, 16);
    [card viewWithTag:12].frame = CGRectMake(4, 26, w - 8, 22);
    [card viewWithTag:13].frame = CGRectMake(4, 48, w - 8, 14);
}

- (void)layoutOverlayControls {
    UIView *root = self.overlayWindow.rootViewController.view;
    if (!root || CGRectIsEmpty(root.bounds)) return;
    [self keepViewInBounds:self.pillBar];
    [self keepViewInBounds:self.miniBubble];

    CGRect bounds = root.bounds;
    UIEdgeInsets safe = root.safeAreaInsets;
    CGFloat maxW = MIN(460.0, bounds.size.width - 16.0);
    CGFloat maxH = MIN(680.0, bounds.size.height - safe.top - safe.bottom - 16.0);
    self.panelCard.frame = CGRectMake(
        (bounds.size.width - maxW) * 0.5,
        safe.top + (bounds.size.height - safe.top - safe.bottom - maxH) * 0.5,
        maxW, maxH
    );

    CGFloat cw = self.panelCard.bounds.size.width;
    CGFloat ch = self.panelCard.bounds.size.height;
    CGFloat headerH = 52.0;
    CGFloat navH = 56.0;

    UIView *topHeader = [self.panelCard viewWithTag:400];
    topHeader.frame = CGRectMake(0, 0, cw, headerH);
    self.panelTitleLabel.frame = CGRectMake(16, 12, cw - 140, 28);
    self.importTopBtn.frame = CGRectMake(cw - 116, 10, 34, 32);
    [topHeader viewWithTag:401].frame = CGRectMake(cw - 78, 10, 34, 32);
    [topHeader viewWithTag:402].frame = CGRectMake(cw - 42, 10, 34, 32);

    self.bottomNavBar.frame = CGRectMake(0, ch - navH, cw, navH);
    CGFloat tabW = cw / 4.0;
    for (NSInteger i = 0; i < (NSInteger)self.navButtons.count; i++) {
        UIButton *b = self.navButtons[(NSUInteger)i];
        b.frame = CGRectMake(tabW * i + 4, 6, tabW - 8, navH - 12);
        b.layer.cornerRadius = 12.0;
    }

    CGFloat y = headerH + 10.0;
    if (self.selectedTab == 0) {
        self.statsRowView.frame = CGRectMake(12, y, cw - 24, 70);
        CGFloat scW = (cw - 24 - 16) / 3.0;
        [self layoutStatCard:[self.statsRowView viewWithTag:501] frame:CGRectMake(0, 0, scW, 70)];
        [self layoutStatCard:[self.statsRowView viewWithTag:502] frame:CGRectMake(scW + 8, 0, scW, 70)];
        [self layoutStatCard:[self.statsRowView viewWithTag:503] frame:CGRectMake((scW + 8) * 2, 0, scW, 70)];
        y += 78.0;
    }

    if (self.selectedTab == 1) {
        self.stepsHeaderBar.frame = CGRectMake(12, y, cw - 24, 38);
        CGFloat half = (cw - 24 - 10) * 0.5;
        self.loopConfigBtn.frame = CGRectMake(0, 0, half, 38);
        self.runActiveBtn.frame = CGRectMake(half + 10, 0, half, 38);
        y += 46.0;
    }

    if (self.selectedTab == 0 || self.selectedTab == 2) {
        self.searchBox.frame = CGRectMake(12, y, cw - 24, 38);
        self.searchField.frame = CGRectMake(36, 2, cw - 24 - 42, 34);
        y += 46.0;
    }

    if (self.selectedTab == 3) {
        self.logToolbar.frame = CGRectMake(12, y, cw - 24, 38);
        CGFloat half = (cw - 24 - 10) * 0.5;
        [self.logToolbar viewWithTag:601].frame = CGRectMake(0, 0, half, 38);
        [self.logToolbar viewWithTag:602].frame = CGRectMake(half + 10, 0, half, 38);
        y += 46.0;
    }

    CGRect bodyFrame = CGRectMake(0, y, cw, MAX(60.0, ch - navH - y));
    self.tableView.frame = bodyFrame;
    self.templateGrid.frame = bodyFrame;
    self.logTextView.frame = CGRectInset(bodyFrame, 12, 4);
    self.fabButton.frame = CGRectMake(cw - 66, ch - navH - 64, 52, 52);

    if (self.actionGridModal) self.actionGridModal.frame = self.panelCard.bounds;
    if (self.stepEditorModal) [self layoutStepEditorModal];
    if (self.templateEditorModal) [self layoutTemplateEditorModal];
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
    if (self.running) [self stopExecutionWithReason:@"Tạm dừng để chỉnh kịch bản."];
    self.panelBackdrop.hidden = NO;
    [self refreshPanelUI];
}

- (void)closePanel {
    [self.panelCard endEditing:YES];
    [self dismissSubModals];
    [self releaseKeyboardFocus];
    self.panelBackdrop.hidden = YES;
    [self updatePillStatus];
}

- (void)handleNavTabTapped:(UIButton *)sender {
    [self.panelCard endEditing:YES];
    [self dismissSubModals];
    [self releaseKeyboardFocus];
    self.selectedTab = sender.tag;
    self.searchQuery = @"";
    self.searchField.text = @"";
    [self refreshPanelUI];
}

- (void)handleSearchChanged {
    self.searchQuery = self.searchField.text ?: @"";
    [self rebuildFilteredData];
    if (self.selectedTab == 0) [self.tableView reloadData];
    else if (self.selectedTab == 2) [self.templateGrid reloadData];
}

- (void)updatePillStatus {
    NSDictionary *macro = [self activeMacro];
    if (self.running) {
        self.playBtn.backgroundColor = LCMColorHex(0xEF4444, 1.0);
        [self.playBtn setImage:[UIImage systemImageNamed:@"stop.fill"] forState:UIControlStateNormal];
        NSDictionary *top = self.execStack.lastObject;
        NSInteger step = top ? [top[@"stepIndex"] integerValue] + 1 : 1;
        NSInteger total = [top[@"actions"] count];
        NSInteger loop = top ? [top[@"loopIteration"] integerValue] : 1;
        [self.statusBtn setTitle:[NSString stringWithFormat:@"B%ld/%ld · V%ld", (long)step, (long)MAX(1, total), (long)loop]
                        forState:UIControlStateNormal];
    } else {
        self.playBtn.backgroundColor = LCMColorHex(0x16A34A, 1.0);
        [self.playBtn setImage:[UIImage systemImageNamed:@"play.fill"] forState:UIControlStateNormal];
        NSString *name = macro[@"name"] ?: @"Mở Macro";
        [self.statusBtn setTitle:name forState:UIControlStateNormal];
    }
}

- (void)refreshPanelUI {
    [self rebuildFilteredData];
    NSDictionary *macro = [self activeMacro];
    NSArray *activeActs = [macro[@"actions"] isKindOfClass:NSArray.class] ? macro[@"actions"] : @[];

    self.statMacrosLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)self.store.macros.count];
    self.statTemplatesLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)self.store.templates.count];
    self.statActionsLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)activeActs.count];

    if (self.selectedTab == 0) self.panelTitleLabel.text = @"Macro của bạn";
    else if (self.selectedTab == 1) self.panelTitleLabel.text = macro[@"name"] ?: @"Các bước";
    else if (self.selectedTab == 2) self.panelTitleLabel.text = @"Mẫu nhận diện";
    else self.panelTitleLabel.text = @"Nhật ký chạy";

    self.importTopBtn.hidden = (self.selectedTab != 0);
    self.statsRowView.hidden = (self.selectedTab != 0);
    self.stepsHeaderBar.hidden = (self.selectedTab != 1);
    self.searchBox.hidden = !(self.selectedTab == 0 || self.selectedTab == 2);
    self.searchField.placeholder = (self.selectedTab == 0) ? @"Tìm kiếm macro..." : @"Tìm kiếm mẫu...";
    self.tableView.hidden = !(self.selectedTab == 0 || self.selectedTab == 1);
    self.templateGrid.hidden = (self.selectedTab != 2);
    self.logToolbar.hidden = (self.selectedTab != 3);
    self.logTextView.hidden = (self.selectedTab != 3);
    self.fabButton.hidden = (self.selectedTab == 3);

    if (self.selectedTab == 2) {
        self.fabButton.backgroundColor = LCMColorHex(0x2563EB, 1.0);
        [self.fabButton setImage:[UIImage systemImageNamed:@"camera.fill"] forState:UIControlStateNormal];
    } else {
        self.fabButton.backgroundColor = LCMColorHex(0x4F46E5, 1.0);
        [self.fabButton setImage:[UIImage systemImageNamed:@"plus"] forState:UIControlStateNormal];
    }

    NSInteger lc = macro[@"loopCount"] ? [macro[@"loopCount"] integerValue] : 1;
    NSString *loopTitle = (lc == 0) ? @"🔁 Lặp: Vô hạn" : (lc == 1 ? @"🔁 Chạy: 1 lần" : [NSString stringWithFormat:@"🔁 Lặp: %ld vòng", (long)lc]);
    [self.loopConfigBtn setTitle:loopTitle forState:UIControlStateNormal];

    for (NSInteger i = 0; i < (NSInteger)self.navButtons.count; i++) {
        UIButton *b = self.navButtons[(NSUInteger)i];
        BOOL sel = (i == self.selectedTab);
        b.backgroundColor = sel ? LCMColorHex(0xDBEAFE, 1.0) : UIColor.clearColor;
        b.tintColor = sel ? LCMColorHex(0x1D4ED8, 1.0) : LCMColorHex(0x64748B, 1.0);
    }

    [self layoutOverlayControls];
    if (self.selectedTab == 0 || self.selectedTab == 1) [self.tableView reloadData];
    else if (self.selectedTab == 2) [self.templateGrid reloadData];
    else [self refreshLogView];
    [self updatePillStatus];
}

#pragma mark - Keyboard & Alert Focus

- (void)acquireKeyboardFocus {
    if (!self.overlayWindow) return;
    if (!self.windowBeforeInput) {
        self.windowBeforeInput = [LCAutoClicker.shared automationTargetWindow];
    }
    self.overlayWindow.allowsTextInput = YES;
    if (!self.overlayWindow.isKeyWindow) [self.overlayWindow makeKeyWindow];
}

- (void)releaseKeyboardFocus {
    if (!self.overlayWindow) return;
    BOOL wasKey = self.overlayWindow.isKeyWindow;
    UIWindow *prev = self.windowBeforeInput;
    self.windowBeforeInput = nil;
    self.inputAlert = nil;
    self.overlayWindow.allowsTextInput = NO;
    if (!wasKey) return;
    if (!prev || prev.hidden || prev.windowScene != self.overlayWindow.windowScene) {
        prev = [LCAutoClicker.shared automationTargetWindow];
    }
    if (prev && prev.canBecomeKeyWindow) {
        if (!prev.isKeyWindow) [prev makeKeyWindow];
    } else if (self.overlayWindow.isKeyWindow) {
        [self.overlayWindow resignKeyWindow];
    }
}

- (BOOL)textFieldShouldBeginEditing:(UITextField *)textField {
    [self acquireKeyboardFocus];
    return YES;
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    if (textField == self.searchField) [self releaseKeyboardFocus];
    return YES;
}

- (void)presentAlert:(UIAlertController *)alert {
    LCMacroOverlayWindow *overlay = self.overlayWindow;
    UIViewController *presenter = overlay.rootViewController;
    if (!overlay || overlay.hidden || !presenter) return;

    if (alert.popoverPresentationController) {
        alert.popoverPresentationController.sourceView = self.panelBackdrop.hidden ? self.pillBar : self.panelCard;
        alert.popoverPresentationController.sourceRect = CGRectMake(24, 24, 40, 40);
    }
    if (presenter.presentedViewController) {
        [presenter dismissViewControllerAnimated:NO completion:^{ [self presentAlert:alert]; }];
        return;
    }
    UITextField *firstInput = alert.textFields.firstObject;
    if (firstInput) {
        self.inputAlert = alert;
        [self acquireKeyboardFocus];
    }
    [presenter presentViewController:alert animated:YES completion:^{
        if (firstInput && !overlay.hidden) {
            if (!overlay.isKeyWindow) [overlay makeKeyWindow];
            [firstInput becomeFirstResponder];
        }
    }];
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
        [self releaseKeyboardFocus];
        if (completion) completion(val);
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:^(UIAlertAction *act) {
        [self releaseKeyboardFocus];
        if (completion) completion(nil);
    }]];
    [self presentAlert:alert];
}

#pragma mark - FAB, Import, Logs

- (void)handleFabTapped {
    if (self.selectedTab == 0) {
        [self promptTextWithTitle:@"Tạo Macro mới"
                          message:@"Đặt tên kịch bản:"
                     defaultValue:[NSString stringWithFormat:@"Macro %lu", (unsigned long)self.store.macros.count + 1]
                      placeholder:@"Ví dụ: Tự nhận quà"
                         keyboard:UIKeyboardTypeDefault
                       completion:^(NSString *val) {
            if (!val.length) return;
            NSMutableDictionary *m = [LCMacroStore newDefaultMacroWithName:val];
            [self.store.macros addObject:m];
            [self.store saveMacros:nil];
            self.selectedMacroId = m[@"id"];
            self.selectedTab = 1;
            [self refreshPanelUI];
        }];
    } else if (self.selectedTab == 1) {
        if (![self activeMacro]) {
            NSMutableDictionary *m = [LCMacroStore newDefaultMacroWithName:@"Macro 1"];
            [self.store.macros addObject:m];
            [self.store saveMacros:nil];
            self.selectedMacroId = m[@"id"];
        }
        [self showActionGridModal];
    } else if (self.selectedTab == 2) {
        [self quickCaptureTemplate];
    }
}

- (void)handleImportJSON {
    NSString *clip = UIPasteboard.generalPasteboard.string ?: @"";
    if (!clip.length) {
        [self showMessage:@"Bộ nhớ tạm trống" body:@"Hãy sao chép JSON kịch bản trước rồi bấm nút Nhập."];
        return;
    }
    NSError *err = nil;
    NSMutableDictionary *imported = [self.store importMacroFromJSONString:clip error:&err];
    if (!imported) {
        [self showMessage:@"Nhập thất bại" body:err.localizedDescription ?: @"JSON không hợp lệ."];
        return;
    }
    self.selectedMacroId = imported[@"id"];
    [self refreshPanelUI];
    [self showMessage:@"Đã nhập Macro" body:[NSString stringWithFormat:@"Đã thêm \"%@\".", imported[@"name"]]];
}

- (void)runActiveFromPanel {
    [self closePanel];
    [self startExecution];
}

- (void)copyLogs {
    UIPasteboard.generalPasteboard.string = self.logTextView.text ?: @"";
    [self showMessage:@"Đã sao chép" body:@"Đã sao chép nhật ký vào bộ nhớ tạm."];
}

- (void)clearLogs {
    [self.logLines removeAllObjects];
    [self refreshLogView];
}

- (void)dismissSubModals {
    [self.actionGridModal removeFromSuperview];
    self.actionGridModal = nil;
    [self.stepEditorModal removeFromSuperview];
    self.stepEditorModal = nil;
    self.stepEditorScroll = nil;
    self.editingStepDraft = nil;
    [self.templateEditorModal removeFromSuperview];
    self.templateEditorModal = nil;
}

#pragma mark - "Thêm hành động" 4-Column Visual Grid Modal (Screenshot 2)

- (void)showActionGridModal {
    [self dismissSubModals];
    UIView *modal = [[UIView alloc] initWithFrame:self.panelCard.bounds];
    modal.backgroundColor = LCMColorHex(0x131524, 1.0);
    modal.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    UIButton *backBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    backBtn.frame = CGRectMake(10, 10, 36, 36);
    backBtn.tintColor = UIColor.whiteColor;
    [backBtn setImage:[UIImage systemImageNamed:@"arrow.left"] forState:UIControlStateNormal];
    [backBtn addTarget:self action:@selector(dismissSubModals) forControlEvents:UIControlEventTouchUpInside];
    [modal addSubview:backBtn];

    UILabel *hdr = [[UILabel alloc] initWithFrame:CGRectMake(50, 10, modal.bounds.size.width - 96, 36)];
    hdr.text = @"Thêm hành động";
    hdr.textColor = UIColor.whiteColor;
    hdr.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    [modal addSubview:hdr];

    UIButton *xBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    xBtn.frame = CGRectMake(modal.bounds.size.width - 44, 10, 36, 36);
    xBtn.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    xBtn.tintColor = LCMColorHex(0x94A3B8, 1.0);
    [xBtn setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
    [xBtn addTarget:self action:@selector(dismissSubModals) forControlEvents:UIControlEventTouchUpInside];
    [modal addSubview:xBtn];

    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 52, modal.bounds.size.width, modal.bounds.size.height - 52)];
    scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [modal addSubview:scroll];

    NSArray *sections = @[
        @{@"title": @"👆 Chạm & Nhận diện", @"color": @(0x38BDF8), @"items": @[
            @{@"type": @"tapTemplate",  @"label": @"Mẫu",        @"icon": @"photo.fill",               @"hex": @(0x3B82F6)},
            @{@"type": @"findTemplate", @"label": @"Tìm mẫu",    @"icon": @"magnifyingglass",          @"hex": @(0x6366F1)},
            @{@"type": @"tapText",      @"label": @"Chạm chữ",   @"icon": @"character.textbox",        @"hex": @(0x0EA5E9)},
            @{@"type": @"findText",     @"label": @"Tìm chữ",    @"icon": @"doc.text.magnifyingglass", @"hex": @(0x06B6D4)},
            @{@"type": @"tap",          @"label": @"Chạm",       @"icon": @"hand.tap.fill",            @"hex": @(0x10B981)},
            @{@"type": @"swipe",        @"label": @"Vuốt",       @"icon": @"hand.draw.fill",           @"hex": @(0xF59E0B)}
        ]},
        @{@"title": @"🎛 Điều khiển", @"color": @(0xA78BFA), @"items": @[
            @{@"type": @"wait",         @"label": @"Đợi",        @"icon": @"hourglass",                @"hex": @(0xD97706)},
            @{@"type": @"runMacro",     @"label": @"Chạy Macro", @"icon": @"play.fill",                @"hex": @(0x14B8A6)},
            @{@"type": @"httpRequest",  @"label": @"HTTP",       @"icon": @"network",                  @"hex": @(0x2563EB)},
            @{@"type": @"endMacro",     @"label": @"Kết thúc",   @"icon": @"rectangle.portrait.and.arrow.right", @"hex": @(0xEF4444)}
        ]},
        @{@"title": @"✏️ Biến & Lặp", @"color": @(0xF472B6), @"items": @[
            @{@"type": @"setVariable",  @"label": @"Gán biến",   @"icon": @"pencil",                   @"hex": @(0xEC4899)},
            @{@"type": @"readText",     @"label": @"Đọc chữ",    @"icon": @"text.viewfinder",          @"hex": @(0x8B5CF6)},
            @{@"type": @"loopStart",    @"label": @"Bắt đầu lặp",@"icon": @"repeat",                   @"hex": @(0x7C3AED)},
            @{@"type": @"loopEnd",      @"label": @"Kết thúc lặp",@"icon": @"checkmark.circle",        @"hex": @(0x6366F1)}
        ]}
    ];

    CGFloat W = modal.bounds.size.width;
    CGFloat pad = 12.0;
    CGFloat gap = 8.0;
    NSInteger cols = (W >= 340.0) ? 4 : 3;
    CGFloat tileW = (W - pad * 2 - gap * (cols - 1)) / (CGFloat)cols;
    CGFloat tileH = 84.0;
    CGFloat curY = 8.0;

    for (NSDictionary *sec in sections) {
        UILabel *secLbl = [[UILabel alloc] initWithFrame:CGRectMake(pad, curY, W - pad * 2, 22)];
        secLbl.text = sec[@"title"];
        secLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
        secLbl.textColor = LCMColorHex([sec[@"color"] unsignedIntValue], 1.0);
        [scroll addSubview:secLbl];
        curY += 28.0;

        NSArray *items = sec[@"items"];
        for (NSUInteger i = 0; i < items.count; i++) {
            NSDictionary *it = items[i];
            NSInteger r = (NSInteger)(i / (NSUInteger)cols);
            NSInteger c = (NSInteger)(i % (NSUInteger)cols);
            uint32_t hex = [it[@"hex"] unsignedIntValue];

            UIControl *tile = [[UIControl alloc] initWithFrame:CGRectMake(pad + c * (tileW + gap), curY + r * (tileH + gap), tileW, tileH)];
            tile.backgroundColor = LCMColorHex(hex, 0.13);
            tile.layer.cornerRadius = 14.0;
            tile.layer.borderWidth = 1.0;
            tile.layer.borderColor = LCMColorHex(hex, 0.42).CGColor;
            tile.accessibilityIdentifier = it[@"type"];
            [tile addTarget:self action:@selector(handleActionTileTapped:) forControlEvents:UIControlEventTouchUpInside];

            UIView *badge = [[UIView alloc] initWithFrame:CGRectMake((tileW - 34) * 0.5, 11, 34, 34)];
            badge.backgroundColor = LCMColorHex(hex, 0.25);
            badge.layer.cornerRadius = 10.0;
            badge.userInteractionEnabled = NO;
            [tile addSubview:badge];

            UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectMake(7, 7, 20, 20)];
            iv.image = [UIImage systemImageNamed:it[@"icon"]];
            iv.tintColor = LCMColorHex(hex, 1.0);
            iv.contentMode = UIViewContentModeScaleAspectFit;
            [badge addSubview:iv];

            UILabel *tl = [[UILabel alloc] initWithFrame:CGRectMake(4, 49, tileW - 8, 30)];
            tl.text = it[@"label"];
            tl.textColor = LCMColorHex(0xE2E8F0, 1.0);
            tl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
            tl.textAlignment = NSTextAlignmentCenter;
            tl.numberOfLines = 2;
            [tile addSubview:tl];

            [scroll addSubview:tile];
        }
        NSInteger rows = ((NSInteger)items.count + cols - 1) / cols;
        curY += rows * (tileH + gap) + 12.0;
    }
    scroll.contentSize = CGSizeMake(W, curY + 20.0);

    [self.panelCard addSubview:modal];
    self.actionGridModal = modal;
}

- (void)handleActionTileTapped:(UIControl *)sender {
    NSString *type = sender.accessibilityIdentifier ?: @"";
    [self dismissSubModals];
    if (type.length) [self createStepOfType:type];
}

#pragma mark - "Sửa mẫu" Template Editor Modal + Re-Crop (Screenshot 4)

- (void)openTemplateEditorForId:(nullable NSString *)templateId
                   croppedImage:(UIImage *)croppedImage
                      fullImage:(nullable UIImage *)fullImage
                       cropRect:(CGRect)cropRect
                   captureWidth:(NSInteger)capW
                  captureHeight:(NSInteger)capH
                          isNew:(BOOL)isNew {
    [self dismissSubModals];
    self.panelBackdrop.hidden = NO;

    self.editingTemplateId = templateId;
    self.editingCroppedImage = croppedImage;
    self.editingFullImage = fullImage;
    self.editingCropRect = cropRect;
    self.editingCapW = capW;
    self.editingCapH = capH;
    self.editingIsNew = isNew;

    NSDictionary *meta = templateId.length ? self.store.templates[templateId] : nil;
    NSString *initialName = meta[@"name"] ?: [NSString stringWithFormat:@"Mẫu %lu", (unsigned long)self.store.templates.count + 1];
    float initialThreshold = meta ? [meta[@"threshold"] floatValue] : 0.80f;
    if (initialThreshold <= 0.1f) initialThreshold = 0.80f;

    UIView *modal = [[UIView alloc] initWithFrame:self.panelCard.bounds];
    modal.backgroundColor = UIColor.whiteColor;
    modal.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    UILabel *hdr = [[UILabel alloc] initWithFrame:CGRectZero];
    hdr.tag = 701;
    hdr.text = isNew ? @"Lưu mẫu mới" : @"Sửa mẫu";
    hdr.font = [UIFont systemFontOfSize:18 weight:UIFontWeightBold];
    hdr.textColor = LCMColorHex(0x0F172A, 1.0);
    [modal addSubview:hdr];

    UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    closeBtn.tag = 702;
    closeBtn.tintColor = LCMColorHex(0x475569, 1.0);
    [closeBtn setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
    [closeBtn addTarget:self action:@selector(closeTemplateEditor) forControlEvents:UIControlEventTouchUpInside];
    [modal addSubview:closeBtn];

    UIView *previewBox = [[UIView alloc] initWithFrame:CGRectZero];
    previewBox.tag = 703;
    previewBox.backgroundColor = LCMColorHex(0xEEF2F7, 1.0);
    previewBox.layer.cornerRadius = 14.0;
    previewBox.layer.borderWidth = 1.0;
    previewBox.layer.borderColor = LCMColorHex(0xCBD5E1, 1.0).CGColor;
    [modal addSubview:previewBox];

    self.editorPreviewImageView = [[UIImageView alloc] initWithImage:croppedImage];
    self.editorPreviewImageView.contentMode = UIViewContentModeScaleAspectFit;
    [previewBox addSubview:self.editorPreviewImageView];

    UIButton *recropBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    recropBtn.tag = 704;
    recropBtn.backgroundColor = LCMColorHex(0xCCFBF1, 1.0);
    recropBtn.tintColor = LCMColorHex(0x0F766E, 1.0);
    recropBtn.layer.cornerRadius = 14.0;
    recropBtn.layer.shadowColor = UIColor.blackColor.CGColor;
    recropBtn.layer.shadowOpacity = 0.18;
    recropBtn.layer.shadowOffset = CGSizeMake(0, 2);
    recropBtn.layer.shadowRadius = 4;
    [recropBtn setImage:[UIImage systemImageNamed:@"crop"] forState:UIControlStateNormal];
    [recropBtn addTarget:self action:@selector(handleEditorRecropTapped) forControlEvents:UIControlEventTouchUpInside];
    [previewBox addSubview:recropBtn];

    UILabel *nameCap = [[UILabel alloc] initWithFrame:CGRectZero];
    nameCap.tag = 705;
    nameCap.text = @"Tên mẫu";
    nameCap.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    nameCap.textColor = LCMColorHex(0x475569, 1.0);
    [modal addSubview:nameCap];

    self.editorNameField = [[UITextField alloc] initWithFrame:CGRectZero];
    self.editorNameField.text = initialName;
    self.editorNameField.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    self.editorNameField.textColor = LCMColorHex(0x0F172A, 1.0);
    self.editorNameField.layer.cornerRadius = 10.0;
    self.editorNameField.layer.borderWidth = 1.0;
    self.editorNameField.layer.borderColor = LCMColorHex(0xCBD5E1, 1.0).CGColor;
    self.editorNameField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12, 10)];
    self.editorNameField.leftViewMode = UITextFieldViewModeAlways;
    self.editorNameField.returnKeyType = UIReturnKeyDone;
    self.editorNameField.delegate = self;
    [modal addSubview:self.editorNameField];

    self.editorThresholdLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.editorThresholdLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
    self.editorThresholdLabel.textColor = LCMColorHex(0x1E293B, 1.0);
    self.editorThresholdLabel.text = [NSString stringWithFormat:@"Ngưỡng khớp: %.0f%%", initialThreshold * 100.0f];
    [modal addSubview:self.editorThresholdLabel];

    UIButton *testBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    testBtn.tag = 706;
    testBtn.backgroundColor = LCMColorHex(0xEFF6FF, 1.0);
    testBtn.layer.cornerRadius = 8.0;
    [testBtn setTitle:@"🎯 Test thử" forState:UIControlStateNormal];
    [testBtn setTitleColor:LCMColorHex(0x2563EB, 1.0) forState:UIControlStateNormal];
    testBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    testBtn.hidden = isNew;
    [testBtn addTarget:self action:@selector(handleEditorTestTapped) forControlEvents:UIControlEventTouchUpInside];
    [modal addSubview:testBtn];

    self.editorThresholdSlider = [[UISlider alloc] initWithFrame:CGRectZero];
    self.editorThresholdSlider.minimumValue = 55.0f;
    self.editorThresholdSlider.maximumValue = 99.0f;
    self.editorThresholdSlider.value = roundf(initialThreshold * 100.0f);
    self.editorThresholdSlider.minimumTrackTintColor = LCMColorHex(0x2563EB, 1.0);
    [self.editorThresholdSlider addTarget:self action:@selector(handleEditorSliderChanged) forControlEvents:UIControlEventValueChanged];
    [modal addSubview:self.editorThresholdSlider];

    UIButton *delBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    delBtn.tag = 707;
    delBtn.backgroundColor = UIColor.whiteColor;
    delBtn.layer.cornerRadius = 21.0;
    delBtn.layer.borderWidth = 1.2;
    delBtn.layer.borderColor = LCMColorHex(0xFCA5A5, 1.0).CGColor;
    [delBtn setTitle:isNew ? @"Hủy" : @"🗑 Xóa" forState:UIControlStateNormal];
    [delBtn setTitleColor:LCMColorHex(0xDC2626, 1.0) forState:UIControlStateNormal];
    delBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    [delBtn addTarget:self action:@selector(handleEditorDeleteTapped) forControlEvents:UIControlEventTouchUpInside];
    [modal addSubview:delBtn];

    UIButton *saveBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    saveBtn.tag = 708;
    saveBtn.backgroundColor = LCMColorHex(0x2563EB, 1.0);
    saveBtn.layer.cornerRadius = 21.0;
    [saveBtn setTitle:@"💾 Lưu" forState:UIControlStateNormal];
    [saveBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    saveBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    [saveBtn addTarget:self action:@selector(handleEditorSaveTapped) forControlEvents:UIControlEventTouchUpInside];
    [modal addSubview:saveBtn];

    [self.panelCard addSubview:modal];
    self.templateEditorModal = modal;
    [self layoutTemplateEditorModal];
}

- (void)layoutTemplateEditorModal {
    UIView *m = self.templateEditorModal;
    if (!m) return;
    m.frame = self.panelCard.bounds;
    CGFloat w = m.bounds.size.width;
    CGFloat h = m.bounds.size.height;
    CGFloat pad = 16.0;

    [m viewWithTag:701].frame = CGRectMake(pad, 12, w - 70, 30);
    [m viewWithTag:702].frame = CGRectMake(w - 46, 10, 34, 34);

    CGFloat botSectionH = 200.0;
    CGFloat previewH = MAX(120.0, h - 54.0 - botSectionH);
    UIView *previewBox = [m viewWithTag:703];
    previewBox.frame = CGRectMake(pad, 50, w - pad * 2, previewH);
    self.editorPreviewImageView.frame = CGRectInset(previewBox.bounds, 12, 12);
    [previewBox viewWithTag:704].frame = CGRectMake(previewBox.bounds.size.width - 56, previewBox.bounds.size.height - 56, 46, 46);

    CGFloat y = CGRectGetMaxY(previewBox.frame) + 12.0;
    [m viewWithTag:705].frame = CGRectMake(pad, y, w - pad * 2, 16);
    y += 18.0;
    self.editorNameField.frame = CGRectMake(pad, y, w - pad * 2, 40);
    y += 50.0;
    self.editorThresholdLabel.frame = CGRectMake(pad, y, w - pad * 2 - 96, 26);
    [m viewWithTag:706].frame = CGRectMake(w - pad - 90, y, 90, 28);
    y += 30.0;
    self.editorThresholdSlider.frame = CGRectMake(pad, y, w - pad * 2, 32);

    CGFloat btnW = (w - pad * 3) * 0.5;
    CGFloat btnY = h - 56.0;
    [m viewWithTag:707].frame = CGRectMake(pad, btnY, btnW, 42);
    [m viewWithTag:708].frame = CGRectMake(pad * 2 + btnW, btnY, btnW, 42);
}

- (void)handleEditorSliderChanged {
    int pct = (int)roundf(self.editorThresholdSlider.value);
    self.editorThresholdLabel.text = [NSString stringWithFormat:@"Ngưỡng khớp: %d%%", pct];
}

- (void)closeTemplateEditor {
    [self.editorNameField resignFirstResponder];
    [self releaseKeyboardFocus];
    [self.templateEditorModal removeFromSuperview];
    self.templateEditorModal = nil;
}

- (void)handleEditorRecropTapped {
    [self.editorNameField resignFirstResponder];
    [self releaseKeyboardFocus];

    UIImage *sourceFull = self.editingFullImage;
    if (!sourceFull && self.editingTemplateId.length) {
        sourceFull = [self.store fullImageForTemplateId:self.editingTemplateId];
    }

    if (sourceFull) {
        NSInteger pxW = self.editingCapW > 0 ? self.editingCapW : (NSInteger)CGImageGetWidth(sourceFull.CGImage);
        NSInteger pxH = self.editingCapH > 0 ? self.editingCapH : (NSInteger)CGImageGetHeight(sourceFull.CGImage);
        self.panelBackdrop.hidden = YES;
        self.pillBar.hidden = YES;

        UIView *root = self.overlayWindow.rootViewController.view;
        LCMacroVisualPickerView *picker = [[LCMacroVisualPickerView alloc] initWithFrame:root.bounds
                                                                                   image:sourceFull
                                                                              pixelWidth:pxW
                                                                             pixelHeight:pxH
                                                                                    mode:LCMacroPickerBox
                                                                              initialBox:self.editingCropRect
                                                                                   title:@"Kéo 4 góc hoặc kéo khung để cắt lại"
                                                                         allowFullScreen:NO
                                                                             allowRetake:YES];
        __weak typeof(self) weakSelf = self;
        picker.onComplete = ^(BOOL confirmed, CGPoint pA, CGPoint pB, CGRect box) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            s.pillBar.hidden = NO;
            s.panelBackdrop.hidden = NO;
            if (!confirmed || CGRectIsEmpty(box)) return;
            UIImage *reCropped = [LCMacroVision cropImage:sourceFull normalizedRect:box];
            if (reCropped) {
                s.editingFullImage = sourceFull;
                s.editingCroppedImage = reCropped;
                s.editingCropRect = box;
                s.editingCapW = pxW;
                s.editingCapH = pxH;
                s.editorPreviewImageView.image = reCropped;
            }
        };
        picker.onRetakeRequested = ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            [s recropFromFreshScreenshot];
        };
        [root addSubview:picker];
    } else {
        [self recropFromFreshScreenshot];
    }
}

- (void)recropFromFreshScreenshot {
    [self captureScreenForVisualPickerWithMode:LCMacroPickerBox
                                    initialBox:self.editingCropRect
                                         title:@"Chụp mới: kéo khung chọn lại vùng mẫu"
                               allowFullScreen:NO
                                    completion:^(LCMacroFrame *frame, BOOL confirmed, CGPoint pA, CGPoint pB, CGRect box) {
        self.panelBackdrop.hidden = NO;
        if (!confirmed || !frame || CGRectIsEmpty(box)) return;
        UIImage *reCropped = [LCMacroVision cropImage:frame.image normalizedRect:box];
        if (reCropped) {
            self.editingFullImage = frame.image;
            self.editingCroppedImage = reCropped;
            self.editingCropRect = box;
            self.editingCapW = frame.width;
            self.editingCapH = frame.height;
            self.editorPreviewImageView.image = reCropped;
        }
    }];
}

- (void)handleEditorTestTapped {
    if (!self.editingTemplateId.length) return;
    // Persist current slider/crop before testing live so test uses latest edits.
    [self persistTemplateEditorDismissing:NO];
    [self testTemplateLive:self.editingTemplateId];
}

- (void)handleEditorDeleteTapped {
    if (self.editingIsNew) {
        [self closeTemplateEditor];
        return;
    }
    NSString *tid = self.editingTemplateId;
    [self closeTemplateEditor];
    if (tid.length) {
        [self.store deleteTemplateWithId:tid];
        [self refreshPanelUI];
    }
}

- (void)handleEditorSaveTapped {
    [self persistTemplateEditorDismissing:YES];
}

- (void)persistTemplateEditorDismissing:(BOOL)dismiss {
    [self.editorNameField resignFirstResponder];
    [self releaseKeyboardFocus];
    UIImage *croppedImg = self.editingCroppedImage;
    if (!croppedImg) return;

    NSString *name = [self.editorNameField.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!name.length) name = @"Ảnh mẫu";
    float threshold = roundf(self.editorThresholdSlider.value) / 100.0f;

    NSError *err = nil;
    if (self.editingIsNew || !self.editingTemplateId.length) {
        NSMutableDictionary *meta = [self.store saveTemplateImage:croppedImg
                                                        fullImage:self.editingFullImage
                                                         cropRect:self.editingCropRect
                                                             name:name
                                                        threshold:threshold
                                                     captureWidth:self.editingCapW
                                                    captureHeight:self.editingCapH
                                                            error:&err];
        if (!meta) {
            [self showMessage:@"Lưu thất bại" body:err.localizedDescription ?: @"Không lưu được PNG."];
            return;
        }
        self.editingTemplateId = meta[@"id"];
        self.editingIsNew = NO;
    } else {
        NSMutableDictionary *meta = self.store.templates[self.editingTemplateId];
        if (meta) {
            meta[@"name"] = name;
            meta[@"threshold"] = @(threshold);
        }
        [self.store updateTemplateId:self.editingTemplateId
                        croppedImage:croppedImg
                           fullImage:self.editingFullImage
                            cropRect:self.editingCropRect
                        captureWidth:self.editingCapW
                       captureHeight:self.editingCapH
                               error:&err];
    }

    if (dismiss) {
        [self closeTemplateEditor];
        self.selectedTab = 2;
        [self refreshPanelUI];
    }
}

#pragma mark - Screen Capture & Visual Pickers

- (void)captureScreenForVisualPickerWithMode:(LCMacroPickerMode)mode
                                  initialBox:(CGRect)initialBox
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
                                                                                       image:frame.image
                                                                                  pixelWidth:frame.width
                                                                                 pixelHeight:frame.height
                                                                                        mode:mode
                                                                                  initialBox:initialBox
                                                                                       title:title
                                                                             allowFullScreen:allowFullScreen
                                                                                 allowRetake:NO];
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
                                    initialBox:CGRectZero
                                         title:@"Kéo vẽ khung quanh nút/biểu tượng cần nhận diện"
                               allowFullScreen:NO
                                    completion:^(LCMacroFrame *frame, BOOL confirmed, CGPoint pA, CGPoint pB, CGRect box) {
        if (!confirmed || !frame || CGRectIsEmpty(box)) return;
        UIImage *cropped = [LCMacroVision cropImage:frame.image normalizedRect:box];
        if (!cropped) {
            [self showMessage:@"Vùng chọn quá nhỏ" body:@"Hãy kéo khung lớn hơn một chút."];
            return;
        }
        [self openTemplateEditorForId:nil
                         croppedImage:cropped
                            fullImage:frame.image
                             cropRect:box
                         captureWidth:frame.width
                        captureHeight:frame.height
                                isNew:YES];
    }];
}

- (void)testTemplateLive:(NSString *)templateId {
    NSDictionary *meta = self.store.templates[templateId];
    if (!meta) return;
    NSInteger tw = 0, th = 0;
    NSData *tmplRGBA = [self.store rgbaDataForTemplateId:templateId outWidth:&tw outHeight:&th];
    if (!tmplRGBA) return;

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
            if (threshold <= 0.1f) threshold = 0.80f;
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
                    if (hits.firstObject) {
                        LCMacroTemplateMatch *best = hits.firstObject;
                        [self appendLog:[NSString stringWithFormat:@"Test [%@]: %.0f%% tại (%.0f%%,%.0f%%)",
                                         meta[@"name"], best.score * 100.0,
                                         CGRectGetMidX(best.normalizedRect) * 100.0, CGRectGetMidY(best.normalizedRect) * 100.0]];
                        [self flashNormalizedRect:best.normalizedRect
                                            label:[NSString stringWithFormat:@"%@ %.0f%%", meta[@"name"], best.score * 100.0]
                                       completion:^{ self.panelBackdrop.hidden = !panelWasOpen; }];
                    } else {
                        self.panelBackdrop.hidden = !panelWasOpen;
                        [self showMessage:@"Chưa khớp trên màn hình"
                                     body:[NSString stringWithFormat:@"Không thấy \"%@\" ở ngưỡng %.0f%%.", meta[@"name"], threshold * 100.0]];
                    }
                });
            });
        }];
    });
}

- (void)flashNormalizedRect:(CGRect)normRect label:(NSString *)label completion:(nullable void (^)(void))completion {
    [self.matchFlashView removeFromSuperview];
    UIView *root = self.overlayWindow.rootViewController.view;
    UIWindow *target = [LCAutoClicker.shared automationTargetWindow];
    CGRect baseBounds = target ? [root convertRect:target.bounds fromView:target] : root.bounds;
    CGRect rect = CGRectMake(
        baseBounds.origin.x + normRect.origin.x * baseBounds.size.width,
        baseBounds.origin.y + normRect.origin.y * baseBounds.size.height,
        MAX(22.0, normRect.size.width * baseBounds.size.width),
        MAX(22.0, normRect.size.height * baseBounds.size.height)
    );
    UIView *box = [[UIView alloc] initWithFrame:rect];
    box.userInteractionEnabled = NO;
    box.layer.borderColor = LCMColorHex(0x10B981, 1.0).CGColor;
    box.layer.borderWidth = 3.0;
    box.backgroundColor = LCMColorHex(0x10B981, 0.22);

    UILabel *tag = [[UILabel alloc] initWithFrame:CGRectMake(0, -22, MAX(120, rect.size.width), 20)];
    tag.backgroundColor = LCMColorHex(0x065F46, 0.94);
    tag.textColor = UIColor.whiteColor;
    tag.font = [UIFont boldSystemFontOfSize:11];
    tag.text = [NSString stringWithFormat:@" %@ ", label];
    tag.layer.cornerRadius = 5.0;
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
        [self captureScreenForVisualPickerWithMode:LCMacroPickerPoint initialBox:CGRectZero
                                             title:@"Chạm vào vị trí muốn click trên màn hình game"
                                   allowFullScreen:NO
                                        completion:^(LCMacroFrame *f, BOOL ok, CGPoint pA, CGPoint pB, CGRect box) {
            if (!ok) return;
            step[@"x"] = @(pA.x); step[@"y"] = @(pA.y);
            [self appendStep:step];
        }];
        return;
    }

    if ([type isEqualToString:@"swipe"]) {
        [self captureScreenForVisualPickerWithMode:LCMacroPickerSwipe initialBox:CGRectZero
                                             title:@"Chạm điểm ĐẦU rồi chạm điểm CUỐI đường vuốt"
                                   allowFullScreen:NO
                                        completion:^(LCMacroFrame *f, BOOL ok, CGPoint pA, CGPoint pB, CGRect box) {
            if (!ok) return;
            step[@"fromX"] = @(pA.x); step[@"fromY"] = @(pA.y);
            step[@"toX"] = @(pB.x); step[@"toY"] = @(pB.y);
            [self appendStep:step];
        }];
        return;
    }

    if ([type isEqualToString:@"tapTemplate"] || [type isEqualToString:@"findTemplate"]) {
        [self pickTemplateWithTitle:@"Chọn mẫu ảnh" completion:^(NSString *tid) {
            if (!tid.length) return;
            step[@"templateId"] = tid;
            [self appendStep:step];
        }];
        return;
    }

    if ([type isEqualToString:@"tapText"] || [type isEqualToString:@"findText"]) {
        [self promptTextWithTitle:[type isEqualToString:@"tapText"] ? @"Chạm chữ OCR" : @"Tìm chữ lưu biến"
                          message:@"Nhập nội dung chữ cần tìm (không phân biệt dấu):"
                     defaultValue:@"" placeholder:@"Ví dụ: Nhận thưởng"
                         keyboard:UIKeyboardTypeDefault completion:^(NSString *val) {
            if (!val.length) return;
            step[@"text"] = val;
            [self appendStep:step];
        }];
        return;
    }

    if ([type isEqualToString:@"readText"]) {
        [self captureScreenForVisualPickerWithMode:LCMacroPickerBox initialBox:CGRectZero
                                             title:@"Kéo chọn vùng đọc chữ OCR (hoặc Toàn màn hình)"
                                   allowFullScreen:YES
                                        completion:^(LCMacroFrame *f, BOOL ok, CGPoint pA, CGPoint pB, CGRect box) {
            if (!ok) return;
            step[@"region"] = [LCMacroStore dictionaryFromRect:box];
            [self promptTextWithTitle:@"Tên biến lưu chữ" message:nil defaultValue:@"ocr" placeholder:@"ocr"
                             keyboard:UIKeyboardTypeDefault completion:^(NSString *vn) {
                if (!vn.length) return;
                step[@"variableName"] = vn;
                [self appendStep:step];
            }];
        }];
        return;
    }

    if ([type isEqualToString:@"wait"]) {
        [self promptTextWithTitle:@"Thời gian đợi (ms)" message:@"1000 ms = 1 giây:"
                     defaultValue:@"1000" placeholder:@"1000" keyboard:UIKeyboardTypeNumberPad completion:^(NSString *val) {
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
        [self promptTextWithTitle:@"Số vòng lặp (0 = vô hạn)" message:@"Thêm bước 'Kết thúc lặp' ở cuối cụm cần lặp:"
                     defaultValue:@"5" placeholder:@"5" keyboard:UIKeyboardTypeNumberPad completion:^(NSString *val) {
            if (!val.length) return;
            step[@"maxCount"] = @(MAX(0, val.integerValue));
            [self appendStep:step];
        }];
        return;
    }

    if ([type isEqualToString:@"runMacro"]) {
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Chọn Macro cần gọi" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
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
        [self promptTextWithTitle:@"URL HTTP Request" message:@"Hỗ trợ chèn biến ${tenBien}:"
                     defaultValue:@"https://" placeholder:@"https://..." keyboard:UIKeyboardTypeURL completion:^(NSString *val) {
            if (!val.length) return;
            step[@"url"] = val;
            [self appendStep:step];
        }];
        return;
    }

    [self appendStep:step];
}

- (void)pickTemplateWithTitle:(NSString *)title completion:(void (^)(NSString * _Nullable templateId))completion {
    [self rebuildFilteredData];
    NSArray<NSString *> *allIds = self.store.templates.allKeys;
    if (allIds.count == 0) {
        [self showMessage:@"Chưa có ảnh mẫu" body:@"Chuyển sang tab 'Mẫu' bấm nút máy ảnh để chụp mẫu trước."];
        if (completion) completion(nil);
        return;
    }
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:title message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *tid in allIds) {
        NSDictionary *meta = self.store.templates[tid];
        NSString *lbl = [NSString stringWithFormat:@"%@ (%.0f%%)", meta[@"name"] ?: tid, [meta[@"threshold"] floatValue] * 100.0];
        [sheet addAction:[UIAlertAction actionWithTitle:lbl style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            if (completion) completion(tid);
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
        if (completion) completion(nil);
    }]];
    [self presentAlert:sheet];
}

- (void)editSetVariableStep:(NSMutableDictionary *)step isNew:(BOOL)isNew {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Gán / Tính toán biến"
                                                                   message:@"Phép toán: set, append, add, sub, mul, div"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = @"Tên biến"; tf.text = step[@"variableName"] ?: @"count"; }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = @"Phép toán (set/add/sub/append)"; tf.text = step[@"operation"] ?: @"set"; }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = @"Giá trị (vd: 1 hoặc ${ocr})"; tf.text = step[@"value"] ?: @"0"; }];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"Lưu" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *vn = weakAlert.textFields[0].text ?: @"";
        NSString *op = weakAlert.textFields[1].text.lowercaseString ?: @"set";
        NSString *val = weakAlert.textFields[2].text ?: @"";
        [self releaseKeyboardFocus];
        if (!vn.length) return;
        step[@"variableName"] = vn; step[@"operation"] = op.length ? op : @"set"; step[@"value"] = val;
        if (isNew) [self appendStep:step];
        else { [self.store saveMacros:nil]; [self refreshPanelUI]; }
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
        [self releaseKeyboardFocus];
    }]];
    [self presentAlert:alert];
}

#pragma mark - "Sửa hành động" Visual Step & Multi-Condition Modal

- (UIButton *)makeStepCallbackButton:(void (^)(void))tap {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    if (@available(iOS 14.0, *)) {
        [btn addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
            if (tap) tap();
        }] forControlEvents:UIControlEventTouchUpInside];
    }
    return btn;
}

- (UITextField *)makeStepDarkField:(NSString *)text
                       placeholder:(NSString *)placeholder
                          keyboard:(UIKeyboardType)keyboard
                          onChange:(void (^)(NSString *val))onChange {
    UITextField *tf = [[UITextField alloc] initWithFrame:CGRectZero];
    tf.text = text ?: @"";
    tf.attributedPlaceholder = [[NSAttributedString alloc] initWithString:(placeholder ?: @"")
                                                               attributes:@{NSForegroundColorAttributeName: LCMColorHex(0x64748B, 1.0)}];
    tf.keyboardType = keyboard;
    tf.returnKeyType = UIReturnKeyDone;
    tf.delegate = self;
    tf.textColor = UIColor.whiteColor;
    tf.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightMedium];
    tf.backgroundColor = LCMColorHex(0x0F172A, 0.85);
    tf.layer.cornerRadius = 10.0;
    tf.layer.borderWidth = 1.0;
    tf.layer.borderColor = LCMColorHex(0x334155, 1.0).CGColor;
    tf.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 10)];
    tf.leftViewMode = UITextFieldViewModeAlways;
    if (@available(iOS 14.0, *)) {
        __weak UITextField *weakTf = tf;
        [tf addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
            if (onChange) onChange(weakTf.text ?: @"");
        }] forControlEvents:UIControlEventEditingChanged];
    }
    return tf;
}

- (UIView *)buildTemplatePreviewBanner:(NSString *)tid onChangeTapped:(void (^)(void))onChange {
    UIView *card = [[UIView alloc] initWithFrame:CGRectZero];
    card.backgroundColor = UIColor.whiteColor;
    card.layer.cornerRadius = 12.0;

    NSDictionary *meta = tid.length ? self.store.templates[tid] : nil;
    UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectMake(10, 8, 46, 46)];
    iv.backgroundColor = LCMColorHex(0xEEF2F7, 1.0);
    iv.layer.cornerRadius = 8.0;
    iv.clipsToBounds = YES;
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.image = tid.length ? [self.store imageForTemplateId:tid] : [UIImage systemImageNamed:@"photo"];
    iv.tintColor = LCMColorHex(0x94A3B8, 1.0);
    [card addSubview:iv];

    UILabel *nameLbl = [[UILabel alloc] initWithFrame:CGRectZero];
    nameLbl.tag = 11;
    nameLbl.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightBold];
    nameLbl.textColor = LCMColorHex(0x0F172A, 1.0);
    nameLbl.text = meta[@"name"] ?: (tid.length ? tid : @"Chưa chọn mẫu");
    [card addSubview:nameLbl];

    UILabel *subLbl = [[UILabel alloc] initWithFrame:CGRectZero];
    subLbl.tag = 12;
    subLbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
    subLbl.textColor = LCMColorHex(0x64748B, 1.0);
    subLbl.text = meta
        ? [NSString stringWithFormat:@"%ld×%ld · %.0f%%",
           (long)[meta[@"width"] integerValue], (long)[meta[@"height"] integerValue], [meta[@"threshold"] floatValue] * 100.0]
        : @"Bấm Đổi để chọn mẫu";
    [card addSubview:subLbl];

    UIButton *chgBtn = [self makeStepCallbackButton:onChange];
    chgBtn.tag = 13;
    chgBtn.backgroundColor = LCMColorHex(0x5B4B9E, 1.0);
    [chgBtn setTitle:@"Change" forState:UIControlStateNormal];
    [chgBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    chgBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    chgBtn.layer.cornerRadius = 15.0;
    [card addSubview:chgBtn];
    return card;
}

- (void)layoutTemplateBanner:(UIView *)card frame:(CGRect)frame {
    card.frame = frame;
    CGFloat w = frame.size.width;
    [card viewWithTag:13].frame = CGRectMake(w - 82, 16, 72, 30);
    [card viewWithTag:11].frame = CGRectMake(64, 11, MAX(40, w - 154), 19);
    [card viewWithTag:12].frame = CGRectMake(64, 32, MAX(40, w - 154), 17);
}

- (UIButton *)makeCheckboxRow:(NSString *)title checked:(BOOL)checked width:(CGFloat)width y:(CGFloat)y onToggle:(void (^)(void))onToggle {
    UIButton *row = [self makeStepCallbackButton:onToggle];
    row.frame = CGRectMake(12, y, width - 24, 34);
    row.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    NSString *sym = checked ? @"checkmark.square.fill" : @"square";
    [row setImage:[UIImage systemImageNamed:sym] forState:UIControlStateNormal];
    row.tintColor = checked ? LCMColorHex(0x818CF8, 1.0) : LCMColorHex(0x94A3B8, 1.0);
    [row setTitle:[NSString stringWithFormat:@"  %@", title] forState:UIControlStateNormal];
    [row setTitleColor:LCMColorHex(0xF1F5F9, 1.0) forState:UIControlStateNormal];
    row.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    return row;
}

- (UIButton *)makeRadioRow:(NSString *)title selected:(BOOL)selected width:(CGFloat)width y:(CGFloat)y onSelect:(void (^)(void))onSelect {
    UIButton *row = [self makeStepCallbackButton:onSelect];
    row.frame = CGRectMake(12, y, width - 24, 32);
    row.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    NSString *sym = selected ? @"largecircle.fill.circle" : @"circle";
    [row setImage:[UIImage systemImageNamed:sym] forState:UIControlStateNormal];
    row.tintColor = selected ? LCMColorHex(0x818CF8, 1.0) : LCMColorHex(0x94A3B8, 1.0);
    [row setTitle:[NSString stringWithFormat:@"  %@", title] forState:UIControlStateNormal];
    [row setTitleColor:LCMColorHex(0xE2E8F0, 1.0) forState:UIControlStateNormal];
    row.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    return row;
}

- (NSString *)resolvedRegionModeForDict:(NSDictionary *)dict defaultForTemplate:(BOOL)defaultTemplateArea {
    NSString *m = [dict[@"regionMode"] isKindOfClass:NSString.class] ? dict[@"regionMode"] : nil;
    if (m.length) return m;
    CGRect custom = [LCMacroStore rectFromDictionary:dict[@"region"]];
    if (!CGRectIsEmpty(custom)) return @"custom";
    return defaultTemplateArea ? @"templateArea" : @"full";
}

- (void)showStepOptionsAtIndex:(NSInteger)index {
    NSMutableDictionary *macro = [self activeMacro];
    NSMutableArray *actions = macro[@"actions"];
    if (index < 0 || index >= (NSInteger)actions.count) return;
    NSDictionary *orig = actions[(NSUInteger)index];
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:orig options:0 error:nil];
    NSMutableDictionary *draft = jsonData
        ? [NSJSONSerialization JSONObjectWithData:jsonData options:NSJSONReadingMutableContainers error:nil]
        : [orig mutableCopy];
    if (![draft isKindOfClass:NSMutableDictionary.class]) return;
    [LCMacroStore mutableConditionsForStep:draft];

    [self dismissSubModals];
    self.editingStepIndex = index;
    self.editingStepDraft = draft;

    UIView *modal = [[UIView alloc] initWithFrame:self.panelCard.bounds];
    modal.backgroundColor = LCMColorHex(0x131524, 1.0);
    modal.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    __weak typeof(self) weakSelf = self;
    UIButton *backBtn = [self makeStepCallbackButton:^{
        [weakSelf closeStepEditor];
    }];
    backBtn.tag = 801;
    backBtn.tintColor = UIColor.whiteColor;
    [backBtn setImage:[UIImage systemImageNamed:@"arrow.left"] forState:UIControlStateNormal];
    [modal addSubview:backBtn];

    UILabel *hdr = [[UILabel alloc] initWithFrame:CGRectZero];
    hdr.tag = 802;
    hdr.text = @"Sửa hành động";
    hdr.textColor = UIColor.whiteColor;
    hdr.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    [modal addSubview:hdr];

    UIButton *upBtn = [self makeStepCallbackButton:^{ [weakSelf moveEditingStepBy:-1]; }];
    upBtn.tag = 803;
    upBtn.tintColor = LCMColorHex(0x94A3B8, 1.0);
    [upBtn setImage:[UIImage systemImageNamed:@"arrow.up"] forState:UIControlStateNormal];
    upBtn.enabled = (index > 0);
    upBtn.alpha = (index > 0) ? 1.0 : 0.35;
    [modal addSubview:upBtn];

    UIButton *downBtn = [self makeStepCallbackButton:^{ [weakSelf moveEditingStepBy:1]; }];
    downBtn.tag = 804;
    downBtn.tintColor = LCMColorHex(0x94A3B8, 1.0);
    [downBtn setImage:[UIImage systemImageNamed:@"arrow.down"] forState:UIControlStateNormal];
    downBtn.enabled = (index + 1 < (NSInteger)actions.count);
    downBtn.alpha = (index + 1 < (NSInteger)actions.count) ? 1.0 : 0.35;
    [modal addSubview:downBtn];

    UIButton *delStepBtn = [self makeStepCallbackButton:^{ [weakSelf deleteEditingStep]; }];
    delStepBtn.tag = 805;
    delStepBtn.tintColor = LCMColorHex(0xF87171, 1.0);
    [delStepBtn setImage:[UIImage systemImageNamed:@"trash"] forState:UIControlStateNormal];
    [modal addSubview:delStepBtn];

    self.stepEditorScroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    self.stepEditorScroll.alwaysBounceVertical = YES;
    [modal addSubview:self.stepEditorScroll];

    UIButton *saveBtn = [self makeStepCallbackButton:^{ [weakSelf commitStepEditor]; }];
    saveBtn.tag = 806;
    saveBtn.backgroundColor = LCMColorHex(0x5865F2, 1.0);
    saveBtn.layer.cornerRadius = 14.0;
    [saveBtn setTitle:@"✓  Cập nhật" forState:UIControlStateNormal];
    [saveBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    saveBtn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    [modal addSubview:saveBtn];

    [self.panelCard addSubview:modal];
    self.stepEditorModal = modal;
    [self layoutStepEditorModal];
}

- (void)layoutStepEditorModal {
    UIView *m = self.stepEditorModal;
    if (!m) return;
    m.frame = self.panelCard.bounds;
    CGFloat w = m.bounds.size.width;
    CGFloat h = m.bounds.size.height;

    [m viewWithTag:801].frame = CGRectMake(10, 10, 34, 34);
    [m viewWithTag:802].frame = CGRectMake(48, 10, w - 166, 34);
    [m viewWithTag:803].frame = CGRectMake(w - 114, 10, 32, 34);
    [m viewWithTag:804].frame = CGRectMake(w - 80, 10, 32, 34);
    [m viewWithTag:805].frame = CGRectMake(w - 44, 10, 34, 34);

    [m viewWithTag:806].frame = CGRectMake(14, h - 56, w - 28, 44);
    self.stepEditorScroll.frame = CGRectMake(0, 50, w, MAX(80.0, h - 114));
    [self rebuildStepEditorContent];
}

- (void)rebuildStepEditorContent {
    UIScrollView *scroll = self.stepEditorScroll;
    NSMutableDictionary *step = self.editingStepDraft;
    if (!scroll || !step) return;
    for (UIView *sub in scroll.subviews) [sub removeFromSuperview];

    CGFloat W = scroll.bounds.size.width;
    if (W < 60.0) return;
    CGFloat pad = 14.0;
    CGFloat cardW = W - pad * 2;
    CGFloat y = 6.0;
    NSString *type = step[@"type"] ?: @"";
    __weak typeof(self) weakSelf = self;

    // 1. Primary Action Config Card
    UIView *actCard = [[UIView alloc] initWithFrame:CGRectZero];
    actCard.backgroundColor = LCMColorHex(0x1E2235, 1.0);
    actCard.layer.cornerRadius = 14.0;
    actCard.layer.borderWidth = 1.0;
    actCard.layer.borderColor = LCMColorHex(0x334155, 1.0).CGColor;

    NSString *sym = nil; UIColor *col = nil;
    [LCMacroEngine iconForStepType:type outSymbol:&sym outColor:&col];
    UIImageView *typeIcon = [[UIImageView alloc] initWithFrame:CGRectMake(12, 12, 20, 20)];
    typeIcon.image = [UIImage systemImageNamed:sym];
    typeIcon.tintColor = col;
    [actCard addSubview:typeIcon];

    UILabel *actTitle = [[UILabel alloc] initWithFrame:CGRectMake(38, 11, cardW - 50, 22)];
    actTitle.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightBold];
    actTitle.textColor = UIColor.whiteColor;
    actTitle.text = [LCMacroStore summaryForStep:step templates:self.store.templates];
    [actCard addSubview:actTitle];
    CGFloat ay = 42.0;

    if ([type isEqualToString:@"tapTemplate"] || [type isEqualToString:@"findTemplate"]) {
        UIView *banner = [self buildTemplatePreviewBanner:(step[@"templateId"] ?: @"") onChangeTapped:^{
            [weakSelf pickTemplateWithTitle:@"Chọn ảnh mẫu" completion:^(NSString *tid) {
                if (!tid.length) return;
                step[@"templateId"] = tid;
                [weakSelf rebuildStepEditorContent];
            }];
        }];
        [self layoutTemplateBanner:banner frame:CGRectMake(12, ay, cardW - 24, 62)];
        [actCard addSubview:banner];
        ay += 72.0;

        UILabel *srTitle = [[UILabel alloc] initWithFrame:CGRectMake(12, ay, cardW - 24, 18)];
        srTitle.text = @"Search Region (Vùng tìm kiếm)";
        srTitle.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        srTitle.textColor = LCMColorHex(0xCBD5E1, 1.0);
        [actCard addSubview:srTitle];
        ay += 22.0;

        NSString *rMode = [self resolvedRegionModeForDict:step defaultForTemplate:NO];
        [actCard addSubview:[self makeRadioRow:@"Full Screen (Toàn màn hình)" selected:[rMode isEqualToString:@"full"] width:cardW y:ay onSelect:^{
            step[@"regionMode"] = @"full";
            [step removeObjectForKey:@"region"];
            [weakSelf rebuildStepEditorContent];
        }]];
        ay += 32.0;
        [actCard addSubview:[self makeRadioRow:@"Template Area (+50px)" selected:[rMode isEqualToString:@"templateArea"] width:cardW y:ay onSelect:^{
            step[@"regionMode"] = @"templateArea";
            [weakSelf rebuildStepEditorContent];
        }]];
        ay += 32.0;
        CGRect cRect = [LCMacroStore rectFromDictionary:step[@"region"]];
        NSString *cTitle = CGRectIsEmpty(cRect)
            ? @"Custom Region (Chọn vùng...)"
            : [NSString stringWithFormat:@"Custom Region (%.0f%%,%.0f%% · %.0f%%×%.0f%%)",
               cRect.origin.x * 100, cRect.origin.y * 100, cRect.size.width * 100, cRect.size.height * 100];
        [actCard addSubview:[self makeRadioRow:cTitle selected:[rMode isEqualToString:@"custom"] width:cardW y:ay onSelect:^{
            [weakSelf captureScreenForVisualPickerWithMode:LCMacroPickerBox initialBox:cRect
                                                     title:@"Kéo chọn vùng tìm kiếm tùy chỉnh" allowFullScreen:NO
                                                completion:^(LCMacroFrame *f, BOOL ok, CGPoint pA, CGPoint pB, CGRect box) {
                if (!ok || CGRectIsEmpty(box)) return;
                step[@"regionMode"] = @"custom";
                step[@"region"] = [LCMacroStore dictionaryFromRect:box];
                [weakSelf rebuildStepEditorContent];
            }];
        }]];
        ay += 38.0;

        UILabel *tmoLbl = [[UILabel alloc] initWithFrame:CGRectMake(12, ay + 8, 130, 20)];
        tmoLbl.text = @"Chờ tối đa (ms):";
        tmoLbl.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
        tmoLbl.textColor = LCMColorHex(0xCBD5E1, 1.0);
        [actCard addSubview:tmoLbl];
        UITextField *tmoField = [self makeStepDarkField:[NSString stringWithFormat:@"%ld", (long)[step[@"timeoutMs"] integerValue]]
                                            placeholder:@"3000" keyboard:UIKeyboardTypeNumberPad
                                               onChange:^(NSString *val) { step[@"timeoutMs"] = @(MAX(0, val.integerValue)); }];
        tmoField.frame = CGRectMake(144, ay, cardW - 156, 36);
        [actCard addSubview:tmoField];
        ay += 44.0;

        if ([type isEqualToString:@"findTemplate"]) {
            UITextField *vnField = [self makeStepDarkField:(step[@"variableName"] ?: @"pos")
                                               placeholder:@"Tên biến lưu tọa độ" keyboard:UIKeyboardTypeDefault
                                                  onChange:^(NSString *val) { step[@"variableName"] = val; }];
            vnField.frame = CGRectMake(12, ay, cardW - 24, 36);
            [actCard addSubview:vnField];
            ay += 44.0;
        }
    } else if ([type isEqualToString:@"tap"]) {
        UIButton *pickBtn = [self makeStepCallbackButton:^{
            [weakSelf captureScreenForVisualPickerWithMode:LCMacroPickerPoint initialBox:CGRectZero title:@"Chạm vị trí mới trên màn hình game" allowFullScreen:NO
                                                completion:^(LCMacroFrame *f, BOOL ok, CGPoint pA, CGPoint pB, CGRect box) {
                if (!ok) return;
                step[@"x"] = @(pA.x); step[@"y"] = @(pA.y); step[@"coordVar"] = @"";
                [weakSelf rebuildStepEditorContent];
            }];
        }];
        pickBtn.frame = CGRectMake(12, ay, cardW - 24, 38);
        pickBtn.backgroundColor = LCMColorHex(0x2563EB, 1.0);
        pickBtn.layer.cornerRadius = 10.0;
        [pickBtn setTitle:@"📍 Chọn lại điểm chạm trên màn hình" forState:UIControlStateNormal];
        [pickBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        pickBtn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
        [actCard addSubview:pickBtn];
        ay += 46.0;

        UITextField *cvField = [self makeStepDarkField:(step[@"coordVar"] ?: @"")
                                           placeholder:@"Hoặc nhập tên biến tọa độ (để trống nếu cố định)" keyboard:UIKeyboardTypeDefault
                                              onChange:^(NSString *val) { step[@"coordVar"] = val; }];
        cvField.frame = CGRectMake(12, ay, cardW - 24, 36);
        [actCard addSubview:cvField];
        ay += 44.0;
    } else if ([type isEqualToString:@"swipe"]) {
        UIButton *pickBtn = [self makeStepCallbackButton:^{
            [weakSelf captureScreenForVisualPickerWithMode:LCMacroPickerSwipe initialBox:CGRectZero title:@"Chạm điểm ĐẦU → điểm CUỐI" allowFullScreen:NO
                                                completion:^(LCMacroFrame *f, BOOL ok, CGPoint pA, CGPoint pB, CGRect box) {
                if (!ok) return;
                step[@"fromX"] = @(pA.x); step[@"fromY"] = @(pA.y); step[@"toX"] = @(pB.x); step[@"toY"] = @(pB.y);
                [weakSelf rebuildStepEditorContent];
            }];
        }];
        pickBtn.frame = CGRectMake(12, ay, cardW - 24, 38);
        pickBtn.backgroundColor = LCMColorHex(0xD97706, 1.0);
        pickBtn.layer.cornerRadius = 10.0;
        [pickBtn setTitle:@"👉 Chọn lại đường vuốt trên màn hình" forState:UIControlStateNormal];
        [pickBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        pickBtn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
        [actCard addSubview:pickBtn];
        ay += 46.0;

        UITextField *durField = [self makeStepDarkField:[NSString stringWithFormat:@"%ld", (long)[step[@"durationMs"] integerValue]]
                                            placeholder:@"Thời gian vuốt ms (350)" keyboard:UIKeyboardTypeNumberPad
                                               onChange:^(NSString *val) { step[@"durationMs"] = @(MAX(100, val.integerValue)); }];
        durField.frame = CGRectMake(12, ay, cardW - 24, 36);
        [actCard addSubview:durField];
        ay += 44.0;
    } else if ([type isEqualToString:@"tapText"] || [type isEqualToString:@"findText"]) {
        UITextField *txtField = [self makeStepDarkField:(step[@"text"] ?: @"")
                                            placeholder:@"Nội dung chữ cần tìm" keyboard:UIKeyboardTypeDefault
                                               onChange:^(NSString *val) { step[@"text"] = val; }];
        txtField.frame = CGRectMake(12, ay, cardW - 24, 36);
        [actCard addSubview:txtField];
        ay += 44.0;

        UITextField *tmoField = [self makeStepDarkField:[NSString stringWithFormat:@"%ld", (long)[step[@"timeoutMs"] integerValue]]
                                            placeholder:@"Timeout tìm chữ ms (3000)" keyboard:UIKeyboardTypeNumberPad
                                               onChange:^(NSString *val) { step[@"timeoutMs"] = @(MAX(0, val.integerValue)); }];
        tmoField.frame = CGRectMake(12, ay, cardW - 24, 36);
        [actCard addSubview:tmoField];
        ay += 44.0;
    } else if ([type isEqualToString:@"readText"]) {
        UITextField *vnField = [self makeStepDarkField:(step[@"variableName"] ?: @"ocr")
                                           placeholder:@"Tên biến lưu chữ" keyboard:UIKeyboardTypeDefault
                                              onChange:^(NSString *val) { step[@"variableName"] = val; }];
        vnField.frame = CGRectMake(12, ay, cardW - 24, 36);
        [actCard addSubview:vnField];
        ay += 44.0;

        UIButton *roiBtn = [self makeStepCallbackButton:^{
            CGRect cur = [LCMacroStore rectFromDictionary:step[@"region"]];
            [weakSelf captureScreenForVisualPickerWithMode:LCMacroPickerBox initialBox:cur title:@"Chọn vùng đọc chữ OCR" allowFullScreen:YES
                                                completion:^(LCMacroFrame *f, BOOL ok, CGPoint pA, CGPoint pB, CGRect box) {
                if (!ok) return;
                step[@"region"] = [LCMacroStore dictionaryFromRect:box];
                [weakSelf rebuildStepEditorContent];
            }];
        }];
        roiBtn.frame = CGRectMake(12, ay, cardW - 24, 36);
        roiBtn.backgroundColor = LCMColorHex(0x4F46E5, 1.0);
        roiBtn.layer.cornerRadius = 10.0;
        [roiBtn setTitle:@"📐 Chọn vùng đọc chữ OCR" forState:UIControlStateNormal];
        [roiBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        roiBtn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
        [actCard addSubview:roiBtn];
        ay += 44.0;
    } else if ([type isEqualToString:@"wait"]) {
        UITextField *wField = [self makeStepDarkField:[NSString stringWithFormat:@"%ld", (long)[step[@"durationMs"] integerValue]]
                                          placeholder:@"Thời gian đợi ms (1000)" keyboard:UIKeyboardTypeNumberPad
                                             onChange:^(NSString *val) { step[@"durationMs"] = @(MAX(10, val.integerValue)); }];
        wField.frame = CGRectMake(12, ay, cardW - 24, 36);
        [actCard addSubview:wField];
        ay += 44.0;
    } else if ([type isEqualToString:@"setVariable"]) {
        UITextField *vnField = [self makeStepDarkField:(step[@"variableName"] ?: @"count")
                                           placeholder:@"Tên biến" keyboard:UIKeyboardTypeDefault
                                              onChange:^(NSString *val) { step[@"variableName"] = val; }];
        vnField.frame = CGRectMake(12, ay, (cardW - 32) * 0.45, 36);
        [actCard addSubview:vnField];

        UITextField *opField = [self makeStepDarkField:(step[@"operation"] ?: @"set")
                                           placeholder:@"set/add/sub" keyboard:UIKeyboardTypeDefault
                                              onChange:^(NSString *val) { step[@"operation"] = val.lowercaseString; }];
        opField.frame = CGRectMake(20 + (cardW - 32) * 0.45, ay, (cardW - 32) * 0.55, 36);
        [actCard addSubview:opField];
        ay += 44.0;

        UITextField *valField = [self makeStepDarkField:(step[@"value"] ?: @"0")
                                            placeholder:@"Giá trị (hỗ trợ ${tenBien})" keyboard:UIKeyboardTypeDefault
                                               onChange:^(NSString *val) { step[@"value"] = val; }];
        valField.frame = CGRectMake(12, ay, cardW - 24, 36);
        [actCard addSubview:valField];
        ay += 44.0;
    } else if ([type isEqualToString:@"loopStart"]) {
        UITextField *lcField = [self makeStepDarkField:[NSString stringWithFormat:@"%ld", (long)[step[@"maxCount"] integerValue]]
                                           placeholder:@"Số lần lặp (0 = vô hạn)" keyboard:UIKeyboardTypeNumberPad
                                              onChange:^(NSString *val) { step[@"maxCount"] = @(MAX(0, val.integerValue)); }];
        lcField.frame = CGRectMake(12, ay, cardW - 24, 36);
        [actCard addSubview:lcField];
        ay += 44.0;
    } else if ([type isEqualToString:@"httpRequest"]) {
        UITextField *uField = [self makeStepDarkField:(step[@"url"] ?: @"https://")
                                          placeholder:@"URL" keyboard:UIKeyboardTypeURL
                                             onChange:^(NSString *val) { step[@"url"] = val; }];
        uField.frame = CGRectMake(12, ay, cardW - 24, 36);
        [actCard addSubview:uField];
        ay += 44.0;
    }

    // Post-delay row on action card
    UILabel *pdLbl = [[UILabel alloc] initWithFrame:CGRectMake(12, ay + 8, 130, 20)];
    pdLbl.text = @"Nghỉ sau bước (ms):";
    pdLbl.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
    pdLbl.textColor = LCMColorHex(0x94A3B8, 1.0);
    [actCard addSubview:pdLbl];
    UITextField *pdField = [self makeStepDarkField:[NSString stringWithFormat:@"%ld", (long)[step[@"postDelayMs"] integerValue]]
                                       placeholder:@"250" keyboard:UIKeyboardTypeNumberPad
                                          onChange:^(NSString *val) { step[@"postDelayMs"] = @(MAX(0, val.integerValue)); }];
    pdField.frame = CGRectMake(144, ay, cardW - 156, 36);
    [actCard addSubview:pdField];
    ay += 48.0;

    actCard.frame = CGRectMake(pad, y, cardW, ay);
    [scroll addSubview:actCard];
    y += ay + 14.0;

    // 2. Multi-Condition Cards (matching Screenshots 1 & 2)
    NSMutableArray<NSMutableDictionary *> *conditions = [LCMacroStore mutableConditionsForStep:step];
    for (NSUInteger ci = 0; ci < conditions.count; ci++) {
        NSMutableDictionary *cond = conditions[ci];
        NSString *cType = cond[@"type"] ?: @"templateVisible";

        UIView *cCard = [[UIView alloc] initWithFrame:CGRectZero];
        cCard.backgroundColor = LCMColorHex(0x272A3A, 1.0);
        cCard.layer.cornerRadius = 16.0;
        cCard.layer.borderWidth = 1.0;
        cCard.layer.borderColor = LCMColorHex(0x64748B, 0.45).CGColor;

        UIImageView *cIcon = [[UIImageView alloc] initWithFrame:CGRectMake(12, 12, 18, 18)];
        cIcon.tintColor = LCMColorHex(0x818CF8, 1.0);
        cIcon.image = [UIImage systemImageNamed:[cType isEqualToString:@"templateVisible"] ? @"photo.fill"
            : ([cType isEqualToString:@"textVisible"] ? @"text.viewfinder" : @"equal.square.fill")];
        [cCard addSubview:cIcon];

        UILabel *cHdr = [[UILabel alloc] initWithFrame:CGRectMake(36, 10, cardW - 114, 22)];
        cHdr.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
        cHdr.textColor = UIColor.whiteColor;
        cHdr.text = [cType isEqualToString:@"templateVisible"] ? @"Template Visible"
            : ([cType isEqualToString:@"textVisible"] ? @"Text Visible" : @"Check Variable");
        [cCard addSubview:cHdr];

        UIButton *copyCondBtn = [self makeStepCallbackButton:^{
            NSData *cd = [NSJSONSerialization dataWithJSONObject:cond options:0 error:nil];
            if (cd) weakSelf.copiedCondition = [NSJSONSerialization JSONObjectWithData:cd options:0 error:nil];
            [weakSelf rebuildStepEditorContent];
        }];
        copyCondBtn.frame = CGRectMake(cardW - 72, 7, 30, 30);
        copyCondBtn.tintColor = LCMColorHex(0xCBD5E1, 1.0);
        [copyCondBtn setImage:[UIImage systemImageNamed:@"doc.on.doc"] forState:UIControlStateNormal];
        [cCard addSubview:copyCondBtn];

        UIButton *delCondBtn = [self makeStepCallbackButton:^{
            [conditions removeObjectAtIndex:ci];
            [weakSelf rebuildStepEditorContent];
        }];
        delCondBtn.frame = CGRectMake(cardW - 38, 7, 30, 30);
        delCondBtn.tintColor = LCMColorHex(0xCBD5E1, 1.0);
        [delCondBtn setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
        [cCard addSubview:delCondBtn];

        CGFloat cy = 42.0;
        if ([cType isEqualToString:@"templateVisible"]) {
            UIView *banner = [self buildTemplatePreviewBanner:(cond[@"templateId"] ?: @"") onChangeTapped:^{
                [weakSelf pickTemplateWithTitle:@"Chọn mẫu điều kiện" completion:^(NSString *tid) {
                    if (!tid.length) return;
                    cond[@"templateId"] = tid;
                    [weakSelf rebuildStepEditorContent];
                }];
            }];
            [self layoutTemplateBanner:banner frame:CGRectMake(12, cy, cardW - 24, 62)];
            [cCard addSubview:banner];
            cy += 70.0;

            [cCard addSubview:[self makeCheckboxRow:@"Execute if NOT visible" checked:[cond[@"invert"] boolValue] width:cardW y:cy onToggle:^{
                cond[@"invert"] = @(![cond[@"invert"] boolValue]);
                [weakSelf rebuildStepEditorContent];
            }]];
            cy += 36.0;

            [cCard addSubview:[self makeCheckboxRow:@"Skip action if condition passes" checked:[cond[@"skipOnPass"] boolValue] width:cardW y:cy onToggle:^{
                cond[@"skipOnPass"] = @(![cond[@"skipOnPass"] boolValue]);
                [weakSelf rebuildStepEditorContent];
            }]];
            cy += 40.0;

            UILabel *srLbl = [[UILabel alloc] initWithFrame:CGRectMake(12, cy, cardW - 24, 18)];
            srLbl.text = @"Search Region";
            srLbl.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
            srLbl.textColor = LCMColorHex(0xCBD5E1, 1.0);
            [cCard addSubview:srLbl];
            cy += 22.0;

            NSString *rMode = [self resolvedRegionModeForDict:cond defaultForTemplate:YES];
            [cCard addSubview:[self makeRadioRow:@"Full Screen" selected:[rMode isEqualToString:@"full"] width:cardW y:cy onSelect:^{
                cond[@"regionMode"] = @"full";
                [cond removeObjectForKey:@"region"];
                [weakSelf rebuildStepEditorContent];
            }]];
            cy += 32.0;
            [cCard addSubview:[self makeRadioRow:@"Template Area (+50px)" selected:[rMode isEqualToString:@"templateArea"] width:cardW y:cy onSelect:^{
                cond[@"regionMode"] = @"templateArea";
                [weakSelf rebuildStepEditorContent];
            }]];
            cy += 32.0;
            CGRect cRect = [LCMacroStore rectFromDictionary:cond[@"region"]];
            NSString *cTitle = CGRectIsEmpty(cRect)
                ? @"Custom Region"
                : [NSString stringWithFormat:@"Custom Region (%.0f%%,%.0f%% · %.0f%%×%.0f%%)",
                   cRect.origin.x * 100, cRect.origin.y * 100, cRect.size.width * 100, cRect.size.height * 100];
            [cCard addSubview:[self makeRadioRow:cTitle selected:[rMode isEqualToString:@"custom"] width:cardW y:cy onSelect:^{
                [weakSelf captureScreenForVisualPickerWithMode:LCMacroPickerBox initialBox:cRect
                                                         title:@"Kéo chọn vùng điều kiện (Custom Region)" allowFullScreen:NO
                                                    completion:^(LCMacroFrame *f, BOOL ok, CGPoint pA, CGPoint pB, CGRect box) {
                    if (!ok || CGRectIsEmpty(box)) return;
                    cond[@"regionMode"] = @"custom";
                    cond[@"region"] = [LCMacroStore dictionaryFromRect:box];
                    [weakSelf rebuildStepEditorContent];
                }];
            }]];
            cy += 38.0;
        } else if ([cType isEqualToString:@"textVisible"]) {
            UITextField *tf = [self makeStepDarkField:(cond[@"text"] ?: @"") placeholder:@"Chữ cần kiểm tra" keyboard:UIKeyboardTypeDefault
                                             onChange:^(NSString *val) { cond[@"text"] = val; }];
            tf.frame = CGRectMake(12, cy, cardW - 24, 36);
            [cCard addSubview:tf];
            cy += 42.0;

            [cCard addSubview:[self makeCheckboxRow:@"Execute if NOT visible" checked:[cond[@"invert"] boolValue] width:cardW y:cy onToggle:^{
                cond[@"invert"] = @(![cond[@"invert"] boolValue]);
                [weakSelf rebuildStepEditorContent];
            }]];
            cy += 36.0;
            [cCard addSubview:[self makeCheckboxRow:@"Skip action if condition passes" checked:[cond[@"skipOnPass"] boolValue] width:cardW y:cy onToggle:^{
                cond[@"skipOnPass"] = @(![cond[@"skipOnPass"] boolValue]);
                [weakSelf rebuildStepEditorContent];
            }]];
            cy += 38.0;
        } else {
            CGFloat third = (cardW - 32) / 3.0;
            UITextField *f1 = [self makeStepDarkField:(cond[@"variableName"] ?: @"count") placeholder:@"Biến" keyboard:UIKeyboardTypeDefault
                                             onChange:^(NSString *val) { cond[@"variableName"] = val; }];
            f1.frame = CGRectMake(12, cy, third, 36);
            [cCard addSubview:f1];
            UITextField *f2 = [self makeStepDarkField:(cond[@"operator"] ?: @"==") placeholder:@"==" keyboard:UIKeyboardTypeDefault
                                             onChange:^(NSString *val) { cond[@"operator"] = val; }];
            f2.frame = CGRectMake(16 + third, cy, third, 36);
            [cCard addSubview:f2];
            UITextField *f3 = [self makeStepDarkField:(cond[@"targetValue"] ?: @"0") placeholder:@"Giá trị" keyboard:UIKeyboardTypeDefault
                                             onChange:^(NSString *val) { cond[@"targetValue"] = val; }];
            f3.frame = CGRectMake(20 + third * 2, cy, third, 36);
            [cCard addSubview:f3];
            cy += 42.0;
            [cCard addSubview:[self makeCheckboxRow:@"Skip action if condition passes" checked:[cond[@"skipOnPass"] boolValue] width:cardW y:cy onToggle:^{
                cond[@"skipOnPass"] = @(![cond[@"skipOnPass"] boolValue]);
                [weakSelf rebuildStepEditorContent];
            }]];
            cy += 38.0;
        }

        // Failure action toggle pill (skip / breakLoop / stop)
        NSString *onFalse = cond[@"onFalse"] ?: @"skip";
        NSString *failDesc = [onFalse isEqualToString:@"stop"] ? @"Khi sai: Dừng Macro" : ([onFalse isEqualToString:@"breakLoop"] ? @"Khi sai: Thoát vòng lặp" : @"Khi sai: Bỏ qua bước");
        UIButton *failBtn = [self makeStepCallbackButton:^{
            NSString *cur = cond[@"onFalse"] ?: @"skip";
            cond[@"onFalse"] = [cur isEqualToString:@"skip"] ? @"breakLoop" : ([cur isEqualToString:@"breakLoop"] ? @"stop" : @"skip");
            [weakSelf rebuildStepEditorContent];
        }];
        failBtn.frame = CGRectMake(12, cy, cardW - 24, 28);
        failBtn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        [failBtn setTitle:[NSString stringWithFormat:@"↪ %@ (chạm để đổi)", failDesc] forState:UIControlStateNormal];
        [failBtn setTitleColor:LCMColorHex(0xA5B4FC, 1.0) forState:UIControlStateNormal];
        failBtn.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
        [cCard addSubview:failBtn];
        cy += 34.0;

        cCard.frame = CGRectMake(pad, y, cardW, cy);
        [scroll addSubview:cCard];
        y += cy + 12.0;
    }

    // 3. "+ Add Condition" + Circular Paste Condition button row (Screenshot 2)
    CGFloat pasteSize = 44.0;
    UIButton *addCondBtn = [self makeStepCallbackButton:^{ [weakSelf promptAddConditionToDraft]; }];
    addCondBtn.frame = CGRectMake(pad, y, cardW - pasteSize - 10.0, pasteSize);
    addCondBtn.backgroundColor = LCMColorHex(0x1E1B38, 0.7);
    addCondBtn.layer.cornerRadius = 12.0;
    addCondBtn.layer.borderWidth = 1.4;
    addCondBtn.layer.borderColor = LCMColorHex(0x7C3AED, 0.85).CGColor;
    [addCondBtn setTitle:@"＋  Add Condition" forState:UIControlStateNormal];
    [addCondBtn setTitleColor:LCMColorHex(0xC4B5FD, 1.0) forState:UIControlStateNormal];
    addCondBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    [scroll addSubview:addCondBtn];

    UIButton *pasteCondBtn = [self makeStepCallbackButton:^{
        if (!weakSelf.copiedCondition) {
            [weakSelf showMessage:@"Chưa sao chép điều kiện" body:@"Bấm biểu tượng sao chép (2 tờ giấy) trên một thẻ điều kiện bất kỳ trước."];
            return;
        }
        NSData *cd = [NSJSONSerialization dataWithJSONObject:weakSelf.copiedCondition options:0 error:nil];
        NSMutableDictionary *pasted = cd ? [NSJSONSerialization JSONObjectWithData:cd options:NSJSONReadingMutableContainers error:nil] : nil;
        if ([pasted isKindOfClass:NSMutableDictionary.class]) {
            [[LCMacroStore mutableConditionsForStep:step] addObject:pasted];
            [weakSelf rebuildStepEditorContent];
        }
    }];
    pasteCondBtn.frame = CGRectMake(pad + cardW - pasteSize, y, pasteSize, pasteSize);
    pasteCondBtn.backgroundColor = LCMColorHex(0x312E81, self.copiedCondition ? 0.95 : 0.45);
    pasteCondBtn.layer.cornerRadius = pasteSize * 0.5;
    pasteCondBtn.tintColor = LCMColorHex(0xC4B5FD, 1.0);
    [pasteCondBtn setImage:[UIImage systemImageNamed:@"doc.on.clipboard"] forState:UIControlStateNormal];
    [scroll addSubview:pasteCondBtn];
    y += pasteSize + 20.0;

    scroll.contentSize = CGSizeMake(W, y);
}

- (void)promptAddConditionToDraft {
    NSMutableDictionary *step = self.editingStepDraft;
    if (!step) return;
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Thêm điều kiện (Condition)" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"🖼 Template Visible (Ảnh mẫu)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self pickTemplateWithTitle:@"Chọn ảnh mẫu cho điều kiện" completion:^(NSString *tid) {
            if (!tid.length) return;
            NSMutableDictionary *c = [@{
                @"type": @"templateVisible",
                @"templateId": tid,
                @"invert": @NO,
                @"skipOnPass": @NO,
                @"regionMode": @"templateArea",
                @"onFalse": @"skip"
            } mutableCopy];
            [[LCMacroStore mutableConditionsForStep:step] addObject:c];
            [self rebuildStepEditorContent];
        }];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"🔤 Text Visible (Chữ OCR)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSMutableDictionary *c = [@{
            @"type": @"textVisible",
            @"text": @"",
            @"ignoreDiacritics": @YES,
            @"invert": @NO,
            @"skipOnPass": @NO,
            @"onFalse": @"skip"
        } mutableCopy];
        [[LCMacroStore mutableConditionsForStep:step] addObject:c];
        [self rebuildStepEditorContent];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"🧮 Check Variable (So sánh biến)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSMutableDictionary *c = [@{
            @"type": @"checkVariable",
            @"variableName": @"count",
            @"operator": @"==",
            @"targetValue": @"0",
            @"skipOnPass": @NO,
            @"onFalse": @"skip"
        } mutableCopy];
        [[LCMacroStore mutableConditionsForStep:step] addObject:c];
        [self rebuildStepEditorContent];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:nil]];
    [self presentAlert:sheet];
}

- (void)moveEditingStepBy:(NSInteger)delta {
    NSMutableDictionary *macro = [self activeMacro];
    NSMutableArray *actions = macro[@"actions"];
    NSInteger cur = self.editingStepIndex;
    NSInteger dst = cur + delta;
    if (!self.editingStepDraft || cur < 0 || cur >= (NSInteger)actions.count || dst < 0 || dst >= (NSInteger)actions.count) return;
    actions[(NSUInteger)cur] = self.editingStepDraft;
    [actions exchangeObjectAtIndex:(NSUInteger)cur withObjectAtIndex:(NSUInteger)dst];
    self.editingStepIndex = dst;
    [self.store saveMacros:nil];
    [self.stepEditorModal viewWithTag:803].alpha = (dst > 0) ? 1.0 : 0.35;
    ((UIButton *)[self.stepEditorModal viewWithTag:803]).enabled = (dst > 0);
    [self.stepEditorModal viewWithTag:804].alpha = (dst + 1 < (NSInteger)actions.count) ? 1.0 : 0.35;
    ((UIButton *)[self.stepEditorModal viewWithTag:804]).enabled = (dst + 1 < (NSInteger)actions.count);
}

- (void)deleteEditingStep {
    NSMutableDictionary *macro = [self activeMacro];
    NSMutableArray *actions = macro[@"actions"];
    if (self.editingStepIndex >= 0 && self.editingStepIndex < (NSInteger)actions.count) {
        [actions removeObjectAtIndex:(NSUInteger)self.editingStepIndex];
        [self.store saveMacros:nil];
    }
    [self closeStepEditor];
    [self refreshPanelUI];
}

- (void)commitStepEditor {
    [self.stepEditorModal endEditing:YES];
    [self releaseKeyboardFocus];
    NSMutableDictionary *macro = [self activeMacro];
    NSMutableArray *actions = macro[@"actions"];
    if (self.editingStepDraft && self.editingStepIndex >= 0 && self.editingStepIndex < (NSInteger)actions.count) {
        actions[(NSUInteger)self.editingStepIndex] = self.editingStepDraft;
        [self.store saveMacros:nil];
    }
    [self closeStepEditor];
    [self refreshPanelUI];
}

- (void)closeStepEditor {
    [self.stepEditorModal endEditing:YES];
    [self releaseKeyboardFocus];
    [self.stepEditorModal removeFromSuperview];
    self.stepEditorModal = nil;
    self.stepEditorScroll = nil;
    self.editingStepDraft = nil;
}

- (void)editActiveMacroLoopConfig {
    NSMutableDictionary *macro = [self activeMacro];
    if (!macro) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Vòng lặp kịch bản"
                                                                   message:@"0 = lặp vô hạn đến khi bấm Dừng."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"Số vòng (1 = chạy 1 lần, 0 = vô hạn)";
        tf.keyboardType = UIKeyboardTypeNumberPad;
        NSInteger curLc = macro[@"loopCount"] ? [macro[@"loopCount"] integerValue] : 1;
        tf.text = [NSString stringWithFormat:@"%ld", (long)curLc];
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
        [self releaseKeyboardFocus];
        macro[@"loopCount"] = @(lc);
        macro[@"loopDelayMs"] = @(ld);
        [self.store saveMacros:nil]; [self refreshPanelUI];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
        [self releaseKeyboardFocus];
    }]];
    [self presentAlert:alert];
}

- (void)showMacroMoreSheet:(NSMutableDictionary *)m {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:m[@"name"] ?: @"Macro" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"✏️ Đổi tên Macro" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self promptTextWithTitle:@"Đổi tên" message:nil defaultValue:m[@"name"] ?: @"" placeholder:@"Tên"
                         keyboard:UIKeyboardTypeDefault completion:^(NSString *v) {
            if (!v.length) return;
            m[@"name"] = v; [self.store saveMacros:nil]; [self refreshPanelUI];
        }];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"📋 Nhân bản Macro" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSData *d = [NSJSONSerialization dataWithJSONObject:m options:0 error:nil];
        NSMutableDictionary *copy = d ? [NSJSONSerialization JSONObjectWithData:d options:NSJSONReadingMutableContainers error:nil] : nil;
        if ([copy isKindOfClass:NSMutableDictionary.class]) {
            copy[@"id"] = [LCMacroStore newIdentifier];
            copy[@"name"] = [NSString stringWithFormat:@"%@ (bản sao)", m[@"name"] ?: @"Macro"];
            [self.store.macros addObject:copy];
            [self.store saveMacros:nil];
            [self refreshPanelUI];
        }
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"📤 Xuất JSON (Copy kèm ảnh mẫu)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSError *err = nil;
        NSString *json = [self.store exportMacroAsJSON:m error:&err];
        if (!json) { [self showMessage:@"Xuất lỗi" body:err.localizedDescription ?: @"Lỗi xuất JSON."]; return; }
        UIPasteboard.generalPasteboard.string = json;
        [self showMessage:@"Đã sao chép JSON" body:@"Đã copy kịch bản kèm ảnh mẫu vào bộ nhớ tạm."];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"🗑 Xóa Macro" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [self.store.macros removeObject:m];
        [self.store saveMacros:nil];
        if ([self.selectedMacroId isEqualToString:m[@"id"]]) self.selectedMacroId = self.store.macros.firstObject[@"id"];
        [self refreshPanelUI];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:nil]];
    [self presentAlert:sheet];
}

#pragma mark - UITableView & UICollectionView Delegates

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return (self.selectedTab == 0) ? 76.0 : 66.0;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (self.selectedTab == 0) return (NSInteger)self.filteredMacros.count;
    if (self.selectedTab == 1) {
        NSArray *acts = [self activeMacro][@"actions"];
        return [acts isKindOfClass:NSArray.class] ? (NSInteger)acts.count : 0;
    }
    return 0;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.selectedTab == 0) {
        LCMacroCardCell *cell = [tableView dequeueReusableCellWithIdentifier:@"LCMacroCardCell"];
        if (!cell) cell = [[LCMacroCardCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"LCMacroCardCell"];
        NSMutableDictionary *m = self.filteredMacros[(NSUInteger)indexPath.row];
        BOOL active = [m[@"id"] isEqualToString:self.selectedMacroId];
        NSArray *acts = [m[@"actions"] isKindOfClass:NSArray.class] ? m[@"actions"] : @[];
        NSInteger lc = m[@"loopCount"] ? [m[@"loopCount"] integerValue] : 1;
        NSString *firstType = [acts.firstObject isKindOfClass:NSDictionary.class] ? acts.firstObject[@"type"] : @"tap";
        NSString *sym = nil; UIColor *col = nil;
        [LCMacroEngine iconForStepType:firstType ?: @"tap" outSymbol:&sym outColor:&col];

        cell.iconCircle.backgroundColor = col;
        cell.iconView.image = [UIImage systemImageNamed:sym];
        cell.nameLabel.text = m[@"name"] ?: @"Macro";
        NSString *lcDesc = (lc == 0) ? @"Vô hạn" : (lc == 1 ? @"1 lần" : [NSString stringWithFormat:@"%ld vòng", (long)lc]);
        cell.metaLabel.text = [NSString stringWithFormat:@"%lu bước · %@", (unsigned long)acts.count, lcDesc];
        cell.badgeLabel.text = active ? @"Đang chọn" : @"Ready";
        cell.badgeLabel.backgroundColor = active ? LCMColorHex(0xDBEAFE, 1.0) : LCMColorHex(0xDCFCE7, 1.0);
        cell.badgeLabel.textColor = active ? LCMColorHex(0x1D4ED8, 1.0) : LCMColorHex(0x15803D, 1.0);
        cell.cardView.layer.borderColor = active ? LCMColorHex(0x3B82F6, 1.0).CGColor : LCMColorHex(0xE2E8F0, 1.0).CGColor;

        __weak typeof(self) weakSelf = self;
        cell.onPlayTapped = ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            s.selectedMacroId = m[@"id"];
            [s closePanel];
            [s startExecution];
        };
        cell.onMoreTapped = ^{
            [weakSelf showMacroMoreSheet:m];
        };
        return cell;
    }

    LCStepCardCell *cell = [tableView dequeueReusableCellWithIdentifier:@"LCStepCardCell"];
    if (!cell) cell = [[LCStepCardCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"LCStepCardCell"];
    NSArray *acts = [self activeMacro][@"actions"];
    NSDictionary *step = acts[(NSUInteger)indexPath.row];
    NSString *sym = nil; UIColor *col = nil;
    [LCMacroEngine iconForStepType:(step[@"type"] ?: @"") outSymbol:&sym outColor:&col];

    cell.iconBox.backgroundColor = [col colorWithAlphaComponent:0.15];
    cell.iconView.image = [UIImage systemImageNamed:sym];
    cell.iconView.tintColor = col;
    cell.titleLabel.text = [NSString stringWithFormat:@"%ld. %@", (long)indexPath.row + 1,
                            [LCMacroStore summaryForStep:step templates:self.store.templates]];
    NSString *cond = [LCMacroStore summaryForStepConditions:step templates:self.store.templates];
    NSInteger postMs = [step[@"postDelayMs"] integerValue];
    cell.subLabel.text = cond.length
        ? [NSString stringWithFormat:@"%@ · nghỉ %ldms", cond, (long)postMs]
        : [NSString stringWithFormat:@"Nghỉ sau bước: %ld ms · Chạm để sửa", (long)postMs];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.selectedTab == 0) {
        NSMutableDictionary *m = self.filteredMacros[(NSUInteger)indexPath.row];
        self.selectedMacroId = m[@"id"];
        self.selectedTab = 1;
        [self refreshPanelUI];
    } else if (self.selectedTab == 1) {
        [self showStepOptionsAtIndex:indexPath.row];
    }
}

- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    return (NSInteger)self.filteredTemplateIds.count;
}

- (__kindof UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    LCTemplateGridCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"LCTemplateGridCell" forIndexPath:indexPath];
    NSString *tid = self.filteredTemplateIds[(NSUInteger)indexPath.item];
    NSDictionary *meta = self.store.templates[tid];
    cell.thumbView.image = [self.store imageForTemplateId:tid];
    cell.nameLabel.text = meta[@"name"] ?: tid;
    cell.badgeLabel.text = [NSString stringWithFormat:@"%.0f%%", [meta[@"threshold"] floatValue] * 100.0];
    return cell;
}

- (CGSize)collectionView:(UICollectionView *)collectionView layout:(UICollectionViewLayout *)collectionViewLayout sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    CGFloat w = collectionView.bounds.size.width;
    NSInteger cols = (w >= 340.0) ? 3 : 2;
    CGFloat itemW = floor((w - 24.0 - (cols - 1) * 10.0) / (CGFloat)cols);
    return CGSizeMake(itemW, itemW + 28.0);
}

- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    NSString *tid = self.filteredTemplateIds[(NSUInteger)indexPath.item];
    NSDictionary *meta = self.store.templates[tid];
    UIImage *cropped = [self.store imageForTemplateId:tid];
    if (!meta || !cropped) return;
    UIImage *full = [self.store fullImageForTemplateId:tid];
    CGRect cropRect = [LCMacroStore rectFromDictionary:meta[@"cropRect"]];
    [self openTemplateEditorForId:tid
                     croppedImage:cropped
                        fullImage:full
                         cropRect:cropRect
                     captureWidth:[meta[@"captureWidth"] integerValue]
                    captureHeight:[meta[@"captureHeight"] integerValue]
                            isNew:NO];
}

#pragma mark - Execution Engine

- (void)toggleRun {
    if (self.running) [self stopExecutionWithReason:@"Người dùng bấm dừng."];
    else [self startExecution];
}

- (void)startExecution {
    NSMutableDictionary *macro = [self activeMacro];
    NSArray *actions = [macro[@"actions"] isKindOfClass:NSArray.class] ? macro[@"actions"] : nil;
    if (!macro || actions.count == 0) {
        [self openPanel];
        [self showMessage:@"Chưa có bước nào" body:@"Hãy thêm ít nhất 1 hành động vào kịch bản trước khi chạy."];
        return;
    }

    [self closePanel];
    self.runGeneration++;
    self.running = YES;
    [self.runtimeVars removeAllObjects];
    [self.execStack removeAllObjects];
    [LCAutoClicker.shared setExternalAutomationActive:YES];

    [self pushExecutionFrameForMacro:macro];
    [self appendLog:[NSString stringWithFormat:@"▶ Bắt đầu [%@] (%lu bước)", macro[@"name"] ?: @"Macro", (unsigned long)actions.count]];
    [self updatePillStatus];

    NSUInteger gen = self.runGeneration;
    dispatch_async(dispatch_get_main_queue(), ^{ [self runNextStepForGeneration:gen]; });
}

- (void)pushExecutionFrameForMacro:(NSDictionary *)macro {
    NSArray *actions = [macro[@"actions"] isKindOfClass:NSArray.class] ? macro[@"actions"] : @[];
    [self.execStack addObject:[@{
        @"macro": macro,
        @"actions": actions,
        @"stepIndex": @0,
        @"loopIteration": @1,
        @"loopStack": [NSMutableArray array]
    } mutableCopy]];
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

        NSDictionary *macro = frame[@"macro"];
        NSInteger loopCount = macro[@"loopCount"] ? [macro[@"loopCount"] integerValue] : 1;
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
        [self evaluateStepConditions:step generation:gen completion:^(BOOL shouldExecute, NSString * _Nullable failAction) {
            if (![self isAliveForGeneration:gen]) return;
            if (!shouldExecute) {
                NSString *onFalse = failAction.length ? failAction : @"skip";
                [self appendLog:[NSString stringWithFormat:@"B%ld bỏ qua theo điều kiện (%@)", (long)idx + 1, onFalse]];
                if ([onFalse isEqualToString:@"stop"]) {
                    [self stopExecutionWithReason:@"Dừng theo điều kiện."];
                    return;
                }
                if ([onFalse isEqualToString:@"breakLoop"]) [self breakEnclosingLoopInFrame:frame fromIndex:idx];
                else frame[@"stepIndex"] = @(idx + 1);
                dispatch_async(dispatch_get_main_queue(), ^{ [self runNextStepForGeneration:gen]; });
                return;
            }
            [self executeStep:step inFrame:frame atIndex:idx generation:gen];
        }];
    };

    if (preDelay > 0) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(preDelay * NSEC_PER_MSEC)), dispatch_get_main_queue(), beginStep);
    else beginStep();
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
            if (depth == 0) { frame[@"stepIndex"] = @(i + 1); return; }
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
        dispatch_async(dispatch_get_main_queue(), ^{ [self runNextStepForGeneration:gen]; });
    }
}

- (void)evaluateStepConditions:(NSDictionary *)step
                    generation:(NSUInteger)gen
                    completion:(void (^)(BOOL shouldExecute, NSString * _Nullable failAction))completion {
    NSMutableArray<NSDictionary *> *list = [NSMutableArray array];
    if ([step[@"conditions"] isKindOfClass:NSArray.class]) {
        for (id c in (NSArray *)step[@"conditions"]) {
            if ([c isKindOfClass:NSDictionary.class]) [list addObject:c];
        }
    }
    if (list.count == 0 && [step[@"condition"] isKindOfClass:NSDictionary.class]) {
        [list addObject:step[@"condition"]];
    }
    if (list.count == 0) {
        completion(YES, nil);
        return;
    }
    [self evaluateConditionList:list atIndex:0 generation:gen completion:completion];
}

- (void)evaluateConditionList:(NSArray<NSDictionary *> *)list
                      atIndex:(NSUInteger)idx
                   generation:(NSUInteger)gen
                   completion:(void (^)(BOOL shouldExecute, NSString * _Nullable failAction))completion {
    if (![self isAliveForGeneration:gen]) { completion(NO, @"stop"); return; }
    if (idx >= list.count) { completion(YES, nil); return; }

    NSDictionary *cond = list[idx];
    BOOL skipOnPass = [cond[@"skipOnPass"] boolValue];
    NSString *onFalse = [cond[@"onFalse"] isKindOfClass:NSString.class] ? cond[@"onFalse"] : @"skip";

    [self evaluateSingleCondition:cond generation:gen completion:^(BOOL passed) {
        if (![self isAliveForGeneration:gen]) { completion(NO, @"stop"); return; }
        if (skipOnPass) {
            if (passed) {
                completion(NO, @"skip");
                return;
            }
        } else if (!passed) {
            completion(NO, onFalse);
            return;
        }
        [self evaluateConditionList:list atIndex:idx + 1 generation:gen completion:completion];
    }];
}

- (void)evaluateSingleCondition:(nullable NSDictionary *)cond generation:(NSUInteger)gen completion:(void (^)(BOOL passed))completion {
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
        CGRect roi = [LCMacroStore effectiveRegionForItem:cond templateId:tid templates:self.store.templates];
        float th = [cond[@"threshold"] floatValue];
        [self findTemplateId:tid threshold:th region:roi timeoutMs:0 generation:gen completion:^(LCMacroTemplateMatch *m) {
            completion(invert ? (m == nil) : (m != nil));
        }];
        return;
    }
    if ([type isEqualToString:@"textVisible"]) {
        NSString *target = [LCMacroStore interpolateString:(cond[@"text"] ?: @"") variables:self.runtimeVars];
        CGRect roi = [LCMacroStore rectFromDictionary:cond[@"region"]];
        BOOL ign = cond[@"ignoreDiacritics"] ? [cond[@"ignoreDiacritics"] boolValue] : YES;
        BOOL cs = [cond[@"caseSensitive"] boolValue];
        [self findText:target region:roi ignoreDiacritics:ign caseSensitive:cs timeoutMs:0 generation:gen completion:^(LCMacroOCRHit *h) {
            completion(invert ? (h == nil) : (h != nil));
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
            if (parts.count == 2) norm = CGPointMake(parts[0].doubleValue, parts[1].doubleValue);
            else {
                [self appendLog:[NSString stringWithFormat:@"B%ld bỏ qua: biến $%@ trống", (long)idx + 1, coordVar]];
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
        if (!targetWindow) { [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen]; return; }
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
        CGRect roi = [LCMacroStore effectiveRegionForItem:step templateId:tid templates:self.store.templates];
        NSInteger timeout = MAX(0, [step[@"timeoutMs"] integerValue]);
        BOOL isTap = [type isEqualToString:@"tapTemplate"];
        [self findTemplateId:tid threshold:th region:roi timeoutMs:timeout generation:gen completion:^(LCMacroTemplateMatch *match) {
            if (![self isAliveForGeneration:gen]) return;
            NSString *saveVar = isTap ? (step[@"saveVar"] ?: @"") : (step[@"variableName"] ?: @"");
            if (!match) {
                if (saveVar.length) self.runtimeVars[saveVar] = @"";
                [self appendLog:[NSString stringWithFormat:@"B%ld không thấy [%@]", (long)idx + 1, self.store.templates[tid][@"name"] ?: tid]];
                [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
                return;
            }
            CGPoint pt = CGPointMake(
                MAX(0.0, MIN(1.0, CGRectGetMidX(match.normalizedRect) + [step[@"offsetX"] doubleValue])),
                MAX(0.0, MIN(1.0, CGRectGetMidY(match.normalizedRect) + [step[@"offsetY"] doubleValue]))
            );
            if (saveVar.length) self.runtimeVars[saveVar] = [NSString stringWithFormat:@"%.4f,%.4f", pt.x, pt.y];
            [self appendLog:[NSString stringWithFormat:@"B%ld thấy [%@] %.0f%%", (long)idx + 1, self.store.templates[tid][@"name"] ?: tid, match.score * 100.0]];
            if (!isTap) { [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen]; return; }
            [self tapNormalizedPoint:pt inWindow:[LCAutoClicker.shared automationTargetWindow] generation:gen completion:^(NSError *err) {
                [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
            }];
        }];
        return;
    }

    if ([type isEqualToString:@"tapText"] || [type isEqualToString:@"findText"]) {
        NSString *needle = [LCMacroStore interpolateString:(step[@"text"] ?: @"") variables:self.runtimeVars];
        CGRect roi = [LCMacroStore rectFromDictionary:step[@"region"]];
        NSInteger timeout = MAX(0, [step[@"timeoutMs"] integerValue]);
        BOOL ign = step[@"ignoreDiacritics"] ? [step[@"ignoreDiacritics"] boolValue] : YES;
        BOOL cs = [step[@"caseSensitive"] boolValue];
        BOOL isTap = [type isEqualToString:@"tapText"];
        [self findText:needle region:roi ignoreDiacritics:ign caseSensitive:cs timeoutMs:timeout generation:gen completion:^(LCMacroOCRHit *hit) {
            if (![self isAliveForGeneration:gen]) return;
            NSString *saveVar = isTap ? (step[@"saveVar"] ?: @"") : (step[@"variableName"] ?: @"");
            if (!hit) {
                if (saveVar.length) self.runtimeVars[saveVar] = @"";
                [self appendLog:[NSString stringWithFormat:@"B%ld không thấy chữ \"%@\"", (long)idx + 1, needle]];
                [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
                return;
            }
            CGPoint pt = CGPointMake(CGRectGetMidX(hit.normalizedRect), CGRectGetMidY(hit.normalizedRect));
            if (saveVar.length) self.runtimeVars[saveVar] = [NSString stringWithFormat:@"%.4f,%.4f", pt.x, pt.y];
            [self appendLog:[NSString stringWithFormat:@"B%ld thấy chữ \"%@\"", (long)idx + 1, hit.text]];
            if (!isTap) { [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen]; return; }
            [self tapNormalizedPoint:pt inWindow:[LCAutoClicker.shared automationTargetWindow] generation:gen completion:^(NSError *err) {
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
            if (!captured) { [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen]; return; }
            dispatch_async(self.visionQueue, ^{
                NSArray<LCMacroOCRHit *> *hits = [LCMacroVision recognizeTextInFrame:captured normalizedRegion:roi error:nil];
                NSMutableArray<NSString *> *parts = [NSMutableArray array];
                for (LCMacroOCRHit *h in hits ?: @[]) [parts addObject:h.text];
                NSString *joined = [parts componentsJoinedByString:@" "];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (![self isAliveForGeneration:gen]) return;
                    self.runtimeVars[varName] = joined;
                    [self appendLog:[NSString stringWithFormat:@"B%ld $%@ = \"%@\"", (long)idx + 1, varName, joined]];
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
            if ([op isEqualToString:@"append"]) self.runtimeVars[vn] = [cur stringByAppendingString:rawVal];
            else if ([op isEqualToString:@"add"] || [op isEqualToString:@"sub"] || [op isEqualToString:@"mul"] || [op isEqualToString:@"div"]) {
                double a = cur.doubleValue, b = rawVal.doubleValue, res = a;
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
        [frame[@"loopStack"] addObject:[@{@"startIndex": @(idx), @"remaining": @(maxC == 0 ? -1 : maxC - 1)} mutableCopy]];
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
                [self finishStepInFrame:frame nextIndex:[topLoop[@"startIndex"] integerValue] + 1 step:step generation:gen];
                return;
            }
            [loopStack removeLastObject];
        }
        [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
        return;
    }

    if ([type isEqualToString:@"runMacro"]) {
        NSDictionary *sub = [self macroById:(step[@"macroId"] ?: @"")];
        frame[@"stepIndex"] = @(idx + 1);
        if (sub && self.execStack.count < 8) [self pushExecutionFrameForMacro:sub];
        dispatch_async(dispatch_get_main_queue(), ^{ [self runNextStepForGeneration:gen]; });
        return;
    }

    if ([type isEqualToString:@"httpRequest"]) {
        NSString *urlStr = [LCMacroStore interpolateString:(step[@"url"] ?: @"") variables:self.runtimeVars];
        NSURL *url = [NSURL URLWithString:urlStr];
        if (!url || !url.scheme.length) { [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen]; return; }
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
                if (!err && saveVar.length) {
                    self.runtimeVars[saveVar] = data ? ([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"") : @"";
                }
                [self finishStepInFrame:frame nextIndex:idx + 1 step:step generation:gen];
            });
        }] resume];
        return;
    }

    if ([type isEqualToString:@"endMacro"]) {
        [self.execStack removeLastObject];
        if (self.execStack.count == 0) [self stopExecutionWithReason:@"Gặp bước Kết thúc."];
        else dispatch_async(dispatch_get_main_queue(), ^{ [self runNextStepForGeneration:gen]; });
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
    if (!tmplRGBA) { completion(nil); return; }
    float threshold = overrideThreshold > 0.1f ? overrideThreshold : [meta[@"threshold"] floatValue];
    if (threshold <= 0.1f) threshold = 0.80f;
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
                if (hits.firstObject || NSProcessInfo.processInfo.systemUptime >= deadline) {
                    completion(hits.firstObject);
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
                if ([hay rangeOfString:foldedNeedle].location != NSNotFound) { matched = h; break; }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (![self isAliveForGeneration:gen]) { completion(nil); return; }
                if (matched || NSProcessInfo.processInfo.systemUptime >= deadline) { completion(matched); return; }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(280 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    [self pollTextNeedle:foldedNeedle region:region ignoreDiacritics:ignoreDiacritics
                           caseSensitive:caseSensitive deadline:deadline generation:gen completion:completion];
                });
            });
        });
    }];
}

@end
