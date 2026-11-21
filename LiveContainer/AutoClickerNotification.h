#pragma once

#import <Foundation/Foundation.h>

// Each multitask guest runs in its own process; address only the selected window.
static inline NSString *LCAutoClickerToggleNotificationName(int pid) {
    return [NSString stringWithFormat:@"com.livecontainer.autoclicker.toggle.%d", pid];
}

static inline NSString *LCXepGachToggleNotificationName(int pid) {
    return [NSString stringWithFormat:@"com.livecontainer.xepgach.toggle.%d", pid];
}

static inline NSString *LCTriPeaksToggleNotificationName(int pid) {
    return [NSString stringWithFormat:@"com.livecontainer.tripeaks.toggle.%d", pid];
}
