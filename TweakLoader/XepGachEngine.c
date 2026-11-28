#include "XepGachEngine.h"
#include <string.h>
#include <stdlib.h>
#include <limits.h>
#include <math.h>

static int maximum(int a, int b) { return a > b ? a : b; }
static int minimum(int a, int b) { return a < b ? a : b; }
bool XGBoardPixel(int r, int g, int b) {
    int hi = maximum(r, maximum(g,b)), lo = minimum(r, minimum(g,b));
    return hi >= 78 && (hi-lo >= 24 || (hi >= 135 && hi-lo >= 10));
}
bool XGPiecePixel(int r, int g, int b) {
    int hi = maximum(r, maximum(g,b)), lo = minimum(r, minimum(g,b));
    return hi >= 88 && hi-lo >= 30 && (r+g+b)/3 >= 42;
}
XGPiece XGNormalize(XGPiece piece) {
    int top=5, left=5;
    for(int r=0;r<5;r++) for(int c=0;c<5;c++) if(piece.cells[r*5+c]) {
        top=minimum(top,r); left=minimum(left,c);
    }
    XGPiece out={{0}};
    if(top==5) return out;
    for(int r=top;r<5;r++) for(int c=left;c<5;c++)
        out.cells[(r-top)*5+c-left]=!!piece.cells[r*5+c];
    return out;
}
bool XGPlace(XGBoard board, XGPiece piece, int row, int col, XGBoard *result) {
    if(!result || row<0 || col<0 || row>=9 || col>=9) return false;
    bool any=false;
    for(int r=0;r<5;r++) for(int c=0;c<5;c++) if(piece.cells[r*5+c]) {
        any=true;
        if(row+r>=9 || col+c>=9 || board.cells[(row+r)*9+col+c]) return false;
    }
    if(!any) return false;
    for(int r=0;r<5;r++) for(int c=0;c<5;c++) if(piece.cells[r*5+c])
        board.cells[(row+r)*9+col+c]=1;
    uint8_t clear[81]={0};
    // Mark all completed units first, then clear simultaneously, including 3x3 boxes.
    for(int i=0;i<9;i++) {
        bool rowFull=true, colFull=true, boxFull=true;
        int br=(i/3)*3, bc=(i%3)*3;
        for(int j=0;j<9;j++) {
            rowFull &= !!board.cells[i*9+j]; colFull &= !!board.cells[j*9+i];
            boxFull &= !!board.cells[(br+j/3)*9+bc+j%3];
        }
        for(int j=0;j<9;j++) {
            if(rowFull) clear[i*9+j]=1;
            if(colFull) clear[j*9+i]=1;
            if(boxFull) clear[(br+j/3)*9+bc+j%3]=1;
        }
    }
    for(int i=0;i<81;i++) if(clear[i]) board.cells[i]=0;
    *result=board;
    return true;
}
bool XGFindActualPlacement(XGBoard before, XGBoard after, XGPiece piece, int plannedRow, int plannedCol, int *outRow, int *outCol) {
    XGPiece norm = XGNormalize(piece);
    int bestR = -1, bestC = -1, bestDist = INT_MAX;
    for (int r = 0; r < 9; r++) {
        for (int c = 0; c < 9; c++) {
            XGBoard cand;
            if (!XGPlace(before, norm, r, c, &cand)) continue;
            if (memcmp(&cand, &after, sizeof(cand)) != 0) continue;
            int dist = abs(r - plannedRow) + abs(c - plannedCol);
            if (dist < bestDist) {
                bestDist = dist;
                bestR = r;
                bestC = c;
            }
        }
    }
    if (bestR < 0) return false;
    if (outRow) *outRow = bestR;
    if (outCol) *outCol = bestC;
    return true;
}
static int evaluate(XGBoard board) {
    // Prefer low occupancy, open neighbours and space for longer pieces.
    int score=0;
    for(int r=0;r<9;r++) for(int c=0;c<9;c++) {
        if(board.cells[r*9+c]) { score+=1000; continue; }
        int neighbours=0;
        if(r>0 && !board.cells[(r-1)*9+c]) neighbours++;
        if(r<8 && !board.cells[(r+1)*9+c]) neighbours++;
        if(c>0 && !board.cells[r*9+c-1]) neighbours++;
        if(c<8 && !board.cells[r*9+c+1]) neighbours++;
        if(neighbours==0) score+=6540;
        else if(neighbours==1) score+=2665;
    }
    return score;
}
typedef struct { XGMove move; int rank; } Candidate;
typedef struct {
    XGPiece pieces[3]; XGMove path[3]; XGPlan best;
    int bestScore; unsigned limit; bool stop;
} Search;
static int compareCandidate(const void *a, const void *b) {
    int x=((const Candidate*)a)->rank, y=((const Candidate*)b)->rank;
    return (x>y)-(x<y);
}
static void search(Search *s, XGBoard board, unsigned remaining, int depth) {
    if(s->stop) return;
    if(s->best.nodes++ >= s->limit) { s->stop=true; s->best.limited=true; return; }
    if(!remaining) {
        int score=evaluate(board);
        if(score<s->bestScore) {
            s->bestScore=score; s->best.count=depth;
            memcpy(s->best.moves,s->path,(size_t)depth*sizeof(XGMove));
        }
        return;
    }
    Candidate candidates[243]; int count=0;
    for(int i=0;i<3;i++) if(remaining & (1u<<i)) {
        bool duplicate=false;
        for(int j=0;j<i;j++) if((remaining & (1u<<j)) &&
            !memcmp(&s->pieces[i], &s->pieces[j], sizeof(XGPiece))) duplicate=true;
        if(duplicate) continue;
        for(int r=0;r<9;r++) for(int c=0;c<9;c++) {
            XGBoard after;
            if(!XGPlace(board,s->pieces[i],r,c,&after)) continue;
            Candidate *candidate=&candidates[count++];
            candidate->move=(XGMove){i,r,c,board,after};
            candidate->rank=evaluate(after);
        }
    }
    qsort(candidates,(size_t)count,sizeof(Candidate),compareCandidate);
    for(int i=0;i<count && !s->stop;i++) {
        s->path[depth]=candidates[i].move;
        search(s,candidates[i].move.after,remaining & ~(1u<<candidates[i].move.slot),depth+1);
    }
}
XGPlan XGSolve(XGBoard board, const XGPiece pieces[3], unsigned nodeLimit) {
    Search s={0}; s.limit=nodeLimit ? nodeLimit : 100000; s.bestScore=INT_MAX;
    unsigned mask=0;
    for(int i=0;i<3;i++) {
        s.pieces[i]=XGNormalize(pieces[i]);
        for(int j=0;j<25;j++) if(s.pieces[i].cells[j]) { mask |= 1u<<i; break; }
    }
    if(mask) search(&s,board,mask,0);
    return s.best;
}

static bool pixel(XGImage image, int x, int y, bool piece) {
    if(!image.rgba || x<0 || y<0 || x>=image.width || y>=image.height) return false;
    const uint8_t *p=image.rgba+y*image.stride+x*4;
    return piece ? XGPiecePixel(p[0],p[1],p[2]) : XGBoardPixel(p[0],p[1],p[2]);
}
XGRect XGGameViewport(double width, double height) {
    if(!isfinite(width) || !isfinite(height) || width<=0 || height<=0) return (XGRect){0};
    double gameWidth=width, gameHeight=height;
    if(width/height>XG_GAME_ASPECT) gameWidth=height*XG_GAME_ASPECT;
    else gameHeight=width/XG_GAME_ASPECT;
    return (XGRect){(width-gameWidth)/(2*width),(height-gameHeight)/(2*height),gameWidth/width,gameHeight/height};
}
static bool validArea(XGImage image, XGRect a) {
    return image.rgba && image.width>0 && image.height>0 && image.stride>=image.width*4 &&
        isfinite(a.x) && isfinite(a.y) && isfinite(a.width) && isfinite(a.height) &&
        a.x>=0 && a.y>=0 && a.width>0 && a.height>0 && a.x+a.width<=1.000001 && a.y+a.height<=1.000001;
}
int XGScanBoard(XGImage image, XGRect area, XGBoard *board) {
    if(!board || !validArea(image,area)) return 81;
    memset(board,0,sizeof(*board)); int ambiguous=0;
    for(int r=0;r<9;r++) for(int c=0;c<9;c++) {
        double x=(area.x+area.width*(c+.5)/9)*image.width;
        double y=(area.y+area.height*(r+.5)/9)*image.height;
        int hits=0;
        for(int dy=-1;dy<=1;dy++) for(int dx=-1;dx<=1;dx++)
            hits+=pixel(image,(int)(x+dx*area.width*image.width/45),
                (int)(y+dy*area.height*image.height/45),false);
        board->cells[r*9+c]=hits>=3;
        if(hits==2 || hits==3) ambiguous++;
    }
    return ambiguous;
}
bool XGScanPiece(XGImage image, XGRect area, double cellWidth, double cellHeight,
                XGPiece *piece, double *touchX, double *touchY) {
    if(!piece || !touchX || !touchY || !validArea(image,area) ||
       !isfinite(cellWidth) || !isfinite(cellHeight) || cellWidth<=0 || cellHeight<=0) return false;
    memset(piece,0,sizeof(*piece));
    int left=image.width, top=image.height, right=-1, bottom=-1;
    int x0=(int)ceil(area.x*image.width), y0=(int)ceil(area.y*image.height);
    int x1=(int)((area.x+area.width)*image.width), y1=(int)((area.y+area.height)*image.height);
    // Require local support to reject isolated sparkles and antialiasing noise.
    for(int y=y0+1;y<y1-1;y++) for(int x=x0+1;x<x1-1;x++)
        if(pixel(image,x,y,true) && pixel(image,x-1,y,true) && pixel(image,x+1,y,true) &&
           pixel(image,x,y-1,true) && pixel(image,x,y+1,true)) {
            left=minimum(left,x); right=maximum(right,x); top=minimum(top,y); bottom=maximum(bottom,y);
        }
    if(right<left) return true; // An empty slot is valid.
    double pitchX=cellWidth*image.width, pitchY=cellHeight*image.height;
    int cols=(int)lround((right-left+3)/pitchX), rows=(int)lround((bottom-top+3)/pitchY);
    if(cols<1 || cols>5 || rows<1 || rows>5) return false;
    if(fabs((right-left+3)/pitchX-cols)>.30 || fabs((bottom-top+3)/pitchY-rows)>.30) return false;
    double originX=(left+right+1-cols*pitchX)/2, originY=(top+bottom+1-rows*pitchY)/2;
    bool first=true;
    for(int r=0;r<rows;r++) for(int c=0;c<cols;c++) {
        double x=originX+(c+.5)*pitchX, y=originY+(r+.5)*pitchY; int hits=0;
        for(int dy=-1;dy<=1;dy++) for(int dx=-1;dx<=1;dx++)
            hits+=pixel(image,(int)(x+dx*pitchX*.18),(int)(y+dy*pitchY*.18),true);
        if(hits>0 && hits<6) return false;
        if(hits>=6) {
            piece->cells[r*5+c]=1;
            if(first) { *touchX=x/image.width; *touchY=y/image.height; first=false; }
        }
    }
    return !first;
}

static inline int xg_luma(XGImage img, int x, int y) {
    if (x < 0) x = 0;
    if (x >= img.width) x = img.width - 1;
    if (y < 0) y = 0;
    if (y >= img.height) y = img.height - 1;
    const uint8_t *p = img.rgba + (size_t)y * (size_t)img.stride + (size_t)x * 4u;
    return (p[0] * 77 + p[1] * 150 + p[2] * 29) >> 8;
}

static double xg_line_vgrad(XGImage img, int x, int y0, int y1, int step) {
    if (x <= 0 || x >= img.width - 1 || y1 <= y0) return 0.0;
    double sum = 0.0;
    int n = 0;
    for (int y = y0; y < y1; y += step) {
        int a = xg_luma(img, x - 1, y);
        int b = xg_luma(img, x, y);
        int c = xg_luma(img, x + 1, y);
        int d1 = abs(b - a);
        int d2 = abs(c - b);
        sum += (double)(d1 > d2 ? d1 : d2);
        n++;
    }
    return n > 0 ? sum / (double)n : 0.0;
}

static double xg_line_hgrad(XGImage img, int y, int x0, int x1, int step) {
    if (y <= 0 || y >= img.height - 1 || x1 <= x0) return 0.0;
    double sum = 0.0;
    int n = 0;
    for (int x = x0; x < x1; x += step) {
        int a = xg_luma(img, x, y - 1);
        int b = xg_luma(img, x, y);
        int c = xg_luma(img, x, y + 1);
        int d1 = abs(b - a);
        int d2 = abs(c - b);
        sum += (double)(d1 > d2 ? d1 : d2);
        n++;
    }
    return n > 0 ? sum / (double)n : 0.0;
}

static double xg_clamp(double v, double lo, double hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static double xg_score_board_square(XGImage img, int bx, int by, int bw, int step) {
    if (bx < 2 || by < 2 || bx + bw >= img.width - 2 || by + bw >= img.height - 2 || bw < 54) {
        return -1e9;
    }
    double vgs[10], hgs[10];
    for (int k = 0; k <= 9; k++) {
        int gx = bx + (k * bw + 4) / 9;
        int gy = by + (k * bw + 4) / 9;
        vgs[k] = xg_line_vgrad(img, gx, by + 2, by + bw - 2, step);
        hgs[k] = xg_line_hgrad(img, gy, bx + 2, bx + bw - 2, step);
    }
    double midV = 0.0, midH = 0.0;
    for (int k = 0; k < 9; k++) {
        int mx = bx + ((2 * k + 1) * bw + 9) / 18;
        int my = by + ((2 * k + 1) * bw + 9) / 18;
        midV += xg_line_vgrad(img, mx, by + 2, by + bw - 2, step);
        midH += xg_line_hgrad(img, my, bx + 2, bx + bw - 2, step);
    }
    midV /= 9.0;
    midH /= 9.0;

    // A real 9x9 board has a closed 4-sided frame plus consistent subtle interior grid seams.
    // Clamping each line prevents 1-2 bright UI icons/text bars from overpowering 20 grid lines.
    double bL = fmin(vgs[0], 26.0);
    double bR = fmin(vgs[9], 26.0);
    double bT = fmin(hgs[0], 26.0);
    double bB = fmin(hgs[9], 26.0);
    double minBorder = fmin(fmin(bL, bR), fmin(bT, bB));
    double avgBorder = 0.25 * (bL + bR + bT + bB);

    double inner = 0.0;
    int innerHits = 0;
    for (int k = 1; k <= 8; k++) {
        double wt = (k == 3 || k == 6) ? 1.5 : 1.0;
        double dv = vgs[k] - midV;
        double dh = hgs[k] - midH;
        if (dv > 0.25) innerHits++;
        if (dh > 0.25) innerHits++;
        inner += (xg_clamp(dv, -4.0, 12.0) + xg_clamp(dh, -4.0, 12.0)) * wt;
    }
    return minBorder * 2.2 + avgBorder * 0.6 + (inner / 16.0) * 3.0 + (double)innerHits * 0.45 - 0.6 * (midV + midH);
}

static double xg_score_ds_square(const int *vPref, const int *hPref, int w, int h, int bx, int by, int bw) {
    if (bx < 1 || by < 1 || bx + bw >= w - 1 || by + bw >= h - 1 || bw < 45) {
        return -1e9;
    }
    int y0 = by + 2, y1 = by + bw - 2;
    int x0 = bx + 2, x1 = bx + bw - 2;
    int span = y1 - y0;
    if (span <= 4) return -1e9;
    double inv = 1.0 / (double)span;
    int hp1 = h + 1;
    int wp1 = w + 1;

    double vgs[10], hgs[10];
    for (int k = 0; k <= 9; k++) {
        int gx = bx + (k * bw + 4) / 9;
        int gy = by + (k * bw + 4) / 9;
        if (k == 0 || k == 9) {
            double bestV = 0.0, bestH = 0.0;
            for (int d = -1; d <= 1; d++) {
                int rx = gx + d;
                if (rx >= 1 && rx < w - 1) {
                    double v = (double)(vPref[rx * hp1 + y1] - vPref[rx * hp1 + y0]) * inv;
                    if (v > bestV) bestV = v;
                }
                int ry = gy + d;
                if (ry >= 1 && ry < h - 1) {
                    double u = (double)(hPref[ry * wp1 + x1] - hPref[ry * wp1 + x0]) * inv;
                    if (u > bestH) bestH = u;
                }
            }
            vgs[k] = bestV;
            hgs[k] = bestH;
        } else {
            vgs[k] = (double)(vPref[gx * hp1 + y1] - vPref[gx * hp1 + y0]) * inv;
            hgs[k] = (double)(hPref[gy * wp1 + x1] - hPref[gy * wp1 + x0]) * inv;
        }
    }
    double midV = 0.0, midH = 0.0;
    for (int k = 0; k < 9; k++) {
        int mx = bx + ((2 * k + 1) * bw + 9) / 18;
        int my = by + ((2 * k + 1) * bw + 9) / 18;
        midV += (double)(vPref[mx * hp1 + y1] - vPref[mx * hp1 + y0]) * inv;
        midH += (double)(hPref[my * wp1 + x1] - hPref[my * wp1 + x0]) * inv;
    }
    midV /= 9.0;
    midH /= 9.0;

    double bL = fmin(vgs[0], 26.0);
    double bR = fmin(vgs[9], 26.0);
    double bT = fmin(hgs[0], 26.0);
    double bB = fmin(hgs[9], 26.0);
    double minBorder = fmin(fmin(bL, bR), fmin(bT, bB));
    double avgBorder = 0.25 * (bL + bR + bT + bB);

    double inner = 0.0;
    int innerHits = 0;
    for (int k = 1; k <= 8; k++) {
        double wt = (k == 3 || k == 6) ? 1.5 : 1.0;
        double dv = vgs[k] - midV;
        double dh = hgs[k] - midH;
        if (dv > 0.25) innerHits++;
        if (dh > 0.25) innerHits++;
        inner += (xg_clamp(dv, -4.0, 12.0) + xg_clamp(dh, -4.0, 12.0)) * wt;
    }
    return minBorder * 2.2 + avgBorder * 0.6 + (inner / 16.0) * 3.0 + (double)innerHits * 0.45 - 0.6 * (midV + midH);
}

typedef struct {
    double score;
    int bx, by, bw;
} XGBoardCand;

static bool xg_try_build_layout(XGImage image, int fBx, int fBy, int fBw, XGLayout *out) {
    int W = image.width, H = image.height;
    XGRect boardRect = {
        (double)fBx / (double)W,
        (double)fBy / (double)H,
        (double)fBw / (double)W,
        (double)fBw / (double)H
    };
    XGBoard scannedBoard = {{0}};
    if (XGScanBoard(image, boardRect, &scannedBoard) > 2) {
        return false;
    }

    // Locate the 3 piece trays directly below the 9x9 board using board-relative proportions
    // so short/wide/landscape windows never bleed down into the game's bottom action buttons.
    double trayTop = boardRect.y + boardRect.height + 0.025 * boardRect.height;
    double trayBottom = boardRect.y + boardRect.height + 0.44 * boardRect.height;
    if (trayBottom > 0.97) trayBottom = 0.97;
    if (trayBottom - trayTop < 0.12 * boardRect.height) return false;

    double trayLeft = boardRect.x - 0.025 * boardRect.width;
    double trayRight = boardRect.x + boardRect.width + 0.025 * boardRect.width;
    if (trayLeft < 0.0) trayLeft = 0.0;
    if (trayRight > 1.0) trayRight = 1.0;

    // Tighten vertical tray bounds around detected piece pixels when present.
    int pxTop = H, pxBottom = -1;
    int ty0 = (int)(trayTop * H), ty1 = (int)(trayBottom * H);
    int tx0 = (int)(trayLeft * W), tx1 = (int)(trayRight * W);
    for (int y = ty0 + 1; y < ty1 - 1; y++) {
        for (int x = tx0 + 1; x < tx1 - 1; x++) {
            if (pixel(image, x, y, true) && pixel(image, x - 1, y, true) && pixel(image, x + 1, y, true)) {
                if (y < pxTop) pxTop = y;
                if (y > pxBottom) pxBottom = y;
            }
        }
    }
    if (pxBottom > pxTop + 4) {
        double pad = 0.04 * boardRect.height;
        double nt = (double)pxTop / (double)H - pad;
        double nb = (double)(pxBottom + 1) / (double)H + pad;
        if (nt > trayTop) trayTop = nt;
        if (nb < trayBottom) trayBottom = nb;
    }

    double slotW = (trayRight - trayLeft) / 3.0;
    double slotH = trayBottom - trayTop;
    XGRect slots[3];
    for (int i = 0; i < 3; i++) {
        slots[i] = (XGRect){ trayLeft + slotW * i, trayTop, slotW, slotH };
    }

    // Auto-select tray cell pitch as a fraction of the board's cell size (typically 0.48..0.64).
    // Score by grid quantization fit and dark seam contrast between adjacent cells (never by raw
    // cell count, which biases toward over-splitting 4x1 into 5x1).
    double boardCellPx = (double)fBw / 9.0;
    double bestRatio = 0.53;
    double bestRatioScore = -1e9;
    XGPiece bestPieces[3] = {{{0}}};
    double bestTX[3] = {0}, bestTY[3] = {0};
    int bestPieceCount = 0;
    bool foundValidRatio = false;

    for (int ri = 44; ri <= 72; ri++) {
        double ratio = (double)ri / 100.0;
        double cw = (boardCellPx * ratio) / (double)W;
        double ch = (boardCellPx * ratio) / (double)H;
        double pitchX = cw * (double)W;
        double pitchY = ch * (double)H;
        XGPiece candPieces[3];
        double candTX[3] = {0}, candTY[3] = {0};
        bool allOk = true;
        int nonEmpty = 0;
        double totalFitErr = 0.0;
        double seamSum = 0.0;
        int seamCount = 0;
        for (int i = 0; i < 3; i++) {
            if (!XGScanPiece(image, slots[i], cw, ch, &candPieces[i], &candTX[i], &candTY[i])) {
                allOk = false;
                break;
            }
            int cells = 0, maxR = -1, maxC = -1;
            for (int r = 0; r < 5; r++) {
                for (int c = 0; c < 5; c++) {
                    if (candPieces[i].cells[r * 5 + c]) {
                        cells++;
                        if (r > maxR) maxR = r;
                        if (c > maxC) maxC = c;
                    }
                }
            }
            if (cells > 0) {
                nonEmpty++;
                int rows = maxR + 1, cols = maxC + 1;
                int left = W, top = H, right = -1, bottom = -1;
                int x0 = (int)ceil(slots[i].x * W), y0 = (int)ceil(slots[i].y * H);
                int x1 = (int)((slots[i].x + slots[i].width) * W), y1 = (int)((slots[i].y + slots[i].height) * H);
                for (int y = y0 + 1; y < y1 - 1; y++) {
                    for (int x = x0 + 1; x < x1 - 1; x++) {
                        if (pixel(image, x, y, true) && pixel(image, x - 1, y, true) && pixel(image, x + 1, y, true) &&
                            pixel(image, x, y - 1, true) && pixel(image, x, y + 1, true)) {
                            left = minimum(left, x);
                            right = maximum(right, x);
                            top = minimum(top, y);
                            bottom = maximum(bottom, y);
                        }
                    }
                }
                if (right >= left) {
                    totalFitErr += fabs((double)(right - left + 3) / pitchX - (double)cols);
                    totalFitErr += fabs((double)(bottom - top + 3) / pitchY - (double)rows);
                    double originX = (double)(left + right + 1 - cols * pitchX) / 2.0;
                    double originY = (double)(top + bottom + 1 - rows * pitchY) / 2.0;
                    for (int r = 0; r < rows; r++) {
                        for (int c = 0; c < cols; c++) {
                            if (!candPieces[i].cells[r * 5 + c]) continue;
                            int cx = (int)(originX + ((double)c + 0.5) * pitchX);
                            int cy = (int)(originY + ((double)r + 0.5) * pitchY);
                            int cl = xg_luma(image, cx, cy);
                            if (r + 1 < rows && candPieces[i].cells[(r + 1) * 5 + c]) {
                                int sy = (int)(originY + (double)(r + 1) * pitchY);
                                int sl = minimum(xg_luma(image, cx, sy - 1),
                                    minimum(xg_luma(image, cx, sy), xg_luma(image, cx, sy + 1)));
                                int cl2 = xg_luma(image, cx, (int)(originY + ((double)r + 1.5) * pitchY));
                                seamSum += 0.5 * (double)(cl + cl2) - (double)sl;
                                seamCount++;
                            }
                            if (c + 1 < cols && candPieces[i].cells[r * 5 + c + 1]) {
                                int sx = (int)(originX + (double)(c + 1) * pitchX);
                                int sl = minimum(xg_luma(image, sx - 1, cy),
                                    minimum(xg_luma(image, sx, cy), xg_luma(image, sx + 1, cy)));
                                int cl2 = xg_luma(image, (int)(originX + ((double)c + 1.5) * pitchX), cy);
                                seamSum += 0.5 * (double)(cl + cl2) - (double)sl;
                                seamCount++;
                            }
                        }
                    }
                }
            }
        }
        if (!allOk) continue;
        double avgFitErr = nonEmpty > 0 ? totalFitErr / (double)nonEmpty : 0.0;
        double avgSeam = seamCount > 0 ? seamSum / (double)seamCount : 0.0;
        double score = (double)nonEmpty * 100.0 - avgFitErr * 35.0 + avgSeam * 0.6 - fabs(ratio - 0.53) * 18.0;
        if (!foundValidRatio || score > bestRatioScore) {
            foundValidRatio = true;
            bestRatioScore = score;
            bestRatio = ratio;
            memcpy(bestPieces, candPieces, sizeof(bestPieces));
            memcpy(bestTX, candTX, sizeof(bestTX));
            memcpy(bestTY, candTY, sizeof(bestTY));
            bestPieceCount = nonEmpty;
        }
    }

    if (!foundValidRatio) {
        return false;
    }

    memset(out, 0, sizeof(*out));
    out->board = boardRect;
    memcpy(out->slots, slots, sizeof(slots));
    out->cellWidth = (boardCellPx * bestRatio) / (double)W;
    out->cellHeight = (boardCellPx * bestRatio) / (double)H;
    out->scannedBoard = scannedBoard;
    memcpy(out->pieces, bestPieces, sizeof(bestPieces));
    memcpy(out->touchX, bestTX, sizeof(bestTX));
    memcpy(out->touchY, bestTY, sizeof(bestTY));
    out->pieceCount = bestPieceCount;
    return true;
}

bool XGDetectLayout(XGImage image, XGLayout *layout) {
    if (!layout || !image.rgba || image.width < 90 || image.height < 120 || image.stride < image.width * 4) {
        return false;
    }
    memset(layout, 0, sizeof(*layout));

    int W = image.width;
    int H = image.height;
    int maxDim = maximum(W, H);
    int ds = maximum(1, (maxDim + 399) / 400);
    int w = W / ds;
    int h = H / ds;
    if (w < 60 || h < 80) {
        ds = 1;
        w = W;
        h = H;
    }

    size_t lumaCount = (size_t)w * (size_t)h;
    int hp1 = h + 1;
    int wp1 = w + 1;
    uint8_t *luma = malloc(lumaCount);
    int *vPref = calloc((size_t)w * (size_t)hp1, sizeof(int));
    int *hPref = calloc((size_t)h * (size_t)wp1, sizeof(int));
    if (!luma || !vPref || !hPref) {
        free(luma);
        free(vPref);
        free(hPref);
        return false;
    }

    for (int y = 0; y < h; y++) {
        int sy = y * ds;
        for (int x = 0; x < w; x++) {
            luma[(size_t)y * (size_t)w + (size_t)x] = (uint8_t)xg_luma(image, x * ds, sy);
        }
    }
    for (int y = 0; y < h; y++) {
        int yOff = y * w;
        int hOff = y * wp1;
        int sH = 0;
        for (int x = 0; x < w; x++) {
            int c = luma[yOff + x];
            int vg = 0;
            if (x > 0 && x < w - 1) {
                int d1 = abs(c - (int)luma[yOff + x - 1]);
                int d2 = abs((int)luma[yOff + x + 1] - c);
                vg = d1 > d2 ? d1 : d2;
            }
            vPref[x * hp1 + y + 1] = vPref[x * hp1 + y] + vg;

            int hg = 0;
            if (y > 0 && y < h - 1) {
                int d1 = abs(c - (int)luma[(y - 1) * w + x]);
                int d2 = abs((int)luma[(y + 1) * w + x] - c);
                hg = d1 > d2 ? d1 : d2;
            }
            sH += hg;
            hPref[hOff + x + 1] = sH;
        }
    }

    // Wide multi-aspect search supports fullscreen, 2:3 / 1:1 / landscape windowed mode,
    // and small resized floating windows where the 9x9 board occupies 34%..98% of min(W,H).
    int minDim = minimum(w, h);
    int minBw = maximum(45, (int)(minDim * 0.34));
    int maxBw = minimum((int)(w * 0.98), (int)(h * 0.74));
    if (minBw > maxBw) minBw = maximum(45, (int)(maxBw * 0.75));
    if (maxBw < 45) {
        free(luma);
        free(vPref);
        free(hPref);
        return false;
    }

    // Collect top distinct board candidates so tray-piece validation breaks any UI-clutter ambiguity.
    XGBoardCand top[8];
    int topCount = 0;
    int yMin = maximum(1, (int)(h * 0.04));
    int yMaxBase = (int)(h * 0.52);

    for (int bw = minBw; bw <= maxBw; bw += 2) {
        int maxY = minimum(yMaxBase, h - bw - maximum(4, (int)(bw * 0.16)));
        if (maxY < yMin) continue;
        int centerBx = (w - bw) / 2;
        int xSpan = maximum(4, w / 8);
        int xStart = maximum(1, centerBx - xSpan);
        int xEnd = minimum(w - bw - 1, centerBx + xSpan);
        for (int by = yMin; by <= maxY; by += 2) {
            for (int bx = xStart; bx <= xEnd; bx += 2) {
                double sc = xg_score_ds_square(vPref, hPref, w, h, bx, by, bw);
                if (sc < 12.0) continue;
                int overlapIdx = -1;
                for (int i = 0; i < topCount; i++) {
                    int tol = maximum(6, bw / 7);
                    if (abs(bx - top[i].bx) <= tol && abs(by - top[i].by) <= tol && abs(bw - top[i].bw) <= tol) {
                        overlapIdx = i;
                        break;
                    }
                }
                if (overlapIdx >= 0) {
                    if (sc > top[overlapIdx].score) {
                        top[overlapIdx] = (XGBoardCand){ sc, bx, by, bw };
                    }
                } else if (topCount < 8) {
                    top[topCount++] = (XGBoardCand){ sc, bx, by, bw };
                } else {
                    int worst = 0;
                    for (int i = 1; i < 8; i++) {
                        if (top[i].score < top[worst].score) worst = i;
                    }
                    if (sc > top[worst].score) {
                        top[worst] = (XGBoardCand){ sc, bx, by, bw };
                    }
                }
            }
        }
    }

    // Refine each candidate to 1px in downscaled space.
    for (int i = 0; i < topCount; i++) {
        int b0x = top[i].bx, b0y = top[i].by, b0w = top[i].bw;
        for (int bw = maximum(45, b0w - 3); bw <= minimum(maxBw, b0w + 3); bw++) {
            for (int by = maximum(1, b0y - 3); by <= minimum(h - bw - 1, b0y + 3); by++) {
                for (int bx = maximum(1, b0x - 3); bx <= minimum(w - bw - 1, b0x + 3); bx++) {
                    double sc = xg_score_ds_square(vPref, hPref, w, h, bx, by, bw);
                    if (sc > top[i].score) {
                        top[i] = (XGBoardCand){ sc, bx, by, bw };
                    }
                }
            }
        }
    }

    free(luma);
    free(vPref);
    free(hPref);

    if (topCount == 0) {
        return false;
    }

    // Evaluate each distinct candidate at full resolution with board + 3-tray validation.
    int fullMaxBw = minimum((int)(W * 0.98), (int)(H * 0.76));
    double bestTotal = -1e9;
    bool foundAny = false;
    XGLayout bestLayout = {0};

    for (int i = 0; i < topCount; i++) {
        int baseBx = top[i].bx * ds;
        int baseBy = top[i].by * ds;
        int baseBw = top[i].bw * ds;
        int fBx = baseBx, fBy = baseBy, fBw = baseBw;
        int fineR = ds + 1;
        int fineSample = maximum(1, fBw / 90);
        double fScore = -1e9;
        for (int bw = maximum(54, baseBw - fineR); bw <= minimum(fullMaxBw, baseBw + fineR); bw++) {
            for (int by = maximum(2, baseBy - fineR); by <= minimum(H - bw - 2, baseBy + fineR); by++) {
                for (int bx = maximum(2, baseBx - fineR); bx <= minimum(W - bw - 2, baseBx + fineR); bx++) {
                    double sc = xg_score_board_square(image, bx, by, bw, fineSample);
                    if (sc > fScore) {
                        fScore = sc;
                        fBx = bx;
                        fBy = by;
                        fBw = bw;
                    }
                }
            }
        }
        if (fBw < 54 || fScore < 10.0) continue;
        XGLayout cand = {0};
        if (!xg_try_build_layout(image, fBx, fBy, fBw, &cand)) continue;
        // Strongly reward candidates that actually have playable pieces in the 3 trays below.
        double total = fScore + (cand.pieceCount > 0 ? 45.0 + (double)cand.pieceCount * 10.0 : 0.0);
        if (!foundAny || total > bestTotal) {
            foundAny = true;
            bestTotal = total;
            bestLayout = cand;
        }
    }

    if (!foundAny) {
        return false;
    }
    *layout = bestLayout;
    return true;
}
