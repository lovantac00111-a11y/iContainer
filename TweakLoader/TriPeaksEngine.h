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

// A visible result button must settle before each tap. Repeated screenshots
// cannot advance the gate; at most three taps are allowed for one dialog.
typedef struct {
    double stableSince,lastSampleAt,lastTapAt;
    unsigned stableSamples,taps;
} TPDialogTapState;
void TPDialogTapReset(TPDialogTapState *state);
bool TPDialogTapReady(TPDialogTapState *state,double timestamp,bool visible,bool unchanged);
void TPDialogTapRecord(TPDialogTapState *state,double timestamp);

typedef struct {
    double width,height;
    unsigned stableSamples;
    bool armed;
} TPWindowRecoveryState;
typedef enum { TP_WINDOW_WAIT,TP_WINDOW_READY,TP_WINDOW_STOP } TPWindowRecoveryResult;
void TPWindowRecoveryBegin(TPWindowRecoveryState *state);
void TPWindowRecoveryCancel(TPWindowRecoveryState *state);
// Foreground restoration is valid even after the host PiP flag has cleared.
TPWindowRecoveryResult TPWindowRecoveryObserve(TPWindowRecoveryState *state,double width,double height,
    bool visible,bool foreground,bool hostPiP);
