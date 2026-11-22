#include "SymbolSortImage.h"
#include "SymbolSortTemplates.h"
#include <stdlib.h>
#include <string.h>
#include <math.h>
typedef struct { int x,y,w,h; } Rim;
static int neutral(const uint8_t *p) {
    int lo=p[0]<p[1] ? p[0]:p[1];if(p[2]<lo) lo=p[2];
    int hi=p[0]>p[1] ? p[0]:p[1];if(p[2]>hi) hi=p[2];return lo>80 && hi-lo<40;
}
static int ink(const uint8_t *p,int threshold) {
    int lo=p[0]<p[1] ? p[0]:p[1];if(p[2]<lo) lo=p[2];
    int hi=p[0]>p[1] ? p[0]:p[1];if(p[2]>hi) hi=p[2];return lo>threshold && hi-lo<75;
}
static int rimOrder(const void *av,const void *bv) {
    const Rim *a=av,*b=bv;return a->y!=b->y ? a->y-b->y:a->x-b->x;
}
static int xOrder(const void *av,const void *bv) {return ((const Rim *)av)->x-((const Rim *)bv)->x;}
static int numberOrder(const void *av,const void *bv) {int a=*(const int *)av,b=*(const int *)bv;return (a>b)-(a<b);}
static bool normalizeGlyph(const uint8_t *rgba,int width,int x0,int y0,int w,int h,SSGlyph *glyph,int threshold) {
    int pw=w+4,ph=h+4;size_t size=(size_t)pw*ph;
    uint8_t *raw=calloc(size,1),*dilated=calloc(size,1),*closed=calloc(size,1),*outside=calloc(size,1);
    int *queue=malloc(size*sizeof(int));
    if(!raw || !dilated || !closed || !outside || !queue) {free(raw);free(dilated);free(closed);free(outside);free(queue);return false;}
    for(int y=0;y<h;y++) for(int x=0;x<w;x++) raw[(y+2)*pw+x+2]=(uint8_t)ink(rgba+((size_t)(y0+y)*width+x0+x)*4,threshold);
    for(int y=1;y<ph-1;y++) for(int x=1;x<pw-1;x++) {
        for(int dy=-1;dy<=1;dy++) for(int dx=-1;dx<=1;dx++) if(raw[(y+dy)*pw+x+dx]) dilated[y*pw+x]=1;
    }
    for(int y=1;y<ph-1;y++) for(int x=1;x<pw-1;x++) {
        int all=1;for(int dy=-1;dy<=1;dy++) for(int dx=-1;dx<=1;dx++) if(!dilated[(y+dy)*pw+x+dx]) all=0;
        closed[y*pw+x]=(uint8_t)all;
    }
    int separateBars=0;
    for(int start=0;start<pw*ph;start++) if(closed[start] && !outside[start]) {
        int head=0,tail=1,minY=ph,maxY=0;queue[0]=start;outside[start]=1;
        while(head<tail) {
            int p=queue[head++],x=p%pw,y=p/pw;if(y<minY)minY=y;if(y>maxY)maxY=y;
            int ns[4]={x>0?p-1:-1,x+1<pw?p+1:-1,y>0?p-pw:-1,y+1<ph?p+pw:-1};
            for(int k=0;k<4;k++) if(ns[k]>=0 && closed[ns[k]] && !outside[ns[k]]) {outside[ns[k]]=1;queue[tail++]=ns[k];}
        }
        if(maxY-minY+1>=h*.7 && tail>=w*h*.07) separateBars++;
    }
    memset(outside,0,size);
    // Outlined symbols can acquire tiny breaks when resized. Their horizontal
    // silhouette remains stable even when flood-fill alone would leak outside.
    for(int y=1;y<ph-1 && separateBars<2;y++) {
        int first=pw,last=-1;
        for(int x=1;x<pw-1;x++) if(closed[y*pw+x]) {if(x<first) first=x;last=x;}
        for(int x=first;x<=last;x++) closed[y*pw+x]=1;
    }
    int head=0,tail=1;queue[0]=0;outside[0]=1;
    while(head<tail) {
        int p=queue[head++],x=p%pw,y=p/pw,ns[4]={x>0?p-1:-1,x+1<pw?p+1:-1,y>0?p-pw:-1,y+1<ph?p+pw:-1};
        for(int k=0;k<4;k++) if(ns[k]>=0 && !outside[ns[k]] && !closed[ns[k]]) {outside[ns[k]]=1;queue[tail++]=ns[k];}
    }
    for(int y=0;y<20;y++) for(int x=0;x<16;x++) {
        int px=2+(int)((x+.5)/16*w),py=2+(int)((y+.5)/20*h);
        if(!outside[py*pw+px]) glyph->rows[y]|=(uint16_t)(1u<<x);
    }
    free(raw);free(dilated);free(closed);free(outside);free(queue);return true;
}
static int findRims(const uint8_t *rgba,int width,int height,Rim *out) {
    int top=(int)(height*.025),bottom=(int)(height*.86),h=bottom-top;
    size_t size=(size_t)width*h;uint8_t *mask=calloc(size,1);int *queue=malloc(size*sizeof(int));
    if(!mask || !queue) {free(mask);free(queue);return 0;}
    for(int y=0;y<h;y++) for(int x=0;x<width;x++) mask[y*width+x]=(uint8_t)neutral(rgba+((size_t)(top+y)*width+x)*4);
    Rim candidates[256];int n=0;
    for(int start=0;start<width*h;start++) if(mask[start]) {
        int head=0,tail=1,x0=width,x1=0,y0=h,y1=0;queue[0]=start;mask[start]=0;
        while(head<tail) {
            int p=queue[head++],x=p%width,y=p/width;
            if(x<x0)x0=x;if(x>x1)x1=x;if(y<y0)y0=y;if(y>y1)y1=y;
            int ns[4]={x>0?p-1:-1,x+1<width?p+1:-1,y>0?p-width:-1,y+1<h?p+width:-1};
            for(int k=0;k<4;k++) if(ns[k]>=0 && mask[ns[k]]) {mask[ns[k]]=0;queue[tail++]=ns[k];}
        }
        int rw=x1-x0+1,rh=y1-y0+1;
        if(rw<width*.04 || rw>width*.16 || rw<rh*3.2 || tail<rw*.7 || rh>height*.02) continue;
        if(n<256) candidates[n++]=(Rim){x0,top+y0,rw,rh};
    }
    free(mask);free(queue);qsort(candidates,(size_t)n,sizeof(Rim),rimOrder);
    int count=0;
    for(int begin=0;begin<n;) {
        int end=begin+1;while(end<n && candidates[end].y-candidates[begin].y<candidates[begin].w*.28) end++;
        Rim row[32];int used=0;
        for(int k=begin;k<end;k++) {
            Rim r=candidates[k];int duplicate=-1;
            for(int j=0;j<used;j++) {
                int overlap=(r.x+r.w<row[j].x+row[j].w ? r.x+r.w:row[j].x+row[j].w)-(r.x>row[j].x ? r.x:row[j].x);
                if(overlap>fmin(r.w,row[j].w)*.5) {duplicate=j;break;}
            }
            if(duplicate>=0) {if(r.w>row[duplicate].w) row[duplicate]=r;}
            else if(used<32) row[used++]=r;
        }
        begin=end;if(used<3 || used>SS_MAX_TUBES) continue;
        qsort(row,(size_t)used,sizeof(Rim),xOrder);
        if(row[used-1].x-row[0].x<width*.24) continue;
        int widths[32],gaps[32];for(int j=0;j<used;j++) widths[j]=row[j].w;
        for(int j=1;j<used;j++) gaps[j-1]=row[j].x-row[j-1].x;
        qsort(widths,(size_t)used,sizeof(int),numberOrder);qsort(gaps,(size_t)(used-1),sizeof(int),numberOrder);
        int median=widths[used/2],gap=gaps[(used-1)/2],valid=1;
        if(gap<median*1.2 || gap>median*2.6) continue;
        for(int j=1;j<used;j++) if(abs(row[j].x-row[j-1].x-gap)>median*.5) valid=0;
        if(!valid || count+used>SS_MAX_TUBES) continue;
        // JPEG/resize can erode the thin rim by several pixels. Column spacing
        // survives that erosion and anchors the four cell centers vertically.
        int calibrated=(int)round(gap*.647);if(calibrated>median) median=calibrated;
        for(int j=0;j<used;j++) {
            double center=row[j].x+row[j].w/2.0;
            if(row[j].w<median*.8 && j) center=out[count-1].x+median/2.0+gap;
            int y=row[0].y;for(int k=1;k<used;k++) if(row[k].y<y) y=row[k].y;
            out[count++]=(Rim){(int)round(center-median/2.0),y,median,median};
        }
    }
    return count;
}
static int glyphRead(const uint8_t *rgba,int width,int height,SSRect region,SSGlyph *glyph,SSRect *box,int threshold) {
    int left=(int)fmax(0,region.x*width),right=(int)fmin(width,(region.x+region.width)*width);
    int top=(int)fmax(0,region.y*height),bottom=(int)fmin(height,(region.y+region.height)*height);
    int rw=right-left,rh=bottom-top;if(rw<1 || rh<1) return -1;
    size_t size=(size_t)rw*rh;uint8_t *mask=calloc(size,1);int *queue=malloc(size*sizeof(int));
    if(!mask || !queue) {free(mask);free(queue);return -1;}
    for(int y=0;y<rh;y++) for(int x=0;x<rw;x++) mask[y*rw+x]=(uint8_t)ink(rgba+((size_t)(top+y)*width+left+x)*4,threshold);
    typedef struct {int x0,y0,x1,y1,area;} Part;
    Part parts[64];int count=0,anchor=-1;double best=1e100;
    for(int start=0;start<rw*rh;start++) if(mask[start]) {
        Part p={rw,rh,0,0,0};int head=0,tail=1;queue[0]=start;mask[start]=0;
        while(head<tail) {
            int pos=queue[head++],x=pos%rw,y=pos/rw;
            if(x<p.x0)p.x0=x;if(x>p.x1)p.x1=x;if(y<p.y0)p.y0=y;if(y>p.y1)p.y1=y;
            for(int dy=-1;dy<=1;dy++) for(int dx=-1;dx<=1;dx++) {
                int xx=x+dx,yy=y+dy;
                if(xx>=0 && yy>=0 && xx<rw && yy<rh && mask[yy*rw+xx]) {mask[yy*rw+xx]=0;queue[tail++]=yy*rw+xx;}
            }
        }
        p.area=tail;if(tail<2 || count>=64) continue;
        double dx=((p.x0+p.x1)*.5-rw*.5)/rw,dy=((p.y0+p.y1)*.5-rh*.5)/rh;
        double score=dx*dx+dy*dy-.1*log((double)tail)+(tail<4 ? .3:0);
        parts[count]=p;if(score<best) {best=score;anchor=count;}count++;
    }
    free(mask);free(queue);if(anchor<0) return 0;
    Part a=parts[anchor];int x0=right,y0=bottom,x1=left,y1=top,hits=0;
    int filterBadge=0;
    if(a.x1-a.x0+1>2*(a.y1-a.y0+1) && a.y1-a.y0+1<rh*.45) {
        for(int i=0;i<count;i++) if(parts[i].y0>a.y1+(a.y1-a.y0+1)*.5 &&
            parts[i].x0>(a.x0+a.x1)*.5+(a.x1-a.x0+1)*.15 &&
            parts[i].x1-parts[i].x0+1<(a.x1-a.x0+1)*.65) filterBadge=1;
    }
    for(int i=0;i<count;i++) {
        Part p=parts[i];int overlap=(p.y1<a.y1 ? p.y1:a.y1)-(p.y0>a.y0 ? p.y0:a.y0)+1;
        int dot=p.y0>a.y1 && p.y0-a.y1<=(a.y1-a.y0+1)*.5 && a.y1-a.y0+1>=rh*.25 &&
            fabs((p.x0+p.x1-a.x0-a.x1)*.5)<=(a.x1-a.x0+1)*.45 && p.area<a.area*.6;
        if(filterBadge && i!=anchor && overlap<1 && !dot) continue;
        if(left+p.x0<x0)x0=left+p.x0;if(left+p.x1>x1)x1=left+p.x1;
        if(top+p.y0<y0)y0=top+p.y0;if(top+p.y1>y1)y1=top+p.y1;hits+=p.area;
    }
    if(hits<6 || x1-x0<3 || y1-y0<3) return 0;
    int w=x1-x0+1,h=y1-y0+1;
    if(w<region.width*width*.16 || h<region.height*height*.14) return -1;
    *glyph=(SSGlyph){.aspect=(double)w/h};
    if(!normalizeGlyph(rgba,width,x0,y0,w,h,glyph,threshold)) return -1;
    *box=(SSRect){(double)x0/width,(double)y0/height,(double)w/width,(double)h/height};return 1;
}
static double distance(const SSGlyph *a,const SSGlyph *b) {
    double best=1;
    for(int dy=-1;dy<=1;dy++) for(int dx=-1;dx<=1;dx++) {
        int different=0,united=0;
        for(int y=0;y<20;y++) for(int x=0;x<16;x++) {
            int bx=x+dx,by=y+dy;
            int av=(a->rows[y]>>x)&1,bv=bx>=0 && bx<16 && by>=0 && by<20 ? (b->rows[by]>>bx)&1:0;
            if(av!=bv) different++;
            if(av || bv) united++;
        }
        double d=(double)different/(united ? united:1)+fabs(log(a->aspect/b->aspect))*.45;if(d<best) best=d;
    }
    return best;
}
static bool failed(SSImageDiagnostics *diagnostics,SSImageIssue issue) {
    if(diagnostics) diagnostics->issue=issue;return false;
}
static bool recognizeAtThreshold(const uint8_t *rgba,int width,int height,SSCatalogue *catalogue,SSScan *scan,
    int threshold,SSImageDiagnostics *diagnostics) {
    *diagnostics=(SSImageDiagnostics){.tube=-1,.level=-1,.inkThreshold=threshold};
    if(!rgba || !catalogue || !scan || width<150 || height<300 || width>4096 || height>4096 || catalogue->count<0 || catalogue->count>SS_MAX_SYMBOLS)
        return failed(diagnostics,SS_IMAGE_INPUT);
    Rim rims[SS_MAX_TUBES];int count=findRims(rgba,width,height,rims);diagnostics->rims=count;
    if(count<3 || count>SS_MAX_TUBES) return failed(diagnostics,SS_IMAGE_RIMS);
    SSCatalogue next=*catalogue;SSScan result={0};result.board.count=count;
    for(int i=0;i<count;i++) {
        Rim rim=rims[i];double cx=rim.x+rim.w/2.0,cell=rim.w*.875,start=rim.y+rim.w*.16;
        result.tubes[i]=(SSRect){(double)rim.x/width,(double)rim.y/height,(double)rim.w/width,rim.w*3.55/height};
        diagnostics->tube=i;
        if(result.tubes[i].y+result.tubes[i].height>.96) return failed(diagnostics,SS_IMAGE_GEOMETRY);
        int seen=0;
        for(int level=0;level<SS_CAPACITY;level++) {
            SSRect area={(cx-rim.w*.34)/width,(start+cell*(level+.5)-cell*.43)/height,rim.w*.68/width,cell*.86/height};
            diagnostics->level=level;
            SSGlyph glyph;SSRect box;int found=glyphRead(rgba,width,height,area,&glyph,&box,threshold);
            if(found<0 || (found==0 && seen)) return failed(diagnostics,SS_IMAGE_GLYPH); // only empty space above packed contents
            if(!found) continue;
            int id=SS_UNKNOWN;seen++;
            double questionDistance=1;
            for(unsigned k=0;k<sizeof(SSQuestionTemplates)/sizeof(SSQuestionTemplates[0]);k++) {
                double d=distance(&glyph,&SSQuestionTemplates[k]);if(d<questionDistance) questionDistance=d;
            }
            if(questionDistance>.3) {
                double shapeBest=1,shapeSecond=1;int shapeType=0;
                for(int type=1;type<=SS_SHAPE_TYPES;type++) {
                    double score=1;
                    for(unsigned k=0;k<sizeof(SSShapeTemplates)/sizeof(SSShapeTemplates[0]);k++) if(SSShapeTemplates[k].type==type) {
                        double d=distance(&glyph,&SSShapeTemplates[k].glyph);if(d<score) score=d;
                    }
                    if(score<shapeBest) {shapeSecond=shapeBest;shapeBest=score;shapeType=type;}
                    else if(score<shapeSecond) shapeSecond=score;
                }
                diagnostics->best=shapeBest;diagnostics->second=shapeSecond;
                if(shapeBest<.3) {
                    if(shapeSecond-shapeBest<.05) return failed(diagnostics,SS_IMAGE_SHAPE);
                    int match=-1;for(int j=0;j<next.count;j++) if(next.types[j]==shapeType) {match=j;break;}
                    if(match<0) {
                        if(next.count>=SS_MAX_SYMBOLS) return failed(diagnostics,SS_IMAGE_BUDGET);
                        match=next.count++;next.glyphs[match]=glyph;next.types[match]=shapeType;
                    }
                    id=match+1;
                } else {
                    if(shapeBest<.4) return failed(diagnostics,SS_IMAGE_SHAPE);
                    double best=1,second=1;int match=-1;
                    for(int j=0;j<next.count;j++) if(next.types[j]==0) {
                        double d=distance(&glyph,&next.glyphs[j]);
                        if(d<best) {second=best;best=d;match=j;} else if(d<second) second=d;
                    }
                    if(best<.25) {
                        if(second-best<.06) return failed(diagnostics,SS_IMAGE_SHAPE);
                        id=match+1;
                    } else {
                        if(best<.36) return failed(diagnostics,SS_IMAGE_SHAPE);
                        if(next.count>=SS_MAX_SYMBOLS) return failed(diagnostics,SS_IMAGE_BUDGET);
                        next.glyphs[next.count++]=glyph;id=next.count;
                    }
                }
            }
            int slot=SS_CAPACITY-level-1;result.board.tubes[i].cells[slot]=id;
            result.glyphs[i][slot]=box;result.board.tubes[i].size++;
        }
    }
    if(!SSValidate(&result.board)) return failed(diagnostics,SS_IMAGE_BUDGET);
    int total=0;for(int i=0;i<count;i++) total+=result.board.tubes[i].size;
    if(next.count>total/SS_CAPACITY) return failed(diagnostics,SS_IMAGE_BUDGET);
    *catalogue=next;*scan=result;return true;
}

bool SSRecognizeWithDiagnostics(const uint8_t *rgba,int width,int height,SSCatalogue *catalogue,SSScan *scan,
    SSImageDiagnostics *diagnostics) {
    SSImageDiagnostics report={.issue=SS_IMAGE_INPUT,.tube=-1,.level=-1};
    if(!rgba || !catalogue || !scan) {if(diagnostics) *diagnostics=report;return false;}
    SSCatalogue base=*catalogue,next=base;SSScan result;
    if(recognizeAtThreshold(rgba,width,height,&next,&result,190,&report)) {
        *catalogue=next;*scan=result;if(diagnostics) *diagnostics=report;return true;
    }
    if(report.issue==SS_IMAGE_INPUT || report.issue==SS_IMAGE_RIMS || report.issue==SS_IMAGE_GEOMETRY) {
        if(diagnostics) *diagnostics=report;return false;
    }
    // Resampling can attenuate thin white outlines below 190. Keep the same
    // shape confidence and four-per-symbol checks at each nearby threshold.
    // Two successful fallback readings must agree; guesses never reach taps.
    bool found=false;SSCatalogue accepted={0};SSScan acceptedScan={0};SSImageDiagnostics acceptedReport={0};
    const int thresholds[2]={185,180};
    for(int i=0;i<2;i++) {
        next=base;SSImageDiagnostics attempt;
        if(!recognizeAtThreshold(rgba,width,height,&next,&result,thresholds[i],&attempt)) continue;
        if(found && (SSHash(&acceptedScan.board)!=SSHash(&result.board) || accepted.count!=next.count ||
            memcmp(accepted.types,next.types,(size_t)next.count*sizeof(int)))) {
            report=attempt;report.issue=SS_IMAGE_AMBIGUOUS;if(diagnostics) *diagnostics=report;return false;
        }
        if(!found) {accepted=next;acceptedScan=result;acceptedReport=attempt;found=true;}
    }
    if(found) {*catalogue=accepted;*scan=acceptedScan;report=acceptedReport;}
    if(diagnostics) *diagnostics=report;
    return found;
}
bool SSRecognize(const uint8_t *rgba,int width,int height,SSCatalogue *catalogue,SSScan *scan) {
    return SSRecognizeWithDiagnostics(rgba,width,height,catalogue,scan,NULL);
}
