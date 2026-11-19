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
