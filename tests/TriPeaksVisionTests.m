#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <CoreText/CoreText.h>
#import <Vision/Vision.h>
#import "../TweakLoader/TriPeaksRecognizer.h"
#import "../TweakLoader/TriPeaksEngine.h"
#import "../TweakLoader/TriPeaksImage.h"
#include <assert.h>
#include <string.h>
#include <math.h>

// Probe execution capability using ordinary text, independent of card OCR.
// Empty/incorrect results from a completed request are NOT an unavailable runtime.
static BOOL accurateVisionAvailable(void) {
    CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
    CGContextRef context=CGBitmapContextCreate(NULL,900,140,8,900*4,rgb,kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(rgb); assert(context);
    CGContextSetRGBFillColor(context,1,1,1,1); CGContextFillRect(context,CGRectMake(0,0,900,140));
    CTFontRef font=CTFontCreateWithName(CFSTR("Helvetica"),48,NULL);
    NSAttributedString *text=[[NSAttributedString alloc] initWithString:@"TRIPEAKS 1234567890"
        attributes:@{(__bridge NSString *)kCTFontAttributeName:(__bridge id)font}];
    CTLineRef line=CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)text);
    CGContextSetRGBFillColor(context,0,0,0,1); CGContextSetTextPosition(context,20,50);
    CTLineDraw(line,context); CFRelease(line); CFRelease(font);
    CGImageRef image=CGBitmapContextCreateImage(context); CGContextRelease(context); assert(image);
    BOOL available=NO;
    for(int cpu=0;cpu<2 && !available;cpu++) {
        VNRecognizeTextRequest *request=[VNRecognizeTextRequest new];
        request.recognitionLevel=VNRequestTextRecognitionLevelAccurate;
        request.recognitionLanguages=@[@"en-US"]; request.usesLanguageCorrection=NO;
        if(cpu) {
            #pragma clang diagnostic push
            #pragma clang diagnostic ignored "-Wdeprecated-declarations"
            request.usesCPUOnly=YES;
            #pragma clang diagnostic pop
        }
        NSError *error=nil;
        VNImageRequestHandler *handler=[[VNImageRequestHandler alloc] initWithCGImage:image options:@{}];
        available=[handler performRequests:@[request] error:&error];
        if(!available) fprintf(stderr,"Vision Accurate capability probe (CPU=%d) failed: %s\n",cpu,(error.description ?: @"no NSError returned").UTF8String);
    }
    CGImageRelease(image); return available;
}

static void testSixNineFixture(NSURL *folder) {
    NSURL *url=[folder URLByAppendingPathComponent:@"tripeaks-six-nine.png"];
    CGImageSourceRef source=CGImageSourceCreateWithURL((__bridge CFURLRef)url,NULL); assert(source);
    CGImageRef image=CGImageSourceCreateImageAtIndex(source,0,NULL); CFRelease(source); assert(image);
    size_t w=CGImageGetWidth(image),h=CGImageGetHeight(image);
    NSMutableData *data=[NSMutableData dataWithLength:w*h*4];
    CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
    CGContextRef context=CGBitmapContextCreate(data.mutableBytes,w,h,8,w*4,rgb,kCGImageAlphaPremultipliedLast|kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(rgb); assert(context);
    CGContextDrawImage(context,CGRectMake(0,0,w,h),image); CGContextRelease(context); CGImageRelease(image);
    // Actual 9, 6, 9 faces cropped from the reported screenshot.
    assert(TPReadSixNine(data.bytes,(int)w,(int)h,(TPRect){4.0/w,4.0/h,88.0/w,116.0/h})==9);
    assert(TPReadSixNine(data.bytes,(int)w,(int)h,(TPRect){96.0/w,4.0/h,88.0/w,116.0/h})==6);
    assert(TPReadSixNine(data.bytes,(int)w,(int)h,(TPRect){188.0/w,4.0/h,86.0/w,117.0/h})==9);
}
static BOOL testReportedRankConflict(NSURL *folder,BOOL runOCR) {
    NSURL *url=[folder URLByAppendingPathComponent:@"tripeaks-red-ranks.png"];
    CGImageSourceRef source=CGImageSourceCreateWithURL((__bridge CFURLRef)url,NULL); assert(source);
    CGImageRef image=CGImageSourceCreateImageAtIndex(source,0,NULL); CFRelease(source); assert(image);
    size_t w=CGImageGetWidth(image),h=CGImageGetHeight(image);
    NSMutableData *data=[NSMutableData dataWithLength:w*h*4];
    CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
    CGContextRef context=CGBitmapContextCreate(data.mutableBytes,w,h,8,w*4,rgb,kCGImageAlphaPremultipliedLast|kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(rgb); assert(context);
    CGContextDrawImage(context,CGRectMake(0,0,w,h),image); CGContextRelease(context);
    TPLayout layout; assert(TPDetectLayout(data.bytes,(int)w,(int)h,&layout));
    TPRect faces[52];
    int count=TPFindFaces(data.bytes,(int)w,(int)h,layout.board,layout.cardWidth,layout.cardHeight,faces,52);
    assert(count==4);
    assert(TPReadSixNine(data.bytes,(int)w,(int)h,faces[3])==6);
    if(!runOCR) { CGImageRelease(image); return YES; }
    CGRect target=CGRectInset(CGRectMake(layout.target.x,layout.target.y,layout.target.width,layout.target.height),-.01,-.008);
    NSError *error=nil;
    TPScan *scan=[LCTriPeaksRecognizer scanImage:image pixels:data width:(NSInteger)w height:(NSInteger)h
        boardArea:CGRectMake(layout.board.x,layout.board.y,layout.board.width,layout.board.height)
        targetArea:target cardSize:CGSizeMake(layout.cardWidth,layout.cardHeight) error:&error];
    CGImageRelease(image);
    if(!scan) {
        fprintf(stderr,"Reported rank-conflict fixture: %s\n",(error.description ?: @"no NSError returned").UTF8String);
        return NO;
    }
    if(scan.targetRank!=3 || scan.cards.count!=4) {
        fprintf(stderr,"Reported rank-conflict fixture: expected target=3, cards=4; received target=%d, cards=%lu\n",scan.targetRank,(unsigned long)scan.cards.count);
        return NO;
    }
    int ranks[]={8,10,4,6};
    for(int i=0;i<4;i++) if(scan.cards[i].rank!=ranks[i]) {
        fprintf(stderr,"Reported rank-conflict fixture: card %d expected=%d, received=%d\n",i,ranks[i],scan.cards[i].rank);
        return NO;
    }
    return YES;
}
static void testGameFontFixtures(NSURL *folder) {
    NSArray *names=@[@"tripeaks-open-ranks.png",@"tripeaks-red-ranks.png",@"tripeaks-level1.png"];
    int expected[3][12]={{6,5,8,12,1,2,7,3,4,13,1,2},{8,10,4,6},{1}};
    int counts[]={12,4,1},targets[]={2,3,13};
    for(int fixture=0;fixture<3;fixture++) {
        NSURL *url=[folder URLByAppendingPathComponent:names[fixture]];
        CGImageSourceRef source=CGImageSourceCreateWithURL((__bridge CFURLRef)url,NULL); assert(source);
        CGImageRef original=CGImageSourceCreateImageAtIndex(source,0,NULL); CFRelease(source); assert(original);
        for(int variant=0;variant<3;variant++) {
            double scale=.75+variant*.25;
            int w=(int)round(CGImageGetWidth(original)*scale),h=(int)round(CGImageGetHeight(original)*scale);
            NSMutableData *pixels=[NSMutableData dataWithLength:(NSUInteger)w*h*4];
            CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
            CGContextRef context=CGBitmapContextCreate(pixels.mutableBytes,(size_t)w,(size_t)h,8,(size_t)w*4,rgb,kCGImageAlphaPremultipliedLast|kCGBitmapByteOrder32Big);
            CGColorSpaceRelease(rgb); assert(context);
            CGContextSetInterpolationQuality(context,kCGInterpolationHigh);
            CGContextDrawImage(context,CGRectMake(0,0,w,h),original); CGContextRelease(context);
            TPLayout layout; assert(TPDetectLayout(pixels.bytes,w,h,&layout));
            TPRect faces[52]; int count=TPFindFaces(pixels.bytes,w,h,layout.board,layout.cardWidth,layout.cardHeight,faces,52);
            assert(count==counts[fixture]);
            assert(TPMatchRank(pixels.bytes,w,h,layout.target)==targets[fixture]);
            for(int i=0;i<count;i++) {
                int rank=TPMatchRank(pixels.bytes,w,h,faces[i]);
                if(rank!=expected[fixture][i]) fprintf(stderr,"Game-font fixture %d scale %.2f card %d: expected=%d got=%d\n",fixture,scale,i,expected[fixture][i],rank);
                assert(rank==expected[fixture][i]);
            }
        }
        CGImageRelease(original);
    }
}

int main(int argc,const char *argv[]) {
    @autoreleasepool {
        BOOL allowUnavailable=argc==3 && strcmp(argv[2],"--allow-unavailable-vision")==0;
        if(argc!=2 && !allowUnavailable) { fprintf(stderr,"Usage: tripeaks-vision-tests level1.png [--allow-unavailable-vision]\n"); return 2; }
        NSError *invalidError=nil;
        TPScan *invalid=[LCTriPeaksRecognizer scanImage:NULL pixels:[NSData data] width:0 height:0
            boardArea:CGRectZero targetArea:CGRectZero cardSize:CGSizeZero error:&invalidError];
        assert(!invalid && invalidError);
        NSURL *url=[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]];
        testSixNineFixture(url.URLByDeletingLastPathComponent);
        testGameFontFixtures(url.URLByDeletingLastPathComponent);
        if(!testReportedRankConflict(url.URLByDeletingLastPathComponent,NO)) return 1;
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
        // Exercise the complete reported-screen recognizer before probing Vision:
        // these supported game-font ranks must not depend on OCR availability.
        if(!testReportedRankConflict(url.URLByDeletingLastPathComponent,YES)) { CGImageRelease(image); return 1; }
        puts("PASS: image validation, face/layout segmentation, real 6/9 glyphs, and blank-image errors");
        if(!accurateVisionAvailable()) {
            CGImageRelease(image);
            if(allowUnavailable) {
                puts("SKIP: live OCR assertions only; Vision Accurate cannot execute on this runner (exit 77).");
                return 77;
            }
            fprintf(stderr,"FAIL: Vision Accurate unavailable; rerun on a supported macOS environment.\n");
            return 1;
        }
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
