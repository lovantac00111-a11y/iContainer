#include "TriPeaksImage.h"
#include "TriPeaksRankTemplates.h"
#include "TriPeaksVictoryTemplate.h"
#include "TriPeaksWildTemplate.h"
#include "TriPeaksLossTemplates.h"
#include <stdlib.h>
#include <math.h>

static int TPWildLetter(const uint8_t *p) { return p[0]>210 && p[1]>210 && p[2]>135; }
static int TPWildGold(const uint8_t *p) { return p[0]>140 && p[1]>95 && p[0]>p[1]*1.04 && p[1]>p[2]*1.25; }
static int TPWildMatches(const uint8_t *rgba,int width,TPRect pixels) {
    int best=1280;
    for(int dy=-1;dy<=1;dy++) for(int dx=-2;dx<=2;dx++) {
        int differences=0,hits=0;
        for(int y=0;y<20;y++) for(int x=0;x<64;x++) {
            int px=(int)(pixels.x+pixels.width*(.05+(x+.5+dx)/64*.9));
            int py=(int)(pixels.y+pixels.height*(.39+(y+.5+dy)/20*.22));
            int letter=TPWildLetter(rgba+((size_t)py*width+px)*4);
            if(letter) hits++;
            if(letter!=(int)((TPWildRows[y][x/32]>>(x%32))&1u)) differences++;
        }
        if(hits>100 && differences<best) best=differences;
    }
    return best<1280*.20;
}
int TPFindWildTarget(const uint8_t *rgba,int width,int height,TPRect region,TPRect *face) {
    if(!rgba || !face || width<100 || height<200 || width>8192 || height>8192 ||
       !isfinite(region.x+region.y+region.width+region.height) || region.x<0 || region.y<0 ||
       region.width<=0 || region.height<=0 || region.x+region.width>1 || region.y+region.height>1) return 0;
    int left=(int)(region.x*width),top=(int)(region.y*height),w=(int)(region.width*width),h=(int)(region.height*height);
    if(w<1 || h<1) return 0;
    size_t size=(size_t)w*h; uint8_t *mask=calloc(size,1); int *queue=malloc(size*sizeof(int));
    if(!mask || !queue) { free(mask);free(queue);return 0; }
    for(int y=0;y<h;y++) for(int x=0;x<w;x++) {
        const uint8_t *p=rgba+((size_t)(top+y)*width+left+x)*4;
        mask[y*w+x]=(uint8_t)(TPWildGold(p) || TPWildLetter(p));
    }
    int found=0;
    for(int start=0;start<w*h;start++) if(mask[start]) {
        int head=0,tail=1,x0=w,y0=h,x1=0,y1=0,gold=0;queue[0]=start;mask[start]=0;
        while(head<tail) {
            int pos=queue[head++],x=pos%w,y=pos/w;
            if(x<x0) x0=x;if(x>x1) x1=x;if(y<y0) y0=y;if(y>y1) y1=y;
            gold+=TPWildGold(rgba+((size_t)(top+y)*width+left+x)*4);
            int ns[4]={x>0 ? pos-1:-1,x+1<w ? pos+1:-1,y>0 ? pos-w:-1,y+1<h ? pos+w:-1};
            for(int i=0;i<4;i++) if(ns[i]>=0 && mask[ns[i]]) {mask[ns[i]]=0;queue[tail++]=ns[i];}
        }
        int fw=x1-x0+1,fh=y1-y0+1;
        if(fw<width*.08 || fw>width*.25 || fh<height*.055 || fh>height*.18 ||
           fw<fh*.6 || fw>fh*.88 || gold<fw*fh*.25) continue;
        TPRect pixels={(double)(left+x0),(double)(top+y0),(double)fw,(double)fh};
        if(!TPWildMatches(rgba,width,pixels)) continue;
        *face=(TPRect){pixels.x/width,pixels.y/height,pixels.width/width,pixels.height/height};found++;
    }
    free(mask);free(queue);return found==1;
}

static int TPGold(const uint8_t *p) {
    return p[0]>100 && p[1]>65 && p[0]>p[1]*1.03 && p[1]>p[2]*1.2;
}
static double TPButtonColorFraction(const uint8_t *rgba,int width,int height,TPRect rect,int color) {
    int hits=0;
    for(int y=0;y<12;y++) for(int x=0;x<30;x++) {
        int px=(int)((rect.x+(x+.5)/30*rect.width)*width),py=(int)((rect.y+(y+.5)/12*rect.height)*height);
        const uint8_t *p=rgba+((size_t)py*width+px)*4;
        int matches=color==1 ? TPGold(p) : color==2 ?
            (p[1]>70 && p[1]>p[0]*1.15 && p[1]>p[2]*1.2) :
            (p[0]>100 && p[0]>p[1]*1.5 && p[0]>p[2]*1.5);
        if(matches) hits++;
    }
    return hits/360.0;
}
int TPDetectVictory(const uint8_t *rgba,int width,int height,TPRect *nextButton) {
    if(!rgba || !nextButton || width<100 || height<200 || width>8192 || height>8192) return 0;
    TPRect next={.56,.712,.31,.036},exit={.125,.712,.31,.036};
    if(TPButtonColorFraction(rgba,width,height,next,1)<.45 || TPButtonColorFraction(rgba,width,height,exit,0)<.45) return 0;
    int best=80*24;
    // Tolerate a small horizontal shift from the centered 9:20 capture crop.
    for(int shift=-1;shift<=1;shift++) {
        int differences=0,hits=0;
        for(int y=0;y<24;y++) for(int x=0;x<80;x++) {
            int px=(int)((.1+(x+.5+shift)/80*.8)*width),py=(int)((.315+(y+.5)/24*.07)*height);
            int gold=TPGold(rgba+((size_t)py*width+px)*4);
            int expected=(int)((TPWinnerRows[y][x/32]>>(x%32))&1u);
            if(gold!=expected) differences++;
            if(gold) hits++;
        }
        if(hits>350 && differences<best) best=differences;
    }
    if(best>80*24*.18) return 0;
    *nextButton=next; return 1;
}

static int TPDialogTextMatches(const uint8_t *rgba,int width,int height,TPRect area,const uint32_t rows[24][3]) {
    int best=96*24;
    for(int zoom=-1;zoom<=1;zoom++) for(int dy=-1;dy<=1;dy++) for(int dx=-1;dx<=1;dx++) {
        int differences=0,hits=0;
        for(int y=0;y<24;y++) for(int x=0;x<96;x++) {
            int px=(int)((area.x+area.width*.5+((x+.5+dx)/96-.5)*area.width*(1+zoom*.03))*width);
            int py=(int)((area.y+(y+.5+dy)/24*area.height)*height);
            const uint8_t *p=rgba+((size_t)py*width+px)*4;
            int lo=p[0],hi=p[0];
            for(int i=1;i<3;i++) { if(p[i]<lo) lo=p[i]; if(p[i]>hi) hi=p[i]; }
            int letter=lo>125 && hi-lo<65;
            if(letter) hits++;
            if(letter!=(int)((rows[y][x/32]>>(x%32))&1u)) differences++;
        }
        if(hits>150 && differences<best) best=differences;
    }
    return best<96*24*.17;
}
TPDialogKind TPDetectDialog(const uint8_t *rgba,int width,int height,TPRect *button) {
    if(!rgba || !button || width<100 || height<200 || width>8192 || height>8192) return TP_DIALOG_NONE;
    if(TPDetectVictory(rgba,width,height,button)) return TP_DIALOG_WIN;
    TPRect giveUp={.10,.51,.31,.035},confirm={.58,.51,.31,.035};
    if(TPButtonColorFraction(rgba,width,height,giveUp,2)>.45 &&
       TPButtonColorFraction(rgba,width,height,confirm,1)>.45 &&
       TPDialogTextMatches(rgba,width,height,(TPRect){.13,.418,.74,.043},TPGiveUpRows)) {
        *button=giveUp; return TP_DIALOG_GIVE_UP;
    }
    TPRect restart={.56,.691,.31,.035},exit={.125,.691,.31,.035};
    if(TPButtonColorFraction(rgba,width,height,restart,1)>.45 &&
       TPButtonColorFraction(rgba,width,height,exit,0)>.45 &&
       TPDialogTextMatches(rgba,width,height,(TPRect){.23,.305,.54,.07},TPLoseRows)) {
        *button=restart; return TP_DIALOG_LOSE;
    }
    return TP_DIALOG_NONE;
}

int TPMatchRank(const uint8_t *rgba,int width,int height,TPRect face) {
    if(!rgba || width<=0 || height<=0 || width>8192 || height>8192 ||
       !isfinite(face.x+face.y+face.width+face.height) || face.x<0 || face.y<0 ||
       face.width<=0 || face.height<=0 || face.x+face.width>1 || face.y+face.height>1) return 0;
    int left=(int)((face.x+face.width*.04)*width),top=(int)((face.y+face.height*.32)*height);
    int w=(int)(face.width*.92*width),h=(int)(face.height*.62*height);
    if(w<10 || h<14 || left+w>width || top+h>height) return 0;
    size_t size=(size_t)w*h;
    int *labels=calloc(size,sizeof(int)),*counts=calloc(size+1,sizeof(int)),*queue=malloc(size*sizeof(int));
    if(!labels || !counts || !queue) { free(labels);free(counts);free(queue);return 0; }
    int light=0;
    for(int y=0;y<h;y++) for(int x=0;x<w;x++) {
        const uint8_t *p=rgba+((size_t)(top+y)*width+left+x)*4;
        if(p[0]>175 && p[1]>175 && p[2]>175) light++;
        labels[y*w+x]=(p[3]>100 && (p[0]<140 || p[1]<140 || p[2]<140)) ? -1 : 0;
    }
    int components=0,largest=0;
    for(int start=0;start<w*h;start++) if(labels[start]==-1) {
        int head=0,tail=1,border=0; components++; queue[0]=start; labels[start]=components;
        while(head<tail) {
            int pos=queue[head++],x=pos%w,y=pos/w;
            if(x==0 || y==0 || x==w-1 || y==h-1) border=1;
            int ns[4]={x>0 ? pos-1:-1,x+1<w ? pos+1:-1,y>0 ? pos-w:-1,y+1<h ? pos+w:-1};
            for(int i=0;i<4;i++) if(ns[i]>=0 && labels[ns[i]]==-1) { labels[ns[i]]=components; queue[tail++]=ns[i]; }
        }
        // A timer/badge may overlap the outer edge of a card. Its clipped
        // component is not part of the central rank glyph.
        counts[components]=border ? 0 : tail;
        if(counts[components]>largest) largest=counts[components];
    }
    int x0=w,y0=h,x1=0,y1=0;
    for(int y=0;y<h;y++) for(int x=0;x<w;x++) if(labels[y*w+x]>0 && counts[labels[y*w+x]]*100>=largest*15) {
        if(x<x0) x0=x; if(x>x1) x1=x; if(y<y0) y0=y; if(y>y1) y1=y;
    }
    int result=0;
    if(largest>=12 && light>(int)size*4/10 && x0>0 && y0>0 && x1<w-1 && y1<h-1 && x1-x0>=3 && y1-y0>=8) {
        int bw=x1-x0+1,bh=y1-y0+1;
        uint32_t rows[48]={0};
        for(int y=0;y<48;y++) for(int x=0;x<32;x++) {
            int sx=x0+(2*x+1)*bw/64,sy=y0+(2*y+1)*bh/96;
            int label=labels[sy*w+sx];
            if(label>0 && counts[label]*100>=largest*15) rows[y]|=UINT32_C(1)<<x;
        }
        double aspect=(double)bw/bh,best=10,second=10;
        for(size_t i=0;i<sizeof(TPRankTemplates)/sizeof(TPRankTemplates[0]);i++) {
            const TPRankTemplate *t=&TPRankTemplates[i]; int differences=0;
            for(int y=0;y<48;y++) {
                uint32_t bits=rows[y]^t->rows[y];
                while(bits) { differences++; bits&=bits-1; }
            }
            double score=differences/(32.0*48)+fabs(aspect-t->aspect)*.12;
            if(score<best) { second=best;best=score;result=t->rank; }
            else if(score<second) second=score;
        }
        if(best>.13 || second-best<.025) result=0;
        if((result==6 || result==9) && TPReadSixNine(rgba,width,height,face)!=result) result=0;
    }
    free(labels);free(counts);free(queue);return result;
}

int TPReadSixNine(const uint8_t *rgba,int width,int height,TPRect face) {
    if(!rgba || width<=0 || height<=0 || width>8192 || height>8192 ||
       !isfinite(face.x+face.y+face.width+face.height) || face.x<0 || face.y<0 ||
       face.width<=0 || face.height<=0 || face.x+face.width>1 || face.y+face.height>1) return 0;
    int left=(int)((face.x+face.width*.065)*width),top=(int)((face.y+face.height*.035)*height);
    int w=(int)(face.width*.34*width),h=(int)(face.height*.29*height);
    if(w<5 || h<7 || left+w>width || top+h>height) return 0;
    size_t size=(size_t)w*h;
    uint8_t *ink=calloc(size,1),*visited=calloc(size,1); int *queue=malloc(size*sizeof(int));
    if(!ink || !visited || !queue) { free(ink); free(visited); free(queue); return 0; }
    for(int y=0;y<h;y++) for(int x=0;x<w;x++) {
        const uint8_t *p=rgba+((size_t)(top+y)*width+left+x)*4;
        ink[y*w+x]=(uint8_t)(p[3]>100 && (p[0]<140 || p[1]<140 || p[2]<140));
    }
    int best=0,x0=0,y0=0,x1=0,y1=0;
    for(int start=0;start<w*h;start++) if(ink[start] && !visited[start]) {
        int head=0,tail=1,l=w,t=h,r=0,b=0; queue[0]=start; visited[start]=1;
        while(head<tail) {
            int pos=queue[head++],x=pos%w,y=pos/w;
            if(x<l) l=x; if(x>r) r=x; if(y<t) t=y; if(y>b) b=y;
            int ns[4]={x>0 ? pos-1:-1,x+1<w ? pos+1:-1,y>0 ? pos-w:-1,y+1<h ? pos+w:-1};
            for(int i=0;i<4;i++) if(ns[i]>=0 && ink[ns[i]] && !visited[ns[i]]) { visited[ns[i]]=1; queue[tail++]=ns[i]; }
        }
        if(tail>best) { best=tail; x0=l;y0=t;x1=r;y1=b; }
    }
    int result=0;
    if(best>=8 && x1-x0>=3 && y1-y0>=5 && x0>0 && y0>0 && x1<w-1 && y1<h-1) {
        for(size_t i=0;i<size;i++) visited[i]=0;
        int largest=0,second=0; double center=0;
        for(int y=y0;y<=y1;y++) for(int x=x0;x<=x1;x++) {
            int start=y*w+x; if(ink[start] || visited[start]) continue;
            int head=0,tail=1,border=0; double sum=0; queue[0]=start; visited[start]=1;
            while(head<tail) {
                int pos=queue[head++],px=pos%w,py=pos/w; sum+=py;
                if(px==x0 || px==x1 || py==y0 || py==y1) border=1;
                int ns[4]={px>x0 ? pos-1:-1,px<x1 ? pos+1:-1,py>y0 ? pos-w:-1,py<y1 ? pos+w:-1};
                for(int i=0;i<4;i++) if(ns[i]>=0 && !ink[ns[i]] && !visited[ns[i]]) { visited[ns[i]]=1; queue[tail++]=ns[i]; }
            }
            if(!border && tail>=2) {
                if(tail>largest) { second=largest; largest=tail; center=sum/tail; }
                else if(tail>second) second=tail;
            }
        }
        if(largest>=2 && largest>second*3) {
            double position=(center-y0)/(y1-y0);
            if(position>.55) result=6;
            else if(position<.45) result=9;
        }
    }
    free(ink); free(visited); free(queue); return result;
}

int TPRegionChanged(const uint8_t *before,const uint8_t *after,int width,int height,TPRect region) {
    if(!before || !after || width<=0 || height<=0 || width>8192 || height>8192 ||
       !isfinite(region.x+region.y+region.width+region.height) || region.x<0 || region.y<0 ||
       region.width<=0 || region.height<=0 || region.x+region.width>1 || region.y+region.height>1) return 0;
    int changed=0,total=0,step=width/300; if(step<1) step=1;
    for(int y=(int)(region.y*height);y<(int)((region.y+region.height)*height);y+=step)
        for(int x=(int)(region.x*width);x<(int)((region.x+region.width)*width);x+=step) {
            size_t pos=((size_t)y*width+x)*4;
            int delta=0;
            for(int c=0;c<3;c++) { int d=abs((int)before[pos+c]-after[pos+c]); if(d>delta) delta=d; }
            if(delta>=32) changed++;
            total++;
        }
    return total>=20 && changed>total/100;
}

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
    if(!found) found=TPFindWildTarget(rgba,width,height,(TPRect){.5,.65,.48,.34},&target);
    if(!found || target.y<.65) return 0;
    *layout=(TPLayout){.board={0,.10,1,target.y-.14},.target=target,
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
