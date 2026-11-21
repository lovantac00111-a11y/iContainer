#import "TriPeaksRecognizer.h"
#import "TriPeaksEngine.h"
#import <Vision/Vision.h>
#import <math.h>

@implementation TPOpenCard
@end
@implementation TPScan
@end

static BOOL TPWhitePixel(NSData *pixels,NSInteger width,NSInteger height,double x,double y) {
    NSInteger px=(NSInteger)(x*width), py=(NSInteger)(y*height);
    if(px<0 || py<0 || px>=width || py>=height || pixels.length<(NSUInteger)(width*height*4)) return NO;
    const uint8_t *p=(const uint8_t *)pixels.bytes+(py*width+px)*4;
    int hi=MAX(p[0],MAX(p[1],p[2])),lo=MIN(p[0],MIN(p[1],p[2]));
    return lo>=155 && hi-lo<75;
}
static BOOL TPWhiteFace(NSData *pixels,NSInteger w,NSInteger h,CGRect rect) {
    // A corner glyph alone is insufficient: reject faces mostly covered by another card.
    int white=0;
    for(int r=0;r<5;r++) for(int c=0;c<5;c++)
        white+=TPWhitePixel(pixels,w,h,rect.origin.x+rect.size.width*(.08+c*.21),rect.origin.y+rect.size.height*(.08+r*.21));
    if(white<16) return NO;
    for(int edge=0;edge<2;edge++) {
        int hits=0;
        for(int c=0;c<5;c++) hits+=TPWhitePixel(pixels,w,h,
            rect.origin.x+rect.size.width*(.12+c*.19),rect.origin.y+rect.size.height*(edge ? .91 : .08));
        if(hits<3) return NO;
    }
    return YES;
}
static int TPRank(NSString *text) {
    if(!text.length) return 0;
    NSCharacterSet *ignored=[NSCharacterSet characterSetWithCharactersInString:@" \n\t♠♥♦♣♤♡♢♧"];
    NSString *rank=[[[text uppercaseString] componentsSeparatedByCharactersInSet:ignored] componentsJoinedByString:@""];
    NSArray *names=@[@"A",@"2",@"3",@"4",@"5",@"6",@"7",@"8",@"9",@"10",@"J",@"Q",@"K"];
    NSUInteger i=[names indexOfObject:rank];
    return i==NSNotFound ? 0 : (int)i+1;
}
static NSError *TPError(NSString *message) {
    return [NSError errorWithDomain:@"TriPeaks" code:1 userInfo:@{NSLocalizedDescriptionKey:message}];
}
static NSArray<VNRecognizedTextObservation *> *TPRecognize(CGImageRef image,CGRect area,NSError **error) {
    VNRecognizeTextRequest *request=[VNRecognizeTextRequest new];
    request.recognitionLevel=VNRequestTextRecognitionLevelAccurate;
    request.recognitionLanguages=@[@"en-US"];
    request.usesLanguageCorrection=NO;
    request.minimumTextHeight=.006;
    request.customWords=@[@"A",@"J",@"Q",@"K",@"10"];
    request.regionOfInterest=CGRectMake(area.origin.x,1-CGRectGetMaxY(area),area.size.width,area.size.height);
    VNImageRequestHandler *handler=[[VNImageRequestHandler alloc] initWithCGImage:image options:@{}];
    if(![handler performRequests:@[request] error:error]) return nil;
    return request.results;
}
@implementation LCTriPeaksRecognizer
+ (TPScan *)scanImage:(CGImageRef)image pixels:(NSData *)pixels width:(NSInteger)width height:(NSInteger)height
           boardArea:(CGRect)board targetArea:(CGRect)target cardSize:(CGSize)cardSize error:(NSError **)error {
    if(!image || width<=0 || height<=0 || pixels.length<(NSUInteger)(width*height*4) ||
       cardSize.width<=0 || cardSize.height<=0) { if(error) *error=TPError(@"Ảnh bài hoặc kích thước lá chưa hợp lệ."); return nil; }
    NSArray *targetText=TPRecognize(image,target,error); if(!targetText) return nil;
    int targetRank=0;
    for(VNRecognizedTextObservation *observation in targetText) {
        VNRecognizedText *text=[observation topCandidates:1].firstObject;
        int rank=TPRank(text.string);
        if(!rank || text.confidence<.75) continue;
        if(targetRank && targetRank!=rank) { if(error) *error=TPError(@"Lá mục tiêu chưa rõ. Căn lại vùng mục tiêu."); return nil; }
        targetRank=rank;
    }
    if(!targetRank) { if(error) *error=TPError(@"Không đọc được lá mục tiêu. Đóng hướng dẫn/hiệu ứng và quét lại."); return nil; }
    NSArray *boardText=TPRecognize(image,board,error); if(!boardText) return nil;
    NSMutableArray<TPOpenCard *> *cards=[NSMutableArray new];
    for(VNRecognizedTextObservation *observation in boardText) {
        VNRecognizedText *text=[observation topCandidates:1].firstObject;
        int rank=TPRank(text.string);
        CGRect glyph=observation.boundingBox;
        glyph.origin.y=1-CGRectGetMaxY(glyph);
        // Use the small top-left rank, not the large central rank or suit symbol.
        if(glyph.size.height<cardSize.height*.10 || glyph.size.height>cardSize.height*.36) continue;
        CGRect rect=CGRectMake(glyph.origin.x-cardSize.width*.08,glyph.origin.y-cardSize.height*.06,cardSize.width,cardSize.height);
        if(!CGRectContainsRect(board,rect) || !TPWhiteFace(pixels,width,height,rect)) continue;
        if(!rank || text.confidence<.8) { if(error) *error=TPError(@"Có ký hiệu trên lá mở chưa đọc chắc chắn. Quét lại hoặc căn lại kích thước lá."); return nil; }
        BOOL duplicate=NO;
        for(TPOpenCard *existing in cards) {
            double distance=hypot(CGRectGetMidX(rect)-CGRectGetMidX(existing.rect),CGRectGetMidY(rect)-CGRectGetMidY(existing.rect));
            if(distance<MIN(cardSize.width,cardSize.height)*.4) {
                if(existing.rank!=rank) { if(error) *error=TPError(@"Nhận diện lá bài không nhất quán. Quét lại."); return nil; }
                duplicate=YES; break;
            }
        }
        if(!duplicate) { TPOpenCard *card=[TPOpenCard new]; card.rank=rank; card.rect=rect; [cards addObject:card]; }
    }
    // Overlapping recognized faces cannot both be exposed. Never guess their stacking order.
    for(NSUInteger i=0;i<cards.count;i++) for(NSUInteger j=i+1;j<cards.count;j++) {
        CGRect overlap=CGRectIntersection(cards[i].rect,cards[j].rect);
        if(!CGRectIsNull(overlap) && overlap.size.width*overlap.size.height>cardSize.width*cardSize.height*.12) {
            if(error) *error=TPError(@"Có lá bài chồng nhau chưa rõ. Chờ lật bài và quét lại."); return nil;
        }
    }
    if(cards.count>TP_MAX_CARDS) { if(error) *error=TPError(@"Vùng bàn bài chứa quá nhiều ký hiệu. Căn lại vùng."); return nil; }
    [cards sortUsingComparator:^NSComparisonResult(TPOpenCard *a,TPOpenCard *b) {
        if(a.rect.origin.y!=b.rect.origin.y) return a.rect.origin.y<b.rect.origin.y ? NSOrderedAscending : NSOrderedDescending;
        return a.rect.origin.x<b.rect.origin.x ? NSOrderedAscending : (a.rect.origin.x>b.rect.origin.x ? NSOrderedDescending : NSOrderedSame);
    }];
    TPScan *scan=[TPScan new]; scan.targetRank=targetRank; scan.cards=cards; return scan;
}
+ (BOOL)scan:(TPScan *)a matches:(TPScan *)b {
    if(!a || !b || a.targetRank!=b.targetRank || a.cards.count!=b.cards.count) return NO;
    NSMutableIndexSet *matched=[NSMutableIndexSet new];
    for(TPOpenCard *card in a.cards) {
        BOOL found=NO;
        for(NSUInteger i=0;i<b.cards.count;i++) {
            TPOpenCard *other=b.cards[i];
            if(![matched containsIndex:i] && card.rank==other.rank &&
               fabs(CGRectGetMidX(card.rect)-CGRectGetMidX(other.rect))<.015 &&
               fabs(CGRectGetMidY(card.rect)-CGRectGetMidY(other.rect))<.015) {
                [matched addIndex:i]; found=YES; break;
            }
        }
        if(!found) return NO;
    }
    return YES;
}
+ (BOOL)stockBackVisibleInPixels:(NSData *)pixels width:(NSInteger)width height:(NSInteger)height point:(CGPoint)point {
    if(width<=0 || height<=0 || pixels.length<(NSUInteger)(width*height*4)) return NO;
    const uint8_t *data=pixels.bytes; int hits=0;
    for(int dy=-1;dy<=1;dy++) for(int dx=-1;dx<=1;dx++) {
        NSInteger x=(NSInteger)(point.x*width)+dx*3,y=(NSInteger)(point.y*height)+dy*3;
        if(x<0 || y<0 || x>=width || y>=height) continue;
        const uint8_t *p=data+(y*width+x)*4;
        if(p[0]>=65 && p[2]>=85 && p[0]>p[1]+12 && p[2]>p[1]+20 && p[2]>=p[0]*.9) hits++;
    }
    return hits>=6;
}
@end
