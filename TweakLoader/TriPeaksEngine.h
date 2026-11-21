#pragma once
#include <stdbool.h>
#include <stdint.h>

#define TP_MAX_CARDS 52
// Ranks: A=1, J=11, Q=12, K=13. Unknown cards are never legal moves.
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
