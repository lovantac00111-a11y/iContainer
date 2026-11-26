#include "../TweakLoader/MacroMatcher.h"

#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void fill_background(uint8_t *buf, int w, int h) {
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            uint8_t *p = buf + ((size_t)y * (size_t)w + (size_t)x) * 4u;
            p[0] = (uint8_t)((x * 3 + y) % 40 + 20);
            p[1] = (uint8_t)((x + y * 2) % 40 + 25);
            p[2] = (uint8_t)((x * 2 + y * 3) % 40 + 30);
            p[3] = 255;
        }
    }
}

static void draw_button(uint8_t *buf, int w, int h, int bx, int by, int bw, int bh,
                        uint8_t r, uint8_t g, uint8_t b) {
    for (int y = 0; y < bh; y++) {
        for (int x = 0; x < bw; x++) {
            int sx = bx + x;
            int sy = by + y;
            if (sx < 0 || sy < 0 || sx >= w || sy >= h) continue;
            uint8_t *p = buf + ((size_t)sy * (size_t)w + (size_t)sx) * 4u;
            int border = (x < 2 || y < 2 || x >= bw - 2 || y >= bh - 2);
            int cross = (abs(x - bw / 2) <= 2 || abs(y - bh / 2) <= 2);
            if (border) {
                p[0] = 240; p[1] = 240; p[2] = 240; p[3] = 255;
            } else if (cross) {
                p[0] = 255; p[1] = 245; p[2] = 220; p[3] = 255;
            } else {
                p[0] = r; p[1] = g; p[2] = b; p[3] = 255;
            }
        }
    }
}

static void crop_rgba(const uint8_t *src, int sw, int rx, int ry, int rw, int rh, uint8_t *dst) {
    for (int y = 0; y < rh; y++) {
        memcpy(dst + (size_t)y * (size_t)rw * 4u,
               src + ((size_t)(ry + y) * (size_t)sw + (size_t)rx) * 4u,
               (size_t)rw * 4u);
    }
}

int main(void) {
    const int sw = 240, sh = 320;
    const int tw = 28, th = 22;
    uint8_t *screen = (uint8_t *)malloc((size_t)sw * (size_t)sh * 4u);
    uint8_t *tmpl = (uint8_t *)malloc((size_t)tw * (size_t)th * 4u);
    assert(screen && tmpl);

    // 1. Single exact match + color-mismatch rejection (same shape in grey vs red).
    fill_background(screen, sw, sh);
    draw_button(screen, sw, sh, 137, 211, tw, th, 210, 40, 35);   // red button (target)
    draw_button(screen, sw, sh, 40, 60, tw, th, 90, 90, 90);      // grey disabled copy
    crop_rgba(screen, sw, 137, 211, tw, th, tmpl);

    LCMMatchResult results[8];
    int found = LCMFindTemplateRGBA(screen, sw, sh, tmpl, tw, th,
                                    (LCMPixelRect){0, 0, 0, 0},
                                    0.85f, 12, LCMSortByScore, results, 8);
    assert(found == 1);
    assert(fabs(results[0].x * sw - 137.0) <= 1.0);
    assert(fabs(results[0].y * sh - 211.0) <= 1.0);
    assert(results[0].score >= 0.98f);

    // 2. ROI filtering excludes target when ROI only covers the grey button area.
    int roiMiss = LCMFindTemplateRGBA(screen, sw, sh, tmpl, tw, th,
                                      (LCMPixelRect){0, 0, 120, 140},
                                      0.85f, 12, LCMSortByScore, results, 8);
    assert(roiMiss == 0);

    // 3. Multiple identical targets found & sorted top-to-bottom.
    draw_button(screen, sw, sh, 150, 50, tw, th, 210, 40, 35);
    draw_button(screen, sw, sh, 30, 120, tw, th, 210, 40, 35);
    int multi = LCMFindTemplateRGBA(screen, sw, sh, tmpl, tw, th,
                                    (LCMPixelRect){0, 0, 0, 0},
                                    0.85f, 16, LCMSortTopToBottom, results, 8);
    assert(multi == 3);
    assert(fabs(results[0].y * sh - 50.0) <= 1.0);
    assert(fabs(results[1].y * sh - 120.0) <= 1.0);
    assert(fabs(results[2].y * sh - 211.0) <= 1.0);

    // 4. Bilinear scaling round-trip preserves match quality.
    const int sw2 = 360, sh2 = 480;
    const int tw2 = 42, th2 = 33;
    uint8_t *screen2 = (uint8_t *)malloc((size_t)sw2 * (size_t)sh2 * 4u);
    uint8_t *tmpl2 = (uint8_t *)malloc((size_t)tw2 * (size_t)th2 * 4u);
    assert(screen2 && tmpl2);
    assert(LCMScaleRGBA(screen, sw, sh, screen2, sw2, sh2) == 1);
    assert(LCMScaleRGBA(tmpl, tw, th, tmpl2, tw2, th2) == 1);
    int scaledFound = LCMFindTemplateRGBA(screen2, sw2, sh2, tmpl2, tw2, th2,
                                          (LCMPixelRect){0, 0, 0, 0},
                                          0.80f, 20, LCMSortByScore, results, 8);
    assert(scaledFound == 3);

    free(screen);
    free(tmpl);
    free(screen2);
    free(tmpl2);
    printf("MacroMatcherTests passed.\n");
    return 0;
}
