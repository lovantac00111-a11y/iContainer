//
//  AutoClicker.h
//  TweakLoader
//
//  Created on 2026/11/17.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@interface LCAutoClicker : NSObject

+ (instancetype)shared;
- (void)showAutoClicker;
- (void)hideAutoClicker;
- (void)toggleAutoClicker;
- (UIWindow *)automationTargetWindow;
- (void)setExternalAutomationActive:(BOOL)active;
- (void)tapInWindow:(UIWindow *)window point:(CGPoint)point shouldCancel:(BOOL (^)(void))shouldCancel
         completion:(void (^)(NSError *error))completion;
- (void)dragInWindow:(UIWindow *)window from:(CGPoint)start to:(CGPoint)end
           duration:(NSTimeInterval)duration shouldCancel:(BOOL (^)(void))shouldCancel
         completion:(void (^)(NSError *error))completion;

@end
