//
//  PiPManager.h
//  LiveContainer
//
//  Created by s s on 2025/6/3.
//
#ifndef LC_PIP_MANAGER_H
#define LC_PIP_MANAGER_H

@import Foundation;
@import AVKit;
@import UIKit;
#import "FoundationPrivate.h"
#import "AppSceneViewController.h"

API_AVAILABLE(ios(16.0))
@interface PiPManager : NSObject<AVPictureInPictureControllerDelegate>
@property (class, nonatomic, readonly) PiPManager *shared;
@property (nonatomic, readonly) bool isPiP;
// Includes a pending start, so host PiP cannot race the delayed AVKit request.
@property (nonatomic, readonly) BOOL isPiPBusy;
- (BOOL)isPiPWithVC:(AppSceneViewController*)vc;
- (BOOL)isPiPWithDecoratedVC:(UIViewController*)vc;
- (void)stopPiP;
- (void)startPiPWithVC:(AppSceneViewController*)vc;

@end

#endif /* LC_PIP_MANAGER_H */
