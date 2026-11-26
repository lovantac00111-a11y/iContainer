#include "MacroMatcher.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#define LCM_MAX_CANDIDATES 64

typedef struct {
    int x;
    int y;
    float score;
} LCMCandidate;

static inline float lcm_luma(const uint8_t *px) {
    return 0.299f * (float)px[0] + 0.587f * (float)px[1] + 0.114f * (float)px[2];
}

int LCMScaleRGBA(const uint8_t *src, int sw, int sh,
                 uint8_t *dst, int dw, int dh) {
    if (!src || !dst || sw <= 0 || sh <= 0 || dw <= 0 || dh <= 0) {
        return 0;
    }
    if (sw == dw && sh == dh) {
        memcpy(dst, src, (size_t)sw * (size_t)sh * 4u);
        return 1;
    }
    double scaleX = (double)sw / (double)dw;
    double scaleY = (double)sh / (double)dh;
    for (int y = 0; y < dh; y++) {
        double sy = ((double)y + 0.5) * scaleY - 0.5;
        if (sy < 0.0) sy = 0.0;
        if (sy > (double)(sh - 1)) sy = (double)(sh - 1);
        int y0 = (int)sy;
        int y1 = (y0 + 1 < sh) ? (y0 + 1) : y0;
        double wy = sy - (double)y0;
        double iwy = 1.0 - wy;
        for (int x = 0; x < dw; x++) {
            double sx = ((double)x + 0.5) * scaleX - 0.5;
            if (sx < 0.0) sx = 0.0;
            if (sx > (double)(sw - 1)) sx = (double)(sw - 1);
            int x0 = (int)sx;
            int x1 = (x0 + 1 < sw) ? (x0 + 1) : x0;
            double wx = sx - (double)x0;
            double iwx = 1.0 - wx;

            const uint8_t *p00 = src + ((size_t)y0 * (size_t)sw + (size_t)x0) * 4u;
            const uint8_t *p10 = src + ((size_t)y0 * (size_t)sw + (size_t)x1) * 4u;
            const uint8_t *p01 = src + ((size_t)y1 * (size_t)sw + (size_t)x0) * 4u;
            const uint8_t *p11 = src + ((size_t)y1 * (size_t)sw + (size_t)x1) * 4u;
            uint8_t *out = dst + ((size_t)y * (size_t)dw + (size_t)x) * 4u;
            for (int c = 0; c < 4; c++) {
                double top = p00[c] * iwx + p10[c] * wx;
                double bot = p01[c] * iwx + p11[c] * wx;
                int v = (int)(top * iwy + bot * wy + 0.5);
                if (v < 0) v = 0;
                if (v > 255) v = 255;
                out[c] = (uint8_t)v;
            }
        }
    }
    return 1;
}

static float lcm_evaluate_patch(const float *screenGray,
                                const uint8_t *screenRGBA,
                                int sw,
                                const float *tmplGray,
                                const uint8_t *tmplRGBA,
                                int tw,
                                int th,
                                float tmplMean,
                                float tmplNorm,
                                float tmplMeanR,
                                float tmplMeanG,
                                float tmplMeanB,
                                int ox,
                                int oy,
                                int sampleStep) {
    int count = 0;
    double sumS = 0.0;
    double sumSS = 0.0;
    double sumST = 0.0;
    double sumT = 0.0;
    double sumTT = 0.0;
    double sumR = 0.0, sumG = 0.0, sumB = 0.0;
    double sumTR = 0.0, sumTG = 0.0, sumTB = 0.0;

    for (int ty = 0; ty < th; ty += sampleStep) {
        const float *sRow = screenGray + (size_t)(oy + ty) * (size_t)sw + (size_t)ox;
        const float *tRow = tmplGray + (size_t)ty * (size_t)tw;
        const uint8_t *sPxRow = screenRGBA + ((size_t)(oy + ty) * (size_t)sw + (size_t)ox) * 4u;
        const uint8_t *tPxRow = tmplRGBA + ((size_t)ty * (size_t)tw) * 4u;
        for (int tx = 0; tx < tw; tx += sampleStep) {
            float s = sRow[tx];
            float t = tRow[tx];
            sumS += s;
            sumSS += (double)s * (double)s;
            sumST += (double)s * (double)t;
            const uint8_t *sp = sPxRow + (size_t)tx * 4u;
            sumR += sp[0];
            sumG += sp[1];
            sumB += sp[2];
            if (sampleStep > 1) {
                sumT += t;
                sumTT += (double)t * (double)t;
                const uint8_t *tp = tPxRow + (size_t)tx * 4u;
                sumTR += tp[0];
                sumTG += tp[1];
                sumTB += tp[2];
            }
            count++;
        }
    }

    if (count == 0) return 0.0f;

    double meanS = sumS / (double)count;
    double varS = sumSS - (double)count * meanS * meanS;
    double meanT = (sampleStep == 1) ? (double)tmplMean : (sumT / (double)count);
    double varT = (sampleStep == 1)
        ? (double)tmplNorm * (double)tmplNorm
        : (sumTT - (double)count * meanT * meanT);

    // Patch-level RGB + opponent chroma fidelity (invariant to 0.5px rescaling shifts,
    // strongly rejects same-shape / same-luma buttons of different hue such as red vs grey).
    double meanR = sumR / (double)count;
    double meanG = sumG / (double)count;
    double meanB = sumB / (double)count;
    double mtR = (sampleStep == 1) ? (double)tmplMeanR : (sumTR / (double)count);
    double mtG = (sampleStep == 1) ? (double)tmplMeanG : (sumTG / (double)count);
    double mtB = (sampleStep == 1) ? (double)tmplMeanB : (sumTB / (double)count);

    double meanRGBDiff = (fabs(meanR - mtR) + fabs(meanG - mtG) + fabs(meanB - mtB)) / (3.0 * 255.0);
    double meanChromaDiff = (
        fabs((meanR - meanG) - (mtR - mtG)) +
        fabs((meanG - meanB) - (mtG - mtB)) +
        fabs((meanB - meanR) - (mtB - mtR))
    ) / (3.0 * 255.0);
    double colorFactor = 1.0 - 1.2 * meanRGBDiff - 1.4 * meanChromaDiff;
    if (colorFactor < 0.0) colorFactor = 0.0;

    // Flat/solid-color templates have near-zero variance; rely directly on color similarity.
    if (varT < 1e-3) {
        if (varS < 25.0 * (double)count) {
            return (float)colorFactor;
        }
        return (float)(colorFactor * 0.5);
    }
    if (varS < 1e-3) {
        return 0.0f;
    }

    double cov = sumST - (double)count * meanS * meanT;
    double denom = sqrt(varS * varT);
    if (denom <= 1e-6) return 0.0f;
    double zncc = cov / denom;
    if (zncc < 0.0) return 0.0f;
    if (zncc > 1.0) zncc = 1.0;

    double combined = zncc * colorFactor;
    if (combined < 0.0) combined = 0.0;
    if (combined > 1.0) combined = 1.0;
    return (float)combined;
}

static void lcm_insert_candidate(LCMCandidate *list, int *count, int capacity, int x, int y, float score, int minDistSq) {
    // Merge nearby candidates keeping the stronger score so one peak doesn't fill the list.
    for (int i = 0; i < *count; i++) {
        int dx = list[i].x - x;
        int dy = list[i].y - y;
        if (dx * dx + dy * dy < minDistSq) {
            if (score > list[i].score) {
                list[i].x = x;
                list[i].y = y;
                list[i].score = score;
            }
            return;
        }
    }
    if (*count < capacity) {
        list[*count].x = x;
        list[*count].y = y;
        list[*count].score = score;
        (*count)++;
        return;
    }
    int worst = 0;
    for (int i = 1; i < capacity; i++) {
        if (list[i].score < list[worst].score) worst = i;
    }
    if (score > list[worst].score) {
        list[worst].x = x;
        list[worst].y = y;
        list[worst].score = score;
    }
}

static int lcm_cmp_score_desc(const void *a, const void *b) {
    const LCMMatchResult *ma = (const LCMMatchResult *)a;
    const LCMMatchResult *mb = (const LCMMatchResult *)b;
    if (ma->score < mb->score) return 1;
    if (ma->score > mb->score) return -1;
    return 0;
}

static int lcm_cmp_top_to_bottom(const void *a, const void *b) {
    const LCMMatchResult *ma = (const LCMMatchResult *)a;
    const LCMMatchResult *mb = (const LCMMatchResult *)b;
    double dy = ma->y - mb->y;
    if (fabs(dy) > 0.01) return dy < 0.0 ? -1 : 1;
    if (ma->x != mb->x) return ma->x < mb->x ? -1 : 1;
    return lcm_cmp_score_desc(a, b);
}

static int lcm_cmp_left_to_right(const void *a, const void *b) {
    const LCMMatchResult *ma = (const LCMMatchResult *)a;
    const LCMMatchResult *mb = (const LCMMatchResult *)b;
    double dx = ma->x - mb->x;
    if (fabs(dx) > 0.01) return dx < 0.0 ? -1 : 1;
    if (ma->y != mb->y) return ma->y < mb->y ? -1 : 1;
    return lcm_cmp_score_desc(a, b);
}

int LCMFindTemplateRGBA(const uint8_t *screen, int sw, int sh,
                        const uint8_t *tmpl, int tw, int th,
                        LCMPixelRect roi,
                        float threshold,
                        int minDistancePx,
                        LCMSortOrder sortOrder,
                        LCMMatchResult *outResults,
                        int maxResults) {
    if (!screen || !tmpl || !outResults || maxResults <= 0 ||
        sw <= 0 || sh <= 0 || tw <= 1 || th <= 1 || tw > sw || th > sh) {
        return -1;
    }
    if (threshold < 0.0f) threshold = 0.0f;
    if (threshold > 1.0f) threshold = 1.0f;

    int rx0 = 0, ry0 = 0, rx1 = sw, ry1 = sh;
    if (roi.width > 0 && roi.height > 0) {
        rx0 = roi.x < 0 ? 0 : roi.x;
        ry0 = roi.y < 0 ? 0 : roi.y;
        rx1 = roi.x + roi.width;
        ry1 = roi.y + roi.height;
        if (rx1 > sw) rx1 = sw;
        if (ry1 > sh) ry1 = sh;
    }
    int maxOX = rx1 - tw;
    int maxOY = ry1 - th;
    if (maxOX < rx0 || maxOY < ry0) {
        return 0;
    }

    size_t screenPixels = (size_t)sw * (size_t)sh;
    size_t tmplPixels = (size_t)tw * (size_t)th;
    float *screenGray = (float *)malloc(screenPixels * sizeof(float));
    float *tmplGray = (float *)malloc(tmplPixels * sizeof(float));
    if (!screenGray || !tmplGray) {
        free(screenGray);
        free(tmplGray);
        return -1;
    }

    // Only convert the ROI rows of the screen to save time on localized searches.
    for (int y = ry0; y < ry1; y++) {
        size_t rowOff = (size_t)y * (size_t)sw;
        for (int x = rx0; x < rx1; x++) {
            screenGray[rowOff + (size_t)x] = lcm_luma(screen + (rowOff + (size_t)x) * 4u);
        }
    }

    double sumT = 0.0, sumTT = 0.0;
    double sumTR = 0.0, sumTG = 0.0, sumTB = 0.0;
    for (size_t i = 0; i < tmplPixels; i++) {
        const uint8_t *px = tmpl + i * 4u;
        float g = lcm_luma(px);
        tmplGray[i] = g;
        sumT += g;
        sumTT += (double)g * (double)g;
        sumTR += px[0];
        sumTG += px[1];
        sumTB += px[2];
    }
    float tmplMean = (float)(sumT / (double)tmplPixels);
    double varT = sumTT - (double)tmplPixels * (double)tmplMean * (double)tmplMean;
    float tmplNorm = varT > 0.0 ? (float)sqrt(varT) : 0.0f;
    float tmplMeanR = (float)(sumTR / (double)tmplPixels);
    float tmplMeanG = (float)(sumTG / (double)tmplPixels);
    float tmplMeanB = (float)(sumTB / (double)tmplPixels);

    // Choose coarse step dynamically so small templates aren't missed and large templates stay fast.
    int minDim = tw < th ? tw : th;
    int coarseGridStep = (minDim >= 48) ? 3 : ((minDim >= 16) ? 2 : 1);
    int sampleStep = (minDim >= 40) ? 3 : ((minDim >= 14) ? 2 : 1);
    float coarseGate = threshold - 0.30f;
    if (coarseGate < 0.25f) coarseGate = 0.25f;
    if (coarseGate > 0.65f) coarseGate = 0.65f;

    int effMinDist = minDistancePx > 0 ? minDistancePx : (minDim / 2 > 4 ? minDim / 2 : 4);
    int coarseMergeSq = (effMinDist / 2 > 3 ? effMinDist / 2 : 3);
    coarseMergeSq *= coarseMergeSq;

    LCMCandidate candidates[LCM_MAX_CANDIDATES];
    int candidateCount = 0;

    for (int oy = ry0; oy <= maxOY; oy += coarseGridStep) {
        for (int ox = rx0; ox <= maxOX; ox += coarseGridStep) {
            float score = lcm_evaluate_patch(
                screenGray, screen, sw,
                tmplGray, tmpl, tw, th,
                tmplMean, tmplNorm, tmplMeanR, tmplMeanG, tmplMeanB,
                ox, oy, sampleStep
            );
            if (score >= coarseGate) {
                lcm_insert_candidate(candidates, &candidateCount, LCM_MAX_CANDIDATES,
                                     ox, oy, score, coarseMergeSq);
            }
        }
    }

    // Refine each coarse candidate at 1px step with full pixel sampling.
    LCMCandidate refined[LCM_MAX_CANDIDATES];
    int refinedCount = 0;
    int refineRadius = coarseGridStep;
    int fineMinDistSq = effMinDist * effMinDist;

    for (int i = 0; i < candidateCount; i++) {
        int cx = candidates[i].x;
        int cy = candidates[i].y;
        int xStart = cx - refineRadius;
        int yStart = cy - refineRadius;
        int xEnd = cx + refineRadius;
        int yEnd = cy + refineRadius;
        if (xStart < rx0) xStart = rx0;
        if (yStart < ry0) yStart = ry0;
        if (xEnd > maxOX) xEnd = maxOX;
        if (yEnd > maxOY) yEnd = maxOY;

        int bestX = cx;
        int bestY = cy;
        float bestScore = -1.0f;

        for (int oy = yStart; oy <= yEnd; oy++) {
            for (int ox = xStart; ox <= xEnd; ox++) {
                float score = lcm_evaluate_patch(
                    screenGray, screen, sw,
                    tmplGray, tmpl, tw, th,
                    tmplMean, tmplNorm, tmplMeanR, tmplMeanG, tmplMeanB,
                    ox, oy, 1
                );
                if (score > bestScore) {
                    bestScore = score;
                    bestX = ox;
                    bestY = oy;
                }
            }
        }

        if (bestScore >= threshold) {
            lcm_insert_candidate(refined, &refinedCount, LCM_MAX_CANDIDATES,
                                 bestX, bestY, bestScore, fineMinDistSq);
        }
    }

    free(screenGray);
    free(tmplGray);

    if (refinedCount == 0) return 0;

    // Sort refined peaks by score descending first, apply strict NMS, then fill outResults.
    LCMMatchResult allMatches[LCM_MAX_CANDIDATES];
    for (int i = 0; i < refinedCount; i++) {
        allMatches[i].x = (double)refined[i].x / (double)sw;
        allMatches[i].y = (double)refined[i].y / (double)sh;
        allMatches[i].width = (double)tw / (double)sw;
        allMatches[i].height = (double)th / (double)sh;
        allMatches[i].score = refined[i].score;
    }
    qsort(allMatches, (size_t)refinedCount, sizeof(LCMMatchResult), lcm_cmp_score_desc);

    int accepted = 0;
    for (int i = 0; i < refinedCount && accepted < maxResults; i++) {
        double px = allMatches[i].x * (double)sw;
        double py = allMatches[i].y * (double)sh;
        int overlap = 0;
        for (int j = 0; j < accepted; j++) {
            double qx = outResults[j].x * (double)sw;
            double qy = outResults[j].y * (double)sh;
            double dx = px - qx;
            double dy = py - qy;
            if (dx * dx + dy * dy < (double)fineMinDistSq) {
                overlap = 1;
                break;
            }
        }
        if (!overlap) {
            outResults[accepted++] = allMatches[i];
        }
    }

    if (sortOrder == LCMSortTopToBottom) {
        qsort(outResults, (size_t)accepted, sizeof(LCMMatchResult), lcm_cmp_top_to_bottom);
    } else if (sortOrder == LCMSortLeftToRight) {
        qsort(outResults, (size_t)accepted, sizeof(LCMMatchResult), lcm_cmp_left_to_right);
    }
    return accepted;
}
