#import "TriPeaksRecognizer.h"
#import "TriPeaksEngine.h"
#import "TriPeaksImage.h"
#import <Vision/Vision.h>
#import <CoreImage/CoreImage.h>
#import <math.h>

@implementation TPOpenCard
@end
@implementation TPScan
@end

static int TPRank(NSString *text) {
    if(!text.length) return 0;
    NSCharacterSet *ignored=[NSCharacterSet characterSetWithCharactersInString:@" \n\t♠♥♦♣♤♡♢♧"];
    NSString *rank=[[[text uppercaseString] componentsSeparatedByCharactersInSet:ignored] componentsJoinedByString:@""];
    NSArray *names=@[@"A",@"2",@"3",@"4",@"5",@"6",@"7",@"8",@"9",@"10",@"J",@"Q",@"K"];
    for(NSUInteger i=0;i<names.count;i++) {
        NSString *name=names[i];
        for(int repeats=1;repeats<=3;repeats++) {
            NSString *expected=[@"" stringByPaddingToLength:name.length*repeats withString:name startingAtIndex:0];
            if([rank isEqualToString:expected]) return (int)i+1;
        }
    }
    return 0;
}
static NSError *TPError(NSString *message) {
    return [NSError errorWithDomain:@"TriPeaks" code:1 userInfo:@{NSLocalizedDescriptionKey:message}];
}
static NSString *TPRectDescription(CGRect rect) {
    return [NSString stringWithFormat:@"(%.4f, %.4f, %.4f, %.4f)",rect.origin.x,rect.origin.y,rect.size.width,rect.size.height];
}
static BOOL TPValidRegion(CGRect rect) {
    return isfinite(rect.origin.x+rect.origin.y+rect.size.width+rect.size.height) &&
        rect.origin.x>=0 && rect.origin.y>=0 && rect.size.width>0 && rect.size.height>0 &&
        CGRectGetMaxX(rect)<=1 && CGRectGetMaxY(rect)<=1;
}
@interface TPRankObservation : NSObject
@property(nonatomic,copy) NSString *text;
@property(nonatomic) float confidence;
@property(nonatomic) CGRect rect;
@end
@implementation TPRankObservation
@end

static NSArray<TPRankObservation *> *TPRecognize(CGImageRef image,CGRect area,BOOL repeat,NSError **error) {
    double width=CGImageGetWidth(image),height=CGImageGetHeight(image);
    CGRect bounds=CGRectMake(0,0,width,height);
    CGRect crop=CGRectIntersection(bounds,CGRectIntegral(CGRectMake(area.origin.x*width,area.origin.y*height,area.size.width*width,area.size.height*height)));
    if(CGRectIsNull(crop) || CGRectIsEmpty(crop)) { if(error) *error=TPError(@"Vùng đọc bài nằm ngoài ảnh."); return nil; }
    CGImageRef cut=CGImageCreateWithImageInRect(image,crop);
    if(!cut) { if(error) *error=TPError(@"Không cắt được vùng ảnh để đọc bài."); return nil; }
    // OCR sees only the top-left rank, never the outer border or large suit/letter.
    CIImage *input=[CIImage imageWithCGImage:cut];
    CGFloat scale=MIN(4,MAX(2,600/MAX(crop.size.width,crop.size.height)));
    input=[input imageByApplyingTransform:CGAffineTransformMakeScale(scale,scale)];
    input=[input imageByApplyingFilter:@"CIColorControls" withInputParameters:@{kCIInputSaturationKey:@0,kCIInputContrastKey:@1.15}];
    // Vision's text detector is more reliable with a line than one isolated glyph.
    // Repeat the same crop, without inventing characters or treating copies as independent evidence.
    CGFloat tileWidth=input.extent.size.width,tileHeight=input.extent.size.height,padding=20;
    int copies=repeat ? 3 : 1;
    CGRect lineRect=CGRectMake(0,0,copies*tileWidth+(copies+1)*padding,tileHeight+2*padding);
    CIImage *line=[[CIImage imageWithColor:[CIColor colorWithRed:1 green:1 blue:1 alpha:1]] imageByCroppingToRect:lineRect];
    for(int i=0;i<copies;i++) {
        CIImage *tile=[input imageByApplyingTransform:CGAffineTransformMakeTranslation(padding+i*(tileWidth+padding),padding)];
        line=[tile imageByCompositingOverImage:line];
    }
    input=line;
    static CIContext *context;
    static dispatch_once_t contextOnce;
    dispatch_once(&contextOnce,^{ context=[CIContext contextWithOptions:@{kCIContextUseSoftwareRenderer:@YES}]; });
    CGImageRef prepared=[context createCGImage:input fromRect:input.extent];
    if(!prepared) prepared=CGImageRetain(cut);
    CGImageRelease(cut);
    NSMutableArray<TPRankObservation *> *recognized=[NSMutableArray new];
    NSError *lastFailure=nil; BOOL performed=NO;
    for(int attempt=0;attempt<3;attempt++) {
        VNRecognizeTextRequest *request=[VNRecognizeTextRequest new];
        request.recognitionLevel=attempt==2 ? VNRequestTextRecognitionLevelFast : VNRequestTextRecognitionLevelAccurate;
        request.recognitionLanguages=@[@"en-US"];
        request.usesLanguageCorrection=NO;
        request.minimumTextHeight=.006;
        request.customWords=@[@"A",@"J",@"Q",@"K",@"10",@"AAA",@"JJJ",@"QQQ",@"KKK",@"101010"];
        if(attempt>0) {
            #pragma clang diagnostic push
            #pragma clang diagnostic ignored "-Wdeprecated-declarations"
            request.usesCPUOnly=YES;
            #pragma clang diagnostic pop
        }
        VNImageRequestHandler *handler=[[VNImageRequestHandler alloc] initWithCGImage:prepared options:@{}];
        NSError *failure=nil;
        BOOL success=[handler performRequests:@[request] error:&failure];
        if(!success) {
            lastFailure=failure ?: TPError(@"Vision không hoàn tất yêu cầu và không trả mã lỗi.");
            NSLog(@"[TriPeaks] OCR attempt=%d region=%@ failed: %@",attempt,TPRectDescription(area),lastFailure);
            continue;
        }
        performed=YES;
        // A successful request with nil results means no text, not an error-less failure.
        for(VNRecognizedTextObservation *observation in request.results ?: @[]) {
            VNRecognizedText *text=[observation topCandidates:1].firstObject;
            if(!text.string.length) continue;
            TPRankObservation *rank=[TPRankObservation new]; rank.text=text.string; rank.confidence=text.confidence;
            rank.rect=area; // Click geometry comes from face segmentation, not the repeated OCR line.
            [recognized addObject:rank];
        }
        BOOL hasRank=NO;
        for(TPRankObservation *candidate in recognized) if(TPRank(candidate.text) && candidate.confidence>=.75) { hasRank=YES; break; }
        if(hasRank || attempt==2) break;
        [recognized removeAllObjects];
        NSLog(@"[TriPeaks] OCR attempt=%d found no readable rank in %@",attempt,TPRectDescription(area));
        // CPU retry is for execution failures; fast mode is the alternative for glyphs.
        if(attempt==0) attempt=1;
    }
    CGImageRelease(prepared);
    if(!performed) {
        if(error) *error=[NSError errorWithDomain:@"TriPeaks" code:2 userInfo:@{
            NSLocalizedDescriptionKey:[NSString stringWithFormat:@"Không đọc được ảnh bằng Vision (%@).",lastFailure.localizedDescription ?: @"không có thông tin lỗi"],
            NSUnderlyingErrorKey:lastFailure ?: TPError(@"Vision không hoàn tất yêu cầu.")
        }];
        return nil;
    }
    return recognized;
}
static unsigned TPRankMask(NSArray<TPRankObservation *> *observations,float minimumConfidence,int shape) {
    unsigned mask=0;
    for(TPRankObservation *observation in observations) {
        int rank=TPRank(observation.text);
        if(!rank || observation.confidence<minimumConfidence) continue;
        if((rank==6 || rank==9) && shape) rank=shape;
        mask|=1u<<rank;
    }
    return mask;
}
static int TPUniqueRank(unsigned mask) {
    if(!mask || (mask & (mask-1))) return 0;
    for(int rank=1;rank<=13;rank++) if(mask==(1u<<rank)) return rank;
    return 0;
}
static int TPReadFaceRank(CGImageRef image,NSData *pixels,NSInteger width,NSInteger height,CGRect face,float minimumConfidence,NSError **error) {
    if(error) *error=nil;
    // This game's fixed central font is more reliable than a language OCR
    // model for isolated ranks. Require a close, unambiguous glyph match;
    // unrecognized fonts and uncertain matches still use Vision.
    int matched=TPMatchRank(pixels.bytes,(int)width,(int)height,
        (TPRect){face.origin.x,face.origin.y,face.size.width,face.size.height});
    if(matched) return matched;
    CGRect corner=CGRectMake(face.origin.x+face.size.width*.065,face.origin.y+face.size.height*.035,
        face.size.width*.34,face.size.height*.29);
    NSArray<TPRankObservation *> *observations=TPRecognize(image,corner,YES,error);
    int shape=TPReadSixNine(pixels.bytes,(int)width,(int)height,(TPRect){face.origin.x,face.origin.y,face.size.width,face.size.height});
    unsigned cornerMask=TPRankMask(observations,minimumConfidence,shape);
    int result=TPUniqueRank(cornerMask);
    if(!result) {
        // The repeated corner crop can yield separate conflicting observations
        // (e.g. 1 and 10). Read the physically separate large central rank, not
        // a majority vote among copies of the same corner.
        CGRect center=CGRectMake(face.origin.x+face.size.width*.04,face.origin.y+face.size.height*.32,
            face.size.width*.92,face.size.height*.62);
        for(int attempt=0;attempt<2 && !result;attempt++) {
            NSArray<TPRankObservation *> *central=TPRecognize(image,center,attempt==1,nil);
            int confirmed=TPUniqueRank(TPRankMask(central,minimumConfidence,shape));
            if(confirmed && (!cornerMask || (cornerMask & (1u<<confirmed)))) result=confirmed;
        }
        if(result) {
            NSLog(@"[TriPeaks] Resolved corner mask=%u with central rank=%d face=%@",cornerMask,result,TPRectDescription(face));
            if(error) *error=nil;
        }
    }
    if(result==6 || result==9) {
        if(!shape) {
            if(error) *error=TPError(@"Chưa phân biệt chắc chắn số 6 và 9. Chờ ảnh rõ rồi quét lại.");
            return 0;
        }
        if(shape!=result) NSLog(@"[TriPeaks] Corrected OCR %d to %d from rank loop position",result,shape);
        result=shape;
    }
    if(!result) {
        for(TPRankObservation *observation in observations)
            NSLog(@"[TriPeaks] Rank corner text=%@ confidence=%.3f region=%@",observation.text,observation.confidence,TPRectDescription(corner));
        if(error) *error=TPError(@"Chưa xác nhận được hạng bài giữa góc và giữa lá. Chờ ảnh rõ rồi quét lại.");
    }
    return result;
}
static int TPReadOrientedRank(NSData *pixels,NSInteger width,NSInteger height,const TPFace *face,NSError **error) {
    int matched=TPMatchOrientedRank(pixels.bytes,(int)width,(int)height,face);
    if(matched) return matched;
    int result=0;NSError *lastError=nil;
    for(int flipped=0;flipped<2;flipped++) {
        NSMutableData *upright=[NSMutableData dataWithLength:96*128*4];
        if(!TPWarpFace(pixels.bytes,(int)width,(int)height,face,flipped,upright.mutableBytes,96,128)) continue;
        CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
        CGContextRef context=CGBitmapContextCreate(upright.mutableBytes,96,128,8,96*4,rgb,kCGImageAlphaPremultipliedLast|kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(rgb);if(!context) continue;
        CGImageRef image=CGBitmapContextCreateImage(context);CGContextRelease(context);if(!image) continue;
        int rank=TPReadFaceRank(image,upright,96,128,CGRectMake(0,0,1,1),.8,&lastError);
        CGImageRelease(image);
        if(result && rank && rank!=result) {
            if(error) *error=TPError(@"Hai hướng xoay của lá cho hạng khác nhau. Chờ ảnh rõ rồi quét lại.");return 0;
        }
        if(rank) result=rank;
    }
    if(!result && error) *error=lastError ?: TPError(@"Chưa đọc rõ lá bài nghiêng. Đang chờ quét lại.");
    return result;
}
@implementation LCTriPeaksRecognizer
+ (TPScan *)scanImage:(CGImageRef)image pixels:(NSData *)pixels width:(NSInteger)width height:(NSInteger)height
           boardArea:(CGRect)board targetArea:(CGRect)target cardSize:(CGSize)cardSize error:(NSError **)error {
    if(error) *error=nil;
    if(!image || width<=0 || height<=0 || pixels.length<(NSUInteger)(width*height*4) ||
       !isfinite(cardSize.width+cardSize.height) || cardSize.width<=0 || cardSize.height<=0 ||
       !TPValidRegion(board) || !TPValidRegion(target)) { if(error) *error=TPError(@"Ảnh bài, vùng đọc hoặc kích thước lá chưa hợp lệ."); return nil; }
    TPRect faces[TP_MAX_CARDS];
    TPRect targetRegion={target.origin.x,target.origin.y,target.size.width,target.size.height},wildFace;
    int targetRank=0;
    if(TPFindWildTarget(pixels.bytes,(int)width,(int)height,targetRegion,&wildFace)) {
        targetRank=TP_RANK_WILD;
    } else {
        int targetCount=TPFindFaces(pixels.bytes,(int)width,(int)height,targetRegion,cardSize.width,cardSize.height,faces,TP_MAX_CARDS);
        if(targetCount!=1) { if(error) *error=TPError(@"Chưa thấy rõ lá mục tiêu hoặc WILD. Chờ ảnh ổn định rồi quét lại."); return nil; }
        targetRank=TPReadFaceRank(image,pixels,width,height,CGRectMake(faces[0].x,faces[0].y,faces[0].width,faces[0].height),.75,error);
    }
    if(!targetRank) return nil;
    TPFace orientedFaces[TP_MAX_CARDS];
    int count=TPFindOrientedFaces(pixels.bytes,(int)width,(int)height,(TPRect){board.origin.x,board.origin.y,board.size.width,board.size.height},cardSize.width,cardSize.height,orientedFaces,TP_MAX_CARDS);
    if(count<0) { if(error) *error=TPError(@"Không tách được các mặt bài. Kiểm tra vùng bàn và kích thước lá."); return nil; }
    int revealScores[TP_MAX_CARDS]={0};
    TPScoreReveals(pixels.bytes,(int)width,(int)height,(TPRect){board.origin.x,board.origin.y,board.size.width,board.size.height},
        cardSize.width,cardSize.height,orientedFaces,count,revealScores);
    NSMutableArray<TPOpenCard *> *cards=[NSMutableArray new];
    for(int i=0;i<count;i++) {
        TPFace face=orientedFaces[i];
        CGRect rect=CGRectMake(face.bounds.x,face.bounds.y,face.bounds.width,face.bounds.height);
        int rank=TPReadOrientedRank(pixels,width,height,&face,error);
        if(!rank) return nil;
        TPOpenCard *card=[TPOpenCard new]; card.rank=rank; card.rect=rect;card.revealScore=revealScores[i];
        NSMutableArray<NSValue *> *corners=[NSMutableArray new];
        for(int j=0;j<4;j++) {
            CGPoint point=CGPointMake(face.corners[j].x,face.corners[j].y);
            [corners addObject:[NSValue value:&point withObjCType:@encode(CGPoint)]];
        }
        card.corners=corners;[cards addObject:card];
    }
    // Overlapping recognized faces cannot both be exposed. Never guess their stacking order.
    for(NSUInteger i=0;i<cards.count;i++) for(NSUInteger j=i+1;j<cards.count;j++) {
        double overlap=TPFaceOverlap(&orientedFaces[i],&orientedFaces[j]);
        if(overlap>cardSize.width*cardSize.height*.12) {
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
    return [self scan:a matches:b includingReveals:NO];
}
+ (BOOL)scan:(TPScan *)a matches:(TPScan *)b includingReveals:(BOOL)includingReveals {
    if(!a || !b || a.targetRank!=b.targetRank || a.cards.count!=b.cards.count) return NO;
    NSMutableIndexSet *matched=[NSMutableIndexSet new];
    for(TPOpenCard *card in a.cards) {
        BOOL found=NO;
        for(NSUInteger i=0;i<b.cards.count;i++) {
            TPOpenCard *other=b.cards[i];
            if(![matched containsIndex:i] && card.rank==other.rank && (!includingReveals || card.revealScore==other.revealScore) &&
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
