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
static int TPWinnerDifference(const uint8_t *rgba,int width,int height,double top,double span) {
    int best=80*24;
    for(int shift=-1;shift<=1;shift++) {
        int differences=0,hits=0;
        for(int y=0;y<24;y++) for(int x=0;x<80;x++) {
            int px=(int)((.1+(x+.5+shift)/80*.8)*width),py=(int)((top+(y+.5)/24*span)*height);
            int gold=TPGold(rgba+((size_t)py*width+px)*4);
            int expected=(int)((TPWinnerRows[y][x/32]>>(x%32))&1u);
            if(gold!=expected) differences++;
            if(gold) hits++;
        }
        if(hits>350 && differences<best) best=differences;
    }
    return best;
}

int TPDetectVictory(const uint8_t *rgba,int width,int height,TPRect *nextButton) {
    if(!rgba || !nextButton || width<100 || height<200 || width>8192 || height>8192) return 0;

    const double referenceCenter=.730;
    int bestDifference=80*24;
    double bestButtons=0;
    TPRect bestButton={0};
    // The windowed viewport can move and scale the entire panel vertically.
    // Require both buttons on the same row before looking for the title above.
    for(int row=-12;row<=12;row++) {
        double center=referenceCenter+row*.004;
        TPRect next={.56,center-.018,.31,.036};
        TPRect exit={.125,next.y,.31,next.height};
        double gold=TPButtonColorFraction(rgba,width,height,next,1);
        if(gold<.45) continue;
        double red=TPButtonColorFraction(rgba,width,height,exit,0);
        if(red<.45) continue;

        for(int zoom=-3;zoom<=3;zoom++) {
            double scale=1+zoom*.025;
            double titleTop=center+(.315-referenceCenter)*scale;
            int difference=TPWinnerDifference(rgba,width,height,titleTop,.07*scale);
            if(difference<bestDifference || (difference==bestDifference && gold+red>bestButtons)) {
                bestDifference=difference;
                bestButtons=gold+red;
                bestButton=next;
            }
        }
    }
    if(bestDifference>80*24*.18) return 0;
    *nextButton=bestButton;
    return 1;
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
    // Gold cards to the left belong to the stock; a WILD target is in the
    // separate far-right slot. Never treat a last stock WILD as the target.
    if(!found) found=TPFindWildTarget(rgba,width,height,(TPRect){.65,.65,.33,.34},&target);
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
    // A final (or frontmost) WILD has no purple back. Search only the stock
    // band to the left of the target, never the paid wildcard/+N controls.
    double stockTop=fmax(.65,target.y-.02),stockBottom=fmin(.99,target.y+target.height+.02);
    TPRect stockBand={.03,stockTop,target.x-.055,stockBottom-stockTop},wildStock;
    if(TPFindWildTarget(rgba,width,height,stockBand,&wildStock) &&
       (layout->stock.width==0 || wildStock.x+wildStock.width>=layout->stock.x+layout->stock.width-target.width*.15))
        layout->stock=wildStock;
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

static double TPCross(TPPoint a,TPPoint b,TPPoint c) {
    return (b.x-a.x)*(c.y-a.y)-(b.y-a.y)*(c.x-a.x);
}
static int TPPointOrder(const void *av,const void *bv) {
    const TPPoint *a=av,*b=bv;
    if(a->x!=b->x) return a->x<b->x ? -1:1;
    return a->y<b->y ? -1:a->y>b->y;
}
static int TPFitFace(const int *pixels,int n,int stride,int left,int top,int radius,int width,int height,
                     double expectedW,double expectedH,TPFace *face) {
    TPPoint *points=malloc((size_t)n*sizeof(TPPoint)),*hull=malloc((size_t)(2*n+1)*sizeof(TPPoint));
    if(!points || !hull) {free(points);free(hull);return -1;}
    for(int i=0;i<n;i++) points[i]=(TPPoint){left+pixels[i]%stride,top+pixels[i]/stride};
    qsort(points,(size_t)n,sizeof(TPPoint),TPPointOrder);
    int k=0;
    for(int i=0;i<n;i++) {
        while(k>=2 && TPCross(hull[k-2],hull[k-1],points[i])<=0) k--;
        hull[k++]=points[i];
    }
    int lower=k+1;
    for(int i=n-2;i>=0;i--) {
        while(k>=lower && TPCross(hull[k-2],hull[k-1],points[i])<=0) k--;
        hull[k++]=points[i];
    }
    k--; free(points);
    double best=1e100,bux=1,buy=0,bminu=0,bmaxu=0,bminv=0,bmaxv=0;
    for(int i=0;i<k;i++) {
        TPPoint a=hull[i],b=hull[(i+1)%k];
        double dx=b.x-a.x,dy=b.y-a.y,length=sqrt(dx*dx+dy*dy);
        if(length<1) continue;
        double ux=dx/length,uy=dy/length,minu=1e100,maxu=-1e100,minv=1e100,maxv=-1e100;
        for(int j=0;j<k;j++) {
            double u=hull[j].x*ux+hull[j].y*uy,v=-hull[j].x*uy+hull[j].y*ux;
            if(u<minu) minu=u;if(u>maxu) maxu=u;if(v<minv) minv=v;if(v>maxv) maxv=v;
        }
        double area=(maxu-minu)*(maxv-minv);
        if(area<best) {best=area;bux=ux;buy=uy;bminu=minu;bmaxu=maxu;bminv=minv;bmaxv=maxv;}
    }
    free(hull);
    if(best==1e100) return 0;
    double cx=bux*(bminu+bmaxu)/2-buy*(bminv+bmaxv)/2;
    double cy=buy*(bminu+bmaxu)/2+bux*(bminv+bmaxv)/2;
    double fw=bmaxu-bminu,fh=bmaxv-bminv,ux=bux,uy=buy;
    if(fw>fh) {double temp=fw;fw=fh;fh=temp;ux=-buy;uy=bux;}
    // Undo the cross-shaped erosion in the fitted rectangle's own axes.
    double padding=radius*fmax(fabs(ux),fabs(uy));fw+=1+2*padding;fh+=1+2*padding;
    if(fw<expectedW*.78 || fw>expectedW*1.18 || fh<expectedH*.78 || fh>expectedH*1.18) return 0;
    double signs[4][2]={{-1,-1},{1,-1},{1,1},{-1,1}};
    double minx=1,miny=1,maxx=0,maxy=0;
    for(int i=0;i<4;i++) {
        double x=cx+signs[i][0]*ux*fw/2-signs[i][1]*uy*fh/2;
        double y=cy+signs[i][0]*uy*fw/2+signs[i][1]*ux*fh/2;
        if(x < -2 || y < -2 || x>width+1 || y>height+1) return 0;
        x=fmax(0,fmin(1,x/width));y=fmax(0,fmin(1,y/height));
        face->corners[i]=(TPPoint){x,y};
        if(x<minx) minx=x;if(x>maxx) maxx=x;if(y<miny) miny=y;if(y>maxy) maxy=y;
    }
    face->bounds=(TPRect){minx,miny,maxx-minx,maxy-miny};return 1;
}
int TPFindOrientedFaces(const uint8_t *rgba,int width,int height,TPRect region,double cardWidth,double cardHeight,TPFace *faces,int capacity) {
    if(!rgba || !faces || width<=0 || height<=0 || width>8192 || height>8192 || capacity<=0 ||
       !isfinite(region.x+region.y+region.width+region.height+cardWidth+cardHeight) ||
       region.x<0 || region.y<0 || region.width<=0 || region.height<=0 || region.x+region.width>1 || region.y+region.height>1 ||
       cardWidth<=0 || cardHeight<=0 || cardWidth>1 || cardHeight>1) return -1;
    int left=(int)(region.x*width),top=(int)(region.y*height),w=(int)(region.width*width),h=(int)(region.height*height);
    if(w<=0 || h<=0) return -1;
    size_t size=(size_t)w*h;uint8_t *mask=calloc(size,1);int *queue=malloc(size*sizeof(int));
    if(!mask || !queue) {free(mask);free(queue);return -1;}
    int radius=(int)(cardWidth*width*.035);if(radius<2) radius=2;
    for(int y=0;y<h;y++) for(int x=0;x<w;x++) {
        int px=left+x,py=top+y;
        mask[y*w+x]=(uint8_t)(white(rgba,width,height,px,py) && white(rgba,width,height,px-radius,py) &&
            white(rgba,width,height,px+radius,py) && white(rgba,width,height,px,py-radius) && white(rgba,width,height,px,py+radius));
    }
    int count=0;
    for(int start=0;start<w*h;start++) if(mask[start]) {
        int head=0,tail=1;queue[0]=start;mask[start]=0;
        while(head<tail) {
            int pos=queue[head++],x=pos%w,y=pos/w;
            int ns[4]={x>0 ? pos-1:-1,x+1<w ? pos+1:-1,y>0 ? pos-w:-1,y+1<h ? pos+w:-1};
            for(int i=0;i<4;i++) if(ns[i]>=0 && mask[ns[i]]) {mask[ns[i]]=0;queue[tail++]=ns[i];}
        }
        double area=cardWidth*width*cardHeight*height;
        if(tail<area*.32 || tail>area*1.4) continue;
        TPFace face;int fit=TPFitFace(queue,tail,w,left,top,radius,width,height,cardWidth*width,cardHeight*height,&face);
        if(fit<0) {count=-1;break;}
        if(!fit) continue;
        if(count>=capacity) {count=-1;break;}
        faces[count++]=face;
    }
    free(mask);free(queue);return count;
}
int TPWarpFace(const uint8_t *rgba,int width,int height,const TPFace *face,int flipped,uint8_t *output,int ow,int oh) {
    if(!rgba || !face || !output || width<=0 || height<=0 || width>8192 || height>8192 || ow<1 || oh<1 || ow>512 || oh>512) return 0;
    for(int i=0;i<4;i++) if(!isfinite(face->corners[i].x+face->corners[i].y) || face->corners[i].x<0 || face->corners[i].x>1 || face->corners[i].y<0 || face->corners[i].y>1) return 0;
    for(int y=0;y<oh;y++) for(int x=0;x<ow;x++) {
        double u=(x+.5)/ow,v=(y+.5)/oh;if(flipped) {u=1-u;v=1-v;}
        double weights[4]={(1-u)*(1-v),u*(1-v),u*v,(1-u)*v},sx=0,sy=0;
        for(int i=0;i<4;i++) {sx+=weights[i]*face->corners[i].x*width;sy+=weights[i]*face->corners[i].y*height;}
        sx=fmax(0,fmin(width-1,sx));sy=fmax(0,fmin(height-1,sy));
        int x0=(int)sx,y0=(int)sy,x1=x0+1<width ? x0+1:x0,y1=y0+1<height ? y0+1:y0;
        double tx=sx-x0,ty=sy-y0;
        for(int c=0;c<4;c++) output[((size_t)y*ow+x)*4+c]=(uint8_t)(
            rgba[((size_t)y0*width+x0)*4+c]*(1-tx)*(1-ty)+rgba[((size_t)y0*width+x1)*4+c]*tx*(1-ty)+
            rgba[((size_t)y1*width+x0)*4+c]*(1-tx)*ty+rgba[((size_t)y1*width+x1)*4+c]*tx*ty+.5);
    }
    return 1;
}
int TPMatchOrientedRank(const uint8_t *rgba,int width,int height,const TPFace *face) {
    uint8_t normalized[96*128*4];int result=0;
    for(int flipped=0;flipped<2;flipped++) {
        if(!TPWarpFace(rgba,width,height,face,flipped,normalized,96,128)) return 0;
        int rank=TPMatchRank(normalized,96,128,(TPRect){0,0,1,1});
        if(rank && result && rank!=result) return 0;
        if(rank) result=rank;
    }
    return result;
}
double TPFaceOverlap(const TPFace *a,const TPFace *b) {
    if(!a || !b) return 0;
    TPPoint polygon[32],next[32];int n=4;
    for(int i=0;i<4;i++) polygon[i]=a->corners[i];
    for(int edge=0;edge<4 && n;edge++) {
        TPPoint p=b->corners[edge],q=b->corners[(edge+1)%4];int count=0;
        TPPoint previous=polygon[n-1];double prev=TPCross(p,q,previous);
        for(int i=0;i<n;i++) {
            TPPoint current=polygon[i];double cur=TPCross(p,q,current);
            if((prev>=0)!=(cur>=0)) {
                double t=prev/(prev-cur);
                next[count++]=(TPPoint){previous.x+t*(current.x-previous.x),previous.y+t*(current.y-previous.y)};
            }
            if(cur>=0) next[count++]=current;
            previous=current;prev=cur;
        }
        n=count;for(int i=0;i<n;i++) polygon[i]=next[i];
    }
    double area=0;for(int i=0;i<n;i++) area+=polygon[i].x*polygon[(i+1)%n].y-polygon[i].y*polygon[(i+1)%n].x;
    return fabs(area)/2;
}

static int TPInsideFace(const TPFace *face,double x,double y) {
    for(int i=0;i<4;i++) if(TPCross(face->corners[i],face->corners[(i+1)%4],(TPPoint){x,y})<0) return 0;
    return 1;
}
static int TPBackPixel(const uint8_t *p) {
    return p[0]>=65 && p[2]>=85 && p[0]>p[1]+12 && p[2]>p[1]+20 && p[2]>=p[0]*.9;
}
// Fit a complete back around a visible purple component. Every unoccluded
// interior sample must belong to that same component: a different back still
// covering it invalidates the proposed immediate reveal.
static uint64_t TPBackBlockers(const int *pixels,int n,int stride,int rows,const int *labels,int label,
    double ew,double eh,int left,int top,int step,int width,int height,const TPFace *faces,int count,TPFace *bestFace) {
    TPPoint *points=malloc((size_t)n*sizeof(TPPoint)),*hull=malloc((size_t)(2*n+1)*sizeof(TPPoint));
    if(!points || !hull) {free(points);free(hull);return 0;}
    for(int i=0;i<n;i++) points[i]=(TPPoint){pixels[i]%stride,pixels[i]/stride};
    qsort(points,(size_t)n,sizeof(TPPoint),TPPointOrder);
    int k=0;
    for(int i=0;i<n;i++) {
        while(k>=2 && TPCross(hull[k-2],hull[k-1],points[i])<=0) k--;
        hull[k++]=points[i];
    }
    int lower=k+1;
    for(int i=n-2;i>=0;i--) {
        while(k>=lower && TPCross(hull[k-2],hull[k-1],points[i])<=0) k--;
        hull[k++]=points[i];
    }
    k--;free(points);
    uint64_t blockers=0;double best=1e100,pad=fmax(1,ew*.03);
    for(int edge=0;edge<k;edge++) {
        double dx=hull[(edge+1)%k].x-hull[edge].x,dy=hull[(edge+1)%k].y-hull[edge].y;
        double length=sqrt(dx*dx+dy*dy);if(length<ew*.25) continue;
        for(int turn=0;turn<2;turn++) {
            double ux=turn ? -dy/length : dx/length,uy=turn ? dx/length : dy/length;
            double minu=1e100,maxu=-1e100,minv=1e100,maxv=-1e100;
            for(int j=0;j<k;j++) {
                double u=hull[j].x*ux+hull[j].y*uy,v=-hull[j].x*uy+hull[j].y*ux;
                if(u<minu) minu=u;if(u>maxu) maxu=u;if(v<minv) minv=v;if(v>maxv) maxv=v;
            }
            if(maxu-minu>ew*1.08 || maxv-minv>eh*1.08 || maxu-minu<ew*.12 || maxv-minv<eh*.12) continue;
            for(int align=0;align<4;align++) {
                double u0=(align&1) ? maxu+pad-ew : minu-pad;
                double v0=(align&2) ? maxv+pad-eh : minv-pad;
                TPFace face={0};double signs[4][2]={{0,0},{1,0},{1,1},{0,1}};int inside=1;
                for(int j=0;j<4;j++) {
                    double u=u0+signs[j][0]*ew,v=v0+signs[j][1]*eh;
                    double x=u*ux-v*uy,y=u*uy+v*ux;
                    if(x<0 || y<0 || x>=stride || y>=rows) {inside=0;break;}
                    face.corners[j]=(TPPoint){(left+x*step)/width,(top+y*step)/height};
                }
                if(!inside) continue;
                int purple=0,bad=0;
                for(int y=0;y<16;y++) for(int x=0;x<12;x++) {
                    double u=u0+(.07+(x+.5)/12*.86)*ew,v=v0+(.07+(y+.5)/16*.86)*eh;
                    int gx=(int)round(u*ux-v*uy),gy=(int)round(u*uy+v*ux);
                    if(gx<0 || gy<0 || gx>=stride || gy>=rows) {bad++;continue;}
                    int sample=labels[gy*stride+gx];
                    if(sample==label) purple++;
                    else if(sample>=0) bad++; // green/background or another covered back
                }
                if(purple<12 || bad>fmax(2,(purple+bad)*.08)) continue;
                uint64_t mask=0;double area=ew*eh*step*step/width/height;
                for(int j=0;j<count;j++) if(TPFaceOverlap(&face,&faces[j])>area*.04) mask|=UINT64_C(1)<<j;
                // If another plausible fit exposes nothing, the geometry is
                // ambiguous; do not turn it into a confident reveal score.
                blockers|=mask ? mask : UINT64_C(1)<<63;
                double penalty=(double)bad/(purple+bad);
                if(penalty<best) {best=penalty;*bestFace=face;}
            }
        }
    }
    free(hull);return blockers;
}
int TPScoreReveals(const uint8_t *rgba,int width,int height,TPRect board,double cardWidth,double cardHeight,
    const TPFace *openFaces,int count,int *scores) {
    if(!scores || count<0 || count>52) return 0;
    for(int i=0;i<count;i++) scores[i]=0;
    if(!rgba || !openFaces || !count || width<1 || height<1 || width>8192 || height>8192 ||
       !isfinite(board.x+board.y+board.width+board.height+cardWidth+cardHeight) ||
       board.x<0 || board.y<0 || board.width<=0 || board.height<=0 || board.x+board.width>1 || board.y+board.height>1 ||
       cardWidth<=0 || cardHeight<=0 || cardWidth>1 || cardHeight>1) return 0;
    int step=(width>height ? width:height)/1000+1;
    int left=(int)(board.x*width),top=(int)(board.y*height);
    int w=(int)(board.width*width)/step,h=(int)(board.height*height)/step;
    if(w<1 || h<1) return 0;
    size_t size=(size_t)w*h;uint8_t *purple=calloc(size,1);int *labels=calloc(size,sizeof(int)),*queue=malloc(size*sizeof(int));
    if(!purple || !labels || !queue) {free(purple);free(labels);free(queue);return 0;}
    for(int y=0;y<h;y++) for(int x=0;x<w;x++) {
        int px=left+x*step,py=top+y*step;
        purple[y*w+x]=(uint8_t)TPBackPixel(rgba+((size_t)py*width+px)*4);
    }
    for(int i=0;i<count;i++) {
        double minx=1,miny=1,maxx=0,maxy=0;
        for(int j=0;j<4;j++) {
            TPPoint p=openFaces[i].corners[j];
            if(!isfinite(p.x+p.y) || p.x<0 || p.x>1 || p.y<0 || p.y>1) goto done;
            if(p.x<minx) minx=p.x;if(p.x>maxx) maxx=p.x;if(p.y<miny) miny=p.y;if(p.y>maxy) maxy=p.y;
        }
        int x0=(int)fmax(0,floor((minx*width-left)/step)),x1=(int)fmin(w,ceil((maxx*width-left)/step));
        int y0=(int)fmax(0,floor((miny*height-top)/step)),y1=(int)fmin(h,ceil((maxy*height-top)/step));
        for(int y=y0;y<y1;y++) for(int x=x0;x<x1;x++)
            if(TPInsideFace(&openFaces[i],(left+x*step+.5)/width,(top+y*step+.5)/height)) labels[y*w+x]=-i-1;
    }
    TPFace backs[52];uint64_t owners[52];int backCount=0,label=0;
    double ew=cardWidth*width/step,eh=cardHeight*height/step;
    for(int start=0;start<w*h;start++) if(purple[start] && !labels[start]) {
        int head=0,tail=1;queue[0]=start;labels[start]=++label;
        while(head<tail) {
            int pos=queue[head++],x=pos%w,y=pos/w;
            int neighbours[4]={x>0 ? pos-1:-1,x+1<w ? pos+1:-1,y>0 ? pos-w:-1,y+1<h ? pos+w:-1};
            for(int i=0;i<4;i++) if(neighbours[i]>=0 && purple[neighbours[i]] && !labels[neighbours[i]]) {
                labels[neighbours[i]]=label;queue[tail++]=neighbours[i];
            }
        }
        if(tail<ew*eh*.06 || tail>ew*eh*1.15) continue;
        TPFace back;uint64_t blockers=TPBackBlockers(queue,tail,w,h,labels,label,ew,eh,left,top,step,width,height,openFaces,count,&back);
        if(!blockers) continue;
        int duplicate=-1;
        for(int i=0;i<backCount;i++) if(TPFaceOverlap(&back,&backs[i])>cardWidth*cardHeight*.72) {duplicate=i;break;}
        if(duplicate>=0) owners[duplicate]|=blockers;
        else if(backCount<52) {backs[backCount]=back;owners[backCount++]=blockers;}
    }
    for(int i=0;i<backCount;i++) if(owners[i] && !(owners[i]&(owners[i]-1)))
        for(int j=0;j<count;j++) if(owners[i]==(UINT64_C(1)<<j)) scores[j]++;
    free(purple);free(labels);free(queue);return backCount;
done:
    free(purple);free(labels);free(queue);return 0;
}
