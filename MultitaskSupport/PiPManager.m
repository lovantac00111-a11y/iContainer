//
//  PiPManager.m
//  LiveContainer
//
//  Created by s s on 2025/6/3.
//
#import "PiPManager.h"
#import "AppSceneViewController.h"
#import "DecoratedAppSceneViewController.h"
#import "../LiveContainer/utils.h"
#import "LiveContainerSwiftUI-Swift.h"
#import <math.h>

API_AVAILABLE(ios(16.0))
@interface PiPManager()
@property(nonatomic, strong) UIView *pipVideoCallContentView;
@property(nonatomic, strong) AVPictureInPictureVideoCallViewController *pipVideoCallViewController;
@property(nonatomic, strong) AVPictureInPictureController *pipController;
@property(nonatomic) AppSceneViewController* displayingVC;
@property(nonatomic) BOOL startingPiP;
@property(nonatomic) NSUInteger startGeneration;
@property(nonatomic) BOOL movedContent;
@property(nonatomic, weak) CALayer *observedPiPLayer;
@end


@implementation PiPManager
API_AVAILABLE(ios(16.0))
static PiPManager* sharedInstance = nil;

+ (instancetype)shared {
    if(!sharedInstance)
        sharedInstance = [[self alloc] init];
    return sharedInstance;
}

- (DecoratedAppSceneViewController *)displayingDecoratedVC {
    return (id)self.displayingVC.delegate;
}

- (BOOL)isPiP {
    return self.pipController.isPictureInPictureActive;
}

- (BOOL)isPiPBusy {
    return self.startingPiP || self.pipController.isPictureInPictureActive || self.movedContent;
}

- (BOOL)isPiPWithVC:(AppSceneViewController*)vc {
    return self.pipController.isPictureInPictureActive && self.displayingVC == vc;
}

- (BOOL)isPiPWithDecoratedVC:(UIViewController*)vc {
    return self.pipController.isPictureInPictureActive && self.displayingDecoratedVC == vc;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSError* error = nil;
        [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:&error];
        [[AVAudioSession sharedInstance] setActive:YES withOptions:1 error:&error];
    }
    return self;
}

- (void)dealloc {
    [self stopObservingPiPLayerBounds];
}

- (void)startObservingPiPLayerBounds:(CALayer *)layer {
    if (!layer || self.observedPiPLayer == layer) return;
    [self stopObservingPiPLayerBounds];
    [layer addObserver:self forKeyPath:@"bounds" options:NSKeyValueObservingOptionNew context:NULL];
    self.observedPiPLayer = layer;
}

- (void)stopObservingPiPLayerBounds {
    CALayer *layer = self.observedPiPLayer;
    if (!layer) return;
    [layer removeObserver:self forKeyPath:@"bounds"];
    self.observedPiPLayer = nil;
}

- (void)startPiPWithVC:(AppSceneViewController*)vc {
    NSAssert(NSThread.isMainThread, @"PiP must start on the main thread");
    if (self.startingPiP || ![LCHostPiPManager.shared prepareForGuestPiP]) {
        NSLog(@"[PiP] Không mở PiP đa nhiệm khi PiP iContainer đang mở hoặc đang khởi động.");
        return;
    }
    BOOL wasActive = self.pipController.isPictureInPictureActive;
    self.pipController.canStartPictureInPictureAutomaticallyFromInline = NO;
    self.pipController.delegate = nil;
    [self.pipController stopPictureInPicture];
    if(self.displayingVC) {
        [self.displayingDecoratedVC unminimizeWindowPiP];
        [self pictureInPictureControllerDidStopPictureInPicture:self.pipController];
    }
    self.pipController = nil;
    self.startingPiP = YES;
    NSUInteger generation = ++self.startGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wasActive * 0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!self.startingPiP || self.startGeneration != generation) { return; }
        self.displayingVC = vc;
        self.pipVideoCallViewController = [AVPictureInPictureVideoCallViewController new];
        self.pipVideoCallViewController.preferredContentSize = vc.view.bounds.size;
        if(vc.usesHostingControllerAPI) {
            self.pipVideoCallContentView = [[UIView alloc] initWithFrame:self.pipVideoCallViewController.view.bounds];
            //self.pipVideoCallContentView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            self.pipVideoCallContentView.layer.anchorPoint = CGPointMake(0, 0);
            self.pipVideoCallContentView.layer.position = CGPointMake(0, 0);
            [self.pipVideoCallViewController.view addSubview:self.pipVideoCallContentView];
        } else {
            self.pipVideoCallContentView = vc.contentView;
        }
        AVPictureInPictureControllerContentSource* contentSource =  [[AVPictureInPictureControllerContentSource alloc] initWithActiveVideoCallSourceView:vc.view contentViewController:self.pipVideoCallViewController];
        self.pipController = [[AVPictureInPictureController alloc] initWithContentSource:contentSource];
        self.pipController.canStartPictureInPictureAutomaticallyFromInline = YES;
        self.pipController.delegate = self;
        [self.pipController setValue:@1 forKey:@"controlsStyle"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!self.startingPiP || self.startGeneration != generation) { return; }
            [self.pipController startPictureInPicture];
        });
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self.startGeneration == generation && self.startingPiP) { [self stopPiP]; }
    });
}

- (void)stopPiP {
    ++self.startGeneration;
    self.startingPiP = NO;
    self.pipController.canStartPictureInPictureAutomaticallyFromInline = NO;
    if (!self.pipController.isPictureInPictureActive) {
        // Cancel any delayed start and release ownership even if AVKit never replied.
        self.pipController.delegate = nil;
        [self.pipController stopPictureInPicture];
        [self pictureInPictureControllerDidStopPictureInPicture:self.pipController];
        return;
    }
    [self.pipController stopPictureInPicture];
}

// PIP delegate
- (void)pictureInPictureControllerWillStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    if (pictureInPictureController != self.pipController) { return; }
    if (![LCHostPiPManager.shared prepareForGuestPiP]) {
        [self stopPiP];
        return;
    }
    self.startingPiP = YES;
    self.movedContent = YES;
    [self.displayingDecoratedVC minimizeWindowPiP];
    if(self.displayingVC.usesHostingControllerAPI) {
        self.pipVideoCallContentView.frame = CGRectMake(0, 0, self.displayingVC.view.bounds.size.width, self.displayingVC.view.bounds.size.height);
        self.pipVideoCallViewController.additionalSafeAreaInsets = self.displayingVC.view.safeAreaInsets;
        [self.pipVideoCallContentView addSubview:self.displayingVC.contentView];
    } else {
        self.displayingVC.contentView.frame = CGRectMake(0, 0, self.displayingVC.view.bounds.size.width, self.displayingVC.view.bounds.size.height);
    }
    [self.pipVideoCallViewController.view addSubview:self.pipVideoCallContentView];
    [self startObservingPiPLayerBounds:self.pipVideoCallViewController.view.layer];
    self.pipVideoCallViewController.preferredContentSize = self.displayingVC.view.bounds.size;
    [self.displayingVC setBackgroundNotificationEnabled:false];
    self.displayingVC.shouldIgnoreSceneUpdates = YES;
}



- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    if (pictureInPictureController != self.pipController) { return; }
    self.startingPiP = NO;
}

- (void)pictureInPictureControllerWillStopPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    if (pictureInPictureController != self.pipController) { return; }
    self.displayingVC.shouldIgnoreSceneUpdates = NO;
    [self.displayingDecoratedVC unminimizeWindowPiP];
}

- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    if (pictureInPictureController != self.pipController) { return; }
    self.startingPiP = NO;
    ++self.startGeneration;
    self.pipController.canStartPictureInPictureAutomaticallyFromInline = NO;
    if (self.movedContent) {
        [self stopObservingPiPLayerBounds];
        self.movedContent = NO;
        self.displayingVC.shouldIgnoreSceneUpdates = NO;
        [self.displayingDecoratedVC unminimizeWindowPiP];
        [self.displayingVC.view insertSubview:self.displayingVC.contentView atIndex:0];
        [self.displayingVC setBackgroundNotificationEnabled:true];
        // resize if needed (eg orientation differs)
        [self.displayingDecoratedVC updateVerticalConstraints];
        self.pipVideoCallContentView.transform = CGAffineTransformIdentity;
    }
    if([NSUserDefaults.lcSharedDefaults boolForKey:@"LCAutoEndPiP"]) {
        self.pipController = nil;
        self.pipVideoCallViewController = nil;
    }
    // FIXME: HostingController path causes a tiny flicker during transition to and from PiP.
    UIWindow *window = self.displayingVC.view.window;
    if (window) [MultitaskDockManager restoreAfterPiPInWindow:window];
    [LCHostPiPManager.shared guestPiPDidStop];
}

- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController failedToStartPictureInPictureWithError:(NSError *)error {
    if (pictureInPictureController != self.pipController) { return; }
    NSLog(@"%@", error.description);
    [self.displayingDecoratedVC unminimizeWindowPiP];
    [self pictureInPictureControllerDidStopPictureInPicture:pictureInPictureController];
}

- (void)observeValueForKeyPath:(NSString*)keyPath ofObject:(NSObject*)object change:(NSDictionary<NSString *,id> *) change context:(void *) context {
    if (![keyPath isEqualToString:@"bounds"]) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    CGRect rect = [change[NSKeyValueChangeNewKey] CGRectValue];
    CGSize contentSize = self.displayingVC.contentView.bounds.size;
    CGFloat scale = self.displayingVC.usesHostingControllerAPI ? self.displayingVC.scaleRatio : 1.0;
    if (contentSize.width <= 0 || contentSize.height <= 0 || scale <= 0 ||
        !isfinite(rect.size.width) || !isfinite(rect.size.height)) {
        return;
    }
    CGAffineTransform transform1 = CGAffineTransformScale(
        CGAffineTransformIdentity,
        rect.size.width / contentSize.width / scale,
        rect.size.height / contentSize.height / scale
    );
    self.pipVideoCallContentView.transform = transform1;
}

@end
