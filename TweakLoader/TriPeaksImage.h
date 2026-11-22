#pragma once
#include <stdint.h>
typedef struct { double x,y,width,height; } TPRect;
typedef struct { double x,y; } TPPoint;
typedef struct { TPPoint corners[4]; TPRect bounds; } TPFace;
int TPFindOrientedFaces(const uint8_t *rgba,int width,int height,TPRect region,double cardWidth,double cardHeight,TPFace *faces,int capacity);
int TPWarpFace(const uint8_t *rgba,int width,int height,const TPFace *face,int flipped,uint8_t *output,int outputWidth,int outputHeight);
// Match both possible portrait directions; return 0 if they disagree.
int TPMatchOrientedRank(const uint8_t *rgba,int width,int height,const TPFace *face);
double TPFaceOverlap(const TPFace *a,const TPFace *b);
// Estimate immediately revealable backs from visible purple regions and their
// open-card blockers. Ambiguous/mostly hidden backs contribute no score.
int TPScoreReveals(const uint8_t *rgba,int width,int height,TPRect board,double cardWidth,double cardHeight,
    const TPFace *openFaces,int count,int *scores);
// Returns full light card faces; thin borders of purple backs are excluded.
// Rectangles are normalized top-left image coordinates. -1 means invalid input/allocation/overflow.
int TPFindFaces(const uint8_t *rgba,int width,int height,TPRect region,double cardWidth,double cardHeight,TPRect *faces,int capacity);
typedef struct { TPRect board,target,stock; double cardWidth,cardHeight; } TPLayout;
// Detect the bottom-right target and purple stock in this game's TriPeaks layout.
// Returns 0 for a menu, ambiguous layout, or missing target. Never infers ranks.
int TPDetectLayout(const uint8_t *rgba,int width,int height,TPLayout *layout);
// Detect a visible stock change even when drawing produces the same rank.
int TPRegionChanged(const uint8_t *before,const uint8_t *after,int width,int height,TPRect region);
// Validate a Vision 6/9 result from the position of the digit's enclosed hole.
// Returns 0 if the glyph is cropped, has multiple holes, or remains ambiguous.
int TPReadSixNine(const uint8_t *rgba,int width,int height,TPRect face);
// Game-font central-glyph match; 0 means unsupported/ambiguous (use OCR).
int TPMatchRank(const uint8_t *rgba,int width,int height,TPRect face);
// Requires the WINNER title, red exit and enabled gold next-level buttons.
// Does not recognize purchase/retry dialogs. Output is normalized top-left.
int TPDetectVictory(const uint8_t *rgba,int width,int height,TPRect *nextButton);
int TPFindWildTarget(const uint8_t *rgba,int width,int height,TPRect region,TPRect *face);
typedef enum { TP_DIALOG_NONE,TP_DIALOG_WIN,TP_DIALOG_GIVE_UP,TP_DIALOG_LOSE } TPDialogKind;
// Returns the recognized dialog and only its authorized continue/give-up button.
TPDialogKind TPDetectDialog(const uint8_t *rgba,int width,int height,TPRect *button);
