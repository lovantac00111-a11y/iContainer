#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#include "../TweakLoader/SymbolSortImage.h"
#include <assert.h>
#include <stdio.h>
#include <math.h>
int main(int argc,const char *argv[]) {
    @autoreleasepool {
        assert(argc==3);
        for(int fixture=1;fixture<argc;fixture++) {
        NSURL *url=[NSURL fileURLWithPath:@(argv[fixture])];
        CGImageSourceRef source=CGImageSourceCreateWithURL((__bridge CFURLRef)url,NULL);assert(source);
        CGImageRef original=CGImageSourceCreateImageAtIndex(source,0,NULL);CFRelease(source);assert(original);
        for(int variant=0;variant<3;variant++) {
            double scale=.75+variant*.25;
            int w=(int)round(CGImageGetWidth(original)*scale),h=(int)round(CGImageGetHeight(original)*scale);
            NSMutableData *pixels=[NSMutableData dataWithLength:(NSUInteger)w*h*4];
            CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
            CGContextRef ctx=CGBitmapContextCreate(pixels.mutableBytes,w,h,8,w*4,rgb,kCGImageAlphaPremultipliedLast|kCGBitmapByteOrder32Big);
            CGColorSpaceRelease(rgb);assert(ctx);CGContextSetInterpolationQuality(ctx,kCGInterpolationHigh);
            CGContextDrawImage(ctx,CGRectMake(0,0,w,h),original);CGContextRelease(ctx);
            SSCatalogue catalogue={0};SSScan scan;
            assert(SSRecognize(pixels.bytes,w,h,&catalogue,&scan));
            if(fixture==1) {
            assert(scan.board.count==12 && catalogue.count==10);
            for(int i=0;i<10;i++) assert(scan.board.tubes[i].size==4);
            assert(scan.board.tubes[10].size==0 && scan.board.tubes[11].size==0);
            assert(scan.board.tubes[0].cells[3]==scan.board.tubes[4].cells[3]); // hearts
            assert(scan.board.tubes[1].cells[3]==scan.board.tubes[6].cells[3]); // circles
            assert(scan.board.tubes[1].cells[2]==scan.board.tubes[9].cells[2]); // plus
            assert(scan.board.tubes[2].cells[2]==scan.board.tubes[9].cells[3]); // squares
            assert(scan.board.tubes[3].cells[3]==scan.board.tubes[7].cells[3]); // bars
            assert(scan.board.tubes[0].cells[0]==SS_UNKNOWN && scan.board.tubes[3].cells[2]==SS_UNKNOWN);
            } else {
                assert(scan.board.count==15 && catalogue.count==13);
                int sizes[15]={4,4,4,4,3,3,4,4,4,4,4,4,4,2,0};
                int expected[15][4]={{-1,3,6,11},{13,12,2,4},{2,3,4,8},{9,7,2,12},{13,1,10,0},
                    {-1,5,4,0},{7,1,8,1},{-1,12,3,2},{-1,6,7,11},{-1,3,10,5},{1,9,10,5},
                    {-1,5,9,12},{-1,10,7,9},{6,6,0,0},{0,0,0,0}};
                for(int i=0;i<15;i++) {
                    assert(scan.board.tubes[i].size==sizes[i]);
                    for(int j=0;j<4;j++) {
                        int id=scan.board.tubes[i].cells[j],type=id>0 ? catalogue.types[id-1]:id;
                        assert(type==expected[i][j]);
                    }
                }
                assert(scan.board.tubes[0].cells[3]!=scan.board.tubes[3].cells[1]); // inverted/upright triangle
                assert(scan.board.tubes[1].cells[1]!=scan.board.tubes[2].cells[3]); // vertical bars/square
                assert(scan.board.tubes[1].cells[0]!=scan.board.tubes[1].cells[3]); // pentagon/circle
            }
            SSMove move=SSChooseMove(&scan.board,NULL,32);assert(move.from>=0 && SSAmount(&scan.board,move.from,move.to));
            for(int i=0;i<scan.board.count;i++) {
                SSRect r=scan.tubes[i];assert(r.x>=0 && r.x+r.width<=1 && r.y>.025 && r.y+r.height<.96);
                if(fixture==1) assert(r.y>.18 && r.y+r.height<.82); // original paid controls stay outside the board
            }
            NSMutableData *changed=[pixels mutableCopy];uint8_t *bytes=changed.mutableBytes;
            // Recolor tube interiors, preserving all white glyph pixels and rims.
            // Symbol IDs must depend on shapes, never on the liquid fill colors.
            for(int i=0;i<scan.board.count;i++) {
                SSRect r=scan.tubes[i];
                for(int y=(int)((r.y+r.height*.09)*h);y<(int)((r.y+r.height*.91)*h);y++)
                    for(int x=(int)((r.x+r.width*.18)*w);x<(int)((r.x+r.width*.82)*w);x++) {
                        uint8_t *p=bytes+((size_t)y*w+x)*4;
                        if(p[0]<170 || p[1]<170 || p[2]<170) {p[0]=25;p[1]=50;p[2]=80;}
                    }
            }
            SSScan recolored;assert(SSRecognize(changed.bytes,w,h,&catalogue,&recolored));
            assert(SSHash(&scan.board)==SSHash(&recolored.board));
        }
        CGImageRelease(original);
        }
        NSMutableData *blank=[NSMutableData dataWithLength:591*1280*4];SSCatalogue empty={0};SSScan absent;
        assert(!SSRecognize(blank.bytes,591,1280,&empty,&absent));
        puts("PASS: 12/15 tubes, 13 shape identities, partial/empty tubes, badge interference, recoloring and board bounds");
    }
    return 0;
}
