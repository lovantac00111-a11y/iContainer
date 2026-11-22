#include "../TweakLoader/TriPeaksImage.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
static void fill(uint8_t *image,int width,int x,int y,int w,int h,int r,int g,int b) {
    for(int row=y;row<y+h;row++) for(int col=x;col<x+w;col++) {
        uint8_t *p=image+((size_t)row*width+col)*4;
        p[0]=(uint8_t)r; p[1]=(uint8_t)g; p[2]=(uint8_t)b; p[3]=255;
    }
}
static void testAutomaticLayout(void) {
    for(int scale=1;scale<=2;scale++) {
        int w=300*scale,h=600*scale;
        uint8_t *image=calloc((size_t)w*h,4); assert(image); TPLayout layout;
        assert(!TPDetectLayout(image,w,h,&layout));
        fill(image,w,215*scale,510*scale,45*scale,60*scale,255,255,255);
        fill(image,w,120*scale,180*scale,45*scale,60*scale,255,255,255);
        fill(image,w,50*scale,510*scale,130*scale,60*scale,140,70,180);
        assert(TPDetectLayout(image,w,h,&layout));
        assert(layout.target.x>.70 && layout.target.x<.73);
        assert(layout.stock.width>.40 && layout.stock.x<.18);
        assert(layout.board.y+layout.board.height<layout.target.y);
        fill(image,w,0,240*scale,45*scale,60*scale,255,255,255);
        fill(image,w,255*scale,240*scale,45*scale,60*scale,255,255,255);
        TPRect edgeFaces[8];
        int edgeCount=TPFindFaces(image,w,h,layout.board,layout.cardWidth,layout.cardHeight,edgeFaces,8);
        assert(edgeCount==3); // existing center card plus complete cards on both image edges
        int leftFound=0,rightFound=0;
        for(int i=0;i<edgeCount;i++) {
            if(edgeFaces[i].x<.01) leftFound=1;
            if(edgeFaces[i].x+edgeFaces[i].width>.99) rightFound=1;
        }
        assert(leftFound && rightFound);
        TPFace oriented[8];
        assert(TPFindOrientedFaces(image,w,h,layout.board,layout.cardWidth,layout.cardHeight,oriented,8)==3);
        assert(TPFindOrientedFaces(image,w,h,layout.board,layout.cardWidth,layout.cardHeight,oriented,2)==-1);
        fill(image,w,170*scale,430*scale,40*scale,54*scale,255,255,255);
        assert(!TPDetectLayout(image,w,h,&layout)); // two plausible targets: refuse
        free(image);
    }
}
static void testStockChanges(void) {
    uint8_t before[100*200*4]={0},after[100*200*4]={0};
    TPRect stock={.1,.8,.6,.15};
    fill(before,100,10,160,60,30,140,70,180);
    memcpy(after,before,sizeof(before));
    assert(!TPRegionChanged(before,after,100,200,stock)); // frozen frame
    fill(after,100,20,20,20,20,255,255,255);
    assert(!TPRegionChanged(before,after,100,200,stock)); // animation elsewhere
    fill(after,100,10,160,60,30,145,75,185);
    assert(!TPRegionChanged(before,after,100,200,stock)); // small color noise
    fill(after,100,10,160,5,30,0,90,0);
    assert(TPRegionChanged(before,after,100,200,stock)); // deck shrinks, rank can repeat
    assert(!TPRegionChanged(after,after,100,200,stock)); // new deck has settled
    assert(!TPRegionChanged(before,after,100,200,(TPRect){.9,.9,.3,.3}));
}
static void testSixNineShapes(void) {
    uint8_t six[100*240*4],nine[100*240*4],eight[100*240*4];
    memset(six,255,sizeof(six)); memset(nine,255,sizeof(nine)); memset(eight,255,sizeof(eight));
    fill(six,100,12,20,4,46,0,0,0);
    fill(six,100,12,43,20,23,0,0,0); fill(six,100,16,47,12,15,255,255,255);
    for(int y=20;y<66;y++) for(int x=12;x<32;x++)
        memcpy(nine+((size_t)y*100+x)*4,six+((size_t)(85-y)*100+43-x)*4,4);
    fill(eight,100,12,20,20,46,0,0,0);
    fill(eight,100,16,24,12,16,255,255,255); fill(eight,100,16,46,12,16,255,255,255);
    TPRect face={0,0,1,1};
    assert(TPReadSixNine(six,100,240,face)==6);
    assert(TPReadSixNine(nine,100,240,face)==9);
    assert(TPReadSixNine(eight,100,240,face)==0);
    memset(six,255,sizeof(six)); assert(TPReadSixNine(six,100,240,face)==0);
    assert(TPMatchRank(six,100,240,face)==0); // blank must never be a rank
    fill(six,100,0,0,100,240,140,70,180);
    assert(TPMatchRank(six,100,240,face)==0); // purple back must never be a rank
}
static void testOrientedGeometry(void) {
    TPFace a={.corners={{.1,.1},{.4,.1},{.4,.4},{.1,.4}}};
    TPFace b={.corners={{.3,.1},{.6,.1},{.6,.4},{.3,.4}}};
    assert(fabs(TPFaceOverlap(&a,&a)-.09)<1e-9);
    assert(fabs(TPFaceOverlap(&a,&b)-.03)<1e-9);
    assert(fabs(TPFaceOverlap(&a,&b)-TPFaceOverlap(&b,&a))<1e-9);
    TPFace tiltedA={.corners={{.1,.1},{.2,.1},{.8,.7},{.7,.7}}};
    TPFace tiltedB={.corners={{.1,.3},{.2,.3},{.8,.9},{.7,.9}}};
    assert(TPFaceOverlap(&tiltedA,&tiltedB)<1e-9); // bounding boxes overlap, actual cards don't
    assert(TPFindOrientedFaces(NULL,100,200,(TPRect){0,0,1,1},.2,.2,&a,1)==-1);
    uint8_t blank[100*200*4]={0},warped[96*128*4];
    assert(TPFindOrientedFaces(blank,100,200,(TPRect){0,0,1,1},.2,.2,&a,1)==0);
    assert(TPWarpFace(blank,100,200,&b,0,warped,96,128));
    assert(TPMatchOrientedRank(blank,100,200,&b)==0);
}
static TPFace revealFace(double x,double y,double angle) {
    TPFace face={0};double offsets[4][2]={{0,0},{60,0},{60,80},{0,80}};
    for(int i=0;i<4;i++) {
        double px=x+offsets[i][0]-250,py=y+offsets[i][1]-300;
        face.corners[i]=(TPPoint){(250+px*cos(angle)-py*sin(angle))/500,(300+px*sin(angle)+py*cos(angle))/1000};
    }
    return face;
}
static void paintRevealFace(uint8_t *image,int width,int height,TPFace face,int back) {
    double cx=0,cy=0;for(int i=0;i<4;i++) {cx+=face.corners[i].x/4;cy+=face.corners[i].y/4;}
    for(int y=0;y<height;y++) for(int x=0;x<width;x++) {
        double px=(x+.5)/width,py=(y+.5)/height;int inside=1,inner=1;
        for(int i=0;i<4;i++) {
            TPPoint p=face.corners[i],q=face.corners[(i+1)%4];
            if((q.x-p.x)*(py-p.y)-(q.y-p.y)*(px-p.x)<0) inside=0;
            p=(TPPoint){cx+(p.x-cx)*.94,cy+(p.y-cy)*.94};
            q=(TPPoint){cx+(q.x-cx)*.94,cy+(q.y-cy)*.94};
            if((q.x-p.x)*(py-p.y)-(q.y-p.y)*(px-p.x)<0) inner=0;
        }
        if(inside) {
            uint8_t *p=image+((size_t)y*width+x)*4;
            p[0]=(uint8_t)(back && inner ? 140:255);p[1]=(uint8_t)(back && inner ? 70:255);
            p[2]=(uint8_t)(back && inner ? 180:255);p[3]=255;
        }
    }
}
static void testRevealScores(void) {
    for(int scale=1;scale<=2;scale++) for(int rotation=0;rotation<3;rotation++) {
        int w=500*scale,h=1000*scale;double angle=rotation==0 ? 0:rotation==1 ? .3:1.5707963267948966;
        uint8_t *image=calloc((size_t)w*h,4);assert(image);
        TPRect board={0,.05,1,.75};int scores[2];
        TPFace open[2]={revealFace(50,250,angle),revealFace(300,250,angle)};
        paintRevealFace(image,w,h,revealFace(270,210,angle),1);
        paintRevealFace(image,w,h,revealFace(335,210,angle),1);
        paintRevealFace(image,w,h,open[0],0);paintRevealFace(image,w,h,open[1],0);
        TPScoreReveals(image,w,h,board,.12,.08,open,2,scores);
        assert(scores[0]==0 && scores[1]==2); // the second A immediately exposes two backs
        memset(image,0,(size_t)w*h*4);
        open[0]=revealFace(210,250,angle);open[1]=revealFace(270,250,angle);
        paintRevealFace(image,w,h,revealFace(240,210,angle),1);
        paintRevealFace(image,w,h,open[0],0);paintRevealFace(image,w,h,open[1],0);
        TPScoreReveals(image,w,h,board,.12,.08,open,2,scores);
        assert(scores[0]==0 && scores[1]==0); // two blockers: neither removal alone flips this back
        memset(image,0,(size_t)w*h*4);
        open[0]=revealFace(50,250,angle);open[1]=revealFace(300,250,angle);
        paintRevealFace(image,w,h,revealFace(270,170,angle),1);
        paintRevealFace(image,w,h,revealFace(270,210,angle),1);
        paintRevealFace(image,w,h,open[0],0);paintRevealFace(image,w,h,open[1],0);
        TPScoreReveals(image,w,h,board,.12,.08,open,2,scores);
        assert(scores[0]==0 && scores[1]==1); // deeper back remains covered by another back
        free(image);
    }
    int score=99;TPFace face=revealFace(50,250,0);
    assert(!TPScoreReveals(NULL,500,1000,(TPRect){0,0,1,1},.12,.08,&face,1,&score) && score==0);
    puts("PASS: reveal counts, shared blockers and layered backs at multiple sizes and rotations");
}
int main(int argc,char **argv) {
    testAutomaticLayout();
    testStockChanges();
    testSixNineShapes();
    testOrientedGeometry();
    testRevealScores();
    uint8_t image[200*400*4]={0}; TPRect faces[52];
    TPRect next;
    assert(!TPDetectVictory(image,200,400,&next));
    fill(image,200,112,284,62,16,220,150,30);
    fill(image,200,25,284,62,16,180,40,30);
    assert(!TPDetectVictory(image,200,400,&next)); // matching buttons, no WINNER title
    assert(TPDetectDialog(image,200,400,&next)==TP_DIALOG_NONE);
    fill(image,200,140,320,30,40,210,155,40);
    TPRect wild;
    assert(!TPFindWildTarget(image,200,400,(TPRect){.5,.65,.48,.34},&wild)); // gold alone is not WILD
    memset(image,0,sizeof(image));
    TPRect all={0,0,1,1};
    assert(TPFindFaces(image,200,400,all,.2,.15,faces,52)==0);
    for(int y=50;y<110;y++) for(int x=50;x<90;x++) {
        size_t p=(size_t)(y*200+x)*4;
        image[p]=image[p+1]=image[p+2]=255; image[p+3]=255;
    }
    assert(TPFindFaces(image,200,400,all,.2,.15,faces,52)==1);
    assert(faces[0].x>.24 && faces[0].x<.26);
    memset(image,0,sizeof(image));
    for(int y=50;y<110;y++) for(int x=50;x<90;x++) if(x<52 || x>=88 || y<52 || y>=108) {
        size_t p=(size_t)(y*200+x)*4; image[p]=image[p+1]=image[p+2]=255;
    }
    assert(TPFindFaces(image,200,400,all,.2,.15,faces,52)==0);
    if(argc==4) {
        int w=atoi(argv[2]),h=atoi(argv[3]); assert(w>0 && h>0);
        size_t bytes=(size_t)w*h*4; uint8_t *rgba=malloc(bytes); assert(rgba);
        FILE *f=NULL;
        #ifdef _WIN32
        assert(fopen_s(&f,argv[1],"rb")==0);
        #else
        f=fopen(argv[1],"rb");
        #endif
        assert(f); assert(fread(rgba,1,bytes,f)==bytes); fclose(f);
        TPLayout automatic; assert(TPDetectLayout(rgba,w,h,&automatic));
        assert(automatic.target.x>.68 && automatic.target.y>.85);
        assert(automatic.stock.width>.3);
        TPRect board={.04,.12,.92,.56},target={.71,.87,.2,.12};
        int n=TPFindFaces(rgba,w,h,board,64.0/w,86.0/h,faces,52);
        printf("Fixture board faces=%d\n",n); assert(n==1);
        printf("Board face: %.4f %.4f %.4f %.4f\n",faces[0].x,faces[0].y,faces[0].width,faces[0].height);
        assert(faces[0].y>.34 && faces[0].y<.36);
        n=TPFindFaces(rgba,w,h,target,64.0/w,86.0/h,faces,52);
        printf("Fixture target faces=%d\n",n); assert(n==1);
        printf("Target face: %.4f %.4f %.4f %.4f\n",faces[0].x,faces[0].y,faces[0].width,faces[0].height);
        free(rgba);
    }
    puts("PASS: light-face segmentation excludes purple-back outlines"); return 0;
}
