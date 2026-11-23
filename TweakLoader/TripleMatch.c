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

typedef struct { int left,top,right,bottom,pixels; } TMFaceFragment;

static int paleCorners(const uint8_t *rgba,int width,int height,TPRect face) {
    int corners=0;
    for(int y=0;y<2;y++) for(int x=0;x<2;x++)
        corners+=pale(pixel(rgba,width,height,face.x+face.width*(.10+.8*x),face.y+face.height*(.10+.8*y)));
    return corners;
}

static int joinFaceFragments(const uint8_t *rgba,int width,int height,TMFaceFragment *fragments,int fragmentCount,TPRect *faces,int count) {
    // Artwork reaching both sides can cut the pale background into two
    // components. Join aligned top and bottom edges of a square face.
    for(int i=0;i<fragmentCount;i++) {
        TMFaceFragment *upper=&fragments[i];
        if(!upper->pixels) continue;
        int w=upper->right-upper->left+1;
        for(int j=i+1;j<fragmentCount;j++) {
            TMFaceFragment *lower=&fragments[j];
            if(!lower->pixels || lower->top<=upper->top || abs(upper->left-lower->left)>w*.07 ||
               abs(upper->right-lower->right)>w*.07 || lower->top-upper->bottom>w*.14 ||
               lower->top-upper->bottom < -w*.14) continue;
            int h=lower->bottom-upper->top+1;
            if(h<w*.83 || h>w*1.14 || upper->pixels+lower->pixels<w*h*.31) continue;
            int x0=upper->left<lower->left ? upper->left:lower->left;
            int x1=upper->right>lower->right ? upper->right:lower->right;
            TPRect face={(double)x0/width,(double)upper->top/height,(double)(x1-x0+1)/width,(double)h/height};
            if(paleCorners(rgba,width,height,face)!=4) continue;
            if(count==TM_MAX_TILES) return -1;
            faces[count++]=face;
            lower->pixels=0;
            break;
        }
    }
    return count;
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

    int count=0,fragmentCount=0;
    TMFaceFragment fragments[TM_MAX_TILES*2];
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
        if(w<minWidth*width || w>maxWidth*width || tail<w*h*.31) continue;
        if(minX==0 || minY==0 || maxX==stride-1 || maxY==rows-1) continue;
        if(h<w*.83 || h>w*1.14) {
            if(h>=w*.19 && h<=w*.76 && fragmentCount<TM_MAX_TILES*2)
                fragments[fragmentCount++]=(TMFaceFragment){left+minX,top+minY,left+maxX,top+maxY,tail};
            continue;
        }
        TPRect face={(double)(left+minX)/width,(double)(top+minY)/height,(double)w/width,(double)h/height};
        if(paleCorners(rgba,width,height,face)<3) continue;
        if(count==TM_MAX_TILES) { count=-1; break; }
        faces[count++]=face;
    }
    free(mask);
    free(queue);
    return count<0 ? count:joinFaceFragments(rgba,width,height,fragments,fragmentCount,faces,count);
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
    int firstRow=(int)ceil((buttonCenter-.135)*height);
    int lastRow=(int)floor((buttonCenter-.085)*height);
    for(int row=firstRow;row<=lastRow;row++) {
        double y=(row+.5)/height;
        int score=0;
        for(int j=0;j<20;j++) {
            double x=.075+j*.045;
            const uint8_t *rim=pixel(rgba,width,height,x,y);
            if(rim[0]<=75 || rim[0]<=rim[2]*1.3) continue;
            for(int step=0;step<3;step++) {
                const uint8_t *inside=pixel(rgba,width,height,x,y+.004+step*.002);
                if(rim[0]>inside[0]+28 && inside[1]<90) { score++; break; }
            }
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

static const uint8_t *iconCell(const TMIcon *icon,int x,int y) {
    static const uint8_t empty[3]={0};
    if(x<0 || x>=TM_ICON_GRID || y<0 || y>=TM_ICON_GRID) return empty;
    return &icon->rgb[(y*TM_ICON_GRID+x)*3];
}

static int cellMinimum(const uint8_t *rgb) {
    int low=rgb[0]<rgb[1] ? rgb[0]:rgb[1];
    return low<rgb[2] ? low:rgb[2];
}

static double iconDistance(const TMIcon *a,const TMIcon *b,const uint8_t *visible) {
    double best=1;
    int referenceSignal=0;
    if(visible) for(size_t i=0;i<sizeof(b->rgb);i++) referenceSignal+=b->rgb[i];
    for(int dy=-1;dy<=1;dy++) for(int dx=-1;dx<=1;dx++) {
        int difference=0,signal=0,visibleReference=0;
        int chromaDifference=0,chromaSignal=0,edgeDifference=0,edgeSignal=0;
        for(int y=0;y<TM_ICON_GRID;y++) for(int x=0;x<TM_ICON_GRID;x++) {
            if(visible && !visible[y*TM_ICON_GRID+x]) continue;
            int bx=x+dx,by=y+dy;
            const uint8_t *u=iconCell(a,x,y),*v=iconCell(b,bx,by);
            for(int channel=0;channel<3;channel++) {
                difference+=abs(u[channel]-v[channel]);
                signal+=u[channel]+v[channel];
                visibleReference+=v[channel];
            }
            if(!visible) {
                int lowU=cellMinimum(u),lowV=cellMinimum(v);
                const uint8_t *aboveU=iconCell(a,x,y-1),*aboveV=iconCell(b,bx,by-1);
                for(int channel=0;channel<3;channel++) {
                    int chromaU=u[channel]-lowU,chromaV=v[channel]-lowV;
                    chromaDifference+=abs(chromaU-chromaV);
                    chromaSignal+=chromaU+chromaV;
                    if(y==0) continue;
                    int edgeU=abs(u[channel]-aboveU[channel]),edgeV=abs(v[channel]-aboveV[channel]);
                    edgeDifference+=abs(edgeU-edgeV);
                    edgeSignal+=edgeU+edgeV;
                }
            }
        }
        if(visible && (visibleReference<1500 || visibleReference<referenceSignal*.30)) continue;
        if(!signal) continue;
        double score=(double)difference/signal;
        // Compare color and texture separately on whole icons so similar
        // silhouettes (for example, apple and raspberry) stay distinct.
        if(!visible) {
            double chroma=chromaSignal ? (double)chromaDifference/chromaSignal:0;
            double edges=edgeSignal ? (double)edgeDifference/edgeSignal:0;
            score+=.25*(fmax(score,fmax(chroma,edges))-score);
        }
        if(score<best) best=score;
    }
    return best;
}

static unsigned matchIcon(const TMIcon *icon,const TMCatalogue *catalogue,const uint8_t *visible,double *distance,double *margin) {
    double best=1,second=1;
    unsigned type=0;
    for(unsigned i=0;i<catalogue->count;i++) {
        double score=iconDistance(icon,&catalogue->icons[i],visible);
        if(score<best) { second=best; best=score; type=i+1; }
        else if(score<second) second=score;
    }
    *distance=best;
    *margin=second-best;
    return type;
}

static unsigned classify(const TMIcon *icon,TMCatalogue *catalogue) {
    int signal=0;
    for(size_t i=0;i<sizeof(icon->rgb);i++) signal+=icon->rgb[i];
    if(signal<1600) return 0;
    double best,margin;
    unsigned type=matchIcon(icon,catalogue,NULL,&best,&margin);
    if((best<.19 && margin>.055) || (best<.225 && margin>.125)) return type;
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

static int underFace(TPRect face,double x,double y) {
    return x>=face.x-face.width*.045 && x<=face.x+face.width*1.045 &&
           y>=face.y-face.height*.045 && y<=face.y+face.height*1.045;
}

typedef struct { TPRect faces[3]; unsigned count; uint64_t mask; } TMBlockers;

static double faceOverlap(TPRect a,TPRect b) {
    double w=fmin(a.x+a.width,b.x+b.width)-fmax(a.x,b.x);
    double h=fmin(a.y+a.height,b.y+b.height)-fmax(a.y,b.y);
    return w>a.width*.10 && h>a.height*.10 ? w*h/(a.width*a.height):0;
}

static int collectBlockers(const TMScan *scan,TPRect face,TMBlockers *blockers) {
    for(unsigned i=0;i<scan->tileCount;i++) {
        TPRect open=scan->tiles[i].rect;
        double overlap=faceOverlap(face,open);
        if(!overlap) continue;
        if(blockers->count==3 || overlap>.75) return 0;
        blockers->faces[blockers->count++]=open;
        blockers->mask|=UINT64_C(1)<<i;
    }
    return 1;
}

static int coveredPoint(const TMBlockers *blockers,double x,double y) {
    for(unsigned i=0;i<blockers->count;i++)
        if(underFace(blockers->faces[i],x,y)) return 1;
    return 0;
}

static int dimBackground(const uint8_t *rgba,int width,int height,TPRect face,const TMBlockers *blockers,double rgb[3]) {
    int count=0,low[3]={255,255,255},high[3]={0};
    for(int y=0;y<2;y++) for(int x=0;x<2;x++) {
        double px=face.x+face.width*(.08+.84*x),py=face.y+face.height*(.08+.84*y);
        if(coveredPoint(blockers,px,py)) continue;
        const uint8_t *p=pixel(rgba,width,height,px,py);
        if(p[1]<62 || p[1]>133 || abs((int)p[0]-p[1])>20 || abs((int)p[2]-p[1])>20) continue;
        count++;
        for(int c=0;c<3;c++) {
            rgb[c]+=p[c];
            if(p[c]<low[c]) low[c]=p[c];
            if(p[c]>high[c]) high[c]=p[c];
        }
    }
    if(count<(blockers->count ? 2:3)) return 0;
    for(int c=0;c<3;c++) {
        if(high[c]-low[c]>22) return 0;
        rgb[c]/=count;
    }
    return 1;
}

static unsigned readCoveredType(const uint8_t *rgba,int width,int height,TPRect face,const TMBlockers *blockers,const TMCatalogue *catalogue) {
    double rgb[3]={0};
    if(!dimBackground(rgba,width,height,face,blockers,rgb)) return 0;
    TMIcon icon={0};
    uint8_t visible[TM_ICON_GRID*TM_ICON_GRID]={0};
    int samples=0;
    for(int y=0;y<TM_ICON_GRID;y++) for(int x=0;x<TM_ICON_GRID;x++) {
        int totals[3]={0},count=0;
        for(int dy=0;dy<2;dy++) for(int dx=0;dx<2;dx++) {
            double px=face.x+face.width*(.10+.80*(x+(.25+.5*dx))/TM_ICON_GRID);
            double py=face.y+face.height*(.10+.80*(y+(.25+.5*dy))/TM_ICON_GRID);
            if(coveredPoint(blockers,px,py)) continue;
            const uint8_t *p=pixel(rgba,width,height,px,py);
            // A bright face in the visible section indicates bad geometry.
            if(p[0]>rgb[0]+48 && p[1]>rgb[1]+48 && p[2]>rgb[2]+48) return 0;
            count++;
            for(int c=0;c<3;c++) totals[c]+=p[c];
        }
        if(count<3) continue;
        int cell=y*TM_ICON_GRID+x;
        visible[cell]=1;
        samples++;
        for(int c=0;c<3;c++) icon.rgb[cell*3+c]=(uint8_t)fmax(0,230*(1-totals[c]/(count*rgb[c])));
    }
    if(samples<TM_ICON_GRID*TM_ICON_GRID*.40) return 0;
    double best,margin;
    unsigned type=matchIcon(&icon,catalogue,visible,&best,&margin);
    return best<(blockers->count ? .215:.18) && margin>.085 ? type:0;
}

static double coveredStep(const TMScan *scan,int horizontal) {
    double size=0;
    for(unsigned i=0;i<scan->tileCount;i++)
        size+=horizontal ? scan->tiles[i].rect.width : scan->tiles[i].rect.height;
    double estimate=size/scan->tileCount*(horizontal ? .55:.59);
    double distance=0,steps=0;
    for(unsigned i=0;i<scan->tileCount;i++) {
        TPRect a=scan->tiles[i].rect;
        for(unsigned j=i+1;j<scan->tileCount;j++) {
            TPRect b=scan->tiles[j].rect;
            double gap=horizontal ? a.x+a.width/2-b.x-b.width/2 : a.y+a.height/2-b.y-b.height/2;
            double cells=round(fabs(gap)/estimate);
            if(cells<1 || cells>6 || fabs(fabs(gap)-cells*estimate)>.20*estimate) continue;
            distance+=fabs(gap);
            steps+=cells;
        }
    }
    return steps ? distance/steps : estimate;
}

static void findCoveredPass(const uint8_t *rgba,int width,int height,TPRect board,double stepX,double stepY,
    const TMCatalogue *catalogue,TMScan *scan,unsigned dimBlockers) {
    for(unsigned i=0;i<scan->tileCount;i++) {
        TPRect open=scan->tiles[i].rect;
        for(int dy=-2;dy<=2;dy++) for(int dx=-2;dx<=2;dx++) {
            if(!dx && !dy) continue;
            if(abs(dx)==2 && abs(dy)==2) continue;
            TPRect face={open.x+stepX*dx,open.y+stepY*dy,open.width,open.height};
            if(face.x<board.x || face.x+face.width>board.x+board.width ||
               face.y<board.y || face.y+face.height>board.y+board.height) continue;
            TMBlockers blockers={0};
            if(!collectBlockers(scan,face,&blockers)) continue;
            unsigned j=0;
            for(;j<scan->coveredCount;j++) if(samePosition(scan->covered[j].rect,face)) break;
            if(j<scan->coveredCount) continue;
            if(dimBlockers) {
                // More can be visible behind an already identified dark tile.
                // Treat that recognition as preview only; its reveal time is unknown.
                if(blockers.count==3) continue;
                unsigned initial=blockers.count;
                for(j=0;j<dimBlockers;j++) {
                    TPRect dark=scan->covered[j].rect;
                    double overlap=faceOverlap(face,dark);
                    if(overlap<.17 || overlap>.60) continue;
                    if(blockers.count>initial) break;
                    blockers.faces[blockers.count++]=dark;
                }
                if(blockers.count==initial || j<dimBlockers) continue;
                blockers.mask=0;
            }
            unsigned type=readCoveredType(rgba,width,height,face,&blockers,catalogue);
            if(!type) continue;
            scan->covered[scan->coveredCount++]=(TMCoveredTile){face,type,blockers.mask};
            if(scan->coveredCount==TM_MAX_TILES) return;
        }
    }
}

static void findCovered(const uint8_t *rgba,int width,int height,TPRect board,const TMCatalogue *catalogue,TMScan *scan) {
    // Fit the board's spacing from the exposed tiles rather than their
    // individual edges, which can shift by a pixel when the window is scaled.
    double stepX=coveredStep(scan,1),stepY=coveredStep(scan,0);
    findCoveredPass(rgba,width,height,board,stepX,stepY,catalogue,scan,0);
    if(scan->coveredCount && scan->coveredCount<TM_MAX_TILES)
        findCoveredPass(rgba,width,height,board,stepX,stepY,catalogue,scan,scan->coveredCount);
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
    findCovered(rgba,width,height,board,&next,&scan);
    *catalogue=next;
    *result=scan;
    return 1;
}

static int trayCounts(const TMScan *scan,unsigned counts[TM_MAX_TYPES+1]) {
    if(!scan || scan->trayCount>TM_TRAY_CAPACITY || scan->tileCount>TM_MAX_TILES || scan->coveredCount>TM_MAX_TILES) return 0;
    for(unsigned i=0;i<scan->trayCount;i++) {
        unsigned type=scan->held[i].type;
        if(!type || type>TM_MAX_TYPES || ++counts[type]>2) return 0;
    }
    return 1;
}

static int sameBlockers(const TMScan *scan,uint64_t mask,const TMScan *previous,uint64_t oldMask) {
    for(unsigned i=0;i<scan->tileCount;i++) {
        if(!(mask&(UINT64_C(1)<<i))) continue;
        unsigned j=0;
        for(;j<previous->tileCount;j++)
            if((oldMask&(UINT64_C(1)<<j)) && samePosition(scan->tiles[i].rect,previous->tiles[j].rect)) break;
        if(j==previous->tileCount) return 0;
        oldMask&=~(UINT64_C(1)<<j);
    }
    return !oldMask;
}

static int forecastMatches(const TMScan *scan,const TMCoveredTile *tile,const TMScan *previous) {
    if(!previous || previous->coveredCount>TM_MAX_TILES || previous->tileCount>TM_MAX_TILES) return 0;
    for(unsigned i=0;i<previous->coveredCount;i++) {
        const TMCoveredTile *old=&previous->covered[i];
        if(old->type==tile->type && samePosition(old->rect,tile->rect) &&
           sameBlockers(scan,tile->blockers,previous,old->blockers)) return 1;
    }
    return 0;
}

#define TM_PLAN_DEPTH 5
#define TM_BEAM_WIDTH 32

typedef struct {
    uint64_t usedOpen,usedCovered;
    uint8_t held[TM_MAX_TYPES+1];
    int slots,triples,pressure,predictedMoves,first,score;
} TMPlan;

static void keepPlan(TMPlan beam[TM_BEAM_WIDTH],int *count,TMPlan candidate) {
    if(*count==TM_BEAM_WIDTH && candidate.score<=beam[*count-1].score) return;
    for(int i=0;i<*count;i++) {
        if(beam[i].usedOpen!=candidate.usedOpen || beam[i].usedCovered!=candidate.usedCovered) continue;
        // The same tiles taken in a better order produce the same future moves.
        if(candidate.score<=beam[i].score) return;
        (*count)--;
        memmove(&beam[i],&beam[i+1],(size_t)(*count-i)*sizeof(*beam));
        break;
    }
    if(*count<TM_BEAM_WIDTH) (*count)++;
    int position=*count-1;
    while(position>0 && candidate.score>beam[position-1].score) {
        beam[position]=beam[position-1];
        position--;
    }
    beam[position]=candidate;
}

static int canClearNext(const TMPlan *plan,const TMScan *scan,const TMCoveredTile *covered,unsigned coveredCount) {
    for(unsigned i=0;i<scan->tileCount;i++)
        if(!(plan->usedOpen&(UINT64_C(1)<<i)) && plan->held[scan->tiles[i].type]==2) return 1;
    for(unsigned i=0;i<coveredCount;i++)
        if((plan->usedOpen&covered[i].blockers)==covered[i].blockers && !(plan->usedCovered&(UINT64_C(1)<<i)) &&
           plan->held[covered[i].type]==2) return 1;
    return 0;
}

int TMChooseTile(const TMScan *scan,const TMScan *previous) {
    unsigned held[TM_MAX_TYPES+1]={0};
    if(!trayCounts(scan,held) || scan->trayCount>=TM_TRAY_CAPACITY) return -1;
    unsigned firstPreference[TM_MAX_TILES]={0};
    for(unsigned i=0;i<scan->tileCount;i++) {
        const TMTile *tile=&scan->tiles[i];
        if(tile->type>TM_MAX_TYPES) return -1;
        firstPreference[i]=held[tile->type]*7+(tile->revealHint>4 ? 4:tile->revealHint)*3;
    }
    TMCoveredTile covered[TM_MAX_TILES];
    unsigned coveredCount=0;
    for(unsigned i=0;i<scan->coveredCount;i++) {
        TMCoveredTile tile=scan->covered[i];
        if(!tile.type || tile.type>TM_MAX_TYPES || !tile.blockers ||
           (scan->tileCount<64 && tile.blockers>>scan->tileCount) ||
           !forecastMatches(scan,&tile,previous)) continue;
        covered[coveredCount++]=tile;
        for(unsigned j=0;j<scan->tileCount;j++)
            if(tile.blockers&(UINT64_C(1)<<j)) firstPreference[j]+=4;
    }

    TMPlan beam[TM_BEAM_WIDTH]={{.slots=(int)scan->trayCount,.first=-1}};
    for(unsigned i=1;i<=TM_MAX_TYPES;i++) beam[0].held[i]=(uint8_t)held[i];
    int count=1,best=-1,bestScore=-10000;
    for(int depth=0;depth<TM_PLAN_DEPTH && count;depth++) {
        TMPlan next[TM_BEAM_WIDTH];
        int nextCount=0;
        for(int i=0;i<count;i++) {
            const TMPlan *plan=&beam[i];
            for(unsigned j=0;j<scan->tileCount+coveredCount;j++) {
                int predicted=j>=scan->tileCount;
                unsigned index=predicted ? j-scan->tileCount:j;
                uint64_t bit=UINT64_C(1)<<index;
                unsigned type;
                if(predicted) {
                    if((plan->usedCovered&bit) || (plan->usedOpen&covered[index].blockers)!=covered[index].blockers) continue;
                    type=covered[index].type;
                } else {
                    if(plan->usedOpen&bit) continue;
                    type=scan->tiles[index].type;
                }
                if(!type) continue;
                int closesTriple=plan->held[type]==2;
                if(!closesTriple && plan->slots>=TM_TRAY_CAPACITY-1) continue;

                TMPlan state=*plan;
                if(predicted) {
                    state.usedCovered|=bit;
                    state.predictedMoves++;
                } else state.usedOpen|=bit;
                if(depth==0) state.first=(int)index;
                state.held[type]=closesTriple ? 0:state.held[type]+1;
                state.triples+=closesTriple;
                state.slots+=closesTriple ? -2:1;
                state.pressure+=state.slots;
                state.score=state.triples*150-state.slots*16-state.pressure*2-state.predictedMoves*24
                    +(int)firstPreference[state.first];

                // Once only one place is left, discard dead ends and count a
                // path only after simulating the move that clears the tray.
                if(state.slots==TM_TRAY_CAPACITY-1 && !canClearNext(&state,scan,covered,coveredCount)) continue;
                if(state.slots<TM_TRAY_CAPACITY-1 && state.score>bestScore) {
                    bestScore=state.score;
                    best=state.first;
                }
                keepPlan(next,&nextCount,state);
            }
        }
        count=nextCount;
        memcpy(beam,next,(size_t)count*sizeof(*beam));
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

int TMTapConfirmed(const TMScan *before,const TMScan *after,unsigned index) {
    unsigned expected[TM_MAX_TYPES+1]={0},actual[TM_MAX_TYPES+1]={0};
    if(!trayCounts(before,expected) || !trayCounts(after,actual) || index>=before->tileCount) return 0;
    TMTile target=before->tiles[index];
    unsigned type=target.type;
    if(!type || type>TM_MAX_TYPES) return 0;
    expected[type]=(expected[type]+1)%3;
    if(memcmp(expected,actual,sizeof(expected))) return 0;
    for(unsigned i=0;i<after->tileCount;i++)
        if((!after->tiles[i].type || after->tiles[i].type==type) && samePosition(target.rect,after->tiles[i].rect)) return 0;

    // Confirm the other exposed tiles stayed put. A tap landing on another
    // tile of the same type can otherwise produce exactly the same tray.
    for(unsigned i=0;i<before->tileCount;i++) {
        if(i==index) continue;
        TMTile open=before->tiles[i];
        unsigned j=0;
        for(;j<after->tileCount;j++)
            if((!open.type || open.type==after->tiles[j].type) && samePosition(open.rect,after->tiles[j].rect)) break;
        if(j==after->tileCount) return 0;
    }
    return 1;
}
