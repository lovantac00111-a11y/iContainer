#include "TriPeaksImage.h"
#include <stdlib.h>
#include <math.h>

int TPDetectLayout(const uint8_t *rgba,int width,int height,TPLayout *layout) {
    if(!rgba || !layout || width<100 || height<200 || width>8192 || height>8192) return 0;
    TPRect target={0}; int found=0;
    for(int step=0;step<7;step++) {
        double cw=.10+step*.02,ch=cw*width/height*1.34;
        TPRect candidates[16];
        int n=TPFindFaces(rgba,width,height,(TPRect){.5,.65,.48,.34},cw,ch,candidates,16);
        for(int i=0;i<n;i++) {
            TPRect r=candidates[i];
            double aspect=r.width*width/(r.height*height);
            if(aspect<.6 || aspect>.88) continue;
            if(found && (fabs(r.x-target.x)>.025 || fabs(r.y-target.y)>.025)) return 0;
            target=r; found=1;
        }
    }
    if(!found || target.y<.65) return 0;
    *layout=(TPLayout){.board={.03,.10,.94,target.y-.14},.target=target,
        .cardWidth=target.width,.cardHeight=target.height};
    // Find purple stock pixels only in the target's horizontal band. Exclude
    // the tableau and the +2/purchase controls above it.
    int x0=width,y0=height,x1=-1,y1=-1,hits=0;
    for(int y=(int)(target.y*height);y<(int)((target.y+target.height)*height);y++)
        for(int x=(int)(.03*width);x<(int)((target.x-.025)*width);x++) {
            const uint8_t *p=rgba+((size_t)y*width+x)*4;
            if(p[0]<65 || p[2]<85 || p[0]<=p[1]+12 || p[2]<=p[1]+20 || p[2]<p[0]*.9) continue;
            if(x<x0) x0=x;
            if(y<y0) y0=y;
            if(x>x1) x1=x;
            if(y>y1) y1=y;
            hits++;
        }
    if(hits>target.width*width*target.height*height*.12 && x1-x0>target.width*width*.6)
        layout->stock=(TPRect){(double)x0/width,(double)y0/height,(double)(x1-x0+1)/width,(double)(y1-y0+1)/height};
    return 1;
}

static int white(const uint8_t *data,int w,int h,int x,int y) {
    if(x<0 || y<0 || x>=w || y>=h) return 0;
    const uint8_t *p=data+((size_t)y*w+x)*4;
    int hi=p[0],lo=p[0];
    for(int i=1;i<3;i++) { if(p[i]>hi) hi=p[i]; if(p[i]<lo) lo=p[i]; }
    return lo>=175 && hi-lo<65;
}
int TPFindFaces(const uint8_t *rgba,int width,int height,TPRect region,double cardWidth,double cardHeight,TPRect *faces,int capacity) {
    if(!rgba || !faces || width<=0 || height<=0 || width>8192 || height>8192 || capacity<=0 ||
       !isfinite(region.x+region.y+region.width+region.height+cardWidth+cardHeight) ||
       region.x<0 || region.y<0 || region.width<=0 || region.height<=0 ||
       region.x+region.width>1 || region.y+region.height>1 || cardWidth<=0 || cardHeight<=0 || cardWidth>1 || cardHeight>1) return -1;
    int left=(int)(region.x*width),top=(int)(region.y*height);
    int w=(int)(region.width*width),h=(int)(region.height*height);
    if(w<=0 || h<=0) return -1;
    size_t size=(size_t)w*h;
    uint8_t *mask=calloc(size,1); int *queue=malloc(size*sizeof(int));
    if(!mask || !queue) { free(mask); free(queue); return -1; }
    int radius=(int)(cardWidth*width*.035); if(radius<2) radius=2;
    // Erode narrow white outlines so touching back-card borders cannot merge faces.
    for(int y=0;y<h;y++) for(int x=0;x<w;x++) {
        int px=left+x,py=top+y;
        mask[y*w+x]=(uint8_t)(white(rgba,width,height,px,py) && white(rgba,width,height,px-radius,py) &&
            white(rgba,width,height,px+radius,py) && white(rgba,width,height,px,py-radius) && white(rgba,width,height,px,py+radius));
    }
    int count=0;
    for(int start=0;start<w*h;start++) if(mask[start]) {
        int head=0,tail=1,x0=w,y0=h,x1=0,y1=0; queue[0]=start; mask[start]=0;
        while(head<tail) {
            int pos=queue[head++],x=pos%w,y=pos/w;
            if(x<x0) x0=x;
            if(x>x1) x1=x;
            if(y<y0) y0=y;
            if(y>y1) y1=y;
            int neighbours[4]={x>0 ? pos-1 : -1,x+1<w ? pos+1 : -1,y>0 ? pos-w : -1,y+1<h ? pos+w : -1};
            for(int i=0;i<4;i++) if(neighbours[i]>=0 && mask[neighbours[i]]) { mask[neighbours[i]]=0; queue[tail++]=neighbours[i]; }
        }
        double fw=x1-x0+1+2*radius,fh=y1-y0+1+2*radius;
        double expectedW=cardWidth*width,expectedH=cardHeight*height;
        if(fw<expectedW*.78 || fw>expectedW*1.18 || fh<expectedH*.78 || fh>expectedH*1.18 || tail<expectedW*expectedH*.32) continue;
        int gx=left+x0-radius,gy=top+y0-radius;
        if(gx<left || gy<top || gx+fw>left+w || gy+fh>top+h) continue;
        if(count>=capacity) { count=-1; break; }
        faces[count++]=(TPRect){(double)gx/width,(double)gy/height,fw/width,fh/height};
    }
    free(mask); free(queue); return count;
}
