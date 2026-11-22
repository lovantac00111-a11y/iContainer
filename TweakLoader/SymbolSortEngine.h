#pragma once
#include <stdint.h>
#include <stdbool.h>
#define SS_MAX_TUBES 16
#define SS_CAPACITY 4
#define SS_MAX_SYMBOLS 16
#define SS_UNKNOWN (-1)
typedef struct { int size;int cells[SS_CAPACITY]; } SSTube; // bottom to top; no sampled values stored here
typedef struct { int count;SSTube tubes[SS_MAX_TUBES]; } SSBoard;
typedef struct { int from,to,amount;double score;unsigned samples; } SSMove;
#define SS_HISTORY_LIMIT 128
typedef struct {
    uint64_t states[SS_HISTORY_LIMIT];
    unsigned count;
    int fewestUnknown, mostCompleted;
} SSMemory;
bool SSValidate(const SSBoard *board);
bool SSSolved(const SSBoard *board);
int SSAmount(const SSBoard *board,int from,int to);
bool SSApply(SSBoard *board,int from,int to);
bool SSMoveObserved(const SSBoard *before,const SSBoard *after,int from,int to);
uint64_t SSHash(const SSBoard *board);
void SSMemoryReset(SSMemory *memory);
// Record the current stable board. A revisit or exhausted history ends the
// search. Newly revealed cells and completed tubes start a new search segment.
bool SSMemoryRecord(SSMemory *memory,const SSBoard *board);
// Samples at most the FIRST unknown below each tube's known prefix, without
// replacement from the remaining four-per-symbol counts. Deeper cells stay -1.
bool SSSampleFrontier(const SSBoard *observed,SSBoard *sample,uint32_t *seed);
// Only the first move is returned. All candidate actions are legal in the
// observed board; hypotheses are never committed to observed game state.
SSMove SSChooseMove(const SSBoard *board,const SSMemory *memory,unsigned samples);
