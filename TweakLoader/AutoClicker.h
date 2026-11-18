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

@end
