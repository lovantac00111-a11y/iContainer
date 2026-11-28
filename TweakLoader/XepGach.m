#import "XepGach.h"
#import "XepGachEngine.h"
#import "AutoClicker.h"
#import "TriPeaksEngine.h"
#import "TriPeaksRecognizer.h"
#import "TriPeaksImage.h"
#import "SymbolSortImage.h"
#import "TripleMatch.h"
#import "../LiveContainer/AutoClickerNotification.h"
#import <ReplayKit/ReplayKit.h>
#import <CoreImage/CoreImage.h>
#import <math.h>
#import <string.h>
#import <stdlib.h>

static XGRect LCAutomationViewport(CGSize size,BOOL cards) {
    // TriPeaks layouts place complete cards at either edge. Only Xep Gach
    // uses the centered 9:20 board; card capture, outlines and taps use all pixels.
    return cards ? (XGRect){0,0,1,1} : XGGameViewport(size.width,size.height);
}

static BOOL LCTPValidRect(CGRect rect) {
    return isfinite(rect.origin.x+rect.origin.y+rect.size.width+rect.size.height) &&
        rect.origin.x>=0 && rect.origin.y>=0 && rect.size.width>.02 && rect.size.height>.02 &&
        CGRectGetMaxX(rect)<=1 && CGRectGetMaxY(rect)<=1;
}
static NSString *LCTPRankName(int rank) {
    if(rank==TP_RANK_WILD) return @"WILD";
    NSArray *names=@[@"?",@"A",@"2",@"3",@"4",@"5",@"6",@"7",@"8",@"9",@"10",@"J",@"Q",@"K"];
    return rank>=1 && rank<=13 ? names[rank] : names[0];
}

@interface XGOverlayWindow : UIWindow
@property(nonatomic,assign) BOOL allowsTextInput;
@end
@implementation XGOverlayWindow
- (BOOL)canBecomeKeyWindow { return self.allowsTextInput; }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit=[super hitTest:point withEvent:event];
    return hit==self || hit==self.rootViewController.view ? nil : hit;
}
@end

@interface XGOverlayController : UIViewController
@property(nonatomic,copy) void (^onLayout)(void);
@end
@implementation XGOverlayController
- (void)viewDidLayoutSubviews { [super viewDidLayoutSubviews]; if(self.onLayout) self.onLayout(); }
- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAll; }
@end

@interface XGSnapshot : NSObject
@property(nonatomic,strong) UIImage *image;
@property(nonatomic,strong) NSData *pixels;
@property(nonatomic) NSInteger width,height;
@property(nonatomic) NSTimeInterval timestamp;
@end
@implementation XGSnapshot
@end

typedef NS_ENUM(NSUInteger, XGToolMode) {
    XGToolBlocks, XGToolTriPeaks, XGToolSymbolSort, XGToolTripleMatch
};

@interface LCXepGach () <UIGestureRecognizerDelegate> {
    XGRect _boardArea;
    XGRect _slotAreas[3];
    XGBoard _board;
    XGPiece _pieces[3];
    double _sourceX[3], _sourceY[3];
    XGPlan _plan;
    TPAutoRetryState _cardRetry;
    TPDialogTapState _cardDialogTap;
    TPWindowRecoveryState _cardWindowRecovery;
    SSCatalogue _symbolCatalogue;
    SSScan _symbolScan;
    SSMemory _symbolMemory;
    BOOL _symbolHasScan;
    TMCatalogue _tripleCatalogue;
    TMScan _tripleScan;
    BOOL _tripleHasScan;
    BOOL _blocksHasScan;
    int _blocksPieceCount;
    int _blocksProbeAttempts;
    int _blocksRecalibrations;
}
@property(nonatomic,strong) XGOverlayWindow *overlay;
@property(nonatomic,weak) UIWindow *gameWindow;
@property(nonatomic,strong) UIView *panel;
@property(nonatomic,strong) UILabel *status;
@property(nonatomic,strong) UIButton *bubble,*startButton;
@property(nonatomic,strong) UIView *preview;
@property(nonatomic,strong) UIImageView *previewImage;
@property(nonatomic,strong) UILabel *previewInstructions;
@property(nonatomic,strong) NSMutableArray<NSValue *> *calibrationPoints;
@property(nonatomic,strong) XGSnapshot *latest;
@property(nonatomic,strong) XGSnapshot *calibrationImage;
@property(nonatomic,strong) CIContext *imageContext;
@property(nonatomic) BOOL capturing,captureStarting,running,busy,calibrated;
@property(nonatomic) BOOL directCapture;
@property(nonatomic,copy) NSString *captureError;
@property(nonatomic) NSUInteger generation,captureGeneration;
@property(nonatomic) NSTimeInterval lastCapture;
@property(nonatomic) double cellWidth,cellHeight,dragOffset;
@property(nonatomic) double calibrationAspect;
@property(nonatomic) CGSize runBounds;
@property(nonatomic,strong) NSURL *configurationURL;
@property(nonatomic,readonly) BOOL cardMode;
@property(nonatomic) BOOL automaticDraw;
@property(nonatomic) CGRect cardBoardArea,targetCardArea;
@property(nonatomic) CGSize cardSize;
@property(nonatomic) CGPoint stockPoint;
@property(nonatomic,strong) TPScan *cardScan;
@property(nonatomic,strong) UIButton *drawToggleButton;
@property(nonatomic,strong) NSTimer *cardPreviewTimer;
@property(nonatomic,strong) UIView *cardFrames;
@property(nonatomic) CGRect stockArea;
@property(nonatomic) BOOL advancingCardLevel;
@property(nonatomic,strong) NSMutableArray<CAShapeLayer *> *cardFrameLayers;
@property(nonatomic,strong) dispatch_queue_t imageProcessingQueue;
@property(nonatomic) NSTimeInterval lastDirectCapture;
@property(nonatomic) NSUInteger cardRecoveryRounds;
@property(nonatomic) BOOL cardRestartPending,cardControlsCompact;
@property(nonatomic,strong) UIButton *cardStopButton;
@property(nonatomic) CGSize cardReferenceSize;
@property(nonatomic) CGRect lastCardAvailableBounds;
@property(nonatomic,strong) XGSnapshot *cardDialogFrame;
@property(nonatomic) BOOL cardWindowRecoveryPending;
@property(nonatomic,copy) NSString *cardStopMessage;
@property(nonatomic,readonly) BOOL blocksMode,symbolSortMode,tripleMatchMode;
@property(nonatomic) XGToolMode toolMode;
@property(nonatomic,strong) UIAlertController *inputAlert;
@property(nonatomic,weak) UIWindow *windowBeforeInput;
@end

@implementation LCXepGach
+ (instancetype)shared {
    static LCXepGach *instance; static dispatch_once_t once;
    dispatch_once(&once,^{ instance=[LCXepGach new]; });
    return instance;
}
- (instancetype)init {
    if((self=[super init])) {
        self.imageContext=[CIContext contextWithOptions:@{kCIContextCacheIntermediates:@NO}];
        self.imageProcessingQueue=dispatch_queue_create("com.icontainer.automation.images",DISPATCH_QUEUE_SERIAL);
        const char *guestHome=getenv("HOME");
        NSString *home=guestHome ? [NSString stringWithUTF8String:guestHome] : NSHomeDirectory();
        NSString *folder=[home stringByAppendingPathComponent:@"Library/Application Support/iContainer"];
        self.configurationURL=[NSURL fileURLWithPath:[folder stringByAppendingPathComponent:@"XepGach.plist"]];
        [self loadConfiguration];
        // Host PiP keeps this guest's live scene and automation active. Ordinary
        // backgrounding still stops queued moves; exiting PiP rechecks that state.
        [[NSNotificationCenter defaultCenter] addObserverForName:UISceneDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            if(note.object==self.gameWindow.windowScene) [self checkAutomationBackgroundState];
        }];
        [[NSNotificationCenter defaultCenter] addObserverForName:LCAutomationHostPiPDidChangeNotificationName() object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            if(LCAutomationHostPiPIsActive()) [self prepareCardAutoForWindowChange];
            else [self checkAutomationBackgroundState];
        }];
    }
    return self;
}
- (void)checkAutomationBackgroundState {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,500*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        UIWindowScene *scene=self.gameWindow.windowScene;
        BOOL background=scene && (scene.activationState==UISceneActivationStateBackground || scene.activationState==UISceneActivationStateUnattached);
        if(background && !LCAutomationHostPiPIsActive())
            [self stopWithMessage:@"Đã dừng khi game xuống nền ngoài PiP iContainer."];
    });
}
- (void)prepareCardAutoForWindowChange {
    if(!self.cardMode || self.cardWindowRecoveryPending || !self.cardControlsCompact ||
       (!self.running && !self.busy && !self.cardRestartPending)) return;
    // Reparenting the host can briefly change guest geometry. Cancel old scans
    // and touches, retain the user's running session, then replan from fresh pixels.
    NSUInteger generation=++self.generation;
    self.running=NO;self.busy=YES;self.cardWindowRecoveryPending=YES;
    TPWindowRecoveryBegin(&_cardWindowRecovery);
    self.cardRestartPending=NO;self.advancingCardLevel=NO;
    self.cardScan=nil;self.cardDialogFrame=nil;_blocksHasScan=NO;[self renderCardFrames];
    self.status.text=@"Đang chờ cửa sổ và ảnh game ổn định để tiếp tục auto…";
    [self waitForCardWindow:generation attempts:40];
}
- (void)waitForCardWindow:(NSUInteger)generation attempts:(int)attempts {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,250*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        if(generation!=self.generation || !self.cardWindowRecoveryPending) return;
        UIWindow *window=self.gameWindow;
        // UIKit may replace the normal game window while restoring its scene.
        // Rebind only within this utility's guest scene, never another container.
        if(!window || window.hidden) {
            UIWindow *candidate=[LCAutoClicker.shared automationTargetWindow];
            if(candidate && candidate!=self.overlay && candidate.windowScene==self.overlay.windowScene &&
               !candidate.hidden && candidate.windowLevel==UIWindowLevelNormal) self.gameWindow=window=candidate;
        }
        BOOL pip=LCAutomationHostPiPIsActive();
        UIScene *scene=window.windowScene ?: self.overlay.windowScene;
        BOOL foreground=scene && (scene.activationState==UISceneActivationStateForegroundActive ||
            scene.activationState==UISceneActivationStateForegroundInactive);
        // The active flag is intentionally cleared before the host's restore
        // resizes finish. A foreground guest may recover in either PiP direction.
        CGSize size=window.bounds.size;
        BOOL visible=window && !window.hidden && !self.overlay.hidden && size.width>0 && size.height>0;
        TPWindowRecoveryResult result=TPWindowRecoveryObserve(&self->_cardWindowRecovery,size.width,size.height,visible,foreground,pip);
        if(result==TP_WINDOW_STOP) { [self stopWithMessage:@"Đã dừng khi game xuống nền ngoài PiP iContainer."];return; }
        if(result==TP_WINDOW_READY) {
            self.cardWindowRecoveryPending=NO;self.runBounds=size;self.cardRecoveryRounds=0;
            [self prepareCardAuto:generation attempts:10];return;
        }
        if(attempts>0) {
            [self waitForCardWindow:generation attempts:attempts-1];return;
        }
        [self stopWithMessage:@"Cửa sổ game chưa ổn định. Bấm Bắt đầu auto để thử lại."];
    });
}
- (BOOL)blocksMode { return self.toolMode==XGToolBlocks; }
- (BOOL)cardMode { return YES; }
- (BOOL)symbolSortMode { return self.toolMode==XGToolSymbolSort; }
- (BOOL)tripleMatchMode { return self.toolMode==XGToolTripleMatch; }
- (void)toggle { [self toggleTool:XGToolBlocks]; }
- (void)toggleTriPeaks { [self toggleTool:XGToolTriPeaks]; }
- (void)toggleSymbolSort { [self toggleTool:XGToolSymbolSort]; }
- (void)toggleTripleMatch { [self toggleTool:XGToolTripleMatch]; }
- (void)toggleTool:(XGToolMode)mode {
    if(self.overlay && !self.overlay.hidden && self.toolMode==mode) { [self close]; return; }
    BOOL changed=self.toolMode!=mode;
    if(changed) {
        [self close];
        [self.panel removeFromSuperview]; [self.bubble removeFromSuperview];
        self.panel=nil; self.bubble=nil;
    }
    self.toolMode=mode;
    if(self.blocksMode) { _blocksHasScan=NO; _blocksPieceCount=0; _blocksProbeAttempts=0; _blocksRecalibrations=0; }
    if(self.symbolSortMode) {_symbolCatalogue=(SSCatalogue){0};_symbolScan=(SSScan){0};_symbolHasScan=NO;SSMemoryReset(&_symbolMemory);}
    if(self.tripleMatchMode) { _tripleCatalogue=(TMCatalogue){0}; _tripleHasScan=NO; }
    self.cardStopMessage=nil;
    self.calibrated=NO;
    if(mode==XGToolTriPeaks || mode==XGToolBlocks) {
        NSString *filename=mode==XGToolTriPeaks ? @"TriPeaks.plist":@"XepGach.plist";
        self.configurationURL=[self.configurationURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:filename];
        [self loadConfiguration];
    }
    UIWindow *game=[LCAutoClicker.shared automationTargetWindow];
    if(!game.windowScene) return;
    self.gameWindow=game;
    self.cardReferenceSize=game.windowScene.screen.bounds.size;
    [LCAutoClicker.shared setExternalAutomationActive:YES];
    if(!self.overlay || self.overlay.windowScene!=game.windowScene) {
        self.overlay.hidden=YES;
        self.overlay=[[XGOverlayWindow alloc] initWithWindowScene:game.windowScene];
        self.overlay.frame=game.bounds;
        self.overlay.windowLevel=UIWindowLevelAlert+110;
        self.overlay.backgroundColor=UIColor.clearColor;
        XGOverlayController *vc=[XGOverlayController new];
        vc.view.backgroundColor=UIColor.clearColor;
        __weak typeof(self) weakSelf=self;
        vc.onLayout=^{ [weakSelf layout]; };
        self.overlay.rootViewController=vc;
        [self buildPanel];
    } else if(!self.panel) {
        [self buildPanel];
    }
    self.overlay.hidden=NO;
    self.panel.hidden=NO; self.bubble.hidden=YES;
    if(self.cardMode) [self.drawToggleButton setTitle:self.automaticDraw ? @"Tự rút: Bật" : @"Tự rút: Tắt" forState:UIControlStateNormal];
    [self layout];
    if(self.cardMode) {
        self.automaticDraw=YES;
        [self.cardPreviewTimer invalidate];
        self.cardPreviewTimer=[NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) {
            if(!self.running && !self.busy && !self.overlay.hidden) [self refreshCardPreview];
        }];
        [self refreshCardPreview];
    }
}
- (UIButton *)button:(NSString *)title action:(SEL)action {
    UIButton *b=[UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font=[UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}
- (void)buildPanel {
    UIView *root=self.overlay.rootViewController.view;
    if(self.cardMode) {
        self.lastCardAvailableBounds=CGRectZero;
        self.cardFrames=[[UIView alloc] initWithFrame:root.bounds];
        self.cardFrames.userInteractionEnabled=NO; [root insertSubview:self.cardFrames atIndex:0];
        self.panel=[UIView new]; self.panel.backgroundColor=[UIColor.secondarySystemBackgroundColor colorWithAlphaComponent:.95];
        self.panel.layer.cornerRadius=16; [root addSubview:self.panel];
        self.startButton=[self button:@"▶ Bắt đầu auto" action:@selector(startCardAuto)];
        self.startButton.frame=CGRectMake(5,3,135,38); [self.panel addSubview:self.startButton];
        self.cardStopButton=[self button:@"■ Dừng" action:@selector(stop)];
        self.cardStopButton.frame=CGRectMake(140,3,75,38); [self.panel addSubview:self.cardStopButton];
        self.cardStopButton.accessibilityLabel=self.blocksMode ? @"Dừng Xếp Gạch" :
            (self.symbolSortMode ? @"Dừng xếp ống tự động" : @"Dừng giải bài tự động");
        if(self.tripleMatchMode) self.cardStopButton.accessibilityLabel=@"Dừng Gom 3";
        self.status=[UILabel new]; self.status.font=[UIFont systemFontOfSize:10]; self.status.numberOfLines=2;
        self.status.frame=CGRectMake(8,42,204,32); [self.panel addSubview:self.status];
        self.status.userInteractionEnabled=self.blocksMode;
        if(self.blocksMode) {
            [self.status addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(editBlocksDragOffset)]];
        }
        self.status.text=self.blocksMode ? @"Xếp Gạch · Đang tự nhận diện bàn 9×9 và 3 khay…" :
            (self.symbolSortMode ? @"Đang tự tìm ống và nhận diện hình…" : @"Đang tự lấy ảnh và nhận diện vùng bài…");
        if(self.tripleMatchMode) self.status.text=@"Gom 3 · Đang quét bàn và khay…";
        UIPanGestureRecognizer *pan=[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(movePanel:)];
        [self.panel addGestureRecognizer:pan];
        return;
    }
    self.panel=[UIView new]; self.panel.backgroundColor=[UIColor.secondarySystemBackgroundColor colorWithAlphaComponent:.96];
    self.panel.layer.cornerRadius=14; [root addSubview:self.panel];
    UIStackView *stack=[UIStackView new]; stack.axis=UILayoutConstraintAxisVertical; stack.spacing=5;
    stack.translatesAutoresizingMaskIntoConstraints=NO; [self.panel addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:self.panel.topAnchor constant:8],
        [stack.leadingAnchor constraintEqualToAnchor:self.panel.leadingAnchor constant:8],
        [stack.trailingAnchor constraintEqualToAnchor:self.panel.trailingAnchor constant:-8],
        [stack.bottomAnchor constraintEqualToAnchor:self.panel.bottomAnchor constant:-8]
    ]];
    NSArray *rows=@[
        @[[self button:self.cardMode ? @"Giải bài · Thu gọn" : @"Xếp Gạch · Thu gọn" action:@selector(minimize)], [self button:@"Đóng" action:@selector(close)]],
        @[[self button:@"Lấy ảnh game" action:@selector(startCapture)], [self button:@"Căn vùng" action:@selector(calibrate)]],
        @[[self button:@"Quét / Xem" action:@selector(scanPreview)], [self button:self.cardMode ? @"Tự rút bài úp" : @"Độ lệch kéo" action:@selector(editOffset)]],
        @[[self button:@"Chạy" action:@selector(toggleRun)], [self button:@"Dừng" action:@selector(stop)]]
    ];
    for(NSArray *buttons in rows) {
        UIStackView *row=[[UIStackView alloc] initWithArrangedSubviews:buttons];
        row.distribution=UIStackViewDistributionFillEqually; [stack addArrangedSubview:row];
        [row.heightAnchor constraintEqualToConstant:30].active=YES;
    }
    self.startButton=rows[3][0];
    self.drawToggleButton=rows[2][1];
    if(self.cardMode) [self.drawToggleButton setTitle:self.automaticDraw ? @"Tự rút: Bật" : @"Tự rút: Tắt" forState:UIControlStateNormal];
    self.status=[UILabel new]; self.status.numberOfLines=3;
    self.status.font=[UIFont systemFontOfSize:11];
    self.status.text=self.cardMode ? @"TriPeaks K ↔ A. Lấy ảnh → Căn vùng → Quét / Xem, rồi Chạy." : @"Lấy ảnh game → Căn vùng → Quét / Xem, rồi Chạy.";
    [stack addArrangedSubview:self.status];
    self.bubble=[self button:self.cardMode ? @"♠ Giải bài" : @"▦ Xếp Gạch" action:@selector(expand)];
    self.bubble.backgroundColor=UIColor.secondarySystemBackgroundColor;
    self.bubble.layer.cornerRadius=15; self.bubble.hidden=YES; [root addSubview:self.bubble];
    UIPanGestureRecognizer *pan=[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(movePanel:)];
    [rows[0][0] addGestureRecognizer:pan];
    [self.bubble addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(movePanel:)]];
}
- (void)layout {
    CGRect available=UIEdgeInsetsInsetRect(self.overlay.rootViewController.view.bounds,self.overlay.safeAreaInsets);
    if(self.cardMode) {
        if(!self.panel || CGRectIsEmpty(available)) return;
        CGSize windowSize=self.overlay.rootViewController.view.bounds.size;
        CGFloat referenceShort=MIN(self.cardReferenceSize.width,self.cardReferenceSize.height);
        CGFloat referenceLong=MAX(self.cardReferenceSize.width,self.cardReferenceSize.height);
        // Scale the complete control, including text, background and hit areas.
        // Comparing short/long edges keeps rotation from shrinking a full window.
        CGFloat scale=referenceShort>0 && referenceLong>0 ? MIN(1,MIN(
            MIN(windowSize.width,windowSize.height)/referenceShort,
            MAX(windowSize.width,windowSize.height)/referenceLong)) : 1;
        CGFloat width=self.cardControlsCompact ? 44 : 220,height=self.cardControlsCompact ? 44 : 80;
        scale=MIN(scale,MIN(available.size.width/width,available.size.height/height));
        CGRect previous=self.lastCardAvailableBounds;
        CGPoint origin=self.panel.frame.origin;
        if(CGRectIsEmpty(self.panel.bounds)) {
            origin=CGPointMake(available.origin.x+6*scale,available.origin.y+6*scale);
        } else if(!CGRectIsEmpty(previous) && !CGRectEqualToRect(previous,available)) {
            origin=CGPointMake(available.origin.x+(origin.x-previous.origin.x)*available.size.width/previous.size.width,
                available.origin.y+(origin.y-previous.origin.y)*available.size.height/previous.size.height);
        }
        CGRect f=(CGRect){origin,CGSizeMake(width*scale,height*scale)};
        f.origin.x=MAX(available.origin.x,MIN(f.origin.x,CGRectGetMaxX(available)-f.size.width));
        f.origin.y=MAX(available.origin.y,MIN(f.origin.y,CGRectGetMaxY(available)-f.size.height));
        // Use local bounds + center; assigning frame on a transformed view is undefined.
        self.panel.bounds=CGRectMake(0,0,width,height);
        self.panel.transform=CGAffineTransformMakeScale(scale,scale);
        self.panel.center=CGPointMake(CGRectGetMidX(f),CGRectGetMidY(f));
        self.lastCardAvailableBounds=available;
        self.panel.layer.cornerRadius=self.cardControlsCompact ? 22 : 16;
        self.startButton.hidden=self.cardControlsCompact;
        self.status.hidden=self.cardControlsCompact;
        self.cardStopButton.frame=self.cardControlsCompact ? CGRectMake(0,0,44,44) : CGRectMake(140,3,75,38);
        [self.cardStopButton setTitle:self.cardControlsCompact ? @"■" : @"■ Dừng" forState:UIControlStateNormal];
        self.cardStopButton.titleLabel.font=[UIFont systemFontOfSize:self.cardControlsCompact ? 18 : 13 weight:UIFontWeightSemibold];
        self.cardFrames.frame=self.overlay.rootViewController.view.bounds;
        [self renderCardFrames];
        if(self.running && !CGSizeEqualToSize(self.runBounds,self.gameWindow.bounds.size)) {
            [self prepareCardAutoForWindowChange];
        }
        return;
    }
    CGFloat width=MIN(300,MAX(160,available.size.width-12));
    if(CGRectIsEmpty(self.panel.frame)) self.panel.frame=CGRectMake(available.origin.x+6,available.origin.y+6,width,225);
    self.panel.frame=CGRectMake(MAX(available.origin.x,MIN(self.panel.frame.origin.x,CGRectGetMaxX(available)-width)),
        MAX(available.origin.y,MIN(self.panel.frame.origin.y,CGRectGetMaxY(available)-225)),width,225);
    self.bubble.frame=CGRectMake(self.panel.frame.origin.x,self.panel.frame.origin.y,110,32);
    self.preview.frame=self.overlay.rootViewController.view.bounds;
    self.previewImage.frame=self.preview.bounds;
    self.previewInstructions.frame=CGRectMake(8,self.overlay.safeAreaInsets.top+5,self.preview.bounds.size.width-16,72);
    UIView *close=[self.preview viewWithTag:100];
    close.frame=CGRectMake(8,CGRectGetHeight(self.preview.bounds)-self.overlay.safeAreaInsets.bottom-42,120,36);
    if(self.running && !CGSizeEqualToSize(self.runBounds,self.gameWindow.bounds.size))
        [self stopWithMessage:@"Cửa sổ thay đổi kích thước. Quét lại trước khi chạy."];
}
- (void)movePanel:(UIPanGestureRecognizer *)pan {
    UIView *view=pan.view==self.bubble ? self.bubble : self.panel;
    CGPoint delta=[pan translationInView:view.superview];
    self.panel.center=CGPointMake(self.panel.center.x+delta.x,self.panel.center.y+delta.y);
    [pan setTranslation:CGPointZero inView:view.superview]; [self layout];
}
- (void)minimize { if(self.cardMode) return; self.panel.hidden=YES; self.bubble.hidden=NO; }
- (void)expand { self.panel.hidden=NO; self.bubble.hidden=YES; }
- (void)endOffsetInputForAlert:(UIAlertController *)alert {
    if(!alert || alert!=self.inputAlert) return;
    XGOverlayWindow *overlay=self.overlay;
    BOOL restoreKeyWindow=overlay.isKeyWindow;
    [alert.viewIfLoaded endEditing:YES];
    UIWindow *window=self.windowBeforeInput;
    self.inputAlert=nil;
    self.windowBeforeInput=nil;
    overlay.allowsTextInput=NO;
    if(!restoreKeyWindow) return;
    if(!window || window.hidden || window.windowScene!=overlay.windowScene) window=self.gameWindow;
    if(window && window.canBecomeKeyWindow) {
        if(!window.isKeyWindow) [window makeKeyWindow];
    } else if(overlay.isKeyWindow) {
        [overlay resignKeyWindow];
    }
}
- (void)stop { [self stopWithMessage:@"Đã dừng."]; }
- (void)stopWithMessage:(NSString *)message {
    [self endOffsetInputForAlert:self.inputAlert];
    self.cardStopMessage=message;self.cardWindowRecoveryPending=NO;
    TPWindowRecoveryCancel(&_cardWindowRecovery);
    self.cardDialogFrame=nil;
    self.generation++; self.running=NO; self.busy=NO;
    self.advancingCardLevel=NO;
    self.cardRestartPending=NO; self.cardControlsCompact=NO;
    TPAutoRetryReset(&_cardRetry);
    [self.startButton setTitle:self.cardMode ? @"▶ Bắt đầu auto" : @"Chạy" forState:UIControlStateNormal];
    if(self.cardMode) { self.panel.hidden=NO; self.cardFrames.hidden=NO; }
    self.status.text=message;
    if(self.cardMode && self.panel) [self layout];
}
- (void)finishCardAuto:(NSString *)message {
    BOOL usable=self.cardMode && self.cardControlsCompact && self.capturing && self.gameWindow &&
        !self.gameWindow.hidden && !self.overlay.hidden && CGSizeEqualToSize(self.runBounds,self.gameWindow.bounds.size);
    if(!usable || !TPAutoRetryBegin(&_cardRetry)) { [self stopWithMessage:message]; return; }
    // Cancel old callbacks, but keep only the small Stop control available
    // throughout the single restart. An explicit Stop never enters this path.
    NSUInteger generation=++self.generation;
    self.running=NO; self.busy=YES; self.cardRestartPending=YES;
    self.advancingCardLevel=NO; self.cardRecoveryRounds=0;
    self.status.text=@"Đang tự chạy lại một lần…";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC),dispatch_get_main_queue(),^{
        if(generation!=self.generation || !self.cardRestartPending || self.overlay.hidden) return;
        self.cardRestartPending=NO;
        [self prepareCardAuto:generation attempts:4];
    });
}
- (void)close {
    [self.cardPreviewTimer invalidate]; self.cardPreviewTimer=nil;
    [self.cardFrames removeFromSuperview]; self.cardFrames=nil;
    self.cardFrameLayers=nil;
    if(self.cardMode) { [self.panel removeFromSuperview]; self.panel=nil; }
    UIAlertController *shownInput=self.inputAlert;
    [self stop]; [self dismissPreview];
    if(shownInput && self.overlay.rootViewController.presentedViewController==shownInput) {
        [self.overlay.rootViewController dismissViewControllerAnimated:NO completion:nil];
    }
    self.overlay.hidden=YES;
    [LCAutoClicker.shared setExternalAutomationActive:NO];
    self.captureGeneration++;
    if(self.capturing && !self.directCapture) [RPScreenRecorder.sharedRecorder stopCaptureWithHandler:^(NSError *error) {}];
    self.capturing=NO; self.directCapture=NO; self.latest=nil;
}
- (void)startCapture {
    if(self.captureStarting || self.running) return;
    if(self.capturing) {
        if(self.latest && NSProcessInfo.processInfo.systemUptime-self.latest.timestamp<2) {
            self.status.text=@"Đang lấy ảnh game. Bấm Căn vùng để chọn vùng."; return;
        }
        if(!self.directCapture) {
            // Allow the user to retry a ReplayKit session that never produced
            // frames. Await its stop before requesting another recording session.
            NSUInteger session=++self.captureGeneration;
            self.capturing=NO; self.captureStarting=YES; self.latest=nil;
            [RPScreenRecorder.sharedRecorder stopCaptureWithHandler:^(NSError *error) {
                dispatch_async(dispatch_get_main_queue(),^{
                    self.captureStarting=NO;
                    if(session==self.captureGeneration && !self.overlay.hidden) [self startCapture];
                });
            }];
            return;
        }
        self.capturing=NO; self.directCapture=NO;
    }
    self.captureError=nil;
    // Capture only the guest window, excluding floating utility windows. This
    // also works when ReplayKit cannot start for an embedded guest scene.
    XGSnapshot *direct=[self captureGameWindow];
    if(direct) {
        self.latest=direct; self.directCapture=YES; self.capturing=YES;
        self.status.text=@"Đã có ảnh cửa sổ game. Bấm Căn vùng để chọn vùng.";
        return;
    }
    self.directCapture=NO;
    RPScreenRecorder *recorder=RPScreenRecorder.sharedRecorder;
    if(!recorder.available || recorder.recording) {
        self.captureError=recorder.recording ? @"Không chụp được cửa sổ game. Hãy tắt bản ghi màn hình khác rồi thử lại." : @"Không chụp được cửa sổ game và ReplayKit chưa khả dụng. Hãy mở game trên màn hình rồi thử lại.";
        self.status.text=self.captureError; return;
    }
    self.captureStarting=YES;
    recorder.microphoneEnabled=NO;
    recorder.cameraEnabled=NO;
    NSUInteger session=++self.captureGeneration;
    BOOL captureCards=self.cardMode;
    __weak typeof(self) weakSelf=self;
    [recorder startCaptureWithHandler:^(CMSampleBufferRef buffer,RPSampleBufferType type,NSError *error) {
        LCXepGach *self=weakSelf; if(!self) return;
        if(error) {
            dispatch_async(dispatch_get_main_queue(),^{
                if(session!=self.captureGeneration) return;
                self.captureError=error.localizedDescription;
                BOOL recoverCards=self.cardMode && self.cardControlsCompact &&
                    (self.running || self.busy || self.cardRestartPending);
                if(LCAutomationHostPiPIsActive() || recoverCards) {
                    // ReplayKit can end when the host leaves the foreground.
                    // Keep the running solver and use the live guest-window
                    // capture path instead of treating PiP as a user Stop.
                    self.captureGeneration++;
                    self.captureStarting=NO;self.directCapture=YES;self.capturing=YES;self.latest=nil;
                    if(recoverCards) [self prepareCardAutoForWindowChange];
                    return;
                }
                self.capturing=NO; self.latest=nil; [self stopWithMessage:self.captureError];
            }); return;
        }
        if(type!=RPSampleBufferTypeVideo) return;
        NSTimeInterval now=NSProcessInfo.processInfo.systemUptime;
        @synchronized(self) {
            if(now-self.lastCapture<.12) return;
            self.lastCapture=now;
        }
        @autoreleasepool {
            CVPixelBufferRef pixel=CMSampleBufferGetImageBuffer(buffer); if(!pixel) return;
            CIImage *image=[CIImage imageWithCVPixelBuffer:pixel];
            NSNumber *orientation=(__bridge NSNumber *)CMGetAttachment(buffer,(__bridge CFStringRef)RPVideoSampleOrientationKey,NULL);
            if(orientation) image=[image imageByApplyingOrientation:orientation.intValue];
            // Capture and touch geometry must share the same mode-specific viewport.
            CGRect extent=image.extent;
            XGRect viewport=LCAutomationViewport(extent.size,captureCards);
            CGRect crop=CGRectMake(extent.origin.x+viewport.x*extent.size.width,
                extent.origin.y+viewport.y*extent.size.height,viewport.width*extent.size.width,viewport.height*extent.size.height);
            image=[image imageByCroppingToRect:crop];
            image=[image imageByApplyingTransform:CGAffineTransformMakeTranslation(-crop.origin.x,-crop.origin.y)];
            CGFloat scale=MIN(1,1920/MAX(image.extent.size.width,image.extent.size.height));
            if(scale<1) image=[image imageByApplyingTransform:CGAffineTransformMakeScale(scale,scale)];
            CGImageRef cg=[self.imageContext createCGImage:image fromRect:image.extent]; if(!cg) return;
            XGSnapshot *frame=[XGSnapshot new]; frame.image=[UIImage imageWithCGImage:cg]; frame.timestamp=now;
            frame.width=CGImageGetWidth(cg); frame.height=CGImageGetHeight(cg);
            NSMutableData *data=[NSMutableData dataWithLength:(NSUInteger)frame.width*frame.height*4];
            CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
            CGContextRef context=CGBitmapContextCreate(data.mutableBytes,frame.width,frame.height,8,frame.width*4,rgb,kCGImageAlphaPremultipliedLast|kCGBitmapByteOrder32Big);
            if(context) { CGContextDrawImage(context,CGRectMake(0,0,frame.width,frame.height),cg); CGContextRelease(context); }
            CGColorSpaceRelease(rgb); CGImageRelease(cg);
            if(!context) return;
            frame.pixels=data;
            dispatch_async(dispatch_get_main_queue(),^{
                if(session!=self.captureGeneration) return;
                BOOL first=self.latest==nil;
                self.latest=frame; self.captureError=nil;
                if(first) self.status.text=@"Đã nhận ảnh game. Bấm Căn vùng để chọn vùng.";
            });
        }
    } completionHandler:^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(),^{
            LCXepGach *self=weakSelf; if(!self) return;
            self.captureStarting=NO;
            if(session!=self.captureGeneration) {
                if(!error) [recorder stopCaptureWithHandler:^(NSError *stopError) {}];
                return;
            }
            self.capturing=error==nil; self.captureError=error.localizedDescription;
            self.status.text=error ? self.captureError : (self.latest ? @"Đã nhận ảnh game. Bấm Căn vùng." : @"Đã bắt đầu lấy ảnh, đang chờ khung hình game…");
        });
    }];
}
- (UIImage *)gameWindowImage {
    NSAssert(NSThread.isMainThread, @"Capture guest UI on the main thread");
    UIWindow *window=self.gameWindow;
    if(!window || window.hidden || window.bounds.size.width<=0 || window.bounds.size.height<=0) return nil;
    UIGraphicsImageRendererFormat *format=[UIGraphicsImageRendererFormat defaultFormat];
    CGFloat maximumDimension=self.cardMode ? 1280 : 1920;
    format.scale=MIN(window.screen.scale,maximumDimension/MAX(window.bounds.size.width,window.bounds.size.height));
    format.opaque=YES;
    UIGraphicsImageRenderer *renderer=[[UIGraphicsImageRenderer alloc] initWithBounds:window.bounds format:format];
    __block BOOL drawn=NO;
    UIImage *shot=[renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        // Flushing remote game surfaces on each scan can repeatedly interrupt
        // PiP's compositor. Card scans consume the already committed frame.
        drawn=[window drawViewHierarchyInRect:window.bounds afterScreenUpdates:!self.cardMode];
    }];
    if(!drawn || !shot.CGImage) return nil;
    return shot;
}
- (XGSnapshot *)frameFromGameImage:(UIImage *)shot cards:(BOOL)cards timestamp:(NSTimeInterval)timestamp {
    if(!shot.CGImage) return nil;
    CIImage *image=[CIImage imageWithCGImage:shot.CGImage];
    CGRect extent=image.extent;
    XGRect viewport=LCAutomationViewport(extent.size,cards);
    CGRect crop=CGRectMake(extent.origin.x+viewport.x*extent.size.width,
        extent.origin.y+viewport.y*extent.size.height,viewport.width*extent.size.width,viewport.height*extent.size.height);
    CGImageRef cg=[self.imageContext createCGImage:image fromRect:CGRectIntegral(crop)];
    if(!cg) return nil;
    XGSnapshot *frame=[XGSnapshot new]; frame.image=[UIImage imageWithCGImage:cg];
    frame.timestamp=timestamp;
    frame.width=CGImageGetWidth(cg); frame.height=CGImageGetHeight(cg);
    NSMutableData *data=[NSMutableData dataWithLength:(NSUInteger)frame.width*frame.height*4];
    CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
    CGContextRef context=CGBitmapContextCreate(data.mutableBytes,frame.width,frame.height,8,frame.width*4,rgb,kCGImageAlphaPremultipliedLast|kCGBitmapByteOrder32Big);
    if(context) { CGContextDrawImage(context,CGRectMake(0,0,frame.width,frame.height),cg); CGContextRelease(context); }
    CGColorSpaceRelease(rgb); CGImageRelease(cg);
    if(!context) return nil;
    // drawViewHierarchy can succeed yet return an empty Metal surface. Do not
    // treat a flat/black bitmap as a usable game image; let ReplayKit try instead.
    const uint8_t *pixels=data.bytes;
    int low[3]={255,255,255},high[3]={0,0,0};
    for(NSInteger y=frame.height/10;y<frame.height*9/10;y+=MAX(1,frame.height/40))
        for(NSInteger x=frame.width/10;x<frame.width*9/10;x+=MAX(1,frame.width/30))
            for(int c=0;c<3;c++) {
                int value=pixels[(y*frame.width+x)*4+c];
                low[c]=MIN(low[c],value); high[c]=MAX(high[c],value);
            }
    if(MAX(MAX(high[0]-low[0],high[1]-low[1]),high[2]-low[2])<12) return nil;
    frame.pixels=data;
    return frame;
}
- (XGSnapshot *)captureGameWindow {
    UIImage *shot=[self gameWindowImage];
    return [self frameFromGameImage:shot cards:self.cardMode timestamp:NSProcessInfo.processInfo.systemUptime];
}
- (void)snapshot:(void (^)(XGSnapshot *frame))completion {
    if(!self.capturing && !self.captureStarting) [self startCapture];
    if(self.directCapture) {
        if(self.cardMode) {
            NSUInteger generation=self.generation,session=self.captureGeneration;
            NSTimeInterval now=NSProcessInfo.processInfo.systemUptime;
            NSTimeInterval delay=.25-(now-self.lastDirectCapture);
            if(delay>0) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(delay*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
                    if(generation!=self.generation) return;
                    if(session!=self.captureGeneration || self.overlay.hidden) { completion(nil); return; }
                    [self snapshot:completion];
                });
                return;
            }
            self.lastDirectCapture=now;
            UIImage *shot=[self gameWindowImage];
            NSTimeInterval timestamp=NSProcessInfo.processInfo.systemUptime;
            dispatch_async(self.imageProcessingQueue,^{
                @autoreleasepool {
                    XGSnapshot *frame=[self frameFromGameImage:shot cards:YES timestamp:timestamp];
                    dispatch_async(dispatch_get_main_queue(),^{
                        if(generation!=self.generation) return;
                        if(session!=self.captureGeneration || self.overlay.hidden) { completion(nil); return; }
                        self.latest=frame;
                        self.captureError=frame ? nil : @"Ảnh cửa sổ game trống. Hãy mở lại tiện ích khi game đang hiển thị.";
                        self.panel.hidden=NO;
                        completion(frame);
                    });
                }
            });
            return;
        }
        XGSnapshot *frame=[self captureGameWindow];
        self.latest=frame;
        if(!frame) self.captureError=@"Ảnh cửa sổ game trống. Hãy mở lại tiện ích khi game đang hiển thị.";
        self.panel.hidden=self.cardMode ? NO : self.running; self.bubble.hidden=!self.running;
        completion(frame); return;
    }
    if(self.captureStarting) {
        // Keep card controls and outlines visible throughout capture. Toggling
        // them for each ReplayKit sample produces continuous flashes in PiP.
        if(!self.cardMode) { self.panel.hidden=YES; self.bubble.hidden=YES; }
        [self waitForSnapshotAfter:NSProcessInfo.processInfo.systemUptime+.15 attempts:30 completion:completion];
        return;
    }
    if(!self.capturing || !self.gameWindow) { completion(nil); return; }
    if(!self.cardMode) { self.panel.hidden=YES; self.bubble.hidden=YES; }
    [self waitForSnapshotAfter:NSProcessInfo.processInfo.systemUptime+.15 attempts:15 completion:completion];
}
- (void)waitForSnapshotAfter:(NSTimeInterval)time attempts:(int)attempts completion:(void (^)(XGSnapshot *))completion {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,100*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        if(self.latest.timestamp>=time && self.latest && self.capturing) {
            self.panel.hidden=self.cardMode ? NO : self.running; self.bubble.hidden=!self.running;
            self.cardFrames.hidden=NO;
            completion(self.latest);
        } else if(attempts>0 && (self.capturing || self.captureStarting) && !self.overlay.hidden) {
            [self waitForSnapshotAfter:time attempts:attempts-1 completion:completion];
        } else {
            // Some guest scenes start ReplayKit but never deliver a video frame.
            XGSnapshot *fallback=[self captureGameWindow];
            if(fallback && !self.capturing && !self.captureStarting) { self.capturing=YES; self.directCapture=YES; }
            self.captureError=fallback ? nil : (self.captureError ?: @"Chưa nhận được khung hình game. Mở game trên màn hình, đóng PiP rồi bấm Lấy ảnh game lại.");
            if(!self.overlay.hidden) {
                self.panel.hidden=NO; self.bubble.hidden=YES;
                self.cardFrames.hidden=NO;
            }
            completion(self.overlay.hidden ? nil : fallback);
        }
    });
}
- (BOOL)frameMatchesWindow:(XGSnapshot *)frame {
    CGSize size=self.gameWindow.bounds.size;
    if(!frame || size.width<=0 || size.height<=0) return NO;
    if(self.cardMode) return frame.height>0 && fabs(frame.width-size.width/size.height*frame.height)<=2;
    return fabs((double)frame.width/frame.height-XG_GAME_ASPECT)<.003;
}
- (void)showPreview:(UIImage *)image instructions:(NSString *)instructions {
    [self dismissPreview];
    self.preview=[[UIView alloc] initWithFrame:self.overlay.rootViewController.view.bounds];
    self.preview.backgroundColor=UIColor.blackColor;
    [self.overlay.rootViewController.view addSubview:self.preview];
    self.previewImage=[[UIImageView alloc] initWithImage:image]; self.previewImage.contentMode=UIViewContentModeScaleAspectFit;
    [self.preview addSubview:self.previewImage];
    self.previewInstructions=[UILabel new]; self.previewInstructions.numberOfLines=4;
    self.previewInstructions.font=[UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    self.previewInstructions.textColor=UIColor.whiteColor;
    self.previewInstructions.backgroundColor=[UIColor.blackColor colorWithAlphaComponent:.7];
    self.previewInstructions.text=instructions; [self.preview addSubview:self.previewInstructions];
    UIButton *close=[self button:@"Đóng / Hủy" action:@selector(dismissPreview)];
    close.tag=100; close.backgroundColor=UIColor.secondarySystemBackgroundColor; [self.preview addSubview:close];
    [self layout];
}
- (void)dismissPreview {
    [self.preview removeFromSuperview]; self.preview=nil; self.previewImage=nil; self.previewInstructions=nil;
    self.calibrationPoints=nil; self.calibrationImage=nil;
}
- (void)calibrate {
    if(self.running || self.busy) return;
    self.busy=YES; NSUInteger generation=self.generation;
    [self snapshot:^(XGSnapshot *frame) {
        if(generation!=self.generation) return;
        self.busy=NO;
        if(!frame) { self.status.text=self.captureError ?: @"Chưa có ảnh game. Bấm Lấy ảnh game và thử lại."; return; }
        if(![self frameMatchesWindow:frame]) { self.status.text=@"Ảnh không đúng vùng game dọc 9:20. Bấm Lấy ảnh game và thử lại."; return; }
        [self showPreview:frame.image instructions:@""];
        self.calibrationImage=frame; self.calibrationPoints=[NSMutableArray new]; [self updateCalibrationInstructions];
        UITapGestureRecognizer *tap=[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(calibrationTap:)];
        tap.delegate=self;
        [self.preview addGestureRecognizer:tap];
    }];
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    for(UIView *view=touch.view;view;view=view.superview)
        if([view isKindOfClass:UIControl.class]) return NO;
    return YES;
}
- (void)updateCalibrationInstructions {
    if(self.cardMode) {
        NSArray *steps=@[@"Góc trên trái vùng bàn bài (không gồm bài rút/mục tiêu)",@"Góc dưới phải vùng bàn bài",
            @"Góc trên trái lá mục tiêu dưới bên phải",@"Góc dưới phải lá mục tiêu",
            @"Tâm lá bài ÚP trên cùng của chồng rút (không chọn nút +2)",
            @"Góc trên trái một lá đang mở trên bàn",@"Góc dưới phải của cùng lá đó"];
        self.previewInstructions.text=[NSString stringWithFormat:@"%lu/7 · %@",(unsigned long)self.calibrationPoints.count+1,steps[self.calibrationPoints.count]];
        return;
    }
    NSArray *steps=@[@"Chạm góc trên trái bàn 9×9",@"Chạm góc dưới phải bàn 9×9",
        @"Khay 1: góc trên trái vùng khay",@"Khay 1: góc dưới phải vùng khay",
        @"Khay 2: góc trên trái vùng khay",@"Khay 2: góc dưới phải vùng khay",
        @"Khay 3: góc trên trái vùng khay",@"Khay 3: góc dưới phải vùng khay",
        @"Chạm tâm một ô gạch trong khay",@"Chạm tâm ô bên cạnh theo chiều ngang trong khay"];
    self.previewInstructions.text=[NSString stringWithFormat:@"%lu/10 · %@",(unsigned long)self.calibrationPoints.count+1,steps[self.calibrationPoints.count]];
}
- (void)calibrationTap:(UITapGestureRecognizer *)tap {
    if(!self.calibrationPoints) return;
    CGPoint point=[tap locationInView:self.previewImage];
    CGSize image=self.calibrationImage.image.size, view=self.previewImage.bounds.size;
    CGFloat scale=MIN(view.width/image.width,view.height/image.height);
    CGRect rect=CGRectMake((view.width-image.width*scale)/2,(view.height-image.height*scale)/2,image.width*scale,image.height*scale);
    if(!CGRectContainsPoint(rect,point)) return;
    point=CGPointMake((point.x-rect.origin.x)/rect.size.width,(point.y-rect.origin.y)/rect.size.height);
    [self.calibrationPoints addObject:[NSValue valueWithCGPoint:point]];
    if(self.cardMode) {
        if(self.calibrationPoints.count<7) [self updateCalibrationInstructions];
        else [self finishCardCalibration];
        return;
    }
    if(self.calibrationPoints.count<10) { [self updateCalibrationInstructions]; return; }
    XGRect areas[4]; BOOL valid=YES;
    for(int i=0;i<4;i++) {
        CGPoint a=self.calibrationPoints[i*2].CGPointValue, b=self.calibrationPoints[i*2+1].CGPointValue;
        areas[i]=(XGRect){a.x,a.y,b.x-a.x,b.y-a.y};
        valid &= areas[i].width>.02 && areas[i].height>.02;
    }
    CGPoint a=self.calibrationPoints[8].CGPointValue,b=self.calibrationPoints[9].CGPointValue;
    double cellWidth=fabs(b.x-a.x), cellHeight=cellWidth*self.calibrationImage.width/self.calibrationImage.height;
    valid &= cellWidth>.005 && cellWidth<.2 && fabs(b.y-a.y)<cellHeight*.5;
    double aspect=(double)self.calibrationImage.width/self.calibrationImage.height;
    valid &= fabs(areas[0].width*aspect/areas[0].height-1)<.12;
    if(!valid) { [self dismissPreview]; self.status.text=@"Vùng hoặc cỡ ô không hợp lệ. Hãy căn lại."; return; }
    _boardArea=areas[0]; for(int i=0;i<3;i++) _slotAreas[i]=areas[i+1];
    self.cellWidth=cellWidth; self.cellHeight=cellHeight; self.calibrated=YES;
    self.calibrationAspect=aspect;
    BOOL saved=[self saveConfiguration]; [self dismissPreview];
    if(saved) self.status.text=@"Đã lưu vùng. Bấm Quét / Xem để kiểm tra trước khi Chạy.";
}
- (BOOL)readFrame:(XGSnapshot *)frame scanPieces:(BOOL)scanPieces {
    if(!frame) { self.status.text=self.captureError ?: @"Chưa nhận được ảnh game."; return NO; }
    if(!self.calibrated || ![self frameMatchesWindow:frame]) { self.status.text=@"Cần căn vùng và lấy ảnh đúng tỉ lệ game."; return NO; }
    if(fabs((double)frame.width/frame.height-self.calibrationAspect)>.003) {
        self.status.text=@"Tỉ lệ game đã đổi. Hãy Căn vùng lại."; return NO;
    }
    XGImage image={frame.pixels.bytes,(int)frame.width,(int)frame.height,(int)frame.width*4};
    int ambiguous=XGScanBoard(image,_boardArea,&_board);
    if(ambiguous) { self.status.text=@"Bàn chưa rõ hoặc đang có hiệu ứng. Quét lại / căn lại vùng."; return NO; }
    if(scanPieces) {
        for(int i=0;i<3;i++) if(!XGScanPiece(image,_slotAreas[i],self.cellWidth,self.cellHeight,&_pieces[i],&_sourceX[i],&_sourceY[i])) {
            self.status.text=[NSString stringWithFormat:@"Chưa nhận rõ khay %d. Căn lại vùng và cỡ ô gạch.",i+1]; return NO;
        }
    }
    return YES;
}
- (UIImage *)annotatedImage:(XGSnapshot *)frame {
    UIGraphicsImageRenderer *renderer=[[UIGraphicsImageRenderer alloc] initWithSize:frame.image.size];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [frame.image drawAtPoint:CGPointZero]; CGContextRef cg=context.CGContext;
        CGFloat width=frame.image.size.width,height=frame.image.size.height;
        CGContextSetLineWidth(cg,MAX(1,width/400));
        for(int r=0;r<9;r++) for(int c=0;c<9;c++) {
            CGRect cell=CGRectMake((_boardArea.x+_boardArea.width*c/9)*width,(_boardArea.y+_boardArea.height*r/9)*height,_boardArea.width*width/9,_boardArea.height*height/9);
            CGContextSetStrokeColorWithColor(cg,(_board.cells[r*9+c] ? UIColor.systemRedColor : UIColor.systemGreenColor).CGColor);
            CGContextStrokeRect(cg,CGRectInset(cell,1,1));
        }
        for(int i=0;i<3;i++) {
            CGRect rect=CGRectMake(_slotAreas[i].x*width,_slotAreas[i].y*height,_slotAreas[i].width*width,_slotAreas[i].height*height);
            CGContextSetStrokeColorWithColor(cg,UIColor.systemYellowColor.CGColor); CGContextStrokeRect(cg,rect);
            NSMutableString *shape=[NSMutableString new];
            for(int r=0;r<5;r++) { for(int c=0;c<5;c++) [shape appendString:_pieces[i].cells[r*5+c] ? @"■" : @"·"]; [shape appendString:@"\n"]; }
            [shape drawAtPoint:rect.origin withAttributes:@{NSFontAttributeName:[UIFont monospacedSystemFontOfSize:MAX(9,width/60) weight:UIFontWeightBold],NSForegroundColorAttributeName:UIColor.whiteColor,NSBackgroundColorAttributeName:UIColor.blackColor}];
        }
    }];
}
- (void)scanPreview {
    if(self.cardMode) { [self cardPreview]; return; }
    if(self.running || self.busy) return;
    self.busy=YES; NSUInteger generation=self.generation;
    [self snapshot:^(XGSnapshot *frame) {
        if(generation!=self.generation) return;
        self.busy=NO;
        if(![self readFrame:frame scanPieces:YES]) return;
        [self showPreview:[self annotatedImage:frame] instructions:@"Bàn: đỏ = có gạch, xanh = trống. Ba khay hiển thị hình đã nhận. Nếu sai, đóng và Căn vùng lại."];
    }];
}
- (void)editOffset {
    if(self.running || self.busy) return;
    if(self.cardMode) {
        self.automaticDraw=!self.automaticDraw;
        [self.drawToggleButton setTitle:self.automaticDraw ? @"Tự rút: Bật" : @"Tự rút: Tắt" forState:UIControlStateNormal];
        self.status.text=self.automaticDraw ? @"Tự rút bài úp: BẬT. Chỉ rút khi không có lá nối được và còn thấy lưng bài tím." : @"Tự rút bài úp: TẮT. Công cụ sẽ dừng khi hết nước nối.";
        if(self.calibrated) [self saveConfiguration];
        return;
    }
    if(!self.calibrated) { self.status.text=@"Căn vùng trước khi chỉnh độ lệch kéo."; return; }
    if(self.overlay.rootViewController.presentedViewController) return;
    UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"Độ lệch khi kéo" message:@"Số ô ngón tay nằm dưới ô gạch đang giữ. Nếu thả bị lệch, chỉnh giá trị này rồi thử lại." preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *text) { text.keyboardType=UIKeyboardTypeNumbersAndPunctuation; text.text=[NSString stringWithFormat:@"%.2f",self.dragOffset]; }];
    __weak UIAlertController *weakAlert=alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"Lưu" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        UIAlertController *current=weakAlert;
        NSString *raw=current.textFields.firstObject.text ?: @"";
        [self endOffsetInputForAlert:current];
        NSScanner *scanner=[NSScanner scannerWithString:raw]; double value;
        if([scanner scanDouble:&value] && scanner.isAtEnd && isfinite(value) && fabs(value)<=4) { self.dragOffset=value; [self saveConfiguration]; }
        else self.status.text=@"Nhập số từ -4 đến 4.";
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
        [self endOffsetInputForAlert:weakAlert];
    }]];
    self.windowBeforeInput=self.gameWindow;
    self.inputAlert=alert;
    self.overlay.allowsTextInput=YES;
    [self.overlay makeKeyWindow];
    UITextField *input=alert.textFields.firstObject;
    [self.overlay.rootViewController presentViewController:alert animated:YES completion:^{
        if(self.inputAlert==alert && !self.overlay.hidden && input.window==self.overlay) {
            if(!self.overlay.isKeyWindow) [self.overlay makeKeyWindow];
            [input becomeFirstResponder];
        }
    }];
}
- (void)toggleRun {
    if(self.running) { [self stop]; return; }
    if(self.busy || !self.calibrated || !self.capturing) { self.status.text=@"Lấy ảnh game và Căn vùng trước khi chạy."; return; }
    self.running=YES; self.runBounds=self.gameWindow.bounds.size; self.generation++;
    [LCAutoClicker.shared setExternalAutomationActive:YES];
    [self.startButton setTitle:@"Tạm dừng" forState:UIControlStateNormal];
    if(self.cardMode) [self nextCardTurn:self.generation];
    else [self nextTurn:self.generation];
}
- (BOOL)canRun:(NSUInteger)generation {
    if(!self.running || generation!=self.generation) return NO;
    if(!self.gameWindow || !self.capturing || self.gameWindow.hidden ||
       !CGSizeEqualToSize(self.runBounds,self.gameWindow.bounds.size)) {
        if(self.cardMode) { [self prepareCardAutoForWindowChange];return NO; }
        [self stopWithMessage:@"Game hoặc ảnh game thay đổi. Kiểm tra và Chạy lại."]; return NO;
    }
    return YES;
}
- (void)nextTurn:(NSUInteger)generation {
    if(![self canRun:generation]) return;
    self.status.text=@"Đang nhận diện bàn và tìm nước đi…";
    [self snapshot:^(XGSnapshot *frame) {
        if(![self canRun:generation]) return;
        if(![self readFrame:frame scanPieces:YES]) { [self stopWithMessage:self.status.text]; return; }
        // Confirm the same board on a second fresh frame before planning.
        XGBoard first=_board;
        NSData *firstPieces=[NSData dataWithBytes:_pieces length:sizeof(_pieces)];
        [self snapshot:^(XGSnapshot *second) {
            if(![self canRun:generation]) return;
            if(![self readFrame:second scanPieces:YES] || memcmp(&first,&_board,sizeof(first)) || memcmp(firstPieces.bytes,_pieces,sizeof(_pieces))) {
                [self stopWithMessage:@"Ảnh game chưa ổn định. Chờ hiệu ứng kết thúc rồi Chạy lại."]; return;
            }
            XGBoard board=_board;
            // NSData owns the copied piece array across the async solver block.
            NSData *pieces=[NSData dataWithBytes:_pieces length:sizeof(_pieces)];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
                XGPlan plan=XGSolve(board,pieces.bytes,120000);
                dispatch_async(dispatch_get_main_queue(),^{
                    if(![self canRun:generation]) return;
                    if(!plan.count) { [self stopWithMessage:@"Không tìm được kế hoạch đặt hết gạch. Kiểm tra nhận diện hoặc kết thúc ván."]; return; }
                    self->_plan=plan; [self executeMove:0 generation:generation];
                });
            });
        }];
    }];
}
- (void)executeMove:(int)index generation:(NSUInteger)generation {
    if(![self canRun:generation]) return;
    if(index>=_plan.count) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,700*NSEC_PER_MSEC),dispatch_get_main_queue(),^{ [self nextTurn:generation]; }); return;
    }
    XGMove move=_plan.moves[index];
    // Verify both board and selected source against fresh pixels before injecting input.
    [self snapshot:^(XGSnapshot *frame) {
        if(![self canRun:generation]) return;
        XGPiece expected=_pieces[move.slot];
        if(![self readFrame:frame scanPieces:YES] || memcmp(&_board,&move.before,sizeof(_board)) || memcmp(&expected,&_pieces[move.slot],sizeof(expected))) {
            [self stopWithMessage:@"Bàn hoặc khay đã thay đổi. Đã dừng trước khi kéo."]; return;
        }
        int reference=0; while(reference<25 && !expected.cells[reference]) reference++;
        CGSize size=self.gameWindow.bounds.size;
        XGRect viewport=XGGameViewport(size.width,size.height);
        CGRect gameArea=CGRectMake(self.gameWindow.bounds.origin.x+viewport.x*size.width,
            self.gameWindow.bounds.origin.y+viewport.y*size.height,viewport.width*size.width,viewport.height*size.height);
        CGPoint start=CGPointMake(gameArea.origin.x+_sourceX[move.slot]*gameArea.size.width,
            gameArea.origin.y+_sourceY[move.slot]*gameArea.size.height);
        CGPoint end=CGPointMake(gameArea.origin.x+(_boardArea.x+_boardArea.width*(move.col+reference%5+.5)/9)*gameArea.size.width,
            gameArea.origin.y+(_boardArea.y+_boardArea.height*(move.row+reference/5+.5+self.dragOffset)/9)*gameArea.size.height);
        [self minimize];
        self.status.text=[NSString stringWithFormat:@"Đang đặt gạch khay %d…",move.slot+1];
        [LCAutoClicker.shared dragInWindow:self.gameWindow from:start to:end duration:.65 shouldCancel:^BOOL {
            return ![self canRun:generation];
        } completion:^(NSError *error) {
            if(![self canRun:generation]) return;
            if(error) { [self stopWithMessage:error.localizedDescription]; return; }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,700*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
                [self verifyMove:move index:index generation:generation attempts:4];
            });
        }];
    }];
}
- (void)verifyMove:(XGMove)move index:(int)index generation:(NSUInteger)generation attempts:(int)attempts {
    if(![self canRun:generation]) return;
    [self snapshot:^(XGSnapshot *frame) {
        if(![self canRun:generation]) return;
        if([self readFrame:frame scanPieces:NO] && !memcmp(&_board,&move.after,sizeof(_board))) {
            self.status.text=@"Đặt đúng. Đang tiếp tục…"; [self executeMove:index+1 generation:generation];
        } else if(attempts>0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,300*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
                [self verifyMove:move index:index generation:generation attempts:attempts-1];
            });
        } else {
            [self stopWithMessage:@"Kết quả đặt khác dự kiến. Kiểm tra Quét / Xem và chỉnh Độ lệch kéo trước khi chạy lại."];
        }
    }];
}
- (void)editBlocksDragOffset {
    if(!self.blocksMode || self.running || self.busy) return;
    if(self.overlay.rootViewController.presentedViewController) return;
    UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"Độ lệch khi kéo (Xếp Gạch)" message:@"Số ô ngón tay nằm dưới tâm mảnh gạch (tự dò, mặc định 1.5). Có thể chỉnh tay từ -4 đến 4." preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *text) { text.keyboardType=UIKeyboardTypeNumbersAndPunctuation; text.text=[NSString stringWithFormat:@"%.2f",self.dragOffset]; }];
    __weak UIAlertController *weakAlert=alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"Lưu" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        UIAlertController *current=weakAlert;
        NSString *raw=current.textFields.firstObject.text ?: @"";
        [self endOffsetInputForAlert:current];
        NSScanner *scanner=[NSScanner scannerWithString:raw]; double value;
        if([scanner scanDouble:&value] && scanner.isAtEnd && isfinite(value) && fabs(value)<=4) {
            self.dragOffset=value;
            [self saveConfiguration];
            self.status.text=[NSString stringWithFormat:@"Xếp Gạch · Đã lưu độ lệch kéo %.2f.",value];
        } else {
            self.status.text=@"Nhập số từ -4 đến 4.";
        }
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
        [self endOffsetInputForAlert:weakAlert];
    }]];
    self.windowBeforeInput=self.gameWindow;
    self.inputAlert=alert;
    self.overlay.allowsTextInput=YES;
    [self.overlay makeKeyWindow];
    UITextField *input=alert.textFields.firstObject;
    [self.overlay.rootViewController presentViewController:alert animated:YES completion:^{
        if(self.inputAlert==alert && !self.overlay.hidden && input.window==self.overlay) {
            if(!self.overlay.isKeyWindow) [self.overlay makeKeyWindow];
            [input becomeFirstResponder];
        }
    }];
}
- (void)readBlocksFrame:(XGSnapshot *)frame generation:(NSUInteger)generation completion:(void (^)(BOOL valid,int pieceCount))completion {
    if(!frame || ![self frameMatchesWindow:frame]) { completion(NO,0); return; }
    dispatch_async(self.imageProcessingQueue,^{
        XGImage img={frame.pixels.bytes,(int)frame.width,(int)frame.height,(int)frame.width*4};
        XGLayout detected={0};
        BOOL ok=XGDetectLayout(img,&detected);
        dispatch_async(dispatch_get_main_queue(),^{
            if(generation!=self.generation) return;
            if(!self.blocksMode || self.overlay.hidden) { completion(NO,0); return; }
            if(ok) {
                self->_boardArea=detected.board;
                for(int i=0;i<3;i++) {
                    self->_slotAreas[i]=detected.slots[i];
                    self->_pieces[i]=detected.pieces[i];
                    self->_sourceX[i]=detected.touchX[i];
                    self->_sourceY[i]=detected.touchY[i];
                }
                self.cellWidth=detected.cellWidth;
                self.cellHeight=detected.cellHeight;
                self->_board=detected.scannedBoard;
                self->_blocksHasScan=YES;
                self->_blocksPieceCount=detected.pieceCount;
                self.calibrated=YES;
            } else {
                self->_blocksHasScan=NO;
                self->_blocksPieceCount=0;
            }
            [self renderCardFrames];
            completion(ok,detected.pieceCount);
        });
    });
}
- (void)nextBlocksTurn:(NSUInteger)generation attempts:(int)attempts {
    if(![self canRun:generation]) return;
    self.status.text=@"Xếp Gạch · Đang tự quét bàn 9×9 và tìm nước đi…";
    [self snapshot:^(XGSnapshot *frame) {
        if(![self canRun:generation]) return;
        [self readBlocksFrame:frame generation:generation completion:^(BOOL valid,int pieceCount) {
            if(![self canRun:generation]) return;
            if(!valid || pieceCount<=0) {
                if(attempts>0) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,350*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
                        [self nextBlocksTurn:generation attempts:attempts-1];
                    });
                    return;
                }
                [self finishCardAuto:@"Chưa tự nhận diện được bàn 9×9 và 3 khay. Mở ván Xếp Gạch rồi thử lại."];
                return;
            }
            XGBoard first=self->_board;
            NSData *firstPieces=[NSData dataWithBytes:self->_pieces length:sizeof(self->_pieces)];
            [self snapshot:^(XGSnapshot *second) {
                if(![self canRun:generation]) return;
                [self readBlocksFrame:second generation:generation completion:^(BOOL valid2,int pieceCount2) {
                    if(![self canRun:generation]) return;
                    if(!valid2 || pieceCount2<=0 || memcmp(&first,&self->_board,sizeof(first)) || memcmp(firstPieces.bytes,self->_pieces,sizeof(self->_pieces))) {
                        if(attempts>0) {
                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,350*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
                                [self nextBlocksTurn:generation attempts:attempts-1];
                            });
                            return;
                        }
                        [self finishCardAuto:@"Ảnh game chưa ổn định. Chờ hiệu ứng xong rồi Bắt đầu auto lại."];
                        return;
                    }
                    XGBoard board=self->_board;
                    NSData *pieces=[NSData dataWithBytes:self->_pieces length:sizeof(self->_pieces)];
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
                        XGPlan plan=XGSolve(board,pieces.bytes,120000);
                        dispatch_async(dispatch_get_main_queue(),^{
                            if(![self canRun:generation]) return;
                            if(!plan.count) {
                                [self finishCardAuto:@"Không tìm được cách đặt hết gạch (hết nước hoặc ván đã kết thúc)."];
                                return;
                            }
                            self->_plan=plan;
                            [self executeBlocksMove:0 generation:generation];
                        });
                    });
                }];
            }];
        }];
    }];
}
- (void)executeBlocksMove:(int)index generation:(NSUInteger)generation {
    if(![self canRun:generation]) return;
    if(index>=_plan.count) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,650*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
            [self nextBlocksTurn:generation attempts:12];
        });
        return;
    }
    XGMove move=_plan.moves[index];
    [self snapshot:^(XGSnapshot *frame) {
        if(![self canRun:generation]) return;
        if(!frame || ![self frameMatchesWindow:frame]) { [self finishCardAuto:@"Ảnh cửa sổ game thay đổi."]; return; }
        XGImage img={frame.pixels.bytes,(int)frame.width,(int)frame.height,(int)frame.width*4};
        XGBoard liveBoard={{0}};
        XGPiece livePiece={{0}};
        double liveTX=0,liveTY=0;
        XGPiece expected=self->_pieces[move.slot];
        if(XGScanBoard(img,self->_boardArea,&liveBoard)>2 ||
           !XGScanPiece(img,self->_slotAreas[move.slot],self.cellWidth,self.cellHeight,&livePiece,&liveTX,&liveTY) ||
           memcmp(&liveBoard,&move.before,sizeof(liveBoard)) ||
           memcmp(&livePiece,&expected,sizeof(expected))) {
            // Re-scan cleanly from next turn instead of dragging stale geometry.
            [self nextBlocksTurn:generation attempts:8];
            return;
        }
        // Compute piece bounding-box center so tall/wide shapes (e.g. 4x1, 3x3, L) all share
        // the exact same dragOffset regardless of where the top-left reference cell sits.
        int refRow=-1, refCol=-1, maxR=-1, maxC=-1;
        for(int r=0;r<5;r++) for(int c=0;c<5;c++) if(expected.cells[r*5+c]) {
            if(refRow<0) { refRow=r; refCol=c; }
            if(r>maxR) maxR=r;
            if(c>maxC) maxC=c;
        }
        if(refRow<0) { [self nextBlocksTurn:generation attempts:8]; return; }
        double centerCol=(maxC+1)*0.5;
        double centerRow=(maxR+1)*0.5;
        double trayCenterX=liveTX+(centerCol-(refCol+0.5))*self.cellWidth;
        double trayCenterY=liveTY+(centerRow-(refRow+0.5))*self.cellHeight;
        CGRect gameArea=self.gameWindow.bounds;
        CGRect safeArea=CGRectInset(gameArea,2,2);
        CGPoint start=CGPointMake(
            MAX(CGRectGetMinX(safeArea),MIN(CGRectGetMaxX(safeArea),gameArea.origin.x+trayCenterX*gameArea.size.width)),
            MAX(CGRectGetMinY(safeArea),MIN(CGRectGetMaxY(safeArea),gameArea.origin.y+trayCenterY*gameArea.size.height)));
        CGPoint end=CGPointMake(
            MAX(CGRectGetMinX(safeArea),MIN(CGRectGetMaxX(safeArea),gameArea.origin.x+(self->_boardArea.x+self->_boardArea.width*(move.col+centerCol)/9.0)*gameArea.size.width)),
            MAX(CGRectGetMinY(safeArea),MIN(CGRectGetMaxY(safeArea),gameArea.origin.y+(self->_boardArea.y+self->_boardArea.height*(move.row+centerRow+self.dragOffset)/9.0)*gameArea.size.height)));
        self.status.text=[NSString stringWithFormat:@"Xếp Gạch · Đang đặt khay %d (lệch %.1f)…",move.slot+1,self.dragOffset];
        [LCAutoClicker.shared dragInWindow:self.gameWindow from:start to:end duration:.50 shouldCancel:^BOOL {
            return ![self canRun:generation];
        } completion:^(NSError *error) {
            if(![self canRun:generation]) return;
            if(error) { [self finishCardAuto:error.localizedDescription]; return; }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,550*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
                [self verifyBlocksMove:move index:index generation:generation attempts:6];
            });
        }];
    }];
}
- (void)verifyBlocksMove:(XGMove)move index:(int)index generation:(NSUInteger)generation attempts:(int)attempts {
    if(![self canRun:generation]) return;
    [self snapshot:^(XGSnapshot *frame) {
        if(![self canRun:generation]) return;
        XGBoard liveBoard={{0}};
        BOOL boardValid=NO;
        if(frame && [self frameMatchesWindow:frame]) {
            XGImage img={frame.pixels.bytes,(int)frame.width,(int)frame.height,(int)frame.width*4};
            boardValid=XGScanBoard(img,self->_boardArea,&liveBoard)<=2;
            if(boardValid && !memcmp(&liveBoard,&move.after,sizeof(liveBoard))) {
                TPAutoRetryConfirmClick(&self->_cardRetry);
                self->_blocksProbeAttempts=0;
                self->_blocksRecalibrations=0;
                self->_board=liveBoard;
                [self renderCardFrames];
                [self executeBlocksMove:index+1 generation:generation];
                return;
            }
        }
        if(attempts>0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,250*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
                [self verifyBlocksMove:move index:index generation:generation attempts:attempts-1];
            });
            return;
        }
        if(boardValid) {
            // Case 1: Piece landed on the board at a shifted cell -> auto-calibrate dragOffset and continue!
            int actualRow=-1, actualCol=-1;
            XGPiece expected=self->_pieces[move.slot];
            if(memcmp(&liveBoard,&move.before,sizeof(liveBoard))!=0 &&
               XGFindActualPlacement(move.before,liveBoard,expected,move.row,move.col,&actualRow,&actualCol)) {
                if(actualRow!=move.row && abs(actualCol-move.col)<=1) {
                    double corrected=self.dragOffset+(double)(move.row-actualRow);
                    if(corrected<-4.0) corrected=-4.0;
                    if(corrected>4.0) corrected=4.0;
                    self.dragOffset=corrected;
                    [self saveConfiguration];
                }
                self->_board=liveBoard;
                [self renderCardFrames];
                if(self->_blocksRecalibrations<5) {
                    self->_blocksRecalibrations++;
                    self->_blocksProbeAttempts=0;
                    TPAutoRetryConfirmClick(&self->_cardRetry);
                    self.status.text=[NSString stringWithFormat:@"Xếp Gạch · Tự chỉnh lệch kéo → %.1f…",self.dragOffset];
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,400*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
                        [self nextBlocksTurn:generation attempts:8];
                    });
                    return;
                }
            }
            // Case 2: Piece snapped back to tray (board unchanged) -> safely probe candidate dragOffsets.
            if(!memcmp(&liveBoard,&move.before,sizeof(liveBoard)) && self->_blocksProbeAttempts<6) {
                static const double kProbes[]={2.0, 2.5, 3.0, 1.5, 0.5, 3.5, 0.0, 1.0};
                int probeCount=(int)(sizeof(kProbes)/sizeof(kProbes[0]));
                double nextOffset=self.dragOffset;
                for(int k=0;k<probeCount;k++) {
                    double cand=kProbes[(self->_blocksProbeAttempts+k)%probeCount];
                    if(fabs(cand-self.dragOffset)>=0.25) { nextOffset=cand; break; }
                }
                self->_blocksProbeAttempts++;
                self.dragOffset=nextOffset;
                [self saveConfiguration];
                self.status.text=[NSString stringWithFormat:@"Xếp Gạch · Tự thử độ lệch kéo %.1f…",self.dragOffset];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,300*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
                    [self executeBlocksMove:index generation:generation];
                });
                return;
            }
        }
        NSString *failMsg=(boardValid && !memcmp(&liveBoard,&move.before,sizeof(liveBoard)))
            ? [NSString stringWithFormat:@"Khay %d không di chuyển (lệch %.1f). Chạm đây chỉnh Độ lệch kéo.",move.slot+1,self.dragOffset]
            : [NSString stringWithFormat:@"Lệch đặt gạch (%.1f). Chạm đây để chỉnh Độ lệch kéo rồi chạy lại.",self.dragOffset];
        [self finishCardAuto:failMsg];
    }];
}

- (BOOL)saveConfiguration {
    if(self.blocksMode) {
        NSDictionary *data=@{@"version":@3,@"dragOffset":@(self.dragOffset)};
        NSError *error=nil;
        [NSFileManager.defaultManager createDirectoryAtURL:self.configurationURL.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:&error];
        if(!error && ![data writeToURL:self.configurationURL atomically:YES])
            error=[NSError errorWithDomain:@"XepGach" code:5 userInfo:@{NSLocalizedDescriptionKey:@"Không lưu được cấu hình."}];
        return error==nil;
    }
    return [self saveCardConfiguration];
}
- (void)loadConfiguration {
    if(self.blocksMode) {
        self.dragOffset=1.5;
        NSDictionary *data=[NSDictionary dictionaryWithContentsOfURL:self.configurationURL];
        if([data isKindOfClass:NSDictionary.class] && [data[@"dragOffset"] isKindOfClass:NSNumber.class]) {
            double offset=[data[@"dragOffset"] doubleValue];
            if(isfinite(offset) && fabs(offset)<=4.0) self.dragOffset=offset;
        }
        return;
    }
    [self loadCardConfiguration];
}

#pragma mark - Symbol sort

- (void)readSymbolFrame:(XGSnapshot *)frame generation:(NSUInteger)generation completion:(void (^)(BOOL valid))completion {
    if(!frame || ![self frameMatchesWindow:frame]) {completion(NO);return;}
    SSCatalogue catalogue=_symbolCatalogue;
    BOOL allowReset=!self.running && !self.cardControlsCompact;
    dispatch_async(self.imageProcessingQueue,^{
        SSCatalogue next=catalogue;SSScan scan={0};
        BOOL valid=SSRecognize(frame.pixels.bytes,(int)frame.width,(int)frame.height,&next,&scan);
        BOOL reset=NO;
        if(!valid && allowReset) {
            next=(SSCatalogue){0};valid=SSRecognize(frame.pixels.bytes,(int)frame.width,(int)frame.height,&next,&scan);reset=valid;
        }
        dispatch_async(dispatch_get_main_queue(),^{
            if(generation!=self.generation) return;
            if(!self.symbolSortMode || self.overlay.hidden) { completion(NO); return; }
            if(valid) {
                if(reset) SSMemoryReset(&self->_symbolMemory);
                self->_symbolCatalogue=next;self->_symbolScan=scan;self->_symbolHasScan=YES;[self renderCardFrames];
            }
            completion(valid);
        });
    });
}
- (void)currentSymbolScan:(NSUInteger)generation completion:(void (^)(BOOL valid))completion {
    [self snapshot:^(XGSnapshot *frame) {
        if(![self canRun:generation]) return;
        [self readSymbolFrame:frame generation:generation completion:^(BOOL valid) {
            if([self canRun:generation]) completion(valid);
        }];
    }];
}
- (BOOL)symbolScan:(const SSScan *)a matches:(const SSScan *)b {
    if(SSHash(&a->board)!=SSHash(&b->board)) return NO;
    for(int i=0;i<a->board.count;i++) if(fabs(a->tubes[i].x-b->tubes[i].x)>.012 ||
        fabs(a->tubes[i].y-b->tubes[i].y)>.012 || fabs(a->tubes[i].width-b->tubes[i].width)>.012) return NO;
    return YES;
}
- (void)nextSymbolTurn:(NSUInteger)generation previous:(NSData *)previous attempts:(int)attempts {
    if(![self canRun:generation]) return;
    self.status.text=@"Đang đọc hình và xác nhận các ống ổn định…";
    [self currentSymbolScan:generation completion:^(BOOL valid) {
        BOOL stable=valid && previous.length==sizeof(SSScan) && [self symbolScan:previous.bytes matches:&self->_symbolScan];
        if(!stable) {
            if(attempts<=0) { [self finishCardAuto:@"Chưa đọc rõ ống/hình. Mở màn chơi ở chế độ Hình Vẽ rồi thử lại."];return; }
            NSData *current=valid ? [NSData dataWithBytes:&self->_symbolScan length:sizeof(SSScan)]:nil;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,350*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
                [self nextSymbolTurn:generation previous:current attempts:attempts-1];
            });return;
        }
        SSBoard board=self->_symbolScan.board;
        if(SSSolved(&board)) { [self stopWithMessage:@"Đã xếp xong các ống."];return; }
        if(!SSMemoryRecord(&self->_symbolMemory,&board)) {
            [self stopWithMessage:@"Đã dừng xếp ống để tránh lặp nước đổ."];
            return;
        }
        SSMemory memory=self->_symbolMemory;
        self.status.text=@"Đang mô phỏng lớp ? đầu tiên của từng ống…";
        dispatch_async(self.imageProcessingQueue,^{
            SSMove move=SSChooseMove(&board,&memory,96);
            dispatch_async(dispatch_get_main_queue(),^{
                if(![self canRun:generation]) return;
                if(move.from<0) { [self stopWithMessage:@"Không còn nước chuyển mới. Đã dừng để tránh lặp."];return; }
                [self performSymbolMove:move expected:board generation:generation];
            });
        });
    }];
}
- (CGPoint)symbolTubePoint:(SSRect)rect {
    CGSize size=self.gameWindow.bounds.size;
    return CGPointMake(self.gameWindow.bounds.origin.x+(rect.x+rect.width*.5)*size.width,
        self.gameWindow.bounds.origin.y+(rect.y+rect.height*.4)*size.height);
}
- (void)performSymbolMove:(SSMove)move expected:(SSBoard)expected generation:(NSUInteger)generation {
    [self currentSymbolScan:generation completion:^(BOOL valid) {
        if(!valid || SSHash(&expected)!=SSHash(&self->_symbolScan.board) || !SSAmount(&self->_symbolScan.board,move.from,move.to)) {
            [self nextSymbolTurn:generation previous:nil attempts:12];return;
        }
        SSScan before=self->_symbolScan;
        CGPoint from=[self symbolTubePoint:before.tubes[move.from]],to=[self symbolTubePoint:before.tubes[move.to]];
        self.status.text=[NSString stringWithFormat:@"Chuyển ống %d → %d · Chờ đọc hình mới…",move.from+1,move.to+1];
        [LCAutoClicker.shared tapInWindow:self.gameWindow point:from shouldCancel:^BOOL {return ![self canRun:generation];}
            completion:^(NSError *error) {
                if(![self canRun:generation]) return;
                if(error) {[self finishCardAuto:error.localizedDescription];return;}
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,200*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
                    if(![self canRun:generation]) return;
                    [LCAutoClicker.shared tapInWindow:self.gameWindow point:to shouldCancel:^BOOL {return ![self canRun:generation];}
                        completion:^(NSError *tapError) {
                            if(![self canRun:generation]) return;
                            if(tapError) {[self finishCardAuto:tapError.localizedDescription];return;}
                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,700*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
                                [self verifySymbolMove:move before:before previous:nil generation:generation attempts:20];
                            });
                        }];
                });
            }];
    }];
}
- (void)verifySymbolMove:(SSMove)move before:(SSScan)before previous:(NSData *)previous generation:(NSUInteger)generation attempts:(int)attempts {
    if(![self canRun:generation]) return;
    [self currentSymbolScan:generation completion:^(BOOL valid) {
        BOOL stable=valid && previous.length==sizeof(SSScan) && [self symbolScan:previous.bytes matches:&self->_symbolScan];
        if(stable && SSMoveObserved(&before.board,&self->_symbolScan.board,move.from,move.to)) {
            if(!SSMemoryRecord(&self->_symbolMemory,&self->_symbolScan.board)) {
                [self stopWithMessage:@"Đã dừng xếp ống để tránh lặp nước đổ."];
                return;
            }
            TPAutoRetryConfirmClick(&self->_cardRetry);
            [self nextSymbolTurn:generation previous:nil attempts:12];return;
        }
        if(attempts>0) {
            NSData *current=valid ? [NSData dataWithBytes:&self->_symbolScan length:sizeof(SSScan)]:nil;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,350*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
                [self verifySymbolMove:move before:before previous:current generation:generation attempts:attempts-1];
            });return;
        }
        [self stopWithMessage:@"Chưa xác nhận game đã chuyển ống. Đã dừng để tránh bấm lặp."];
    }];
}

#pragma mark - Gom 3

- (void)readTripleFrame:(XGSnapshot *)frame generation:(NSUInteger)generation completion:(void (^)(BOOL valid))completion {
    if(!frame || ![self frameMatchesWindow:frame]) { completion(NO); return; }
    TMCatalogue catalogue=_tripleCatalogue;
    dispatch_async(self.imageProcessingQueue,^{
        TMCatalogue next=catalogue;
        TMScan scan;
        BOOL valid=TMRecognize(frame.pixels.bytes,(int)frame.width,(int)frame.height,&next,&scan);
        dispatch_async(dispatch_get_main_queue(),^{
            if(generation!=self.generation) return;
            if(!self.tripleMatchMode || self.overlay.hidden) { completion(NO); return; }
            self->_tripleHasScan=valid;
            if(valid) {
                self->_tripleCatalogue=next;
                self->_tripleScan=scan;
            }
            [self renderCardFrames];
            completion(valid);
        });
    });
}

- (void)readCurrentTripleScan:(NSUInteger)generation completion:(void (^)(BOOL valid))completion {
    [self snapshot:^(XGSnapshot *frame) {
        if(![self canRun:generation]) return;
        [self readTripleFrame:frame generation:generation completion:^(BOOL valid) {
            if([self canRun:generation]) completion(valid);
        }];
    }];
}

- (void)nextTripleTurn:(NSUInteger)generation previous:(NSData *)previous attempts:(int)attempts {
    if(![self canRun:generation]) return;
    [self readCurrentTripleScan:generation completion:^(BOOL valid) {
        BOOL stable=valid && previous.length==sizeof(TMScan) && TMScanMatches(previous.bytes,&self->_tripleScan);
        if(!stable) {
            if(attempts<=0) {
                [self stopWithMessage:@"Chưa đọc ổn định các ô và khay Gom 3."];
                return;
            }
            NSData *current=valid ? [NSData dataWithBytes:&self->_tripleScan length:sizeof(TMScan)]:nil;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,350*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
                [self nextTripleTurn:generation previous:current attempts:attempts-1];
            });
            return;
        }
        int index=TMChooseTile(&self->_tripleScan,previous.bytes);
        if(index<0) {
            [self stopWithMessage:@"Chưa thấy nước gom bộ mà vẫn còn chỗ trong khay."];
            return;
        }
        [self tapTripleTile:(unsigned)index generation:generation];
    }];
}

- (void)tapTripleTile:(unsigned)index generation:(NSUInteger)generation {
    if(![self canRun:generation]) return;
    TMTile tile=_tripleScan.tiles[index];
    NSData *before=[NSData dataWithBytes:&_tripleScan length:sizeof(TMScan)];
    CGRect bounds=self.gameWindow.bounds;
    CGPoint point=CGPointMake(bounds.origin.x+(tile.rect.x+tile.rect.width/2)*bounds.size.width,
                              bounds.origin.y+(tile.rect.y+tile.rect.height/2)*bounds.size.height);
    [LCAutoClicker.shared tapInWindow:self.gameWindow point:point shouldCancel:^BOOL { return ![self canRun:generation]; }
        completion:^(NSError *error) {
            if(![self canRun:generation]) return;
            if(error) { [self stopWithMessage:error.localizedDescription]; return; }
            [self verifyTripleTap:index before:before previous:nil generation:generation attempts:15];
        }];
}

- (void)verifyTripleTap:(unsigned)index before:(NSData *)before previous:(NSData *)previous generation:(NSUInteger)generation attempts:(int)attempts {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,400*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        if(![self canRun:generation]) return;
        [self readCurrentTripleScan:generation completion:^(BOOL valid) {
            BOOL moved=valid && TMTapConfirmed(before.bytes,&self->_tripleScan,index);
            if(moved && previous.length==sizeof(TMScan) && TMScanMatches(previous.bytes,&self->_tripleScan)) {
                TPAutoRetryConfirmClick(&self->_cardRetry);
                NSData *current=[NSData dataWithBytes:&self->_tripleScan length:sizeof(TMScan)];
                [self nextTripleTurn:generation previous:current attempts:12];
                return;
            }
            if(attempts<=0) {
                [self stopWithMessage:@"Chưa xác nhận ô đã rời bàn và khay đổi đúng. Auto đã dừng để tránh bấm lặp."];
                return;
            }
            NSData *current=moved ? [NSData dataWithBytes:&self->_tripleScan length:sizeof(TMScan)]:nil;
            [self verifyTripleTap:index before:before previous:current generation:generation attempts:attempts-1];
        }];
    });
}

#pragma mark - TriPeaks and shared scan controls

- (void)startCardAuto {
    if(self.running || self.cardRestartPending) return;
    if(!self.gameWindow || self.gameWindow.hidden) {
        UIWindow *candidate=[LCAutoClicker.shared automationTargetWindow];
        if(candidate && candidate!=self.overlay) self.gameWindow=candidate;
    }
    NSString *startMessage=self.blocksMode ? @"Xếp Gạch · Đang tự nhận diện bàn 9×9 và 3 khay…" :
        (self.tripleMatchMode ? @"Gom 3 · Đang tự quét bàn và khay…" :
        (self.symbolSortMode ? @"Đang tự quét các ống và hình…" : @"Đang tự quét và căn vùng bài…"));
    [self stopWithMessage:startMessage];
    self.cardStopMessage=nil;
    if(self.blocksMode) { _blocksHasScan=NO; _blocksPieceCount=0; _blocksProbeAttempts=0; _blocksRecalibrations=0; }
    if(self.symbolSortMode) {_symbolCatalogue=(SSCatalogue){0};_symbolHasScan=NO;SSMemoryReset(&_symbolMemory);}
    if(self.tripleMatchMode) { _tripleCatalogue=(TMCatalogue){0}; _tripleHasScan=NO; }
    self.cardRecoveryRounds=0;
    self.cardControlsCompact=YES; self.runBounds=self.gameWindow.bounds.size;
    [self layout];
    self.busy=YES; NSUInteger generation=self.generation;
    [self prepareCardAuto:generation attempts:4];
}
- (void)prepareCardAuto:(NSUInteger)generation attempts:(int)attempts {
    if(generation!=self.generation || !self.cardMode || self.overlay.hidden) return;
    [self snapshot:^(XGSnapshot *frame) {
        if(generation!=self.generation || !self.cardMode || self.overlay.hidden) return;
        if(!frame && attempts>0) {
            self.status.text=@"Chưa có ảnh rõ · Đang lấy ảnh lại…";
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,500*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
                [self prepareCardAuto:generation attempts:attempts-1];
            });
            return;
        }
        self.busy=NO;
        if(!frame) { [self finishCardAuto:self.captureError ?: @"Đã lấy ảnh nhiều lần nhưng chưa nhận được ảnh game."]; return; }
        self.running=YES; self.runBounds=self.gameWindow.bounds.size; self.automaticDraw=YES;
        [self.startButton setTitle:@"Đang chạy…" forState:UIControlStateNormal];
        if(self.blocksMode) [self nextBlocksTurn:generation attempts:10];
        else if(self.symbolSortMode) [self nextSymbolTurn:generation previous:nil attempts:12];
        else if(self.tripleMatchMode) [self nextTripleTurn:generation previous:nil attempts:12];
        else [self nextCardTurn:generation];
    }];
}
- (void)refreshCardPreview {
    if(!self.cardMode || self.running || self.busy || self.overlay.hidden) return;
    if(!self.gameWindow || self.gameWindow.hidden) {
        UIWindow *candidate=[LCAutoClicker.shared automationTargetWindow];
        if(candidate && candidate!=self.overlay) self.gameWindow=candidate;
    }
    self.busy=YES; NSUInteger generation=self.generation;
    [self snapshot:^(XGSnapshot *frame) {
        if(generation!=self.generation) return;
        if(self.blocksMode) {
            if((!frame || ![self frameMatchesWindow:frame]) && !self.directCapture) {
                XGSnapshot *direct=[self captureGameWindow];
                if(direct) {
                    self.directCapture=YES; self.capturing=YES; self.latest=direct; frame=direct;
                }
            }
            [self readBlocksFrame:frame generation:generation completion:^(BOOL valid,int pieceCount) {
                self.busy=NO;
                self.status.text=self.cardStopMessage ?: (valid
                    ? [NSString stringWithFormat:@"Xếp Gạch · Bàn 9×9 · %d khay · Lệch %.1f (chạm chỉnh)",pieceCount,self.dragOffset]
                    : @"Xếp Gạch · Chưa thấy rõ bàn 9×9 và 3 khay.");
            }];
            return;
        }
        if(self.tripleMatchMode) {
            [self readTripleFrame:frame generation:generation completion:^(BOOL valid) {
                self.busy=NO;
                self.status.text=self.cardStopMessage ?: (valid ? [NSString stringWithFormat:@"Gom 3 · %u ô sáng · %u ô lớp dưới · Khay %u/%d",self->_tripleScan.tileCount,self->_tripleScan.coveredCount,self->_tripleScan.trayCount,TM_TRAY_CAPACITY] : @"Gom 3 · Chưa đọc rõ bàn và khay.");
            }];
            return;
        }
        if(self.symbolSortMode) {
            [self readSymbolFrame:frame generation:generation completion:^(BOOL valid) {
                self.busy=NO;
                self.status.text=self.cardStopMessage ?: (valid ? [NSString stringWithFormat:@"Xếp ống · %d ống · Đã nhận hình và dấu ?",self->_symbolScan.board.count] : @"Chưa đọc rõ các ống/hình. Đang chờ ảnh ổn định…");
            }];return;
        }
        TPRect next={0};
        TPDialogKind dialog=frame ? TPDetectDialog(frame.pixels.bytes,(int)frame.width,(int)frame.height,&next) : TP_DIALOG_NONE;
        if(dialog!=TP_DIALOG_NONE) {
            self.busy=NO; self.cardScan=nil; [self renderCardFrames];
            self.status.text=self.cardStopMessage ?: (dialog==TP_DIALOG_WIN ? @"Đã thắng · Bấm Bắt đầu auto để sang ải sau." :
                @"Đã hết nước đi · Bấm Bắt đầu auto để từ bỏ và chơi lại."); return;
        }
        [self readCardsInFrame:frame completion:^(TPScan *scan,NSError *error) {
            if(generation!=self.generation) return;
            self.busy=NO;
            if(!scan) { self.cardScan=nil; [self renderCardFrames]; self.status.text=self.cardStopMessage ?: error.localizedDescription; return; }
            self.status.text=self.cardStopMessage ?: [NSString stringWithFormat:@"Mục tiêu %@ · %lu lá mở · Sẵn sàng",LCTPRankName(scan.targetRank),(unsigned long)scan.cards.count];
        }];
    }];
}
- (void)renderCardFrames {
    if(!self.cardFrames) return;
    if(!self.cardFrameLayers) self.cardFrameLayers=[NSMutableArray new];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    BOOL hasFrames=self.blocksMode ? _blocksHasScan : (self.tripleMatchMode ? _tripleHasScan : self.symbolSortMode ? _symbolHasScan : self.cardScan!=nil);
    if(!hasFrames) {
        for(CAShapeLayer *layer in self.cardFrameLayers) layer.hidden=YES;
        [CATransaction commit]; return;
    }
    CGSize size=self.gameWindow.bounds.size;
    XGRect viewport=LCAutomationViewport(size,self.cardMode);
    __block NSUInteger index=0;
    void (^paintPath)(UIBezierPath *,UIColor *,UIBezierPath *)=^(UIBezierPath *path,UIColor *color,UIBezierPath *visibility) {
        CAShapeLayer *shape;
        if(index<self.cardFrameLayers.count) shape=self.cardFrameLayers[index];
        else {
            shape=[CAShapeLayer layer]; shape.fillColor=UIColor.clearColor.CGColor; shape.lineWidth=1.5;
            [self.cardFrameLayers addObject:shape]; [self.cardFrames.layer addSublayer:shape];
        }
        index++;
        if(!CGRectEqualToRect(shape.frame,self.cardFrames.bounds)) shape.frame=self.cardFrames.bounds;
        if(!shape.path || !CGPathEqualToPath(shape.path,path.CGPath)) shape.path=path.CGPath;
        if(!shape.strokeColor || !CGColorEqualToColor(shape.strokeColor,color.CGColor)) shape.strokeColor=color.CGColor;
        if(!visibility) {
            if(shape.mask) shape.mask=nil;
        } else {
            CAShapeLayer *mask=(CAShapeLayer *)shape.mask;
            if(!mask) {
                mask=[CAShapeLayer layer];
                mask.fillRule=kCAFillRuleEvenOdd;
                mask.fillColor=UIColor.blackColor.CGColor;
                shape.mask=mask;
            }
            mask.frame=shape.bounds;
            if(!mask.path || !CGPathEqualToPath(mask.path,visibility.CGPath)) mask.path=visibility.CGPath;
        }
        shape.hidden=NO;
    };
    CGRect (^overlayRect)(CGRect)=^CGRect(CGRect r) {
        CGRect logical=CGRectMake(self.gameWindow.bounds.origin.x+(viewport.x+r.origin.x*viewport.width)*size.width,
            self.gameWindow.bounds.origin.y+(viewport.y+r.origin.y*viewport.height)*size.height,
            r.size.width*viewport.width*size.width,r.size.height*viewport.height*size.height);
        return [self.gameWindow convertRect:logical toWindow:self.overlay];
    };
    void (^outline)(CGRect,UIColor *)=^(CGRect r,UIColor *color) {
        if(CGRectIsEmpty(r)) return;
        paintPath([UIBezierPath bezierPathWithRoundedRect:overlayRect(r) cornerRadius:3],color,nil);
    };
    if(self.blocksMode) {
        outline(CGRectMake(_boardArea.x,_boardArea.y,_boardArea.width,_boardArea.height),UIColor.systemCyanColor);
        for(int r=0;r<9;r++) for(int c=0;c<9;c++) {
            CGRect cell=CGRectMake(_boardArea.x+_boardArea.width*c/9.0,_boardArea.y+_boardArea.height*r/9.0,_boardArea.width/9.0,_boardArea.height/9.0);
            outline(cell,_board.cells[r*9+c] ? UIColor.systemRedColor : [UIColor.systemGreenColor colorWithAlphaComponent:.45]);
        }
        for(int i=0;i<3;i++) {
            outline(CGRectMake(_slotAreas[i].x,_slotAreas[i].y,_slotAreas[i].width,_slotAreas[i].height),UIColor.systemYellowColor);
        }
        for(NSUInteger i=index;i<self.cardFrameLayers.count;i++) self.cardFrameLayers[i].hidden=YES;
        [CATransaction commit];
        return;
    }
    if(self.tripleMatchMode) {
        TPRect tray=_tripleScan.tray;
        outline(CGRectMake(tray.x,tray.y,tray.width,tray.height),UIColor.systemBlueColor);
        for(unsigned i=0;i<_tripleScan.trayCount;i++) {
            TPRect r=_tripleScan.held[i].rect;
            outline(CGRectMake(r.x,r.y,r.width,r.height),UIColor.systemBlueColor);
        }
        for(unsigned i=0;i<_tripleScan.coveredCount;i++) {
            TMCoveredTile tile=_tripleScan.covered[i];
            TPRect r=tile.rect;
            CGRect face=overlayRect(CGRectMake(r.x,r.y,r.width,r.height));
            UIBezierPath *visible=nil;
            for(unsigned j=0;j<_tripleScan.tileCount;j++) {
                TPRect blocker=_tripleScan.tiles[j].rect;
                CGRect top=overlayRect(CGRectMake(blocker.x,blocker.y,blocker.width,blocker.height));
                if(!CGRectIntersectsRect(face,top)) continue;
                CGRect hole=CGRectIntersection(self.cardFrames.bounds,top);
                if(CGRectIsEmpty(hole)) continue;
                if(!visible) visible=[UIBezierPath bezierPathWithRect:self.cardFrames.bounds];
                [visible appendPath:[UIBezierPath bezierPathWithRect:hole]];
            }
            paintPath([UIBezierPath bezierPathWithRoundedRect:face cornerRadius:3],
                [UIColor.systemOrangeColor colorWithAlphaComponent:.68],visible);
        }
        for(unsigned i=0;i<_tripleScan.tileCount;i++) {
            TMTile tile=_tripleScan.tiles[i];
            TPRect r=tile.rect;
            UIColor *color=tile.type ? UIColor.systemTealColor:UIColor.systemGrayColor;
            outline(CGRectMake(r.x,r.y,r.width,r.height),color);
        }
        for(NSUInteger i=index;i<self.cardFrameLayers.count;i++) self.cardFrameLayers[i].hidden=YES;
        [CATransaction commit];
        return;
    }
    if(self.symbolSortMode) {
        for(int i=0;i<_symbolScan.board.count;i++) {
            SSRect tube=_symbolScan.tubes[i];outline(CGRectMake(tube.x,tube.y,tube.width,tube.height),UIColor.systemBlueColor);
            for(int j=0;j<_symbolScan.board.tubes[i].size;j++) {
                SSRect glyph=_symbolScan.glyphs[i][j];
                outline(CGRectMake(glyph.x,glyph.y,glyph.width,glyph.height),_symbolScan.board.tubes[i].cells[j]==SS_UNKNOWN ? UIColor.systemGrayColor:UIColor.systemTealColor);
            }
        }
        for(NSUInteger i=index;i<self.cardFrameLayers.count;i++) self.cardFrameLayers[i].hidden=YES;
        [CATransaction commit];return;
    }
    outline(self.targetCardArea,UIColor.systemYellowColor);
    outline(self.stockArea,UIColor.systemBlueColor);
    for(TPOpenCard *card in self.cardScan.cards) {
        UIColor *color=TPCanJoin(self.cardScan.targetRank,card.rank) ? UIColor.systemGreenColor : UIColor.systemOrangeColor;
        if(card.corners.count!=4) {outline(card.rect,color);continue;}
        UIBezierPath *path=[UIBezierPath bezierPath];
        for(NSUInteger i=0;i<4;i++) {
            CGPoint point;[card.corners[i] getValue:&point size:sizeof(point)];
            CGPoint logical=CGPointMake(self.gameWindow.bounds.origin.x+(viewport.x+point.x*viewport.width)*size.width,
                self.gameWindow.bounds.origin.y+(viewport.y+point.y*viewport.height)*size.height);
            CGPoint overlay=[self.gameWindow convertPoint:logical toWindow:self.overlay];
            if(i==0) [path moveToPoint:overlay];else [path addLineToPoint:overlay];
        }
        [path closePath];paintPath(path,color,nil);
    }
    for(NSUInteger i=index;i<self.cardFrameLayers.count;i++) self.cardFrameLayers[i].hidden=YES;
    [CATransaction commit];
}

- (void)finishCardCalibration {
    CGPoint a=self.calibrationPoints[0].CGPointValue,b=self.calibrationPoints[1].CGPointValue;
    CGRect board=CGRectMake(a.x,a.y,b.x-a.x,b.y-a.y);
    a=self.calibrationPoints[2].CGPointValue; b=self.calibrationPoints[3].CGPointValue;
    CGRect target=CGRectMake(a.x,a.y,b.x-a.x,b.y-a.y);
    CGPoint stock=self.calibrationPoints[4].CGPointValue;
    a=self.calibrationPoints[5].CGPointValue; b=self.calibrationPoints[6].CGPointValue;
    CGRect sample=CGRectMake(a.x,a.y,b.x-a.x,b.y-a.y);
    BOOL valid=LCTPValidRect(board) && LCTPValidRect(target) && LCTPValidRect(sample) &&
        CGRectContainsRect(board,sample) && CGRectIsEmpty(CGRectIntersection(board,target)) &&
        sample.size.width<.3 && sample.size.height<.25 &&
        stock.y>CGRectGetMaxY(board)+.02 && stock.y<1 && stock.x>0 &&
        stock.x<target.origin.x && fabs(stock.y-CGRectGetMidY(target))<target.size.height*.8;
    if(!valid) { [self dismissPreview]; self.status.text=@"Vùng chưa hợp lệ. Bài rút phải ở dưới bàn, bên trái lá mục tiêu; chọn đủ một lá mở trên bàn."; return; }
    self.cardBoardArea=board; self.targetCardArea=target; self.stockPoint=stock;
    self.cardSize=sample.size; self.calibrated=YES;
    BOOL saved=[self saveCardConfiguration];
    [self dismissPreview];
    if(saved) self.status.text=@"Đã lưu vùng bài. Quét / Xem để kiểm tra lá mục tiêu và các lá được đọc trước khi Chạy.";
}
- (BOOL)saveCardConfiguration {
    NSDictionary *data=@{@"version":@1,@"board":NSStringFromCGRect(self.cardBoardArea),
        @"target":NSStringFromCGRect(self.targetCardArea),@"cardSize":NSStringFromCGSize(self.cardSize),
        @"stock":NSStringFromCGPoint(self.stockPoint),@"autoDraw":@(self.automaticDraw)};
    NSError *error=nil;
    [NSFileManager.defaultManager createDirectoryAtURL:self.configurationURL.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:&error];
    if(!error && ![data writeToURL:self.configurationURL atomically:YES])
        error=[NSError errorWithDomain:@"TriPeaks" code:5 userInfo:@{NSLocalizedDescriptionKey:@"Không lưu được vùng bài."}];
    if(error) self.status.text=error.localizedDescription;
    return error==nil;
}
- (void)loadCardConfiguration {
    self.automaticDraw=NO; self.cardScan=nil;
    NSDictionary *data=[NSDictionary dictionaryWithContentsOfURL:self.configurationURL];
    if(![data isKindOfClass:NSDictionary.class] || ![data[@"version"] isKindOfClass:NSNumber.class] || [data[@"version"] intValue]!=1) return;
    for(NSString *key in @[@"board",@"target",@"cardSize",@"stock"]) if(![data[key] isKindOfClass:NSString.class]) return;
    CGRect board=CGRectFromString(data[@"board"]),target=CGRectFromString(data[@"target"]);
    CGSize size=CGSizeFromString(data[@"cardSize"]); CGPoint stock=CGPointFromString(data[@"stock"]);
    if(!LCTPValidRect(board) || !LCTPValidRect(target) || !CGRectIsEmpty(CGRectIntersection(board,target)) ||
       !isfinite(size.width+size.height+stock.x+stock.y) || size.width<=.02 || size.width>=.3 || size.height<=.02 || size.height>=.25 ||
       stock.x<=0 || stock.x>=target.origin.x || stock.y<=CGRectGetMaxY(board)+.02 || stock.y>=1 ||
       fabs(stock.y-CGRectGetMidY(target))>=target.size.height*.8) return;
    self.cardBoardArea=board; self.targetCardArea=target; self.cardSize=size; self.stockPoint=stock;
    if([data[@"autoDraw"] isKindOfClass:NSNumber.class]) self.automaticDraw=[data[@"autoDraw"] boolValue];
    self.calibrated=YES;
}
- (void)readCardsInFrame:(XGSnapshot *)frame completion:(void (^)(TPScan *scan,NSError *error))completion {
    if(!frame) {
        completion(nil,[NSError errorWithDomain:@"TriPeaks" code:1 userInfo:@{NSLocalizedDescriptionKey:self.captureError ?: @"Chưa nhận được ảnh game."}]); return;
    }
    if(![self frameMatchesWindow:frame]) {
        completion(nil,[NSError errorWithDomain:@"TriPeaks" code:1 userInfo:@{NSLocalizedDescriptionKey:@"Ảnh chưa khớp kích thước cửa sổ game. Chờ giao diện ổn định rồi thử lại."}]); return;
    }
    NSUInteger requestGeneration=self.generation;
    dispatch_async(self.imageProcessingQueue,^{
        NSError *error=nil;
        TPLayout detected={0}; TPScan *scan=nil;
        CGRect board=CGRectZero,target=CGRectZero,stock=CGRectZero; CGSize size=CGSizeZero; CGPoint stockPoint=CGPointZero;
        if(TPDetectLayout(frame.pixels.bytes,(int)frame.width,(int)frame.height,&detected)) {
            board=CGRectMake(detected.board.x,detected.board.y,detected.board.width,detected.board.height);
            target=CGRectIntersection(CGRectMake(0,0,1,1),CGRectInset(CGRectMake(detected.target.x,detected.target.y,detected.target.width,detected.target.height),-.01,-.008));
            stock=CGRectMake(detected.stock.x,detected.stock.y,detected.stock.width,detected.stock.height);
            size=CGSizeMake(detected.cardWidth,detected.cardHeight);
            stockPoint=CGPointMake(MAX(CGRectGetMinX(stock),CGRectGetMaxX(stock)-size.width*.45),CGRectGetMidY(stock));
            scan=[LCTriPeaksRecognizer scanImage:frame.image.CGImage pixels:frame.pixels width:frame.width height:frame.height
                boardArea:board targetArea:target cardSize:size error:&error];
        } else error=[NSError errorWithDomain:@"TriPeaks" code:1 userInfo:@{NSLocalizedDescriptionKey:@"Chưa thấy bàn bài và lá mục tiêu. Mở ván bài, đóng hướng dẫn rồi thử lại."}];
        dispatch_async(dispatch_get_main_queue(),^{
            if(requestGeneration!=self.generation) return;
            if(!self.cardMode || self.overlay.hidden) { completion(nil,nil); return; }
            self.cardBoardArea=board; self.targetCardArea=target; self.stockArea=stock;
            self.stockPoint=stockPoint; self.cardSize=size; self.calibrated=scan!=nil;
            self.cardScan=scan; [self renderCardFrames];
            completion(scan,error);
        });
    });
}
- (void)cardPreview {
    if(self.running || self.busy) return;
    self.busy=YES; NSUInteger generation=self.generation;
    [self snapshot:^(XGSnapshot *frame) {
        if(generation!=self.generation) return;
        [self readCardsInFrame:frame completion:^(TPScan *scan,NSError *error) {
            if(generation!=self.generation) return;
            self.busy=NO;
            if(!scan) { self.status.text=error.localizedDescription; return; }
            self.cardScan=scan;
            UIGraphicsImageRenderer *renderer=[[UIGraphicsImageRenderer alloc] initWithSize:frame.image.size];
            UIImage *preview=[renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
                [frame.image drawAtPoint:CGPointZero]; CGContextRef cg=context.CGContext;
                CGContextSetLineWidth(cg,MAX(1,frame.image.size.width/300));
                CGFloat w=frame.image.size.width,h=frame.image.size.height;
                CGContextSetStrokeColorWithColor(cg,UIColor.systemYellowColor.CGColor);
                CGRect target=self.targetCardArea;
                CGContextStrokeRect(cg,CGRectMake(target.origin.x*w,target.origin.y*h,target.size.width*w,target.size.height*h));
                for(TPOpenCard *card in scan.cards) {
                    CGRect rect=CGRectMake(card.rect.origin.x*w,card.rect.origin.y*h,card.rect.size.width*w,card.rect.size.height*h);
                    BOOL legal=TPCanJoin(scan.targetRank,card.rank);
                    CGContextSetStrokeColorWithColor(cg,(legal ? UIColor.systemGreenColor : UIColor.systemOrangeColor).CGColor);
                    CGContextStrokeRect(cg,rect);
                    [LCTPRankName(card.rank) drawAtPoint:CGPointMake(CGRectGetMidX(rect),CGRectGetMidY(rect)) withAttributes:@{
                        NSFontAttributeName:[UIFont boldSystemFontOfSize:MAX(16,w/28)],NSForegroundColorAttributeName:UIColor.blackColor,NSBackgroundColorAttributeName:UIColor.whiteColor}];
                }
            }];
            [self showPreview:preview instructions:[NSString stringWithFormat:@"Mục tiêu %@ · Đọc được %lu lá mở. Xanh = nối được, cam = chưa nối được. Nếu đọc sai hoặc thiếu lá, đóng và căn lại vùng.",LCTPRankName(scan.targetRank),(unsigned long)scan.cards.count]];
        }];
    }];
}
- (void)currentCardScan:(NSUInteger)generation completion:(void (^)(TPScan *scan,XGSnapshot *frame,NSError *error))completion {
    [self snapshot:^(XGSnapshot *frame) {
        if(![self canRun:generation]) return;
        TPRect next={0};
        TPDialogKind dialog=frame ? TPDetectDialog(frame.pixels.bytes,(int)frame.width,(int)frame.height,&next) : TP_DIALOG_NONE;
        if(dialog!=TP_DIALOG_NONE) {
            [self beginCardDialog:dialog generation:generation]; return;
        }
        [self readCardsInFrame:frame completion:^(TPScan *scan,NSError *error) {
            if([self canRun:generation]) completion(scan,frame,error);
        }];
    }];
}
- (void)beginCardDialog:(TPDialogKind)dialog generation:(NSUInteger)generation {
    if(![self canRun:generation] || self.advancingCardLevel) return;
    self.advancingCardLevel=YES;
    // Invalidate old solver/verification callbacks without stopping auto.
    NSUInteger transition=++self.generation;
    TPDialogTapReset(&_cardDialogTap);self.cardDialogFrame=nil;
    self.cardScan=nil; [self renderCardFrames];
    self.status.text=dialog==TP_DIALOG_WIN ? @"Đã thắng · Đang xác nhận nút Ải sau…" :
        dialog==TP_DIALOG_GIVE_UP ? @"Đã thua · Đang xác nhận nút Từ bỏ…" : @"Đã thua · Đang xác nhận Bắt đầu lại…";
    [self confirmCardDialog:dialog generation:transition attempts:60];
}
- (BOOL)cardDialogReadyInFrame:(XGSnapshot *)frame button:(TPRect)button {
    XGSnapshot *previous=self.cardDialogFrame;
    BOOL unchanged=previous && previous.width==frame.width && previous.height==frame.height &&
        !TPRegionChanged(previous.pixels.bytes,frame.pixels.bytes,(int)frame.width,(int)frame.height,button);
    self.cardDialogFrame=frame;
    return TPDialogTapReady(&_cardDialogTap,frame.timestamp,true,unchanged);
}
- (void)tapCardDialog:(TPDialogKind)dialog frame:(XGSnapshot *)frame button:(TPRect)button generation:(NSUInteger)generation {
    if(![self canRun:generation]) return;
    CGSize size=self.gameWindow.bounds.size;XGRect viewport=LCAutomationViewport(size,self.cardMode);
    CGPoint point=CGPointMake(self.gameWindow.bounds.origin.x+(viewport.x+(button.x+button.width/2)*viewport.width)*size.width,
        self.gameWindow.bounds.origin.y+(viewport.y+(button.y+button.height/2)*viewport.height)*size.height);
    TPDialogTapRecord(&_cardDialogTap,frame.timestamp);self.cardDialogFrame=nil;
    self.status.text=dialog==TP_DIALOG_WIN ? @"Đang mở ải sau…" :
        dialog==TP_DIALOG_GIVE_UP ? @"Đang từ bỏ · Chờ màn LOSE…" : @"Đang bắt đầu lại…";
    [LCAutoClicker.shared tapInWindow:self.gameWindow point:point shouldCancel:^BOOL { return ![self canRun:generation]; }
        completion:^(NSError *error) {
            if(![self canRun:generation]) return;
            if(error) { [self finishCardAuto:error.localizedDescription]; return; }
            [self waitForCardDialogResult:dialog generation:generation attempts:60];
        }];
}
- (void)confirmCardDialog:(TPDialogKind)dialog generation:(NSUInteger)transition attempts:(int)attempts {
    if(![self canRun:transition]) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,300*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        if(![self canRun:transition]) return;
        [self snapshot:^(XGSnapshot *frame) {
            if(![self canRun:transition]) return;
            TPRect next={0};
            TPDialogKind actual=frame ? TPDetectDialog(frame.pixels.bytes,(int)frame.width,(int)frame.height,&next) : TP_DIALOG_NONE;
            if(actual!=TP_DIALOG_NONE && actual!=dialog) {
                self.advancingCardLevel=NO;
                [self beginCardDialog:actual generation:transition];return;
            }
            if(actual==dialog && [self cardDialogReadyInFrame:frame button:next]) {
                [self tapCardDialog:dialog frame:frame button:next generation:transition];return;
            }
            if(actual!=dialog) {
                TPDialogTapReady(&self->_cardDialogTap,frame ? frame.timestamp : NSProcessInfo.processInfo.systemUptime,false,false);
                self.cardDialogFrame=nil;
            }
            if(attempts>0) {
                self.status.text=@"Đang chờ màn kết quả và nút tiếp tục hiện ổn định…";
                [self confirmCardDialog:dialog generation:transition attempts:attempts-1];return;
            }
            [self finishCardAuto:self.captureError ?: @"Chưa xác nhận được nút tiếp tục sau khi chờ màn kết quả."];
        }];
    });
}
- (void)waitForCardDialogResult:(TPDialogKind)dialog generation:(NSUInteger)generation attempts:(int)attempts {
    if(![self canRun:generation]) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,400*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        if(![self canRun:generation]) return;
        [self snapshot:^(XGSnapshot *frame) {
            if(![self canRun:generation]) return;
            TPLayout layout; TPRect next;
            TPDialogKind actual=frame ? TPDetectDialog(frame.pixels.bytes,(int)frame.width,(int)frame.height,&next) : TP_DIALOG_NONE;
            if(dialog==TP_DIALOG_GIVE_UP && actual==TP_DIALOG_LOSE) {
                TPAutoRetryConfirmClick(&self->_cardRetry);
                self.advancingCardLevel=NO;
                [self beginCardDialog:TP_DIALOG_LOSE generation:generation]; return;
            }
            if(frame && dialog!=TP_DIALOG_GIVE_UP && actual==TP_DIALOG_NONE &&
               TPDetectLayout(frame.pixels.bytes,(int)frame.width,(int)frame.height,&layout)) {
                TPAutoRetryConfirmClick(&self->_cardRetry);
                self.advancingCardLevel=NO; self.cardRecoveryRounds=0; [self nextCardTurn:generation]; return;
            }
            if(actual==dialog) {
                // A tap during the entrance animation may be ignored. Retry
                // only this same enabled, settled dialog, with a cooldown/cap.
                if([self cardDialogReadyInFrame:frame button:next]) {
                    [self tapCardDialog:dialog frame:frame button:next generation:generation];return;
                }
            } else {
                TPDialogTapReady(&self->_cardDialogTap,frame ? frame.timestamp : NSProcessInfo.processInfo.systemUptime,false,false);
                self.cardDialogFrame=nil;
            }
            if(attempts>0) { [self waitForCardDialogResult:dialog generation:generation attempts:attempts-1]; return; }
            [self finishCardAuto:dialog==TP_DIALOG_GIVE_UP ? @"Chưa thấy màn LOSE sau Từ bỏ. Kiểm tra game rồi Bắt đầu auto lại." :
                @"Chưa thấy bàn mới sau khi tiếp tục. Kiểm tra lượt chơi hoặc kết nối rồi Bắt đầu auto lại."];
        }];
    });
}
- (void)nextCardTurn:(NSUInteger)generation {
    if(![self canRun:generation]) return;
    self.status.text=@"Đang đọc bài và tìm chuỗi nối K ↔ A…";
    [self stableCardScan:nil generation:generation attempts:10 completion:^(TPScan *second,XGSnapshot *frame,NSError *error) {
            if(!second) { [self retryCardCheck:error.localizedDescription ?: @"Chưa đọc ổn định bàn bài." generation:generation]; return; }
            // No exposed card is also a valid no-move state. Let the solver
            // request one stock draw, then read the resulting board again.
            TPCard cards[TP_MAX_CARDS]={0};
            for(NSUInteger i=0;i<second.cards.count;i++) cards[i]=(TPCard){second.cards[i].rank,true,second.cards[i].revealScore};
            NSData *input=[NSData dataWithBytes:cards length:sizeof(cards)];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
                TPChoice choice=TPChooseMove(second.targetRank,input.bytes,(int)second.cards.count,100000);
                dispatch_async(dispatch_get_main_queue(),^{
                    if([self canRun:generation]) [self performCardChoice:choice scan:second generation:generation];
                });
            });
    }];
}
- (void)retryCardCheck:(NSString *)reason generation:(NSUInteger)generation {
    if(![self canRun:generation]) return;
    if(self.cardRecoveryRounds>=3) {
        [self finishCardAuto:[NSString stringWithFormat:@"Đã kiểm tra lại nhiều đợt nhưng chưa xác nhận được bàn bài. %@",reason]];
        return;
    }
    self.cardRecoveryRounds++;
    self.status.text=[NSString stringWithFormat:@"Đang kiểm tra lại đợt %lu/3…",(unsigned long)self.cardRecoveryRounds];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC),dispatch_get_main_queue(),^{
        if([self canRun:generation]) [self nextCardTurn:generation];
    });
}
- (void)waitForCardEndDialog:(NSUInteger)generation attempts:(int)attempts {
    if(![self canRun:generation]) return;
    self.status.text=@"Hết bài rút · Đang chờ kết quả ván…";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,400*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        if(![self canRun:generation]) return;
        [self snapshot:^(XGSnapshot *frame) {
            if(![self canRun:generation]) return;
            TPRect button;
            TPDialogKind dialog=frame ? TPDetectDialog(frame.pixels.bytes,(int)frame.width,(int)frame.height,&button) : TP_DIALOG_NONE;
            if(dialog!=TP_DIALOG_NONE) { [self beginCardDialog:dialog generation:generation]; return; }
            if(attempts>0) { [self waitForCardEndDialog:generation attempts:attempts-1]; return; }
            [self finishCardAuto:@"Hết bài rút nhưng chưa thấy màn kết quả. Kiểm tra game rồi Bắt đầu auto lại."];
        }];
    });
}
- (void)stableCardScan:(TPScan *)previous generation:(NSUInteger)generation attempts:(int)attempts
            completion:(void (^)(TPScan *,XGSnapshot *,NSError *))completion {
    if(![self canRun:generation]) return;
    [self currentCardScan:generation completion:^(TPScan *scan,XGSnapshot *frame,NSError *error) {
        if(scan && previous && [LCTriPeaksRecognizer scan:previous matches:scan includingReveals:YES]) { completion(scan,frame,nil); return; }
        if(attempts<=0) { completion(nil,frame,error); return; }
        self.status.text=@"Đang quét lại để xác nhận bàn bài ổn định…";
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,400*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
            [self stableCardScan:scan generation:generation attempts:attempts-1 completion:completion];
        });
    }];
}
- (void)performCardChoice:(TPChoice)choice scan:(TPScan *)expected generation:(NSUInteger)generation {
    [self currentCardScan:generation completion:^(TPScan *fresh,XGSnapshot *frame,NSError *error) {
        if(!fresh || ![LCTriPeaksRecognizer scan:fresh matches:expected includingReveals:YES]) {
            // Never execute a choice against a stale board. Rescan and replan
            // instead of continuing the previously predicted chain.
            [self retryCardCheck:@"Bàn bài thay đổi trong lúc tính nước đi." generation:generation]; return;
        }
        BOOL draw=choice.firstIndex<0;
        CGPoint normalized=self.stockPoint; int wanted=0;
        if(draw) {
            for(TPOpenCard *card in fresh.cards) if(TPCanJoin(fresh.targetRank,card.rank)) {
                [self nextCardTurn:generation]; return;
            }
            if(![self stockTapPointInFrame:frame point:&normalized]) {
                [self waitForCardEndDialog:generation attempts:45]; return;
            }
        }
        if(!draw) {
            if((NSUInteger)choice.firstIndex>=expected.cards.count) { [self stop]; return; }
            TPOpenCard *card=expected.cards[choice.firstIndex];
            if(!TPCanJoin(fresh.targetRank,card.rank)) { [self stop]; return; }
            wanted=card.rank;
            normalized=CGPointMake(CGRectGetMidX(card.rect),CGRectGetMidY(card.rect));
        }
        CGSize size=self.gameWindow.bounds.size; XGRect viewport=LCAutomationViewport(size,self.cardMode);
        CGPoint point=CGPointMake(self.gameWindow.bounds.origin.x+(viewport.x+normalized.x*viewport.width)*size.width,
            self.gameWindow.bounds.origin.y+(viewport.y+normalized.y*viewport.height)*size.height);
        [self minimize];
        CGRect beforeStock=self.stockArea;
        self.status.text=draw ? @"Không có lá nối được · Rút 1 lá rồi tính lại…" : [NSString stringWithFormat:@"%@ → %@ · chuỗi nhìn thấy %d lá",LCTPRankName(fresh.targetRank),LCTPRankName(wanted),choice.chainLength];
        [LCAutoClicker.shared tapInWindow:self.gameWindow point:point shouldCancel:^BOOL { return ![self canRun:generation]; }
            completion:^(NSError *touchError) {
                if(![self canRun:generation]) return;
                if(touchError) { [self finishCardAuto:touchError.localizedDescription]; return; }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,500*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
                    [self verifyCardMoveFrom:fresh frame:frame stock:beforeStock draw:draw observation:nil observedFrame:nil generation:generation attempts:20];
                });
            }];
    }];
}
- (BOOL)stockTapPointInFrame:(XGSnapshot *)frame point:(CGPoint *)point {
    CGRect stock=self.stockArea;
    if(!frame || CGRectIsEmpty(stock) || !CGRectContainsRect(CGRectMake(0,0,1,1),stock)) return NO;
    CGRect search=CGRectIntersection(CGRectMake(0,0,1,1),CGRectInset(stock,-.01,-.008));
    TPRect wild;
    if(TPFindWildTarget(frame.pixels.bytes,(int)frame.width,(int)frame.height,
        (TPRect){search.origin.x,search.origin.y,search.size.width,search.size.height},&wild)) {
        *point=CGPointMake(wild.x+wild.width/2,wild.y+wild.height/2); return YES;
    }
    if(CGRectContainsPoint(stock,self.stockPoint) &&
       [LCTriPeaksRecognizer stockBackVisibleInPixels:frame.pixels width:frame.width height:frame.height point:self.stockPoint]) {
        *point=self.stockPoint; return YES;
    }
    // A logo/highlight may cover the card's center. Find another confirmed
    // purple patch on the rightmost stock card, staying inside the drawn box.
    CGFloat width=MIN(stock.size.width,self.cardSize.width);
    for(int row=0;row<3;row++) for(int col=0;col<5;col++) {
        CGPoint candidate=CGPointMake(CGRectGetMaxX(stock)-width*(.25+col*.1),
            stock.origin.y+stock.size.height*(.35+row*.15));
        if(CGRectContainsPoint(stock,candidate) &&
           [LCTriPeaksRecognizer stockBackVisibleInPixels:frame.pixels width:frame.width height:frame.height point:candidate]) {
            *point=candidate; return YES;
        }
    }
    return NO;
}
- (void)verifyCardMoveFrom:(TPScan *)before frame:(XGSnapshot *)beforeFrame stock:(CGRect)beforeStock
                     draw:(BOOL)draw observation:(TPScan *)observation observedFrame:(XGSnapshot *)observedFrame
               generation:(NSUInteger)generation attempts:(int)attempts {
    if(![self canRun:generation]) return;
    self.status.text=@"Đang chờ bài ổn định để tính nước đi mới…";
    [self currentCardScan:generation completion:^(TPScan *scan,XGSnapshot *frame,NSError *error) {
        BOOL stable=scan && observation && [LCTriPeaksRecognizer scan:observation matches:scan];
        BOOL changed=scan && ![LCTriPeaksRecognizer scan:before matches:scan];
        if(draw && stable && !changed && !CGRectIsEmpty(beforeStock) &&
           beforeFrame.width==frame.width && beforeFrame.height==frame.height &&
           observedFrame.width==frame.width && observedFrame.height==frame.height) {
            TPRect stock={beforeStock.origin.x,beforeStock.origin.y,beforeStock.size.width,beforeStock.size.height};
            // Drawing can produce the same rank. Require a changed stock image
            // that has itself settled, rather than repeatedly tapping a frozen frame.
            changed=TPRegionChanged(beforeFrame.pixels.bytes,frame.pixels.bytes,(int)frame.width,(int)frame.height,stock) &&
                !TPRegionChanged(observedFrame.pixels.bytes,frame.pixels.bytes,(int)frame.width,(int)frame.height,stock);
        }
        if(stable && changed) {
            TPAutoRetryConfirmClick(&self->_cardRetry);
            self.cardRecoveryRounds=0;
            self.cardScan=scan; [self nextCardTurn:generation];
        } else if(attempts>0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,250*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
                [self verifyCardMoveFrom:before frame:beforeFrame stock:beforeStock draw:draw observation:scan observedFrame:frame generation:generation attempts:attempts-1];
            });
        } else {
            [self finishCardAuto:error.localizedDescription ?: @"Chưa xác nhận game đã nhận cú bấm hoặc bàn chưa ổn định. Đã dừng để tránh bấm lặp; kiểm tra game rồi Bắt đầu auto lại."];
        }
    }];
}
@end
