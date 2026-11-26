#ifndef LC_MACRO_MATCHER_H
#define LC_MACRO_MATCHER_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    int x;
    int y;
    int width;
    int height;
} LCMPixelRect;

typedef struct {
    double x;       // Normalized [0, 1] top-left X
    double y;       // Normalized [0, 1] top-left Y
    double width;   // Normalized [0, 1] width
    double height;  // Normalized [0, 1] height
    float score;    // Combined similarity score in [0, 1]
} LCMMatchResult;

typedef enum {
    LCMSortByScore = 0,
    LCMSortTopToBottom = 1,
    LCMSortLeftToRight = 2
} LCMSortOrder;

// Scales an RGBA8888 bitmap using bilinear interpolation into dst (dw * dh * 4 bytes).
// Returns 1 on success, 0 on invalid arguments.
int LCMScaleRGBA(const uint8_t *src, int sw, int sh,
                 uint8_t *dst, int dw, int dh);

// Finds up to maxResults occurrences of tmpl (tw x th RGBA8888) inside screen (sw x sh RGBA8888),
// restricted to roi (if roi.width <= 0 or roi.height <= 0, searches the entire screen).
// Uses coarse-to-fine Zero-Mean Normalized Cross-Correlation (ZNCC) combined with mean RGB
// consistency to avoid false matches between identically shaped buttons of different colors.
// Returns the number of matches written to outResults (0..maxResults), or -1 on invalid input.
int LCMFindTemplateRGBA(const uint8_t *screen, int sw, int sh,
                        const uint8_t *tmpl, int tw, int th,
                        LCMPixelRect roi,
                        float threshold,
                        int minDistancePx,
                        LCMSortOrder sortOrder,
                        LCMMatchResult *outResults,
                        int maxResults);

#ifdef __cplusplus
}
#endif

#endif // LC_MACRO_MATCHER_H
