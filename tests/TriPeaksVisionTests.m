#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import "../TweakLoader/TriPeaksRecognizer.h"
#import "../TweakLoader/TriPeaksEngine.h"
#import "../TweakLoader/TriPeaksImage.h"
#include <assert.h>

int main(int argc,const char *argv[]) {
    @autoreleasepool {
        if(argc!=2) { fprintf(stderr,"Usage: tripeaks-vision-tests level1.png\n"); return 2; }
        NSError *invalidError=nil;
        TPScan *invalid=[LCTriPeaksRecognizer scanImage:NULL pixels:[NSData data] width:0 height:0
            boardArea:CGRectZero targetArea:CGRectZero cardSize:CGSizeZero error:&invalidError];
        assert(!invalid && invalidError);
        NSURL *url=[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]];
        CGImageSourceRef source=CGImageSourceCreateWithURL((__bridge CFURLRef)url,NULL);
        assert(source);
        CGImageRef original=CGImageSourceCreateImageAtIndex(source,0,NULL); CFRelease(source);
        assert(original);
        // Match the centered 9:20 crop used by the guest capture path.
        double height=(double)CGImageGetHeight(original),originalWidth=(double)CGImageGetWidth(original);
        double cropWidth=height*9/20;
        CGImageRef image=CGImageCreateWithImageInRect(original,CGRectMake((originalWidth-cropWidth)/2,0,cropWidth,height));
        CGImageRelease(original); assert(image);
        NSInteger width=(NSInteger)CGImageGetWidth(image),h=(NSInteger)CGImageGetHeight(image);
        NSMutableData *pixels=[NSMutableData dataWithLength:(NSUInteger)(width*h*4)];
        CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
        CGContextRef context=CGBitmapContextCreate(pixels.mutableBytes,(size_t)width,(size_t)h,8,(size_t)width*4,rgb,kCGImageAlphaPremultipliedLast|kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(rgb); assert(context);
        CGContextDrawImage(context,CGRectMake(0,0,width,h),image); CGContextRelease(context);
        TPRect faces[52];
        int boardFaces=TPFindFaces(pixels.bytes,(int)width,(int)h,(TPRect){.04,.12,.92,.56},64.0/width,86.0/h,faces,52);
        int targetFaces=TPFindFaces(pixels.bytes,(int)width,(int)h,(TPRect){.71,.87,.2,.12},64.0/width,86.0/h,faces,52);
        if(boardFaces!=1 || targetFaces!=1) {
            fprintf(stderr,"Face segmentation failed: board=%d target=%d, expected 1 each\n",boardFaces,targetFaces);
            CGImageRelease(image); return 1;
        }
        // An empty image must always return a useful NSError, even if Vision.results is nil.
        NSMutableData *blank=[NSMutableData dataWithLength:(NSUInteger)(width*h*4)];
        CGColorSpaceRef blankRGB=CGColorSpaceCreateDeviceRGB();
        CGContextRef blankContext=CGBitmapContextCreate(blank.mutableBytes,(size_t)width,(size_t)h,8,(size_t)width*4,blankRGB,kCGImageAlphaPremultipliedLast|kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(blankRGB); assert(blankContext);
        CGImageRef blankImage=CGBitmapContextCreateImage(blankContext); CGContextRelease(blankContext);
        assert(blankImage);
        NSError *blankError=nil;
        TPScan *empty=[LCTriPeaksRecognizer scanImage:blankImage pixels:blank width:width height:h
            boardArea:CGRectMake(.04,.12,.92,.56) targetArea:CGRectMake(.71,.87,.20,.12)
            cardSize:CGSizeMake(64.0/width,86.0/h) error:&blankError];
        CGImageRelease(blankImage);
        assert(!empty && blankError.localizedDescription.length);
        NSError *error=nil;
        TPScan *scan=[LCTriPeaksRecognizer scanImage:image pixels:pixels width:width height:h
            boardArea:CGRectMake(.04,.12,.92,.56) targetArea:CGRectMake(.71,.87,.20,.12)
            cardSize:CGSizeMake(64.0/width,86.0/h) error:&error];
        CGImageRelease(image);
        if(!scan) {
            fprintf(stderr,"Vision fixture failed: %s\n",(error.description ?: @"Recognizer returned nil without NSError").UTF8String);
            return 1;
        }
        if(scan.targetRank!=13 || scan.cards.count!=1 || scan.cards[0].rank!=1) {
            fprintf(stderr,"Expected target K and one open A; got target=%d cards=%lu\n",scan.targetRank,(unsigned long)scan.cards.count);
            return 1;
        }
        TPCard card={scan.cards[0].rank,true,0};
        assert(TPChooseMove(scan.targetRank,&card,1,100).firstIndex==0);
        assert([LCTriPeaksRecognizer scan:scan matches:scan]);
        puts("PASS: provided level-1 screenshot recognizes K target, one exposed A, and K-to-A move");
    }
    return 0;
}
