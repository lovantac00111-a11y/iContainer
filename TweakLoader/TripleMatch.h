#pragma once
#include "TriPeaksImage.h"

#define TM_MAX_TILES 64
#define TM_MAX_TYPES 32
#define TM_TRAY_CAPACITY 7
#define TM_ICON_GRID 12

typedef struct { uint8_t rgb[TM_ICON_GRID*TM_ICON_GRID*3]; } TMIcon;
typedef struct { unsigned count; TMIcon icons[TM_MAX_TYPES]; } TMCatalogue;
typedef struct { TPRect rect; unsigned type, revealHint; } TMTile;
typedef struct {
    TPRect tray;
    unsigned tileCount, trayCount;
    TMTile tiles[TM_MAX_TILES], held[TM_TRAY_CAPACITY];
} TMScan;

// All coordinates are normalized, with the origin at the top left.
int TMRecognize(const uint8_t *rgba,int width,int height,TMCatalogue *catalogue,TMScan *result);
// Return an index into the exposed tiles, or -1 if no safe move remains.
int TMChooseTile(const TMScan *scan);
int TMScanMatches(const TMScan *a,const TMScan *b);
int TMTapConfirmed(const TMScan *before,const TMScan *after,unsigned type);
