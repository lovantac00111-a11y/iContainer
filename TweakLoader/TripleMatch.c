#include "TripleMatch.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

static const uint8_t *pixel(const uint8_t *rgba,int width,int height,double x,double y) {
    int col=(int)fmax(0,fmin(width-1,x*width));
    int row=(int)fmax(0,fmin(height-1,y*height));
    return rgba+((size_t)row*width+col)*4;
}

static int pale(const uint8_t *p) {
    int low=(int)fmin(p[0],fmin(p[1],p[2]));
    int high=(int)fmax(p[0],fmax(p[1],p[2]));
    return low>=165 && high-low<48;
}

static int findTiles(const uint8_t *rgba,int width,int height,TPRect area,double minWidth,double maxWidth,TPRect *faces) {
    int left=(int)(area.x*width),top=(int)(area.y*height);
    int stride=(int)(area.width*width),rows=(int)(area.height*height);
    size_t size=(size_t)stride*rows;
    uint8_t *mask=malloc(size);
    int *queue=malloc(size*sizeof(*queue));
    if(!mask || !queue) { free(mask); free(queue); return -1; }
    for(int y=0;y<rows;y++) for(int x=0;x<stride;x++)
        mask[y*stride+x]=(uint8_t)pale(rgba+((size_t)(top+y)*width+left+x)*4);

    int count=0;
    for(int start=0;start<stride*rows;start++) {
        if(!mask[start]) continue;
        int head=0,tail=1,minX=stride,maxX=0,minY=rows,maxY=0;
        queue[0]=start;
        mask[start]=0;
        while(head<tail) {
            int pos=queue[head++],x=pos%stride,y=pos/stride;
            if(x<minX) minX=x;
            if(x>maxX) maxX=x;
            if(y<minY) minY=y;
            if(y>maxY) maxY=y;
            for(int dy=-1;dy<=1;dy++) for(int dx=-1;dx<=1;dx++) {
                int nx=x+dx,ny=y+dy;
                if(nx<0 || ny<0 || nx>=stride || ny>=rows) continue;
                int neighbor=ny*stride+nx;
                if(mask[neighbor]) { mask[neighbor]=0; queue[tail++]=neighbor; }
            }
        }
        int w=maxX-minX+1,h=maxY-minY+1;
        if(w<minWidth*width || w>maxWidth*width || h<w*.83 || h>w*1.14 || tail<w*h*.31) continue;
        if(minX==0 || minY==0 || maxX==stride-1 || maxY==rows-1) continue;
        TPRect face={(double)(left+minX)/width,(double)(top+minY)/height,(double)w/width,(double)h/height};
        int corners=0;
        for(int y=0;y<2;y++) for(int x=0;x<2;x++)
            corners+=pale(pixel(rgba,width,height,face.x+face.width*(.10+.8*x),face.y+face.height*(.10+.8*y)));
        if(corners<3) continue;
        if(count==TM_MAX_TILES) { count=-1; break; }
        faces[count++]=face;
    }
    free(mask);
    free(queue);
    return count;
}

static int findTray(const uint8_t *rgba,int width,int height,TPRect *tray) {
    // The board has a dark tray above the gold/green/green footer buttons.
    // Track their shared row so points in the footer are never tile candidates.
    int best=0;
    double buttonCenter=0;
    for(int row=0;row<=28;row++) {
        double y=.925+row*.002;
        int matches[3]={0};
        for(int i=0;i<3;i++) for(int j=0;j<9;j++) {
            const uint8_t *p=pixel(rgba,width,height,.10+i*.315+j*.016,y);
            if(i==0) matches[i]+=p[0]>120 && p[0]>p[1]*1.16 && p[1]>p[2]*1.25;
            else matches[i]+=p[1]>80 && p[1]>p[0]*1.18 && p[1]>p[2]*1.45;
        }
        int score=matches[0]+matches[1]+matches[2];
        if(matches[0]>=4 && matches[1]>=4 && matches[2]>=4 && score>best) {
            buttonCenter=y;
            best=score;
        }
    }
    if(!best) return 0;
    double border=0;
    int borderScore=0;
    for(int row=0;row<=25;row++) {
        double y=buttonCenter-.135+row*.002;
        int score=0;
        for(int j=0;j<20;j++) {
            double x=.075+j*.045;
            const uint8_t *rim=pixel(rgba,width,height,x,y);
            const uint8_t *inside=pixel(rgba,width,height,x,y+.006);
            if(rim[0]>75 && rim[0]>rim[2]*1.3 && rim[0]>inside[0]+28 && inside[1]<90) score++;
        }
        if(score>borderScore) { borderScore=score; border=y; }
    }
    if(borderScore<10 || buttonCenter-border<.09) return 0;
    *tray=(TPRect){.015,border+.006,.97,buttonCenter-border-.037};
    return 1;
}

static void readIcon(const uint8_t *rgba,int width,int height,TPRect rect,TMIcon *icon) {
    for(int y=0;y<TM_ICON_GRID;y++) for(int x=0;x<TM_ICON_GRID;x++) {
        int sum[3]={0};
        for(int dy=0;dy<2;dy++) for(int dx=0;dx<2;dx++) {
            double px=rect.x+rect.width*(.10+.80*(x+(.25+.5*dx))/TM_ICON_GRID);
            double py=rect.y+rect.height*(.10+.80*(y+(.25+.5*dy))/TM_ICON_GRID);
            const uint8_t *p=pixel(rgba,width,height,px,py);
            for(int channel=0;channel<3;channel++) sum[channel]+=p[channel];
        }
        for(int channel=0;channel<3;channel++) {
            // Pale tile background contributes little to icon identity.
            int shade=230-sum[channel]/4;
            icon->rgb[(y*TM_ICON_GRID+x)*3+channel]=(uint8_t)(shade>0 ? shade:0);
        }
    }
}

static double iconDistance(const TMIcon *a,const TMIcon *b) {
    double best=1;
    for(int dy=-1;dy<=1;dy++) for(int dx=-1;dx<=1;dx++) {
        int difference=0,signal=0;
        for(int y=0;y<TM_ICON_GRID;y++) for(int x=0;x<TM_ICON_GRID;x++) {
            int bx=x+dx,by=y+dy;
            for(int channel=0;channel<3;channel++) {
                int u=a->rgb[(y*TM_ICON_GRID+x)*3+channel];
                int v=bx>=0 && bx<TM_ICON_GRID && by>=0 && by<TM_ICON_GRID ? b->rgb[(by*TM_ICON_GRID+bx)*3+channel]:0;
                difference+=abs(u-v);
                signal+=u+v;
            }
        }
        if(signal && (double)difference/signal<best) best=(double)difference/signal;
    }
    return best;
}

static unsigned classify(const TMIcon *icon,TMCatalogue *catalogue) {
    int signal=0;
    for(size_t i=0;i<sizeof(icon->rgb);i++) signal+=icon->rgb[i];
    if(signal<1600) return 0;
    double best=1,second=1;
    unsigned type=0;
    for(unsigned i=0;i<catalogue->count;i++) {
        double distance=iconDistance(icon,&catalogue->icons[i]);
        if(distance<best) { second=best; best=distance; type=i+1; }
        else if(distance<second) second=distance;
    }
    if(best<.19 && second-best>.055) return type;
    if(best<.25 || catalogue->count>=TM_MAX_TYPES) return 0;
    catalogue->icons[catalogue->count++]=*icon;
    return catalogue->count;
}

static int compareTiles(const void *left,const void *right) {
    const TMTile *a=left,*b=right;
    int rowA=(int)round(a->rect.y*100),rowB=(int)round(b->rect.y*100);
    if(rowA!=rowB) return rowA-rowB;
    return (a->rect.x>b->rect.x)-(a->rect.x<b->rect.x);
}

static int samePosition(TPRect a,TPRect b) {
    return fabs(a.x+a.width*.5-b.x-b.width*.5)<.025 && fabs(a.y+a.height*.5-b.y-b.height*.5)<.015;
}

static unsigned revealHint(const uint8_t *rgba,int width,int height,TPRect tile) {
    unsigned edges=0;
    // Look for patches of dimmed tile faces around the edge of the bright tile.
    // This is a preference only; no tap target is inferred for a covered tile.
    for(int side=0;side<4;side++) {
        int neutral=0;
        for(int i=0;i<7;i++) {
            double u=.16+i*.11;
            double x=side<2 ? tile.x+tile.width*(side==0 ? -.11:1.11):tile.x+tile.width*u;
            double y=side>=2 ? tile.y+tile.height*(side==2 ? -.11:1.11):tile.y+tile.height*u;
            const uint8_t *p=pixel(rgba,width,height,x,y);
            if(p[1]>=55 && p[1]<=155 && abs((int)p[0]-p[1])<24 && abs((int)p[2]-p[1])<24) neutral++;
        }
        if(neutral>=4) edges++;
    }
    return edges;
}

int TMRecognize(const uint8_t *rgba,int width,int height,TMCatalogue *catalogue,TMScan *result) {
    if(!rgba || width<200 || height<360 || width>4096 || height>4096 || width>height ||
       !catalogue || catalogue->count>TM_MAX_TYPES || !result) return 0;
    TMScan scan={0};
    if(!findTray(rgba,width,height,&scan.tray)) return 0;
    TPRect board={0,.074,1,scan.tray.y-.17};
    TPRect faces[TM_MAX_TILES];
    int count=findTiles(rgba,width,height,board,.105,.155,faces);
    if(count<1) return 0;
    TMCatalogue next=*catalogue;
    for(int i=0;i<count;i++) {
        TMIcon icon;
        readIcon(rgba,width,height,faces[i],&icon);
        unsigned type=classify(&icon,&next);
        scan.tiles[scan.tileCount++]=(TMTile){faces[i],type,revealHint(rgba,width,height,faces[i])};
    }
    qsort(scan.tiles,scan.tileCount,sizeof(scan.tiles[0]),compareTiles);

    // Tray artwork can be smaller than the same tile on the board.
    count=findTiles(rgba,width,height,scan.tray,.060,.155,faces);
    if(count<0 || count>TM_TRAY_CAPACITY) return 0;
    for(int i=0;i<count;i++) {
        TMIcon icon;
        readIcon(rgba,width,height,faces[i],&icon);
        unsigned type=classify(&icon,&next);
        if(!type) return 0;
        scan.held[scan.trayCount++]=(TMTile){faces[i],type,0};
    }
    // Refuse to treat bright partial tiles in the tray as empty slots.
    int unexplained=0;
    for(int y=0;y<16;y++) for(int x=0;x<100;x++) {
        double px=scan.tray.x+scan.tray.width*(x+.5)/100;
        double py=scan.tray.y+scan.tray.height*(y+.5)/16;
        const uint8_t *p=pixel(rgba,width,height,px,py);
        if(p[0]<175 || p[1]<175 || p[2]<175) continue;
        int covered=0;
        for(unsigned i=0;i<scan.trayCount;i++) {
            TPRect r=scan.held[i].rect;
            if(px>=r.x-.004 && px<=r.x+r.width+.004 && py>=r.y-.004 && py<=r.y+r.height+.004) covered=1;
        }
        if(!covered) unexplained++;
    }
    if(unexplained>12) return 0;
    *catalogue=next;
    *result=scan;
    return 1;
}

static int trayCounts(const TMScan *scan,unsigned counts[TM_MAX_TYPES+1]) {
    if(!scan || scan->trayCount>TM_TRAY_CAPACITY || scan->tileCount>TM_MAX_TILES) return 0;
    for(unsigned i=0;i<scan->trayCount;i++) {
        unsigned type=scan->held[i].type;
        if(!type || type>TM_MAX_TYPES || ++counts[type]>2) return 0;
    }
    return 1;
}

int TMChooseTile(const TMScan *scan) {
    unsigned held[TM_MAX_TYPES+1]={0},open[TM_MAX_TYPES+1]={0};
    if(!trayCounts(scan,held) || scan->trayCount>=TM_TRAY_CAPACITY) return -1;
    for(unsigned i=0;i<scan->tileCount;i++) {
        unsigned type=scan->tiles[i].type;
        if(type>TM_MAX_TYPES) return -1;
        if(!type) continue;
        open[type]++;
    }
    int best=-1,bestScore=-1;
    for(unsigned i=0;i<scan->tileCount;i++) {
        const TMTile *tile=&scan->tiles[i];
        unsigned type=tile->type;
        if(!type) continue;
        unsigned needed=3-held[type];
        unsigned freeSlots=TM_TRAY_CAPACITY-scan->trayCount;
        int finishable=open[type]>=needed && freeSlots>=needed;
        // Reserve a slot for a finishing match when no complete set is known.
        if(!finishable && freeSlots<=1) continue;
        int score=(finishable ? 1000-(int)needed*100:0)+(int)held[type]*20+(int)tile->revealHint*12;
        if(open[type]>1) score+=15;
        if(score>bestScore) { bestScore=score; best=(int)i; }
    }
    return best;
}

int TMScanMatches(const TMScan *a,const TMScan *b) {
    unsigned left[TM_MAX_TYPES+1]={0},right[TM_MAX_TYPES+1]={0};
    if(!trayCounts(a,left) || !trayCounts(b,right) || a->tileCount!=b->tileCount ||
       memcmp(left,right,sizeof(left))) return 0;
    uint64_t matched=0;
    for(unsigned i=0;i<a->tileCount;i++) {
        unsigned j=0;
        for(;j<b->tileCount;j++) if(!(matched&(UINT64_C(1)<<j)) && a->tiles[i].type==b->tiles[j].type &&
            samePosition(a->tiles[i].rect,b->tiles[j].rect)) break;
        if(j==b->tileCount) return 0;
        matched|=UINT64_C(1)<<j;
    }
    return samePosition(a->tray,b->tray);
}

int TMTapConfirmed(const TMScan *before,const TMScan *after,unsigned type) {
    unsigned expected[TM_MAX_TYPES+1]={0},actual[TM_MAX_TYPES+1]={0};
    if(!type || type>TM_MAX_TYPES || !trayCounts(before,expected) || !trayCounts(after,actual)) return 0;
    expected[type]=(expected[type]+1)%3;
    return memcmp(expected,actual,sizeof(expected))==0;
}
