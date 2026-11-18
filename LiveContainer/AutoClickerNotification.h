#pragma once

#import <Foundation/Foundation.h>

// Each multitask guest runs in its own process; address only the selected window.
static inline NSString *LCAutoClickerToggleNotificationName(int pid) {
    return [NSString stringWithFormat:@"com.livecontainer.autoclicker.toggle.%d", pid];
}
