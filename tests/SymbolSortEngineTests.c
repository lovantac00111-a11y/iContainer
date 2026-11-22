#include "../TweakLoader/SymbolSortEngine.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

static void testPourLoop(void) {
    // Level 6: only the plus and square groups can move, by one unit each.
    // With every other tube blocked, undoing either pour cannot expose an item.
    SSBoard board={.count=12,.tubes={
        {4,{-1,3,2,1}},{3,{-1,6,5}},{3,{-1,-1,8}},{4,{-1,-1,8,8}},
        {4,{-1,2,6,1}},{3,{-1,-1,2}},{4,{3,2,6,6}},{3,{7,7,7}},
        {4,{-1,10,10,10}},{4,{-1,-1,5,5}},{2,{9,9}},{2,{4,4}}
    }};
    assert(SSAmount(&board,9,1)==1);
    SSBoard original=board;
    SSMemory memory;
    SSMemoryReset(&memory);
    assert(SSMemoryRecord(&memory,&board));
    assert(SSApply(&board,9,1));
    assert(SSMoveObserved(&original,&board,9,1));
    assert(SSAmount(&board,9,1)==0);
    assert(SSMemoryRecord(&memory,&board));

    // The reverse is legal by capacity but returns to a visited board.
    assert(SSAmount(&board,1,9)==1);
    SSBoard back=board;
    assert(SSApply(&back,1,9));
    assert(SSHash(&back)==SSHash(&original));
    assert(!SSMemoryRecord(&memory,&back));

    SSMove move=SSChooseMove(&board,&memory,96);
    assert(move.from==3 && move.to==2);
    assert(SSApply(&board,move.from,move.to));
    assert(SSMemoryRecord(&memory,&board));
    move=SSChooseMove(&board,&memory,96);
    assert(move.from==1 && move.to==9); // new combination, not an immediate reversal
    assert(SSApply(&board,move.from,move.to));
    assert(SSMemoryRecord(&memory,&board));
    assert(SSChooseMove(&board,&memory,96).from==-1); // all reachable boards seen
    puts("PASS: one-slot pours cannot repeat the level 6 loop");
}

int main(void) {
    testPourLoop();
    SSBoard observed={.count=16};
    for(int i=0;i<14;i++) observed.tubes[i]=(SSTube){4,{SS_UNKNOWN,SS_UNKNOWN,SS_UNKNOWN,i+1}};
    assert(SSValidate(&observed));SSBoard original=observed;
    uint32_t seed=12345;
    for(int trial=0;trial<256;trial++) {
        SSBoard sampled;assert(SSSampleFrontier(&observed,&sampled,&seed));
        int counts[17]={0},filled=0;
        for(int i=0;i<14;i++) {
            assert(sampled.tubes[i].cells[0]==SS_UNKNOWN && sampled.tubes[i].cells[1]==SS_UNKNOWN);
            assert(sampled.tubes[i].cells[2]>=1 && sampled.tubes[i].cells[2]<=14);
            assert(sampled.tubes[i].cells[3]==i+1);filled++;
            for(int j=0;j<4;j++) if(sampled.tubes[i].cells[j]>0) counts[sampled.tubes[i].cells[j]]++;
        }
        assert(filled==14 && sampled.tubes[14].size==0 && sampled.tubes[15].size==0);
        for(int s=1;s<=14;s++) assert(counts[s]<=4);
        assert(!memcmp(&original,&observed,sizeof(observed))); // hypotheses never become observations
    }
    SSMemory memory;SSMemoryReset(&memory);SSMove move=SSChooseMove(&observed,&memory,64);
    assert(SSMemoryRecord(&memory,&observed));
    assert(move.from>=0 && move.from<14 && move.to>=14 && move.to<16);
    assert(move.amount==1 && SSAmount(&observed,move.from,move.to)==1);
    SSBoard after=observed;assert(SSApply(&after,move.from,move.to));
    after.tubes[move.from].cells[2]=move.from==0 ? 2:1; // actual game reveals a new symbol
    assert(SSMoveObserved(&observed,&after,move.from,move.to));
    assert(!SSMoveObserved(&observed,&observed,move.from,move.to)); // frozen image is not progress
    assert(SSMemoryRecord(&memory,&after));assert(memory.count==1); // a new symbol resets the search segment
    SSBoard prefix={.count=4,.tubes={{4,{SS_UNKNOWN,SS_UNKNOWN,2,1}},{4,{SS_UNKNOWN,SS_UNKNOWN,2,1}},{0,{0}},{0,{0}}}};
    SSBoard sampled;assert(SSSampleFrontier(&prefix,&sampled,&seed));
    assert(sampled.tubes[0].cells[0]==SS_UNKNOWN && sampled.tubes[0].cells[1]>0 && sampled.tubes[0].cells[2]==2);
    SSBoard grouped={.count=4,.tubes={{4,{2,2,1,1}},{2,{1,1}},{2,{2,2}},{0,{0}}}};
    assert(SSAmount(&grouped,0,1)==2);assert(SSApply(&grouped,0,1));assert(!SSSolved(&grouped));
    assert(SSApply(&grouped,0,2));assert(SSSolved(&grouped));
    assert(SSChooseMove(&grouped,NULL,64).from==-1);
    SSBoard mixed={.count=4,.tubes={{4,{1,2,1,2}},{4,{2,1,2,1}},{0,{0}},{0,{0}}}};
    SSMemoryReset(&memory);
    for(int i=0;i<64 && !SSSolved(&mixed);i++) {
        assert(SSMemoryRecord(&memory,&mixed));
        move=SSChooseMove(&mixed,&memory,32);assert(move.from>=0 && SSAmount(&mixed,move.from,move.to));
        SSBoard before=mixed;assert(SSApply(&mixed,move.from,move.to));assert(SSMoveObserved(&before,&mixed,move.from,move.to));
        assert(SSMemoryRecord(&memory,&mixed));
    }
    assert(SSSolved(&mixed));
    assert(!SSAmount(&observed,0,1)); // different known tops
    observed.tubes[0].cells[0]=0;assert(!SSValidate(&observed));
    assert(SSChooseMove(&observed,NULL,64).from==-1);
    puts("PASS: at most 14 frontier samples, untouched deeper unknowns, symbol budgets, legal group pours, observed progress and solving");
    return 0;
}
