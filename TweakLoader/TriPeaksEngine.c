#include "TriPeaksEngine.h"
#include <string.h>

void TPAutoRetryReset(TPAutoRetryState *state) {
    if(state) *state=(TPAutoRetryState){0};
}
void TPAutoRetryConfirmClick(TPAutoRetryState *state) {
    if(state) state->confirmedClick=true;
}
bool TPAutoRetryBegin(TPAutoRetryState *state) {
    if(!state || (state->retried && !state->confirmedClick)) return false;
    state->retried=true; state->confirmedClick=false;
    return true;
}

void TPDialogTapReset(TPDialogTapState *state) {
    if(state) *state=(TPDialogTapState){0};
}
bool TPDialogTapReady(TPDialogTapState *state,double timestamp,bool visible,bool unchanged) {
    if(!state || !(timestamp>state->lastSampleAt)) return false;
    state->lastSampleAt=timestamp;
    if(!visible) { state->stableSamples=0; return false; }
    if(!state->stableSamples || !unchanged) {
        state->stableSince=timestamp; state->stableSamples=1;
    } else state->stableSamples++;
    return state->taps<3 && state->stableSamples>=3 && timestamp-state->stableSince>=1.5 &&
        (!state->taps || timestamp-state->lastTapAt>=3);
}
void TPDialogTapRecord(TPDialogTapState *state,double timestamp) {
    if(!state) return;
    state->taps++;state->lastTapAt=timestamp;state->stableSamples=0;
}

void TPWindowRecoveryBegin(TPWindowRecoveryState *state) {
    if(state) *state=(TPWindowRecoveryState){.armed=true};
}
void TPWindowRecoveryCancel(TPWindowRecoveryState *state) {
    if(state) *state=(TPWindowRecoveryState){0};
}
TPWindowRecoveryResult TPWindowRecoveryObserve(TPWindowRecoveryState *state,double width,double height,
    bool visible,bool foreground,bool hostPiP) {
    if(!state || !state->armed) return TP_WINDOW_STOP;
    if(!foreground && !hostPiP) { TPWindowRecoveryCancel(state);return TP_WINDOW_STOP; }
    if(!visible || !(width>0 && height>0)) { state->stableSamples=0;return TP_WINDOW_WAIT; }
    if(width!=state->width || height!=state->height || !state->stableSamples) {
        state->width=width;state->height=height;state->stableSamples=1;
    } else state->stableSamples++;
    if(state->stableSamples<7) return TP_WINDOW_WAIT;
    state->armed=false;return TP_WINDOW_READY;
}

bool TPCanJoin(int target, int rank) {
    if(target==TP_RANK_WILD) return rank>=1 && rank<=13;
    if(target<1 || target>13 || rank<1 || rank>13) return false;
    int delta=target>rank ? target-rank : rank-target;
    return delta==1 || delta==12;
}
typedef struct {
    const TPCard *cards;
    int count;
    unsigned limit;
    TPChoice result;
    int bestReveal;
} TPSearch;
static void visit(TPSearch *s,int target,uint64_t used,int first,int length,int reveal) {
    if(s->result.nodes>=s->limit) { s->result.limited=true; return; }
    s->result.nodes++;
    if(length>s->result.chainLength || (length==s->result.chainLength && reveal>s->bestReveal)) {
        s->result.firstIndex=first; s->result.chainLength=length; s->bestReveal=reveal;
    }
    // Equal-rank cards with identical reveal scores have equivalent known futures.
    uint16_t seenRanks=0;
    for(int i=0;i<s->count;i++) {
        TPCard card=s->cards[i];
        if((used & (UINT64_C(1)<<i)) || !card.exposed || !TPCanJoin(target,card.rank)) continue;
        uint16_t bit=(uint16_t)(1u<<card.rank);
        if(seenRanks & bit) continue;
        // Choose the equal-rank representative that opens the most known blockers.
        int selected=i;
        for(int j=i+1;j<s->count;j++) if(!(used & (UINT64_C(1)<<j)) && s->cards[j].exposed &&
            s->cards[j].rank==card.rank && s->cards[j].revealScore>s->cards[selected].revealScore) selected=j;
        seenRanks|=bit;
        visit(s,card.rank,used | (UINT64_C(1)<<selected),first<0 ? selected : first,length+1,
              reveal+s->cards[selected].revealScore);
        if(s->result.nodes>=s->limit) { s->result.limited=true; return; }
    }
}
TPChoice TPChooseMove(int target,const TPCard *cards,int count,unsigned nodeLimit) {
    TPSearch s={0}; s.result.firstIndex=-1;
    if(!cards || count<1 || count>TP_MAX_CARDS || target<1 || target>TP_RANK_WILD) return s.result;
    s.cards=cards; s.count=count; s.limit=nodeLimit ? nodeLimit : 100000;
    visit(&s,target,0,-1,0,0);
    return s.result;
}
