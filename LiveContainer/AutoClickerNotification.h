#pragma once

#import <Foundation/Foundation.h>
#import <notify.h>
#import <unistd.h>
#import <dispatch/dispatch.h>

// Each multitask guest runs in its own process; address only the selected window.
static inline NSString *LCAutoClickerToggleNotificationName(int pid) {
    return [NSString stringWithFormat:@"com.livecontainer.autoclicker.toggle.%d", pid];
}

static inline NSString *LCMacroEngineToggleNotificationName(int pid) {
    return [NSString stringWithFormat:@"com.livecontainer.macro.toggle.%d", pid];
}

static inline NSString *LCXepGachToggleNotificationName(int pid) {
    return [NSString stringWithFormat:@"com.livecontainer.xepgach.toggle.%d", pid];
}

static inline NSString *LCTriPeaksToggleNotificationName(int pid) {
    return [NSString stringWithFormat:@"com.livecontainer.tripeaks.toggle.%d", pid];
}
static inline NSString *LCSymbolSortToggleNotificationName(int pid) {
    return [NSString stringWithFormat:@"com.livecontainer.symbol-sort.toggle.%d",pid];
}
static inline NSString *LCTripleMatchToggleNotificationName(int pid) {
    return [NSString stringWithFormat:@"com.livecontainer.triple-match.toggle.%d",pid];
}

static inline NSString *LCAutomationHostPiPNotificationName(int pid) {
    return [NSString stringWithFormat:@"com.livecontainer.automation.host-pip.%d",pid];
}
static inline NSString *LCAutomationHostPiPDidChangeNotificationName(void) {
    return @"LCAutomationHostPiPDidChange";
}
static inline BOOL LCAutomationHostPiPIsActive(void) {
    static int token=-1;static dispatch_once_t once;
    dispatch_once(&once,^{
        if(notify_register_check(LCAutomationHostPiPNotificationName(getpid()).UTF8String,&token)!=NOTIFY_STATUS_OK) token=-1;
    });
    uint64_t state=0;
    return token>=0 && notify_get_state(token,&state)==NOTIFY_STATUS_OK && state==1;
}
