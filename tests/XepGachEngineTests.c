#include "../TweakLoader/XepGachEngine.h"
#include <assert.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <math.h>

static void viewportTests(void) {
    const double dimensions[][2]={{360,800},{390,844},{400,1000},{800,400},{180,400}};
    for(int i=0;i<5;i++) {
        double w=dimensions[i][0],h=dimensions[i][1];
        XGRect a=XGGameViewport(w,h);
        assert(fabs(a.width*w/(a.height*h)-XG_GAME_ASPECT)<1e-9);
        assert(fabs(a.x+a.width/2-.5)<1e-9 && fabs(a.y+a.height/2-.5)<1e-9);
        assert(a.x>=0 && a.y>=0 && a.x+a.width<=1 && a.y+a.height<=1);
        // Resizing the same viewport uniformly preserves normalized touch positions.
        XGRect resized=XGGameViewport(w*.6,h*.6);
        assert(fabs(a.x+a.width*.3-(resized.x+resized.width*.3))<1e-9);
        assert(fabs(a.y+a.height*.7-(resized.y+resized.height*.7))<1e-9);
    }
    assert(XGGameViewport(0,800).width==0);
}

static XGPiece single(void) { XGPiece p={{1}}; return p; }
static int count(XGBoard b) { int n=0; for(int i=0;i<81;i++) n+=!!b.cells[i]; return n; }
static void placementTests(void) {
    XGBoard b={{0}}, out;
    for(int i=0;i<8;i++) b.cells[i]=1;
    assert(XGPlace(b,single(),0,8,&out)); assert(count(out)==0);
    b=(XGBoard){{0}};
    for(int i=0;i<8;i++) b.cells[i*9]=1;
    assert(XGPlace(b,single(),8,0,&out)); assert(count(out)==0);
    b=(XGBoard){{0}};
    for(int r=0;r<3;r++) for(int c=0;c<3;c++) b.cells[r*9+c]=1;
    b.cells[20]=0;
    assert(XGPlace(b,single(),2,2,&out)); assert(count(out)==0);
    // Completing row + column + box must clear their union simultaneously.
    b=(XGBoard){{0}};
    for(int i=0;i<9;i++) { b.cells[i]=1; b.cells[i*9]=1; }
    for(int r=0;r<3;r++) for(int c=0;c<3;c++) b.cells[r*9+c]=1;
    b.cells[0]=0;
    assert(XGPlace(b,single(),0,0,&out)); assert(count(out)==0);
    assert(!XGPlace(b,single(),0,1,&out));
    assert(!XGPlace(b,single(),-1,0,&out));
    XGPiece wide={{1,1}};
    assert(!XGPlace(b,wide,8,8,&out));
    assert(!XGPlace(b,(XGPiece){{0}},8,8,&out));
    XGPiece offset={{0}}; offset.cells[12]=1; offset.cells[13]=1;
    XGPiece normalized=XGNormalize(offset);
    assert(normalized.cells[0] && normalized.cells[1]);
}
static XGBoard referencePlace(XGBoard board,XGPiece p,int row,int col) {
    for(int r=0;r<5;r++) for(int c=0;c<5;c++) if(p.cells[r*5+c]) board.cells[(row+r)*9+col+c]=1;
    XGBoard before=board;
    for(int i=0;i<27;i++) {
        int cells[9],full=1;
        for(int j=0;j<9;j++) {
            cells[j]=i<9 ? i*9+j : (i<18 ? j*9+i-9 : ((i-18)/3*3+j/3)*9+(i-18)%3*3+j%3);
            full &= before.cells[cells[j]]!=0;
        }
        if(full) for(int j=0;j<9;j++) board.cells[cells[j]]=0;
    }
    return board;
}
static void solverTests(void) {
    srand(71);
    for(int trial=0;trial<50;trial++) {
        XGBoard b={{0}}; for(int i=0;i<81;i++) b.cells[i]=rand()%100<38;
        XGPiece pieces[3]={single(),{{1,1}},{{1,0,0,0,0,1}}};
        XGPlan plan=XGSolve(b,pieces,3000);
        if(!plan.count) continue;
        assert(plan.count==3); unsigned used=0;
        for(int i=0;i<plan.count;i++) {
            XGMove m=plan.moves[i];
            assert(m.slot>=0 && m.slot<3 && !(used & (1u<<m.slot))); used |= 1u<<m.slot;
            assert(!memcmp(&b,&m.before,sizeof(b)));
            for(int r=0;r<5;r++) for(int c=0;c<5;c++) if(pieces[m.slot].cells[r*5+c]) {
                assert(m.row+r<9 && m.col+c<9); assert(!b.cells[(m.row+r)*9+m.col+c]);
            }
            b=referencePlace(b,pieces[m.slot],m.row,m.col);
            assert(!memcmp(&b,&m.after,sizeof(b)));
        }
        assert(used==7);
    }
    XGBoard full; memset(&full,1,sizeof(full));
    XGPiece pieces[3]={single(),single(),single()};
    assert(XGSolve(full,pieces,2000).count==0);
    XGBoard empty={{0}}; XGPlan limited=XGSolve(empty,pieces,1);
    assert(limited.limited && limited.count==0);
    pieces[1]=(XGPiece){{0}}; pieces[2]=(XGPiece){{0}};
    assert(XGSolve(empty,pieces,2000).count==1);
    pieces[0]=(XGPiece){{1,1}}; pieces[1]=(XGPiece){{0}}; pieces[2]=single();
    full.cells[0]=0;
    XGPlan ordered=XGSolve(full,pieces,3000);
    assert(ordered.count==2 && ordered.moves[0].slot==2 && ordered.moves[1].slot==0);
}
static void rectangle(uint8_t *rgba,int width,int x,int y,int w,int h) {
    for(int r=y;r<y+h;r++) for(int c=x;c<x+w;c++) {
        int p=(r*width+c)*4; rgba[p]=200; rgba[p+1]=110; rgba[p+2]=50; rgba[p+3]=255;
    }
}
static void scannerTests(void) {
    assert(XGBoardPixel(200,110,50)); assert(!XGBoardPixel(20,20,20));
    assert(!XGPiecePixel(180,180,180)); assert(XGPiecePixel(200,110,50));
    for(int scale=1;scale<=3;scale++) {
        int width=360*scale,height=720*scale;
        uint8_t *pixels=calloc((size_t)width*height,4); assert(pixels);
        XGImage image={pixels,width,height,width*4};
        // Board occupies x=0..360, y=0..360. Cell 4,3 is full.
        rectangle(pixels,width,120*scale,160*scale,40*scale,40*scale);
        XGBoard board; assert(XGScanBoard(image,(XGRect){0,0,1,.5},&board)==0);
        assert(count(board)==1 && board.cells[4*9+3]);
        // Tray L piece, 20 px pitch, one-pixel borders.
        rectangle(pixels,width,21*scale,421*scale,18*scale,18*scale);
        rectangle(pixels,width,21*scale,441*scale,18*scale,18*scale);
        rectangle(pixels,width,41*scale,441*scale,18*scale,18*scale);
        XGPiece piece; double x=0,y=0;
        assert(XGScanPiece(image,(XGRect){0,.55,.3,.2},20.0/360,20.0/720,&piece,&x,&y));
        assert(piece.cells[0] && piece.cells[5] && piece.cells[6] && !piece.cells[1]);
        assert(x>.07 && x<.1 && y>.58 && y<.61);
        assert(!XGScanPiece(image,(XGRect){0,.55,.3,.2},2.0/360,2.0/720,&piece,&x,&y));
        assert(XGScanBoard(image,(XGRect){-.1,0,.5,.5},&board)==81);
        assert(XGScanPiece(image,(XGRect){.6,.6,.3,.2},20.0/360,20.0/720,&piece,&x,&y));
        for(int i=0;i<25;i++) assert(!piece.cells[i]);
        free(pixels);
    }
}
int main(void) {
    viewportTests(); placementTests(); solverTests(); scannerTests();
    puts("PASS: 9:20 viewport mapping, placement, simultaneous clearing, bounded solver replay, RGB scanner at 3 resolutions");
    return 0;
}
