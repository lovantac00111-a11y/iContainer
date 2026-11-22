#include "../TweakLoader/TriPeaksEngine.h"
#include <assert.h>
#include <stdlib.h>
#include <stdio.h>

static int oracle(int target,const TPCard *cards,int count,unsigned used) {
    int best=0;
    for(int i=0;i<count;i++) if(!(used & (1u<<i)) && cards[i].exposed) {
        int rank=cards[i].rank;
        // Independent modular-rank rule, including A/K wrap.
        if(rank<1 || rank>13 || (target!=TP_RANK_WILD && (rank-target+13)%13!=1 && (target-rank+13)%13!=1)) continue;
        int length=1+oracle(rank,cards,count,used | (1u<<i));
        if(length>best) best=length;
    }
    return best;
}
int main(void) {
    TPWindowRecoveryState window;
    TPWindowRecoveryBegin(&window);
    // Starting host PiP: no foreground scene yet, but PiP owns the guest.
    for(int i=0;i<3;i++) assert(TPWindowRecoveryObserve(&window,300,650,true,false,true)==TP_WINDOW_WAIT);
    // Returning to the app clears PiP before the final guest resize arrives.
    assert(TPWindowRecoveryObserve(&window,390,844,true,true,false)==TP_WINDOW_WAIT);
    for(int i=0;i<5;i++) assert(TPWindowRecoveryObserve(&window,390,844,true,true,false)==TP_WINDOW_WAIT);
    assert(TPWindowRecoveryObserve(&window,390,844,true,true,false)==TP_WINDOW_READY);
    assert(TPWindowRecoveryObserve(&window,390,844,true,true,false)==TP_WINDOW_STOP); // resume only once
    TPWindowRecoveryBegin(&window);
    for(int i=0;i<6;i++) assert(TPWindowRecoveryObserve(&window,390,844,true,true,false)==TP_WINDOW_WAIT);
    assert(TPWindowRecoveryObserve(&window,390,844,false,true,false)==TP_WINDOW_WAIT); // replaced/hidden window resets stability
    for(int i=0;i<6;i++) assert(TPWindowRecoveryObserve(&window,390,844,true,true,false)==TP_WINDOW_WAIT);
    assert(TPWindowRecoveryObserve(&window,390,844,true,true,false)==TP_WINDOW_READY);
    TPWindowRecoveryBegin(&window);
    assert(TPWindowRecoveryObserve(&window,0,0,true,true,false)==TP_WINDOW_WAIT);
    TPWindowRecoveryCancel(&window); // explicit Stop cancels any pending resume
    assert(TPWindowRecoveryObserve(&window,390,844,true,true,true)==TP_WINDOW_STOP);
    TPWindowRecoveryBegin(&window);
    assert(TPWindowRecoveryObserve(&window,390,844,true,false,false)==TP_WINDOW_STOP); // ordinary background
    assert(TPWindowRecoveryObserve(&window,390,844,true,true,false)==TP_WINDOW_STOP); // no automatic restart later
    assert(TPWindowRecoveryObserve(NULL,390,844,true,true,true)==TP_WINDOW_STOP);
    puts("PASS: PiP entry/exit recovery, foreground without PiP flag, hidden-window settling and explicit cancellation");
    TPDialogTapState dialog;
    TPDialogTapReset(&dialog);
    assert(!TPDialogTapReady(&dialog,1,true,false));
    assert(!TPDialogTapReady(&dialog,1.3,true,true));
    assert(!TPDialogTapReady(&dialog,1.6,true,true)); // 300 ms confirmation is too early
    assert(!TPDialogTapReady(&dialog,2,true,false)); // animation resets settling time
    assert(!TPDialogTapReady(&dialog,2.5,true,true));
    assert(!TPDialogTapReady(&dialog,3,true,true));
    assert(TPDialogTapReady(&dialog,3.5,true,true));
    TPDialogTapRecord(&dialog,3.5);
    assert(!TPDialogTapReady(&dialog,3.5,true,true)); // stale capture cannot confirm a tap
    assert(!TPDialogTapReady(&dialog,4,true,true));
    assert(!TPDialogTapReady(&dialog,5.5,true,true));
    assert(TPDialogTapReady(&dialog,6.5,true,true)); // ignored tap: same dialog is still settled
    TPDialogTapRecord(&dialog,6.5);
    assert(!TPDialogTapReady(&dialog,7,false,false)); // loading/purchase UI cannot be tapped
    assert(!TPDialogTapReady(&dialog,8,true,true));
    assert(!TPDialogTapReady(&dialog,9,true,true));
    assert(TPDialogTapReady(&dialog,9.5,true,true));
    TPDialogTapRecord(&dialog,9.5);
    for(int i=10;i<30;i++) assert(!TPDialogTapReady(&dialog,i,true,true)); // bounded retries
    TPDialogTapReset(&dialog);
    assert(!TPDialogTapReady(&dialog,30,true,false));
    assert(!TPDialogTapReady(&dialog,31,true,true));
    assert(TPDialogTapReady(&dialog,31.5,true,true)); // next dialog has its own gate
    assert(!TPDialogTapReady(NULL,40,true,true));
    puts("PASS: result animation settling, stale captures, bounded tap retries and new-dialog reset");
    TPAutoRetryState retry;
    TPAutoRetryReset(&retry);
    assert(TPAutoRetryBegin(&retry));
    assert(!TPAutoRetryBegin(&retry)); // second stop with no confirmed click is final
    TPAutoRetryConfirmClick(&retry);
    assert(TPAutoRetryBegin(&retry)); // actual progress permits a retry after a later stall
    assert(!TPAutoRetryBegin(&retry));
    TPAutoRetryReset(&retry); // user starts a new session
    assert(TPAutoRetryBegin(&retry));
    assert(!TPAutoRetryBegin(NULL));
    assert(TPCanJoin(13,1) && TPCanJoin(1,13));
    assert(TPCanJoin(1,2) && TPCanJoin(12,13));
    assert(!TPCanJoin(1,1) && !TPCanJoin(0,1) && !TPCanJoin(13,14));
    assert(!TPCanJoin(4,6));
    for(int rank=1;rank<=13;rank++) assert(TPCanJoin(TP_RANK_WILD,rank));
    assert(!TPCanJoin(TP_RANK_WILD,0) && !TPCanJoin(TP_RANK_WILD,TP_RANK_WILD));
    TPCard wildStart[]={{7,true,0},{9,true,0},{10,true,0},{11,true,0},{0,true,0}};
    TPChoice wildMove=TPChooseMove(TP_RANK_WILD,wildStart,5,10000);
    assert(wildMove.firstIndex==1 && wildMove.chainLength==3);
    TPCard example[]={{1,true,0}};
    TPChoice move=TPChooseMove(13,example,1,1000);
    assert(move.firstIndex==0 && move.chainLength==1);
    TPCard branch[]={{1,true,0},{12,true,0},{11,true,0},{10,true,0}};
    move=TPChooseMove(13,branch,4,1000);
    assert(move.firstIndex==1 && move.chainLength==3);
    TPCard hidden[]={{12,false,0},{1,true,0},{2,false,0},{0,true,0}};
    move=TPChooseMove(13,hidden,4,1000);
    assert(move.firstIndex==1 && move.chainLength==1);
    TPCard equivalent[]={{1,true,0},{1,true,2}};
    assert(TPChooseMove(13,equivalent,2,1000).firstIndex==1);
    TPCard revealAces[]={{1,true,0},{1,true,2},{2,true,0},{3,true,0}};
    move=TPChooseMove(13,revealAces,4,1000);
    assert(move.firstIndex==1 && move.chainLength==3); // same A: prefer the one that frees two cards
    revealAces[0].revealScore=3;
    assert(TPChooseMove(13,revealAces,4,1000).firstIndex==0); // independent of scan/index order
    assert(TPChooseMove(6,example,1,1000).firstIndex==-1);
    assert(TPChooseMove(13,example,1,1).limited);
    assert(TPChooseMove(0,example,1,1000).firstIndex==-1);
    assert(TPChooseMove(1,NULL,1,1000).firstIndex==-1);
    assert(TPChooseMove(1,example,53,1000).firstIndex==-1);
    // No move requests a stock draw; reevaluate immediately with the drawn rank.
    TPCard noJoin[]={{9,true,0},{3,true,0},{8,true,0}};
    assert(TPChooseMove(5,noJoin,3,1000).firstIndex==-1);
    assert(TPChooseMove(5,noJoin,0,1000).firstIndex==-1);
    move=TPChooseMove(9,noJoin,3,1000);
    assert(move.firstIndex==2 && noJoin[move.firstIndex].rank==8);
    // Exhaustive independent oracle on randomized small visible/hidden boards.
    srand(1901);
    for(int trial=0;trial<500;trial++) {
        TPCard cards[9]; int target=1+rand()%14, count=1+rand()%9;
        for(int i=0;i<count;i++) cards[i]=(TPCard){1+rand()%13,rand()%5!=0,rand()%3};
        move=TPChooseMove(target,cards,count,100000);
        int best=oracle(target,cards,count,0);
        assert(move.chainLength==best);
        if(best) {
            assert(move.firstIndex>=0 && move.firstIndex<count && cards[move.firstIndex].exposed);
            assert(TPCanJoin(target,cards[move.firstIndex].rank));
            assert(1+oracle(cards[move.firstIndex].rank,cards,count,1u<<move.firstIndex)==best);
        } else assert(move.firstIndex==-1);
    }
    puts("PASS: K/A wrap, branching, hidden/unknown ranks, limits, 500 independent oracle comparisons");
    return 0;
}
