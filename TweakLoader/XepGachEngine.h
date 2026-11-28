#pragma once
#include <stdint.h>
#include <stdbool.h>

// Native adaptation of XepGach's 9x9 Blokie engine. No platform dependencies.
typedef struct { uint8_t cells[81]; } XGBoard;
typedef struct { uint8_t cells[25]; } XGPiece;
typedef struct { int slot, row, col; XGBoard before, after; } XGMove;
typedef struct { XGMove moves[3]; int count; unsigned nodes; bool limited; } XGPlan;
bool XGPlace(XGBoard board, XGPiece piece, int row, int col, XGBoard *result);
bool XGFindActualPlacement(XGBoard before, XGBoard after, XGPiece piece, int plannedRow, int plannedCol, int *outRow, int *outCol);
XGPiece XGNormalize(XGPiece piece);
XGPlan XGSolve(XGBoard board, const XGPiece pieces[3], unsigned nodeLimit);
bool XGBoardPixel(int r, int g, int b);
bool XGPiecePixel(int r, int g, int b);
typedef struct { double x,y,width,height; } XGRect;
#define XG_GAME_ASPECT (9.0 / 20.0)
// Centered 9:20 game area inside an image/window, excluding letterboxing.
XGRect XGGameViewport(double width, double height);
typedef struct { const uint8_t *rgba; int width,height,stride; } XGImage;
typedef struct {
    XGRect board;
    XGRect slots[3];
    double cellWidth;
    double cellHeight;
    XGBoard scannedBoard;
    XGPiece pieces[3];
    double touchX[3];
    double touchY[3];
    int pieceCount;
} XGLayout;
// All rectangles/points are normalized to the guest image, independently of host resize.
int XGScanBoard(XGImage image, XGRect area, XGBoard *board);
bool XGScanPiece(XGImage image, XGRect area, double cellWidth, double cellHeight,
                XGPiece *piece, double *touchX, double *touchY);
// Automatically locates the 9x9 board, 3 piece trays, and tray cell pitch from a raw RGBA frame.
bool XGDetectLayout(XGImage image, XGLayout *layout);
