#pragma once
#include "SymbolSortEngine.h"
typedef struct { double x,y,width,height; } SSRect;
typedef struct { uint16_t rows[20];double aspect; } SSGlyph;
typedef struct { int count;int types[SS_MAX_SYMBOLS];SSGlyph glyphs[SS_MAX_SYMBOLS]; } SSCatalogue;
typedef struct {
    SSBoard board;SSRect tubes[SS_MAX_TUBES],glyphs[SS_MAX_TUBES][SS_CAPACITY];
} SSScan;
typedef enum {
    SS_IMAGE_OK,SS_IMAGE_INPUT,SS_IMAGE_RIMS,SS_IMAGE_GEOMETRY,SS_IMAGE_GLYPH,
    SS_IMAGE_SHAPE,SS_IMAGE_BUDGET,SS_IMAGE_AMBIGUOUS
} SSImageIssue;
typedef struct {
    SSImageIssue issue;int tube,level,rims,inkThreshold;double best,second;
} SSImageDiagnostics;
// Reads WHITE SHAPES only for identity. Fill colors are never symbol IDs.
// A failed/ambiguous scan leaves the catalogue and observed board unchanged.
bool SSRecognize(const uint8_t *rgba,int width,int height,SSCatalogue *catalogue,SSScan *scan);
bool SSRecognizeWithDiagnostics(const uint8_t *rgba,int width,int height,SSCatalogue *catalogue,SSScan *scan,
    SSImageDiagnostics *diagnostics);
