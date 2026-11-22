#include "../TweakLoader/SymbolSortEngine.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
int main(void) {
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
    assert(move.from>=0 && move.from<14 && move.to>=14 && move.to<16);
    assert(move.amount==1 && SSAmount(&observed,move.from,move.to)==1);
    SSBoard after=observed;assert(SSApply(&after,move.from,move.to));
    after.tubes[move.from].cells[2]=move.from==0 ? 2:1; // actual game reveals a new symbol
    assert(SSMoveObserved(&observed,&after,move.from,move.to));
    assert(!SSMoveObserved(&observed,&observed,move.from,move.to)); // frozen image is not progress
    SSMemoryRecord(&memory,&after,move.from,move.to);assert(memory.count==1);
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
        move=SSChooseMove(&mixed,&memory,32);assert(move.from>=0 && SSAmount(&mixed,move.from,move.to));
        SSBoard before=mixed;assert(SSApply(&mixed,move.from,move.to));assert(SSMoveObserved(&before,&mixed,move.from,move.to));
        SSMemoryRecord(&memory,&mixed,move.from,move.to);
    }
    assert(SSSolved(&mixed));
    assert(!SSAmount(&observed,0,1)); // different known tops
    observed.tubes[0].cells[0]=0;assert(!SSValidate(&observed));
    assert(SSChooseMove(&observed,NULL,64).from==-1);
    puts("PASS: at most 14 frontier samples, untouched deeper unknowns, symbol budgets, legal group pours, observed progress and solving");
    return 0;
}
