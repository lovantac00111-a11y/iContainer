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
static void autoDetectTests(void) {
    int W=360, H=780;
    uint8_t *pixels=calloc((size_t)W*H,4); assert(pixels);
    // Dark slate background.
    for(int y=0;y<H;y++) for(int x=0;x<W;x++) {
        int p=(y*W+x)*4; pixels[p]=18; pixels[p+1]=24; pixels[p+2]=36; pixels[p+3]=255;
    }
    // 9x9 board centered at bx=27, by=150, bw=306 (cell=34px) with crisp cell grid lines.
    int bx=27, by=150, bw=306, cell=34;
    for(int r=0;r<9;r++) for(int c=0;c<9;c++) {
        int x0=bx+c*cell, y0=by+r*cell;
        int darkBox=((r/3+c/3)%2)==0;
        for(int dy=0;dy<cell;dy++) for(int dx=0;dx<cell;dx++) {
            int p=((y0+dy)*W+(x0+dx))*4;
            bool seam=(dx==0 || dy==0 || dx==cell-1 || dy==cell-1);
            if(seam) { pixels[p]=10; pixels[p+1]=12; pixels[p+2]=18; }
            else if(darkBox) { pixels[p]=38; pixels[p+1]=44; pixels[p+2]=58; }
            else { pixels[p]=46; pixels[p+1]=54; pixels[p+2]=70; }
            pixels[p+3]=255;
        }
    }
    // Place 2 filled orange blocks on board at (2,3) and (5,6).
    rectangle(pixels,W,bx+3*cell+3,by+2*cell+3,cell-6,cell-6);
    rectangle(pixels,W,bx+6*cell+3,by+5*cell+3,cell-6,cell-6);
    // Draw 3 tray pieces below board (pitch = 18px ~= 0.53 * 34px).
    int pitch=18, ty=510;
    // Slot 0: 2x1 horizontal piece
    rectangle(pixels,W,52,ty,pitch-2,pitch-2);
    rectangle(pixels,W,52+pitch,ty,pitch-2,pitch-2);
    // Slot 1: 4x1 vertical piece (must decode as 4x1, never over-split to 5x1)
    for(int k=0;k<4;k++) rectangle(pixels,W,171,ty+k*pitch,pitch-2,pitch-2);
    // Slot 2: L piece (3 cells)
    rectangle(pixels,W,268,ty,pitch-2,pitch-2);
    rectangle(pixels,W,268,ty+pitch,pitch-2,pitch-2);
    rectangle(pixels,W,268+pitch,ty+pitch,pitch-2,pitch-2);

    XGImage img={pixels,W,H,W*4};
    XGLayout detected={0};
    assert(XGDetectLayout(img,&detected));
    assert(fabs(detected.board.x*W-bx)<=3.0);
    assert(fabs(detected.board.y*H-by)<=3.0);
    assert(fabs(detected.board.width*W-bw)<=4.0);
    assert(count(detected.scannedBoard)==2 && detected.scannedBoard.cells[2*9+3] && detected.scannedBoard.cells[5*9+6]);
    assert(detected.pieceCount==3);
    assert(detected.pieces[0].cells[0] && detected.pieces[0].cells[1] && !detected.pieces[0].cells[2]);
    assert(detected.pieces[1].cells[0] && detected.pieces[1].cells[5] && detected.pieces[1].cells[10] && detected.pieces[1].cells[15] && !detected.pieces[1].cells[20]);
    assert(detected.pieces[2].cells[0] && detected.pieces[2].cells[5] && detected.pieces[2].cells[6] && !detected.pieces[2].cells[1]);
    // Verify XGFindActualPlacement detects shifted landing and line-clear landing.
    XGBoard shifted={0};
    assert(XGPlace(detected.scannedBoard,detected.pieces[1],1,4,&shifted));
    int ar=-1, ac=-1;
    assert(XGFindActualPlacement(detected.scannedBoard,shifted,detected.pieces[1],3,4,&ar,&ac));
    assert(ar==1 && ac==4);
    XGBoard almostRow={0}, cleared={0};
    for(int c=0;c<8;c++) almostRow.cells[c]=1;
    assert(XGPlace(almostRow,single(),0,8,&cleared));
    assert(XGFindActualPlacement(almostRow,cleared,single(),2,8,&ar,&ac));
    assert(ar==0 && ac==8);
    free(pixels);

    // Windowed-mode tests: 2:3 (320x480), landscape (480x320), AND subtle dark-green
    // 9:20 windowed board (364x816) with high-contrast top reward icons/text distractors
    // matching real Wisdom of Ants windowed screenshots.
    const int winCases[][5] = {
        // W, H, bx, by, cell (bw = 9*cell)
        {320, 480, 56, 100, 23},
        {480, 320, 170, 66, 16},
        {364, 816, 11, 146, 38},
    };
    for(int t=0;t<3;t++) {
        int wW=winCases[t][0], wH=winCases[t][1], wBx=winCases[t][2], wBy=winCases[t][3], wCell=winCases[t][4];
        int wBw=wCell*9;
        uint8_t *wp=calloc((size_t)wW*wH,4); assert(wp);
        for(int y=0;y<wH;y++) for(int x=0;x<wW;x++) {
            int p=(y*wW+x)*4; wp[p]=18; wp[p+1]=24; wp[p+2]=22; wp[p+3]=255;
        }
        // High-contrast top reward chest / score UI distractors above the board!
        if(t==2) {
            for(int i=0;i<5;i++) {
                int rx=20+i*72, ry=34;
                for(int dy=0;dy<34;dy++) for(int dx=0;dx<34;dx++) {
                    int p=((ry+dy)*wW+(rx+dx))*4;
                    bool edge=(dx<2 || dy<2 || dx>=32 || dy>=32);
                    wp[p]=edge?230:190; wp[p+1]=edge?210:150; wp[p+2]=edge?120:60; wp[p+3]=255;
                }
            }
            for(int x=120;x<244;x++) for(int y=104;y<122;y++) {
                int p=(y*wW+x)*4;
                wp[p]=wp[p+1]=wp[p+2]=((x/6)%2)?220:30; wp[p+3]=255;
            }
        }
        // Outer green frame around the 9x9 board
        for(int y=wBy-4;y<wBy+wBw+4;y++) for(int x=wBx-4;x<wBx+wBw+4;x++) {
            if(x<0 || y<0 || x>=wW || y>=wH) continue;
            if(x<wBx || x>=wBx+wBw || y<wBy || y>=wBy+wBw) {
                int p=(y*wW+x)*4; wp[p]=48; wp[p+1]=60; wp[p+2]=46; wp[p+3]=255;
            }
        }
        for(int r=0;r<9;r++) for(int c=0;c<9;c++) {
            int x0=wBx+c*wCell, y0=wBy+r*wCell;
            int darkBox=((r/3+c/3)%2)==0;
            for(int dy=0;dy<wCell;dy++) for(int dx=0;dx<wCell;dx++) {
                int p=((y0+dy)*wW+(x0+dx))*4;
                bool seam=(dx==0 || dy==0 || dx==wCell-1 || dy==wCell-1);
                if(t==2) {
                    // Subtle real-game dark-green contrast (~3..6 luma interior seams!)
                    if(seam) { wp[p]=26; wp[p+1]=32; wp[p+2]=26; }
                    else if(darkBox) { wp[p]=32; wp[p+1]=39; wp[p+2]=32; }
                    else { wp[p]=42; wp[p+1]=52; wp[p+2]=42; }
                } else {
                    if(seam) { wp[p]=10; wp[p+1]=12; wp[p+2]=18; }
                    else if(darkBox) { wp[p]=38; wp[p+1]=44; wp[p+2]=58; }
                    else { wp[p]=46; wp[p+1]=54; wp[p+2]=70; }
                }
                wp[p+3]=255;
            }
        }
        // Filled block at (1,2)
        rectangle(wp,wW,wBx+2*wCell+2,wBy+1*wCell+2,wCell-4,wCell-4);
        // Tray 2x1 piece in slot 1 below board
        int wpitch=(int)lround(wCell*0.54);
        int wty=wBy+wBw+(int)(wBw*0.12);
        int wtx=wBx+wBw/2-wpitch;
        rectangle(wp,wW,wtx,wty,wpitch-2,wpitch-2);
        rectangle(wp,wW,wtx+wpitch,wty,wpitch-2,wpitch-2);
        // Bright orange bottom button bar well below trays (must NOT corrupt tray scan)
        int btnY=wBy+wBw+(int)(wBw*0.58);
        if(btnY+10<wH) rectangle(wp,wW,wBx,btnY,wBw,8);

        XGImage wimg={wp,wW,wH,wW*4};
        XGLayout wdet={0};
        assert(XGDetectLayout(wimg,&wdet));
        assert(fabs(wdet.board.x*wW-wBx)<=3.0);
        assert(fabs(wdet.board.y*wH-wBy)<=3.0);
        assert(fabs(wdet.board.width*wW-wBw)<=4.0);
        assert(count(wdet.scannedBoard)==1 && wdet.scannedBoard.cells[1*9+2]);
        assert(wdet.pieceCount==1 && wdet.pieces[1].cells[0] && wdet.pieces[1].cells[1] && !wdet.pieces[1].cells[2]);
        free(wp);
    }
}
int main(void) {
    viewportTests(); placementTests(); solverTests(); scannerTests(); autoDetectTests();
    puts("PASS: 9:20 viewport mapping, placement, simultaneous clearing, bounded solver replay, RGB scanner & auto layout detection");
    return 0;
}
