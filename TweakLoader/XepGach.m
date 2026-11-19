#import "XepGach.h"
#import "XepGachEngine.h"
#import "AutoClicker.h"
#import <ReplayKit/ReplayKit.h>
#import <CoreImage/CoreImage.h>
#import <math.h>
#import <string.h>
#import <stdlib.h>

@interface XGOverlayWindow : UIWindow
@end
@implementation XGOverlayWindow
- (BOOL)canBecomeKeyWindow { return NO; }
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

@interface LCXepGach () <UIGestureRecognizerDelegate> {
    XGRect _boardArea;
    XGRect _slotAreas[3];
    XGBoard _board;
    XGPiece _pieces[3];
    double _sourceX[3], _sourceY[3];
    XGPlan _plan;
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
@property(nonatomic) NSUInteger generation,captureGeneration;
@property(nonatomic) NSTimeInterval lastCapture;
@property(nonatomic) double cellWidth,cellHeight,dragOffset;
@property(nonatomic) double calibrationAspect;
@property(nonatomic) CGSize runBounds;
@property(nonatomic,strong) NSURL *configurationURL;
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
        const char *guestHome=getenv("HOME");
        NSString *home=guestHome ? [NSString stringWithUTF8String:guestHome] : NSHomeDirectory();
        NSString *folder=[home stringByAppendingPathComponent:@"Library/Application Support/iContainer"];
        self.configurationURL=[NSURL fileURLWithPath:[folder stringByAppendingPathComponent:@"XepGach.plist"]];
        [self loadConfiguration];
        // Suspension must never leave queued moves armed for a later foreground session.
        [[NSNotificationCenter defaultCenter] addObserverForName:UISceneDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            if(note.object==self.gameWindow.windowScene) [self stopWithMessage:@"Đã dừng khi game xuống nền."];
        }];
    }
    return self;
}
- (void)toggle {
    if(self.overlay && !self.overlay.hidden) { [self close]; return; }
    UIWindow *game=[LCAutoClicker.shared automationTargetWindow];
    if(!game.windowScene) return;
    self.gameWindow=game;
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
    }
    self.overlay.hidden=NO;
    self.panel.hidden=NO; self.bubble.hidden=YES;
    [self layout];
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
        @[[self button:@"Xếp Gạch · Thu gọn" action:@selector(minimize)], [self button:@"Đóng" action:@selector(close)]],
        @[[self button:@"Lấy ảnh game" action:@selector(startCapture)], [self button:@"Căn vùng" action:@selector(calibrate)]],
        @[[self button:@"Quét / Xem" action:@selector(scanPreview)], [self button:@"Độ lệch kéo" action:@selector(editOffset)]],
        @[[self button:@"Chạy" action:@selector(toggleRun)], [self button:@"Dừng" action:@selector(stop)]]
    ];
    for(NSArray *buttons in rows) {
        UIStackView *row=[[UIStackView alloc] initWithArrangedSubviews:buttons];
        row.distribution=UIStackViewDistributionFillEqually; [stack addArrangedSubview:row];
        [row.heightAnchor constraintEqualToConstant:30].active=YES;
    }
    self.startButton=rows[3][0];
    self.status=[UILabel new]; self.status.numberOfLines=3;
    self.status.font=[UIFont systemFontOfSize:11];
    self.status.text=@"Lấy ảnh game → Căn vùng → Quét / Xem, rồi Chạy.";
    [stack addArrangedSubview:self.status];
    self.bubble=[self button:@"▦ Xếp Gạch" action:@selector(expand)];
    self.bubble.backgroundColor=UIColor.secondarySystemBackgroundColor;
    self.bubble.layer.cornerRadius=15; self.bubble.hidden=YES; [root addSubview:self.bubble];
    UIPanGestureRecognizer *pan=[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(movePanel:)];
    [rows[0][0] addGestureRecognizer:pan];
    [self.bubble addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(movePanel:)]];
}
- (void)layout {
    CGRect available=UIEdgeInsetsInsetRect(self.overlay.rootViewController.view.bounds,self.overlay.safeAreaInsets);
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
- (void)minimize { self.panel.hidden=YES; self.bubble.hidden=NO; }
- (void)expand { self.panel.hidden=NO; self.bubble.hidden=YES; }
- (void)stop { [self stopWithMessage:@"Đã dừng."]; }
- (void)stopWithMessage:(NSString *)message {
    self.generation++; self.running=NO; self.busy=NO;
    [self.startButton setTitle:@"Chạy" forState:UIControlStateNormal];
    self.status.text=message;
}
- (void)close {
    [self stop]; [self dismissPreview]; self.overlay.hidden=YES;
    [LCAutoClicker.shared setExternalAutomationActive:NO];
    self.captureGeneration++;
    if(self.capturing) [RPScreenRecorder.sharedRecorder stopCaptureWithHandler:^(NSError *error) {}];
    self.capturing=NO; self.latest=nil;
}
- (void)startCapture {
    if(self.captureStarting || self.running) return;
    if(self.capturing) { self.status.text=@"Đang lấy ảnh game."; return; }
    RPScreenRecorder *recorder=RPScreenRecorder.sharedRecorder;
    if(!recorder.available || recorder.recording) { self.status.text=@"Không thể lấy ảnh: hãy tắt bản ghi màn hình đang chạy."; return; }
    self.captureStarting=YES;
    recorder.microphoneEnabled=NO;
    recorder.cameraEnabled=NO;
    NSUInteger session=++self.captureGeneration;
    __weak typeof(self) weakSelf=self;
    [recorder startCaptureWithHandler:^(CMSampleBufferRef buffer,RPSampleBufferType type,NSError *error) {
        LCXepGach *self=weakSelf; if(!self) return;
        if(error) {
            dispatch_async(dispatch_get_main_queue(),^{
                if(session!=self.captureGeneration) return;
                self.capturing=NO; self.latest=nil; [self stopWithMessage:error.localizedDescription];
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
            // Calibration and scanning always use the same 9:20 logical game area.
            CGRect extent=image.extent;
            XGRect viewport=XGGameViewport(extent.size.width,extent.size.height);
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
            dispatch_async(dispatch_get_main_queue(),^{ if(session==self.captureGeneration) self.latest=frame; });
        }
    } completionHandler:^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(),^{
            LCXepGach *self=weakSelf; if(!self) return;
            self.captureStarting=NO;
            if(session!=self.captureGeneration) {
                if(!error) [recorder stopCaptureWithHandler:^(NSError *stopError) {}];
                return;
            }
            self.capturing=error==nil; self.status.text=error ? error.localizedDescription : @"Đã lấy ảnh. Căn vùng bàn và ba khay gạch.";
        });
    }];
}
- (void)snapshot:(void (^)(XGSnapshot *frame))completion {
    if(!self.capturing || !self.gameWindow) { completion(nil); return; }
    self.panel.hidden=YES; self.bubble.hidden=YES;
    [self waitForSnapshotAfter:NSProcessInfo.processInfo.systemUptime+.15 attempts:15 completion:completion];
}
- (void)waitForSnapshotAfter:(NSTimeInterval)time attempts:(int)attempts completion:(void (^)(XGSnapshot *))completion {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,100*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        if(self.latest.timestamp>=time && self.latest && self.capturing) {
            self.panel.hidden=self.running; self.bubble.hidden=!self.running;
            completion(self.latest);
        } else if(attempts>0 && self.capturing && !self.overlay.hidden) {
            [self waitForSnapshotAfter:time attempts:attempts-1 completion:completion];
        } else {
            self.panel.hidden=NO; self.bubble.hidden=YES; completion(nil);
        }
    });
}
- (BOOL)frameMatchesWindow:(XGSnapshot *)frame {
    CGSize size=self.gameWindow.bounds.size;
    if(!frame || size.width<=0 || size.height<=0) return NO;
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
        if(![self frameMatchesWindow:frame]) { self.status.text=@"Cần ảnh game dọc 9:20. Bấm Lấy ảnh game và thử lại."; return; }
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
    if(!self.calibrated) { self.status.text=@"Căn vùng trước khi chỉnh độ lệch kéo."; return; }
    UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"Độ lệch khi kéo" message:@"Số ô ngón tay nằm dưới ô gạch đang giữ. Nếu thả bị lệch, chỉnh giá trị này rồi thử lại." preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *text) { text.keyboardType=UIKeyboardTypeNumbersAndPunctuation; text.text=[NSString stringWithFormat:@"%.2f",self.dragOffset]; }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Lưu" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSScanner *scanner=[NSScanner scannerWithString:alert.textFields.firstObject.text ?: @""]; double value;
        if([scanner scanDouble:&value] && scanner.isAtEnd && isfinite(value) && fabs(value)<=4) { self.dragOffset=value; [self saveConfiguration]; }
        else self.status.text=@"Nhập số từ -4 đến 4.";
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:nil]];
    [self.overlay.rootViewController presentViewController:alert animated:YES completion:nil];
}
- (void)toggleRun {
    if(self.running) { [self stop]; return; }
    if(self.busy || !self.calibrated || !self.capturing) { self.status.text=@"Lấy ảnh game và Căn vùng trước khi chạy."; return; }
    self.running=YES; self.runBounds=self.gameWindow.bounds.size; self.generation++;
    [LCAutoClicker.shared setExternalAutomationActive:YES];
    [self.startButton setTitle:@"Tạm dừng" forState:UIControlStateNormal];
    [self nextTurn:self.generation];
}
- (BOOL)canRun:(NSUInteger)generation {
    if(!self.running || generation!=self.generation) return NO;
    if(!self.gameWindow || !self.capturing || self.gameWindow.hidden ||
       !CGSizeEqualToSize(self.runBounds,self.gameWindow.bounds.size)) {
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
- (BOOL)saveConfiguration {
    NSMutableArray *areas=[NSMutableArray new];
    for(int i=0;i<4;i++) {
        XGRect a=i==0 ? _boardArea : _slotAreas[i-1];
        [areas addObject:@[@(a.x),@(a.y),@(a.width),@(a.height)]];
    }
    NSDictionary *data=@{@"version":@2,@"areas":areas,@"cellWidth":@(self.cellWidth),@"cellHeight":@(self.cellHeight),@"dragOffset":@(self.dragOffset),@"aspect":@(self.calibrationAspect)};
    NSError *error=nil;
    [NSFileManager.defaultManager createDirectoryAtURL:self.configurationURL.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:&error];
    if(!error && ![data writeToURL:self.configurationURL atomically:YES])
        error=[NSError errorWithDomain:@"XepGach" code:5 userInfo:@{NSLocalizedDescriptionKey:@"Không lưu được cấu hình."}];
    if(error) self.status.text=error.localizedDescription;
    return error==nil;
}
- (void)loadConfiguration {
    self.dragOffset=1;
    NSDictionary *data=[NSDictionary dictionaryWithContentsOfURL:self.configurationURL];
    if(![data isKindOfClass:NSDictionary.class] || ![data[@"version"] isKindOfClass:NSNumber.class] || [data[@"version"] integerValue]!=2) return;
    NSArray *areas=data[@"areas"]; if(![areas isKindOfClass:NSArray.class] || areas.count!=4) return;
    XGRect parsed[4];
    for(int i=0;i<4;i++) {
        NSArray *a=areas[i]; if(![a isKindOfClass:NSArray.class] || a.count!=4) return;
        for(id value in a) if(![value isKindOfClass:NSNumber.class]) return;
        parsed[i]=(XGRect){[a[0] doubleValue],[a[1] doubleValue],[a[2] doubleValue],[a[3] doubleValue]};
        XGRect p=parsed[i];
        if(!isfinite(p.x+p.y+p.width+p.height) || p.x<0 || p.y<0 || p.width<=0 || p.height<=0 || p.x+p.width>1.000001 || p.y+p.height>1.000001) return;
    }
    for(NSString *key in @[@"cellWidth",@"cellHeight",@"dragOffset",@"aspect"])
        if(![data[key] isKindOfClass:NSNumber.class]) return;
    double w=[data[@"cellWidth"] doubleValue],h=[data[@"cellHeight"] doubleValue],offset=[data[@"dragOffset"] doubleValue],aspect=[data[@"aspect"] doubleValue];
    if(!isfinite(w+h+offset+aspect) || w<=0 || h<=0 || w>.2 || h>.2 || fabs(offset)>4 || fabs(aspect-XG_GAME_ASPECT)>.003) return;
    _boardArea=parsed[0]; for(int i=0;i<3;i++) _slotAreas[i]=parsed[i+1];
    self.cellWidth=w; self.cellHeight=h; self.dragOffset=offset; self.calibrationAspect=aspect; self.calibrated=YES;
}
@end
