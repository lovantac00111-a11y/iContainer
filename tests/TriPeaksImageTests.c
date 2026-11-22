#include "../TweakLoader/TriPeaksImage.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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
        fill(image,w,170*scale,430*scale,40*scale,54*scale,255,255,255);
        assert(!TPDetectLayout(image,w,h,&layout)); // two plausible targets: refuse
        free(image);
    }
}
int main(int argc,char **argv) {
    testAutomaticLayout();
    uint8_t image[200*400*4]={0}; TPRect faces[52];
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
