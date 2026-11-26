#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface LCMacroEngine : NSObject

+ (instancetype)shared;
- (void)show;
- (void)hide;
- (void)toggle;
- (BOOL)isVisible;
- (BOOL)isRunning;

@end

NS_ASSUME_NONNULL_END
