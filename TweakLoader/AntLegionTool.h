//
//  AntLegionTool.h
//  TweakLoader (iContainer built-in tool)
//
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@interface LCAntLegionTool : NSObject
// Call once from UIKit+GuestHooks constructor when
// guestAppInfo[@"enableAntLegion"] is enabled.
+ (void)startAntLegionTool;
@end
