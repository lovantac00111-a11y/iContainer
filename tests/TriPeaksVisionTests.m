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
static void testVictoryDialog(NSURL *folder,NSString *fixture,double expectedButtonCenter) {
    NSURL *url=[folder URLByAppendingPathComponent:fixture];
    CGImageSourceRef source=CGImageSourceCreateWithURL((__bridge CFURLRef)url,NULL); assert(source);
    CGImageRef original=CGImageSourceCreateImageAtIndex(source,0,NULL); CFRelease(source); assert(original);
    for(int variant=0;variant<3;variant++) {
        double scale=.75+variant*.25;
        int w=(int)round(CGImageGetWidth(original)*scale),h=(int)round(CGImageGetHeight(original)*scale);
        NSMutableData *pixels=[NSMutableData dataWithLength:(NSUInteger)w*h*4];
        CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
        CGContextRef context=CGBitmapContextCreate(pixels.mutableBytes,(size_t)w,(size_t)h,8,(size_t)w*4,rgb,kCGImageAlphaPremultipliedLast|kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(rgb); assert(context);
        CGContextDrawImage(context,CGRectMake(0,0,w,h),original);
        CGContextRelease(context);
        TPRect next; assert(TPDetectDialog(pixels.bytes,w,h,&next)==TP_DIALOG_WIN);
        double centerX=next.x+next.width/2,centerY=next.y+next.height/2;
        assert(centerX>.6 && centerX<.85 && fabs(centerY-expectedButtonCenter)<.015);
        NSMutableData *disabled=[pixels mutableCopy];
        uint8_t *bytes=disabled.mutableBytes;
        for(int y=(int)((expectedButtonCenter-.042)*h);y<(int)((expectedButtonCenter+.042)*h);y++)
            for(int x=(int)(.53*w);x<(int)(.91*w);x++) {
            uint8_t *p=bytes+((size_t)y*w+x)*4; p[0]=p[1]=p[2]=80;
        }
        assert(!TPDetectVictory(disabled.bytes,w,h,&next));
        NSMutableData *noTitle=[pixels mutableCopy]; bytes=noTitle.mutableBytes;
        for(int y=(int)(.29*h);y<(int)(.40*h);y++) for(int x=0;x<w;x++) {
            uint8_t *p=bytes+((size_t)y*w+x)*4; p[0]=p[1]=p[2]=0;
        }
        assert(!TPDetectVictory(noTitle.bytes,w,h,&next)); // buttons alone are insufficient
    }
    CGImageRelease(original);
}
static void testLossDialogs(NSURL *folder) {
    NSArray *names=@[@"tripeaks-give-up.png",@"tripeaks-lose.png"];
    TPDialogKind kinds[]={TP_DIALOG_GIVE_UP,TP_DIALOG_LOSE};
    for(int fixture=0;fixture<2;fixture++) {
        CGImageSourceRef source=CGImageSourceCreateWithURL((__bridge CFURLRef)[folder URLByAppendingPathComponent:names[fixture]],NULL); assert(source);
        CGImageRef original=CGImageSourceCreateImageAtIndex(source,0,NULL); CFRelease(source); assert(original);
        for(int variant=0;variant<3;variant++) {
            double scale=.75+variant*.25;
            int w=(int)round(CGImageGetWidth(original)*scale),h=(int)round(CGImageGetHeight(original)*scale);
            NSMutableData *pixels=[NSMutableData dataWithLength:(NSUInteger)w*h*4];
            CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
            CGContextRef context=CGBitmapContextCreate(pixels.mutableBytes,(size_t)w,(size_t)h,8,(size_t)w*4,rgb,kCGImageAlphaPremultipliedLast|kCGBitmapByteOrder32Big);
            CGColorSpaceRelease(rgb); assert(context);
            CGContextDrawImage(context,CGRectMake(0,0,w,h),original); CGContextRelease(context);
            TPRect button;
            assert(TPDetectDialog(pixels.bytes,w,h,&button)==kinds[fixture]);
            // The give-up dialog must choose LEFT, never the gold confirm button.
            assert(fixture==0 ? button.x+button.width<.5 : button.x>.5);
            NSMutableData *disabled=[pixels mutableCopy]; uint8_t *bytes=disabled.mutableBytes;
            for(int y=(int)(button.y*h);y<(int)((button.y+button.height)*h);y++)
                for(int x=(int)(button.x*w);x<(int)((button.x+button.width)*w);x++) {
                    uint8_t *p=bytes+((size_t)y*w+x)*4; p[0]=p[1]=p[2]=80;
                }
            assert(TPDetectDialog(disabled.bytes,w,h,&button)==TP_DIALOG_NONE);
            NSMutableData *noText=[pixels mutableCopy]; bytes=noText.mutableBytes;
            for(int y=(int)(.29*h);y<(int)(.47*h);y++) for(int x=(int)(.1*w);x<(int)(.9*w);x++) {
                uint8_t *p=bytes+((size_t)y*w+x)*4; p[0]=p[1]=p[2]=0;
            }
            assert(TPDetectDialog(noText.bytes,w,h,&button)==TP_DIALOG_NONE);
        }
        CGImageRelease(original);
    }
}
static void testEdgeCards(NSURL *folder) {
    NSArray *names=@[@"tripeaks-edge-cards.png",@"tripeaks-edge-cards-draw.png"];
    int ranks[]={3,2,8,5,6,12,2},targets[]={12,8};
    double xs[]={.107,.505,.904,.745,.107,.426,.585},ys[]={.263,.263,.263,.410,.557,.557,.557};
    for(int fixture=0;fixture<2;fixture++) {
        CGImageSourceRef source=CGImageSourceCreateWithURL((__bridge CFURLRef)[folder URLByAppendingPathComponent:names[fixture]],NULL); assert(source);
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
            assert(layout.board.x==0 && layout.board.width==1);
            TPRect faces[52]; int n=TPFindFaces(pixels.bytes,w,h,layout.board,layout.cardWidth,layout.cardHeight,faces,52);
            assert(n==7);
            assert(TPMatchRank(pixels.bytes,w,h,layout.target)==targets[fixture]);
            int found[7]={0};
            for(int i=0;i<n;i++) {
                int expected=-1;
                for(int j=0;j<7;j++) if(fabs(faces[i].x+faces[i].width/2-xs[j])<.025 &&
                    fabs(faces[i].y+faces[i].height/2-ys[j])<.025) expected=j;
                assert(expected>=0 && !found[expected]); found[expected]=1;
                assert(TPMatchRank(pixels.bytes,w,h,faces[i])==ranks[expected]);
            }
        }
        CGImageRelease(original);
    }
}
static void testWildTarget(NSURL *folder) {
    CGImageSourceRef source=CGImageSourceCreateWithURL((__bridge CFURLRef)[folder URLByAppendingPathComponent:@"tripeaks-wild.png"],NULL); assert(source);
    CGImageRef original=CGImageSourceCreateImageAtIndex(source,0,NULL); CFRelease(source); assert(original);
    for(int variant=0;variant<3;variant++) {
        double scale=.75+variant*.25;
        int w=(int)round(CGImageGetWidth(original)*scale),h=(int)round(CGImageGetHeight(original)*scale);
        NSMutableData *pixels=[NSMutableData dataWithLength:(NSUInteger)w*h*4];
        CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
        CGContextRef context=CGBitmapContextCreate(pixels.mutableBytes,(size_t)w,(size_t)h,8,(size_t)w*4,rgb,kCGImageAlphaPremultipliedLast|kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(rgb); assert(context);
        CGContextDrawImage(context,CGRectMake(0,0,w,h),original);
        CGImageRef image=CGBitmapContextCreateImage(context); CGContextRelease(context); assert(image);
        TPLayout layout; assert(TPDetectLayout(pixels.bytes,w,h,&layout));
        CGRect target=CGRectInset(CGRectMake(layout.target.x,layout.target.y,layout.target.width,layout.target.height),-.01,-.008);
        NSError *error=nil;
        TPScan *scan=[LCTriPeaksRecognizer scanImage:image pixels:pixels width:w height:h
            boardArea:CGRectMake(layout.board.x,layout.board.y,layout.board.width,layout.board.height)
            targetArea:target cardSize:CGSizeMake(layout.cardWidth,layout.cardHeight) error:&error];
        CGImageRelease(image);
        if(!scan) fprintf(stderr,"WILD fixture: %s\n",error.description.UTF8String);
        assert(scan && scan.targetRank==TP_RANK_WILD && scan.cards.count==7);
        int counts[14]={0}; TPCard cards[7];
        for(int i=0;i<7;i++) {
            assert(scan.cards[i].rank>=1 && scan.cards[i].rank<=13);
            counts[scan.cards[i].rank]++; cards[i]=(TPCard){scan.cards[i].rank,true,scan.cards[i].revealScore};
        }
        assert(counts[6]==1 && counts[10]==2 && counts[11]==2 && counts[12]==2);
        TPChoice choice=TPChooseMove(TP_RANK_WILD,cards,7,100000);
        assert(choice.firstIndex>=0 && choice.chainLength==5);
        int emptyJack=-1,revealingJack=-1;
        for(int i=0;i<7;i++) if(cards[i].rank==11) {
            if(cards[i].revealScore==0) emptyJack=i;
            else revealingJack=i;
        }
        assert(emptyJack>=0 && revealingJack>=0); // actual recognition must supply nonzero reveal scores
        assert(TPChooseMove(10,cards,7,100000).firstIndex==revealingJack);
        TPScan *rescored=[TPScan new];rescored.targetRank=scan.targetRank;
        NSMutableArray<TPOpenCard *> *copies=[NSMutableArray new];
        for(TPOpenCard *originalCard in scan.cards) {
            TPOpenCard *copy=[TPOpenCard new];copy.rank=originalCard.rank;copy.rect=originalCard.rect;
            copy.corners=originalCard.corners;copy.revealScore=originalCard.revealScore+1;[copies addObject:copy];
        }
        rescored.cards=copies;
        assert([LCTriPeaksRecognizer scan:scan matches:rescored]); // changed estimates do not prove a successful click
        assert(![LCTriPeaksRecognizer scan:scan matches:rescored includingReveals:YES]); // but must replan before tapping
        NSMutableData *noWord=[pixels mutableCopy]; uint8_t *bytes=noWord.mutableBytes;
        for(int y=(int)((layout.target.y+layout.target.height*.35)*h);y<(int)((layout.target.y+layout.target.height*.70)*h);y++)
            for(int x=(int)((layout.target.x+layout.target.width*.02)*w);x<(int)((layout.target.x+layout.target.width*.98)*w);x++) {
                uint8_t *p=bytes+((size_t)y*w+x)*4; p[0]=210;p[1]=155;p[2]=40;
            }
        TPRect wild; assert(!TPFindWildTarget(noWord.bytes,w,h,(TPRect){.5,.65,.48,.34},&wild));
    }
    CGImageRelease(original);
}
static void testFinalWildStock(NSURL *folder) {
    CGImageSourceRef source=CGImageSourceCreateWithURL((__bridge CFURLRef)[folder URLByAppendingPathComponent:@"tripeaks-stock-wild.png"],NULL);assert(source);
    CGImageRef original=CGImageSourceCreateImageAtIndex(source,0,NULL);CFRelease(source);assert(original);
    for(int variant=0;variant<3;variant++) { @autoreleasepool {
        double scale=.75+variant*.25;
        int w=(int)round(CGImageGetWidth(original)*scale),h=(int)round(CGImageGetHeight(original)*scale);
        NSMutableData *pixels=[NSMutableData dataWithLength:(NSUInteger)w*h*4];
        CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
        CGContextRef context=CGBitmapContextCreate(pixels.mutableBytes,(size_t)w,(size_t)h,8,(size_t)w*4,rgb,kCGImageAlphaPremultipliedLast|kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(rgb);assert(context);CGContextDrawImage(context,CGRectMake(0,0,w,h),original);
        CGImageRef image=CGBitmapContextCreateImage(context);CGContextRelease(context);assert(image);
        TPLayout layout;assert(TPDetectLayout(pixels.bytes,w,h,&layout));
        TPRect stock=layout.stock,wild;
        assert(stock.width>0 && stock.x+stock.width<layout.target.x);
        assert(TPFindWildTarget(pixels.bytes,w,h,(TPRect){stock.x-.01,stock.y-.008,stock.width+.02,stock.height+.016},&wild));
        NSError *error=nil;
        TPScan *scan=[LCTriPeaksRecognizer scanImage:image pixels:pixels width:w height:h
            boardArea:CGRectMake(layout.board.x,layout.board.y,layout.board.width,layout.board.height)
            targetArea:CGRectInset(CGRectMake(layout.target.x,layout.target.y,layout.target.width,layout.target.height),-.01,-.008)
            cardSize:CGSizeMake(layout.cardWidth,layout.cardHeight) error:&error];
        CGImageRelease(image);assert(scan && scan.targetRank==7 && scan.cards.count==5);
        TPCard cards[5];for(int i=0;i<5;i++) cards[i]=(TPCard){scan.cards[i].rank,true,0};
        assert(TPChooseMove(7,cards,5,10000).firstIndex==-1);
        assert(TPChooseMove(TP_RANK_WILD,cards,5,10000).chainLength==3);
        // Simulate drawing the last gold card into the target slot.
        int tw=(int)(layout.target.width*w),th=(int)(layout.target.height*h);
        int tx=(int)(layout.target.x*w),ty=(int)(layout.target.y*h);
        TPFace face={.corners={{stock.x,stock.y},{stock.x+stock.width,stock.y},
            {stock.x+stock.width,stock.y+stock.height},{stock.x,stock.y+stock.height}}};
        NSMutableData *drawn=[NSMutableData dataWithLength:(NSUInteger)tw*th*4];
        assert(TPWarpFace(pixels.bytes,w,h,&face,0,drawn.mutableBytes,tw,th));
        NSMutableData *after=[pixels mutableCopy];uint8_t *bytes=after.mutableBytes;
        for(int y=(int)(stock.y*h)-2;y<(int)((stock.y+stock.height)*h)+2;y++)
            for(int x=(int)(stock.x*w)-2;x<(int)((stock.x+stock.width)*w)+2;x++) {
                uint8_t *p=bytes+((size_t)y*w+x)*4;p[0]=10;p[1]=70;p[2]=40;
            }
        for(int y=0;y<th;y++) memcpy(bytes+((size_t)(ty+y)*w+tx)*4,(const uint8_t *)drawn.bytes+(size_t)y*tw*4,(size_t)tw*4);
        TPLayout updated;assert(TPDetectLayout(after.bytes,w,h,&updated));
        assert(updated.stock.width==0);
        TPRect targetRegion={updated.target.x-.01,updated.target.y-.008,updated.target.width+.02,updated.target.height+.016};
        assert(TPFindWildTarget(after.bytes,w,h,targetRegion,&wild));
        NSMutableData *missingTarget=[pixels mutableCopy];bytes=missingTarget.mutableBytes;
        for(int y=ty-2;y<ty+th+2;y++) for(int x=tx-2;x<tx+tw+2;x++) {
            uint8_t *p=bytes+((size_t)y*w+x)*4;p[0]=10;p[1]=70;p[2]=40;
        }
        assert(!TPDetectLayout(missingTarget.bytes,w,h,&updated)); // stock WILD cannot masquerade as target
    }}
    CGImageRelease(original);
}
static void testRotatedCards(NSURL *folder) {
    CGImageSourceRef source=CGImageSourceCreateWithURL((__bridge CFURLRef)[folder URLByAppendingPathComponent:@"tripeaks-rotated.png"],NULL);assert(source);
    CGImageRef original=CGImageSourceCreateImageAtIndex(source,0,NULL);CFRelease(source);assert(original);
    for(int variant=0;variant<3;variant++) {
        double scale=.75+variant*.25;
        int w=(int)round(CGImageGetWidth(original)*scale),h=(int)round(CGImageGetHeight(original)*scale);
        NSMutableData *pixels=[NSMutableData dataWithLength:(NSUInteger)w*h*4];
        CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
        CGContextRef context=CGBitmapContextCreate(pixels.mutableBytes,(size_t)w,(size_t)h,8,(size_t)w*4,rgb,kCGImageAlphaPremultipliedLast|kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(rgb);assert(context);CGContextDrawImage(context,CGRectMake(0,0,w,h),original);
        CGImageRef image=CGBitmapContextCreateImage(context);CGContextRelease(context);assert(image);
        TPLayout layout;assert(TPDetectLayout(pixels.bytes,w,h,&layout));
        NSError *error=nil;
        TPScan *scan=[LCTriPeaksRecognizer scanImage:image pixels:pixels width:w height:h
            boardArea:CGRectMake(layout.board.x,layout.board.y,layout.board.width,layout.board.height)
            targetArea:CGRectInset(CGRectMake(layout.target.x,layout.target.y,layout.target.width,layout.target.height),-.01,-.008)
            cardSize:CGSizeMake(layout.cardWidth,layout.cardHeight) error:&error];
        CGImageRelease(image);
        if(!scan) fprintf(stderr,"Rotated fixture: %s\n",error.description.UTF8String);
        assert(scan && scan.targetRank==8 && scan.cards.count==5);
        int counts[14]={0},tilted=0;
        for(TPOpenCard *card in scan.cards) {
            assert(card.rank>=1 && card.rank<=13 && card.corners.count==4);counts[card.rank]++;
            CGPoint a,b;[card.corners[0] getValue:&a size:sizeof(a)];[card.corners[1] getValue:&b size:sizeof(b)];
            if(fabs(a.x-b.x)>.002 && fabs(a.y-b.y)>.002) tilted++;
        }
        assert(counts[10]==1 && counts[6]==1 && counts[4]==1 && counts[8]==1 && counts[7]==1 && tilted==4);
    }
    CGImageRelease(original);
}
static void testRankRotationMatrix(NSURL *folder) {
    struct {const char *file;int rank,x,y,w,h;} samples[]={
        {"tripeaks-open-ranks.png",1,254,425,89,118},{"tripeaks-open-ranks.png",2,348,425,89,118},
        {"tripeaks-open-ranks.png",3,207,550,89,119},{"tripeaks-open-ranks.png",4,301,550,89,119},
        {"tripeaks-open-ranks.png",5,207,299,89,118},{"tripeaks-open-ranks.png",6,254,174,89,118},
        {"tripeaks-open-ranks.png",7,113,550,89,119},{"tripeaks-open-ranks.png",8,301,299,89,118},
        {"tripeaks-six-nine.png",9,4,4,88,116},{"tripeaks-red-ranks.png",10,204,413,93,116},
        {"tripeaks-wild.png",11,159,183,69,92},{"tripeaks-open-ranks.png",12,160,425,89,118},
        {"tripeaks-open-ranks.png",13,395,550,89,119}};
    int angles[]={0,17,45,90,135,180,270};
    for(size_t i=0;i<sizeof(samples)/sizeof(samples[0]);i++) {
        NSURL *url=[folder URLByAppendingPathComponent:[NSString stringWithUTF8String:samples[i].file]];
        CGImageSourceRef source=CGImageSourceCreateWithURL((__bridge CFURLRef)url,NULL);assert(source);
        CGImageRef image=CGImageSourceCreateImageAtIndex(source,0,NULL);CFRelease(source);assert(image);
        CGImageRef card=CGImageCreateWithImageInRect(image,CGRectMake(samples[i].x,samples[i].y,samples[i].w,samples[i].h));
        CGImageRelease(image);assert(card);
        for(size_t angle=0;angle<sizeof(angles)/sizeof(angles[0]);angle++) { @autoreleasepool {
            NSMutableData *pixels=[NSMutableData dataWithLength:300*400*4];
            CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
            CGContextRef context=CGBitmapContextCreate(pixels.mutableBytes,300,400,8,300*4,rgb,kCGImageAlphaPremultipliedLast|kCGBitmapByteOrder32Big);
            CGColorSpaceRelease(rgb);assert(context);
            CGContextSetRGBFillColor(context,10/255.0,80/255.0,45/255.0,1);CGContextFillRect(context,CGRectMake(0,0,300,400));
            CGContextTranslateCTM(context,150,200);CGContextRotateCTM(context,angles[angle]*3.141592653589793/180);
            CGContextSetInterpolationQuality(context,kCGInterpolationHigh);
            CGContextDrawImage(context,CGRectMake(-samples[i].w/2.0,-samples[i].h/2.0,samples[i].w,samples[i].h),card);CGContextRelease(context);
            TPFace faces[4];int n=TPFindOrientedFaces(pixels.bytes,300,400,(TPRect){0,0,1,1},samples[i].w/300.0,samples[i].h/400.0,faces,4);
            int rank=n==1 ? TPMatchOrientedRank(pixels.bytes,300,400,&faces[0]) : 0;
            if(rank!=samples[i].rank) fprintf(stderr,"Rank rotation matrix expected=%d angle=%d got=%d faces=%d\n",samples[i].rank,angles[angle],rank,n);
            assert(n==1 && rank==samples[i].rank);
        }}
        CGImageRelease(card);
    }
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
            TPRect next; assert(!TPDetectVictory(pixels.bytes,w,h,&next));
            assert(TPDetectDialog(pixels.bytes,w,h,&next)==TP_DIALOG_NONE);
            TPRect wild; assert(!TPFindWildTarget(pixels.bytes,w,h,(TPRect){.5,.65,.48,.34},&wild));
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
        testEdgeCards(url.URLByDeletingLastPathComponent);
        testWildTarget(url.URLByDeletingLastPathComponent);
        testFinalWildStock(url.URLByDeletingLastPathComponent);
        testRotatedCards(url.URLByDeletingLastPathComponent);
        testRankRotationMatrix(url.URLByDeletingLastPathComponent);
        testVictoryDialog(url.URLByDeletingLastPathComponent,@"tripeaks-victory.png",.730);
        testVictoryDialog(url.URLByDeletingLastPathComponent,@"tripeaks-window-victory.png",.711);
        testLossDialogs(url.URLByDeletingLastPathComponent);
        if(!testReportedRankConflict(url.URLByDeletingLastPathComponent,NO)) return 1;
        CGImageSourceRef source=CGImageSourceCreateWithURL((__bridge CFURLRef)url,NULL);
        assert(source);
        CGImageRef original=CGImageSourceCreateImageAtIndex(source,0,NULL); CFRelease(source);
        assert(original);
        // TriPeaks keeps the complete window, including cards near either edge.
        CGImageRef image=CGImageRetain(original);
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
