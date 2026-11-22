//
//  VirtualWindowsHostView.m
//  LiveContainer
//
//  Created by Duy Tran on 22/2/26.
//
#import "DecoratedAppSceneViewController.h"
#import "VirtualWindowsHostView.h"

@interface VirtualWindowsHostView ()
@property(nonatomic) BOOL fullscreenContentVisible;
@property(nonatomic) BOOL fullscreenRefreshScheduled;
@end

@implementation VirtualWindowsHostView
- (instancetype)init {
    CGRect frame = ((UIWindowScene *)UIApplication.sharedApplication.connectedScenes.anyObject).keyWindow.bounds;
    self = [super initWithFrame:frame];
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.shouldForwardTapAction = YES;
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    [self refreshFullscreenAppearance];
}
- (void)didAddSubview:(UIView *)subview {
    [super didAddSubview:subview];
    [self refreshFullscreenAppearance];
}
- (void)willRemoveSubview:(UIView *)subview {
    [super willRemoveSubview:subview];
    [self refreshFullscreenAppearance];
}
- (void)bringSubviewToFront:(UIView *)view {
    [super bringSubviewToFront:view];
    [self refreshFullscreenAppearance];
}
- (void)refreshFullscreenAppearance {
    if (self.fullscreenRefreshScheduled) return;
    self.fullscreenRefreshScheduled = YES;
    // Publish after layout/removal has completed, outside SwiftUI's view update.
    dispatch_async(dispatch_get_main_queue(), ^{
        self.fullscreenRefreshScheduled = NO;
        BOOL fullscreen = NO;
        for (UIView *view in self.subviews.reverseObjectEnumerator) {
            if (view.hidden || view.alpha < 0.01) continue;
            UIViewController *controller = (id)view._viewDelegate;
            if (![controller isKindOfClass:DecoratedAppSceneViewController.class]) continue;
            fullscreen = ((DecoratedAppSceneViewController *)controller).isMaximized;
            break;
        }
        if (fullscreen == self.fullscreenContentVisible) return;
        self.fullscreenContentVisible = fullscreen;
        [[NSNotificationCenter defaultCenter] postNotificationName:@"LCMultitaskFullscreenChanged"
            object:self userInfo:@{@"hidden": @(fullscreen)}];
    });
}
- (BOOL)handleStatusBarTapAction:(UIAction *)action {
    if(!self.shouldForwardTapAction) return NO;
    // grab the frontmost app window, if it's visible pass this event to it
    UIView *frontmostView = self.subviews.lastObject;
    if(!frontmostView.hidden) {
        DecoratedAppSceneViewController *decoratedVC = (id)frontmostView._viewDelegate;
        [decoratedVC.appSceneVC handleStatusBarTapAction:action];
    }
    return !frontmostView.hidden;
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView* hitView = [super hitTest:point withEvent:event];
    if(hitView == self) {
        self.shouldForwardTapAction = NO;
        return nil;
    } else {
        self.shouldForwardTapAction = YES;
        return hitView;
    }
}
@end
