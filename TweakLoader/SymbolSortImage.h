#pragma once
#include "SymbolSortEngine.h"
typedef struct { double x,y,width,height; } SSRect;
typedef struct { uint16_t rows[20];double aspect; } SSGlyph;
typedef struct { int count;int types[SS_MAX_SYMBOLS];SSGlyph glyphs[SS_MAX_SYMBOLS]; } SSCatalogue;
typedef struct {
    SSBoard board;SSRect tubes[SS_MAX_TUBES],glyphs[SS_MAX_TUBES][SS_CAPACITY];
} SSScan;
// Reads WHITE SHAPES only for identity. Fill colors are never symbol IDs.
// A failed/ambiguous scan leaves the catalogue and observed board unchanged.
bool SSRecognize(const uint8_t *rgba,int width,int height,SSCatalogue *catalogue,SSScan *scan);
