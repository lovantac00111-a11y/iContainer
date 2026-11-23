#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#include "../TweakLoader/TripleMatch.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>

static void testMoveChoice(void) {
    TMScan board={.tileCount=3,.trayCount=TM_TRAY_CAPACITY-1};
    board.tiles[0]=(TMTile){.rect={.1,.2,.13,.06},.type=3,.revealHint=4};
    board.tiles[1]=(TMTile){.rect={.4,.2,.13,.06},.type=2};
    board.tiles[2]=(TMTile){.rect={.7,.2,.13,.06},.type=1};
    for(unsigned i=0;i<board.trayCount;i++) board.held[i].type=i/2+1;
    assert(TMChooseTile(&board,NULL)==0); // finish a triple even with one slot left
    board.tiles[0].type=4;
    board.tiles[1].type=5;
    board.tiles[2].type=6;
    assert(TMChooseTile(&board,NULL)==-1);
    board.tiles[1].type=1;
    assert(TMChooseTile(&board,NULL)==1);

    TMScan after=board;
    after.trayCount-=2;
    for(unsigned i=0;i<after.trayCount;i++) after.held[i]=board.held[i+2];
    after.tileCount--;
    after.tiles[1]=after.tiles[2];
    assert(TMTapConfirmed(&board,&after,1));
    assert(!TMTapConfirmed(&board,&after,2));
    assert(!TMTapConfirmed(&board,&board,1));

    board.trayCount=0;
    for(unsigned i=0;i<board.tileCount;i++) board.tiles[i].type=2;
    board.tiles[2].revealHint=3;
    board.tiles[0].revealHint=0;
    assert(TMChooseTile(&board,NULL)==2); // same match, prefer the tile above more material
}

static void testCoveredChoice(void) {
    TMScan scan={
        .tileCount=3,.trayCount=5,.coveredCount=1,
        .tiles={{{.1,.2,.13,.06},1,2},{{.4,.2,.13,.06},2,0},{{.7,.2,.13,.06},3,0}},
        .held={{.type=1},{.type=4},{.type=5},{.type=5},{.type=6}},
        .covered={{{.47,.23,.13,.06},5,UINT64_C(1)<<1}},
    };
    TMScan previous=scan;
    assert(TMChooseTile(&scan,&previous)==1); // open the third tile of a set held in the tray
    previous.covered[0].type=6;
    assert(TMChooseTile(&scan,&previous)==-1); // protect the penultimate slot without a confirmed route
    scan.covered[0].blockers=0;
    assert(TMChooseTile(&scan,&scan)==-1); // visually known, with unknown blockers
    scan.covered[0].blockers=(UINT64_C(1)<<1)|(UINT64_C(1)<<2);
    assert(TMChooseTile(&scan,&scan)==-1); // there is room for only one blocker
    scan.trayCount--;
    previous=scan;
    TMTile swap=previous.tiles[0];
    previous.tiles[0]=previous.tiles[2];
    previous.tiles[2]=swap;
    previous.covered[0].blockers=(UINT64_C(1)<<0)|(UINT64_C(1)<<1);
    int first=TMChooseTile(&scan,&previous);
    assert(first==1 || first==2); // enough room to remove both blockers before clearing the set
    scan.trayCount++;
    scan.held[scan.trayCount++].type=6;
    previous=scan;
    assert(TMChooseTile(&scan,&previous)==-1); // covered tiles never justify using the last slot
    scan.tiles[2].type=5;
    assert(TMChooseTile(&scan,&previous)==2);
}

static void testLookaheadAndTapVerification(void) {
    TMScan board={
        .tileCount=3,.trayCount=3,.coveredCount=2,
        .tiles={{{.1,.2,.13,.06},2,4},{{.4,.2,.13,.06},4,0},{{.7,.2,.13,.06},5,0}},
        .held={{.type=1},{.type=2},{.type=3}},
        .covered={{{.46,.23,.13,.06},1,UINT64_C(1)<<1},{{.76,.23,.13,.06},1,UINT64_C(1)<<2}},
    };
    int best=TMChooseTile(&board,&board);
    assert(best==1 || best==2); // both blockers must go before the two covered tiles complete a triple
    assert(TMChooseTile(&board,NULL)==0);

    board.tiles[2].type=board.tiles[1].type;
    TMScan after=board;
    after.held[after.trayCount++].type=board.tiles[1].type;
    assert(!TMTapConfirmed(&board,&after,1)); // tray changed, but both tiles are still on the board
    after.tileCount--;
    assert(!TMTapConfirmed(&board,&after,1)); // the other tile of the same type disappeared
    assert(TMTapConfirmed(&board,&after,2));
    after.tiles[1]=board.tiles[2];
    assert(TMTapConfirmed(&board,&after,1));
}

static CGContextRef drawScreenshot(CGImageRef image,NSMutableData *pixels,int width,int height) {
    CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
    CGContextRef context=CGBitmapContextCreate(pixels.mutableBytes,width,height,8,width*4,rgb,kCGImageAlphaPremultipliedLast|kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(rgb);
    assert(context);
    CGContextDrawImage(context,CGRectMake(0,0,width,height),image);
    return context;
}

static void testScreenshot(CGImageRef image,double scale) {
    int width=(int)round(CGImageGetWidth(image)*scale);
    int height=(int)round(CGImageGetHeight(image)*scale);
    NSMutableData *pixels=[NSMutableData dataWithLength:(NSUInteger)width*height*4];
    CGContextRef context=drawScreenshot(image,pixels,width,height);

    TMCatalogue catalogue={0};
    TMScan before;
    assert(TMRecognize(pixels.bytes,width,height,&catalogue,&before));
    assert(before.tileCount==9 && before.trayCount==0 && catalogue.count==8);
    assert(before.tray.y>.84 && before.tray.y+before.tray.height<.94);
    unsigned cheese=before.tiles[4].type;
    assert(cheese && cheese==before.tiles[7].type && cheese!=before.tiles[8].type);
    assert(TMChooseTile(&before,NULL)>=0);
    // The same covered tiles should be found when this board is resized.
    BOOL foundWatermelon=NO,foundHoney=NO,foundFly=NO,foundOnion=NO;
    for(unsigned i=0;i<before.coveredCount;i++) {
        TMCoveredTile tile=before.covered[i];
        assert(!(tile.blockers>>before.tileCount));
        if(tile.type==before.tiles[2].type && (tile.blockers&(UINT64_C(1)<<1)) &&
           fabs(tile.rect.x-.628)<.020 && fabs(tile.rect.y-.118)<.012) foundWatermelon=YES;
        if(tile.type==before.tiles[8].type && (tile.blockers&(UINT64_C(1)<<8)) &&
           fabs(tile.rect.x-.628)<.020 && fabs(tile.rect.y-.435)<.012) foundHoney=YES;
        if(tile.type==before.tiles[6].type && (tile.blockers&(UINT64_C(1)<<7)) &&
           fabs(tile.rect.x-.108)<.020 && fabs(tile.rect.y-.371)<.012) foundFly=YES;
        if(tile.type==before.tiles[5].type && (tile.blockers&(UINT64_C(1)<<8)) &&
           fabs(tile.rect.x-.763)<.020 && fabs(tile.rect.y-.371)<.012) foundOnion=YES;
    }
    assert(foundWatermelon && foundHoney && foundFly && foundOnion);

    // Simulate the image of a board tile reduced to tray size. This checks both
    // the tray geometry and the same icon ID across board and tray artwork.
    double originalHeight=CGImageGetHeight(image);
    double originalWidth=CGImageGetWidth(image);
    CGImageRef tile=CGImageCreateWithImageInRect(image,CGRectMake(.435*originalWidth,.277*originalHeight,.125*originalWidth,.055*originalHeight));
    assert(tile);
    int size=(int)round(.096*width);
    int top=(int)round(.856*height);
    CGContextDrawImage(context,CGRectMake(.12*width,height-top-size,size,size),tile);
    CGImageRelease(tile);
    TPRect removed=before.tiles[4].rect;
    CGRect removedPixels=CGRectMake(removed.x*width,(1-removed.y-removed.height)*height,
        removed.width*width,removed.height*height);
    CGContextSetRGBFillColor(context,.08,.12,.08,1);
    CGContextFillRect(context,CGRectInset(removedPixels,-2,-2));
    CGContextRelease(context);

    TMScan after;
    assert(TMRecognize(pixels.bytes,width,height,&catalogue,&after));
    assert(after.trayCount==1 && after.held[0].type==cheese);
    assert(TMTapConfirmed(&before,&after,4));
    assert(!TMScanMatches(&before,&after));
}

static void testWindowedApples(CGImageRef image,double scale,TMCatalogue *catalogue) {
    int width=(int)round(CGImageGetWidth(image)*scale);
    int height=(int)round(CGImageGetHeight(image)*scale);
    NSMutableData *pixels=[NSMutableData dataWithLength:(NSUInteger)width*height*4];
    CGContextRelease(drawScreenshot(image,pixels,width,height));

    TMScan scan;
    assert(TMRecognize(pixels.bytes,width,height,catalogue,&scan));
    assert(scan.tileCount==6 && scan.trayCount==6);
    unsigned apple=scan.tiles[4].type,berry=scan.tiles[1].type;
    assert(apple && berry && apple!=berry);
    assert(fabs(scan.tiles[4].rect.x-.37)<.02 && fabs(scan.tiles[4].rect.y-.34)<.02);
    unsigned limes[2]={0};
    for(unsigned i=0;i<scan.trayCount;i++) {
        TMTile tile=scan.held[i];
        if(tile.rect.x>.42 && tile.rect.x<.47) limes[0]=tile.type;
        if(tile.rect.x>.55 && tile.rect.x<.60) limes[1]=tile.type;
        if(tile.rect.x>.67) assert(tile.type==berry);
    }
    assert(limes[0] && limes[0]==limes[1]);
    BOOL foundApple=NO;
    for(unsigned i=0;i<scan.coveredCount;i++) {
        TMCoveredTile tile=scan.covered[i];
        if(tile.type==apple && (tile.blockers&(UINT64_C(1)<<5)) && fabs(tile.rect.x-.505)<.018 && fabs(tile.rect.y-.407)<.014)
            foundApple=YES;
    }
    assert(foundApple);
    assert(TMChooseTile(&scan,&scan)==-1); // full except for one slot, no open match
}

static unsigned typeAt(const TMScan *scan,double x,double y) {
    for(unsigned i=0;i<scan->tileCount;i++) {
        TMTile tile=scan->tiles[i];
        if(fabs(tile.rect.x-x)<.018 && fabs(tile.rect.y-y)<.012) return tile.type;
    }
    return 0;
}

static void testDenseBoard(CGImageRef image,double scale) {
    int width=(int)round(CGImageGetWidth(image)*scale);
    int height=(int)round(CGImageGetHeight(image)*scale);
    NSMutableData *pixels=[NSMutableData dataWithLength:(NSUInteger)width*height*4];
    CGContextRelease(drawScreenshot(image,pixels,width,height));

    TMScan scan;
    TMCatalogue catalogue={0};
    assert(TMRecognize(pixels.bytes,width,height,&catalogue,&scan));
    unsigned onion=typeAt(&scan,.50,.182),leaf=typeAt(&scan,.372,.12);
    assert(onion && onion==typeAt(&scan,.355,.466) && leaf && onion!=leaf && scan.trayCount==2);
    BOOL foundLeaf=NO;
    for(unsigned i=0;i<scan.coveredCount;i++) {
        TMCoveredTile tile=scan.covered[i];
        if(tile.type==leaf && !tile.blockers && fabs(tile.rect.x-.177)<.018 && fabs(tile.rect.y-.183)<.014)
            foundLeaf=YES;
    }
    assert(foundLeaf);
}

static CGImageRef loadScreenshot(const char *path) {
    NSURL *url=[NSURL fileURLWithPath:@(path)];
    CGImageSourceRef source=CGImageSourceCreateWithURL((__bridge CFURLRef)url,NULL);
    assert(source);
    CGImageRef image=CGImageSourceCreateImageAtIndex(source,0,NULL);
    CFRelease(source);
    assert(image);
    return image;
}

int main(int argc,const char *argv[]) {
    @autoreleasepool {
        assert(argc==4);
        testMoveChoice();
        testCoveredChoice();
        testLookaheadAndTapVerification();
        CGImageRef image=loadScreenshot(argv[1]);
        for(int i=0;i<3;i++) testScreenshot(image,.75+i*.25);
        CGImageRelease(image);
        CGImageRef windowed=loadScreenshot(argv[2]);
        TMCatalogue catalogue={0};
        for(int i=0;i<3;i++) testWindowedApples(windowed,.75+i*.25,&catalogue);
        CGImageRelease(windowed);
        CGImageRef dense=loadScreenshot(argv[3]);
        for(int i=0;i<3;i++) testDenseBoard(dense,.75+i*.25);
        CGImageRelease(dense);
        puts("PASS: exposed and covered tiles, dense board, tray recognition and triple removal");
    }
    return 0;
}
