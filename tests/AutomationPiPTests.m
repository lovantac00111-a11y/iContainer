#import <Foundation/Foundation.h>
#import "../LiveContainer/AutoClickerNotification.h"
#include <assert.h>
#include <stdio.h>

int main(void) {
    @autoreleasepool {
        int sender=-1;
        NSString *name=LCAutomationHostPiPNotificationName(getpid());
        assert(![name isEqualToString:LCAutomationHostPiPNotificationName(getpid()+1)]);
        assert(notify_register_check(name.UTF8String,&sender)==NOTIFY_STATUS_OK);
        assert(notify_set_state(sender,0)==NOTIFY_STATUS_OK);
        assert(!LCAutomationHostPiPIsActive());
        // The guest reads the state synchronously, even before its queued
        // notification callback runs during a background/foreground transition.
        assert(notify_set_state(sender,1)==NOTIFY_STATUS_OK);
        assert(LCAutomationHostPiPIsActive());
        assert(notify_post(name.UTF8String)==NOTIFY_STATUS_OK);
        assert(LCAutomationHostPiPIsActive());
        assert(notify_set_state(sender,0)==NOTIFY_STATUS_OK);
        assert(!LCAutomationHostPiPIsActive());
        assert(notify_cancel(sender)==NOTIFY_STATUS_OK);
        puts("PASS: per-guest host PiP state, immediate background check, and release");
    }
    return 0;
}
