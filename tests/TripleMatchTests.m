#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#include "../TweakLoader/TripleMatch.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>

static void testMoveChoice(void) {
    TMScan board={.tileCount=3,.trayCount=TM_TRAY_CAPACITY-1};
    board.tiles[0]=(TMTile){.type=3,.revealHint=4};
    board.tiles[1]=(TMTile){.type=2};
    board.tiles[2]=(TMTile){.type=1};
    for(unsigned i=0;i<board.trayCount;i++) board.held[i].type=i/2+1;
    assert(TMChooseTile(&board)==0); // finish a triple even with one slot left
    board.tiles[0].type=4;
    board.tiles[1].type=5;
    board.tiles[2].type=6;
    assert(TMChooseTile(&board)==-1);
    board.tiles[1].type=1;
    assert(TMChooseTile(&board)==1);

    TMScan after=board;
    after.trayCount-=2;
    for(unsigned i=0;i<after.trayCount;i++) after.held[i]=board.held[i+2];
    assert(TMTapConfirmed(&board,&after,1));
    assert(!TMTapConfirmed(&board,&after,2));
    assert(!TMTapConfirmed(&board,&board,1));

    board.trayCount=0;
    for(unsigned i=0;i<board.tileCount;i++) board.tiles[i].type=2;
    board.tiles[2].revealHint=3;
    board.tiles[0].revealHint=0;
    assert(TMChooseTile(&board)==2); // same match, prefer the tile above more material
}

static void testScreenshot(CGImageRef image,double scale) {
    int width=(int)round(CGImageGetWidth(image)*scale);
    int height=(int)round(CGImageGetHeight(image)*scale);
    NSMutableData *pixels=[NSMutableData dataWithLength:(NSUInteger)width*height*4];
    CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
    CGContextRef context=CGBitmapContextCreate(pixels.mutableBytes,width,height,8,width*4,rgb,kCGImageAlphaPremultipliedLast|kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(rgb);
    assert(context);
    CGContextDrawImage(context,CGRectMake(0,0,width,height),image);

    TMCatalogue catalogue={0};
    TMScan before;
    assert(TMRecognize(pixels.bytes,width,height,&catalogue,&before));
    assert(before.tileCount==9 && before.trayCount==0 && catalogue.count==8);
    assert(before.tray.y>.84 && before.tray.y+before.tray.height<.94);
    unsigned cheese=before.tiles[4].type;
    assert(cheese && cheese==before.tiles[7].type && cheese!=before.tiles[8].type);
    assert(TMChooseTile(&before)>=0);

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
    CGContextRelease(context);

    TMScan after;
    assert(TMRecognize(pixels.bytes,width,height,&catalogue,&after));
    assert(after.trayCount==1 && after.held[0].type==cheese);
    assert(TMTapConfirmed(&before,&after,cheese));
    assert(!TMScanMatches(&before,&after));
}

int main(int argc,const char *argv[]) {
    @autoreleasepool {
        assert(argc==2);
        testMoveChoice();
        NSURL *url=[NSURL fileURLWithPath:@(argv[1])];
        CGImageSourceRef source=CGImageSourceCreateWithURL((__bridge CFURLRef)url,NULL);
        assert(source);
        CGImageRef image=CGImageSourceCreateImageAtIndex(source,0,NULL);
        CFRelease(source);
        assert(image);
        for(int i=0;i<3;i++) testScreenshot(image,.75+i*.25);
        CGImageRelease(image);
        puts("PASS: exposed tiles, matching artwork in the tray, triple removal and tray capacity");
    }
    return 0;
}
