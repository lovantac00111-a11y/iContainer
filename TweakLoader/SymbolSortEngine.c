#include "SymbolSortEngine.h"
#include <string.h>
#include <float.h>
static uint32_t randomNext(uint32_t *seed) {
    uint32_t x=*seed ? *seed:0x9e3779b9u;x^=x<<13;x^=x>>17;x^=x<<5;*seed=x;return x;
}
bool SSValidate(const SSBoard *b) {
    if(!b || b->count<3 || b->count>SS_MAX_TUBES) return false;
    int counts[SS_MAX_SYMBOLS+1]={0},total=0;
    for(int i=0;i<b->count;i++) {
        const SSTube *t=&b->tubes[i];if(t->size<0 || t->size>SS_CAPACITY) return false;
        total+=t->size;
        for(int j=0;j<t->size;j++) {
            int s=t->cells[j];if(s!=SS_UNKNOWN && (s<1 || s>SS_MAX_SYMBOLS || ++counts[s]>SS_CAPACITY)) return false;
        }
    }
    return total>0 && total%SS_CAPACITY==0 && total/SS_CAPACITY<=SS_MAX_SYMBOLS;
}
static bool uniform(const SSTube *t) {
    if(!t->size || t->cells[0]<1) return false;
    for(int i=1;i<t->size;i++) if(t->cells[i]!=t->cells[0]) return false;
    return true;
}
static bool complete(const SSTube *tube) {
    return tube->size==SS_CAPACITY && uniform(tube);
}
bool SSSolved(const SSBoard *b) {
    if(!SSValidate(b)) return false;
    for(int i=0;i<b->count;i++) if(b->tubes[i].size && !complete(&b->tubes[i])) return false;
    return true;
}
int SSAmount(const SSBoard *b,int from,int to) {
    if(!b || b->count<1 || b->count>SS_MAX_TUBES || from<0 || to<0 || from>=b->count || to>=b->count || from==to) return 0;
    const SSTube *a=&b->tubes[from],*d=&b->tubes[to];
    if(a->size<1 || a->size>SS_CAPACITY || d->size<0 || d->size>=SS_CAPACITY) return 0;
    int symbol=a->cells[a->size-1];if(symbol<1 || (d->size && d->cells[d->size-1]!=symbol)) return 0;
    int n=1;while(n<a->size && a->cells[a->size-n-1]==symbol) n++;
    return n<SS_CAPACITY-d->size ? n:SS_CAPACITY-d->size;
}
bool SSApply(SSBoard *b,int from,int to) {
    int n=SSAmount(b,from,to);if(!n) return false;
    SSTube *a=&b->tubes[from],*d=&b->tubes[to];int symbol=a->cells[a->size-1];
    while(n--) {d->cells[d->size++]=symbol;a->cells[--a->size]=0;}return true;
}
bool SSMoveObserved(const SSBoard *before,const SSBoard *after,int from,int to) {
    if(!SSValidate(before) || !SSValidate(after) || before->count!=after->count || !SSAmount(before,from,to)) return false;
    int removed=before->tubes[from].size-after->tubes[from].size;
    if(removed<1 || after->tubes[to].size-before->tubes[to].size!=removed) return false;
    int symbol=before->tubes[from].cells[before->tubes[from].size-1];
    for(int i=0;i<before->count;i++) {
        const SSTube *a=&before->tubes[i],*b=&after->tubes[i];
        if(i!=from && i!=to && a->size!=b->size) return false;
        int keep=a->size<b->size ? a->size:b->size;
        for(int j=0;j<keep;j++) if(a->cells[j]!=b->cells[j] && !(i==from && a->cells[j]==SS_UNKNOWN && b->cells[j]>0)) return false;
        if(i==to) for(int j=a->size;j<b->size;j++) if(b->cells[j]!=symbol) return false;
    }
    return true;
}
uint64_t SSHash(const SSBoard *b) {
    uint64_t h=UINT64_C(1469598103934665603);if(!b || b->count<0 || b->count>SS_MAX_TUBES) return 0;
    h=(h^(unsigned)b->count)*UINT64_C(1099511628211);
    for(int i=0;i<b->count;i++) {
        if(b->tubes[i].size<0 || b->tubes[i].size>SS_CAPACITY) return 0;
        h=(h^(unsigned)b->tubes[i].size)*UINT64_C(1099511628211);
        for(int j=0;j<b->tubes[i].size;j++) h=(h^(unsigned)(b->tubes[i].cells[j]+2))*UINT64_C(1099511628211);
    }
    return h;
}
void SSMemoryReset(SSMemory *memory) {
    if(memory) *memory=(SSMemory){0};
}
static bool visited(const SSMemory *memory,uint64_t hash) {
    if(!memory) return false;
    for(unsigned i=0;i<memory->count;i++) {
        if(memory->states[i]==hash) return true;
    }
    return false;
}
bool SSMemoryRecord(SSMemory *memory,const SSBoard *board) {
    if(!memory || !SSValidate(board)) return false;
    uint64_t hash=SSHash(board);
    if(memory->count && memory->states[memory->count-1]==hash) return true;
    if(visited(memory,hash)) return false;

    int unknown=0,completed=0;
    for(int i=0;i<board->count;i++) {
        const SSTube *tube=&board->tubes[i];
        if(complete(tube)) completed++;
        for(int j=0;j<tube->size;j++) if(tube->cells[j]==SS_UNKNOWN) unknown++;
    }
    if(!memory->count || unknown<memory->fewestUnknown || completed>memory->mostCompleted) {
        if(!memory->count || unknown<memory->fewestUnknown) memory->fewestUnknown=unknown;
        if(completed>memory->mostCompleted) memory->mostCompleted=completed;
        memory->count=0;
    }
    if(memory->count>=SS_HISTORY_LIMIT) return false;
    memory->states[memory->count++]=hash;
    return true;
}
bool SSSampleFrontier(const SSBoard *b,SSBoard *sample,uint32_t *seed) {
    if(!SSValidate(b) || !sample || !seed) return false;
    int total=0,budget[SS_MAX_SYMBOLS+1]={0},order[SS_MAX_TUBES];
    for(int i=0;i<b->count;i++) {total+=b->tubes[i].size;order[i]=i;}
    int symbols=total/SS_CAPACITY;
    for(int s=1;s<=symbols;s++) budget[s]=SS_CAPACITY;
    for(int i=0;i<b->count;i++) for(int j=0;j<b->tubes[i].size;j++) if(b->tubes[i].cells[j]>0) {
        int s=b->tubes[i].cells[j];
        if(s>symbols || --budget[s]<0) return false;
    }
    *sample=*b;
    for(int i=b->count-1;i>0;i--) {int j=(int)(randomNext(seed)%(unsigned)(i+1)),t=order[i];order[i]=order[j];order[j]=t;}
    for(int k=0;k<b->count;k++) {
        SSTube *t=&sample->tubes[order[k]];int slot=t->size-1;
        if(slot<0 || t->cells[slot]==SS_UNKNOWN) continue;
        while(slot>=0 && t->cells[slot]!=SS_UNKNOWN) slot--;
        if(slot<0) continue;
        int remaining=0;for(int s=1;s<=symbols;s++) remaining+=budget[s];
        if(!remaining) return false;
        int pick=(int)(randomNext(seed)%(unsigned)remaining),chosen=1;
        while(chosen<=symbols && pick>=budget[chosen]) {pick-=budget[chosen];chosen++;}
        if(chosen>symbols) return false;
        t->cells[slot]=chosen;budget[chosen]--;
    }
    return true;
}
static bool useful(const SSBoard *b,int from,int to) {
    if(!SSAmount(b,from,to)) return false;
    const SSTube *t=&b->tubes[from];
    return !(uniform(t) && (t->size==SS_CAPACITY || b->tubes[to].size==0));
}
static double value(const SSBoard *b) {
    double score=0;int empty=0;
    for(int i=0;i<b->count;i++) {
        const SSTube *t=&b->tubes[i];if(!t->size) {empty++;continue;}
        if(uniform(t)) score+=t->size==SS_CAPACITY ? 65:8;
        for(int j=0;j<t->size;j++) {
            if(t->cells[j]==SS_UNKNOWN) score-=2;
            if(j && t->cells[j]>0 && t->cells[j]==t->cells[j-1]) score+=7;
            else if(j && t->cells[j]>0 && t->cells[j-1]>0) score-=5;
        }
    }
    return score+empty*16-(empty==0 ? 55:0);
}
static double future(const SSBoard *b,int depth,int from,int to,unsigned *budget) {
    double best=value(b);if(depth<=0 || !*budget) return best;
    for(int i=0;i<b->count;i++) for(int j=0;j<b->count;j++) if(!(i==to && j==from) && useful(b,i,j)) {
        if(!*budget) return best;(*budget)--;
        SSBoard next=*b;SSApply(&next,i,j);double v=future(&next,depth-1,i,j,budget)-1;
        if(v>best) best=v;
    }
    return best;
}
SSMove SSChooseMove(const SSBoard *b,const SSMemory *m,unsigned samples) {
    SSMove best={.from=-1,.to=-1,.score=-DBL_MAX};if(!SSValidate(b) || SSSolved(b)) return best;
    if(m && m->count>=SS_HISTORY_LIMIT) return best;
    if(samples<16) samples=16;if(samples>256) samples=256;
    uint32_t initial=(uint32_t)(SSHash(b)^(SSHash(b)>>32));
    for(int i=0;i<b->count;i++) for(int j=0;j<b->count;j++) if(useful(b,i,j)) {
        SSBoard observed=*b;int n=SSAmount(b,i,j);SSApply(&observed,i,j);
        if(visited(m,SSHash(&observed))) continue;
        int reveals=observed.tubes[i].size && observed.tubes[i].cells[observed.tubes[i].size-1]==SS_UNKNOWN;
        double sum=0,worst=DBL_MAX;unsigned stalled=0,done=0;uint32_t seed=initial;
        for(unsigned s=0;s<samples;s++) {
            SSBoard sampled;if(!SSSampleFrontier(b,&sampled,&seed)) return (SSMove){.from=-1,.to=-1};
            SSApply(&sampled,i,j);unsigned budget=96;
            double v=future(&sampled,2,i,j,&budget);int options=0;
            for(int a=0;a<b->count;a++) for(int d=0;d<b->count;d++) if(!(a==j && d==i) && useful(&sampled,a,d)) options++;
            if(!options && !SSSolved(&sampled)) stalled++;
            sum+=v;if(v<worst) worst=v;done++;
        }
        double score=.75*sum/done+.25*worst-80.0*stalled/done+reveals*12;
        if(score>best.score) best=(SSMove){i,j,n,score,done};
    }
    return best;
}
