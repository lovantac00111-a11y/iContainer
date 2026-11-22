#pragma once
#include <stdbool.h>
#include <stdint.h>

#define TP_MAX_CARDS 52
#define TP_RANK_WILD 14
// Ranks: A=1, J=11, Q=12, K=13. WILD is target-only; unknown ranks stay illegal.
typedef struct {
    int rank;
    bool exposed;
    int revealScore;
} TPCard;
typedef struct {
    int firstIndex;
    int chainLength;
    unsigned nodes;
    bool limited;
} TPChoice;
bool TPCanJoin(int target, int rank);
TPChoice TPChooseMove(int target, const TPCard *cards, int count, unsigned nodeLimit);

typedef struct { bool retried; bool confirmedClick; } TPAutoRetryState;
void TPAutoRetryReset(TPAutoRetryState *state);
void TPAutoRetryConfirmClick(TPAutoRetryState *state);
// One automatic restart per stall. Only a confirmed game response rearms it.
bool TPAutoRetryBegin(TPAutoRetryState *state);
