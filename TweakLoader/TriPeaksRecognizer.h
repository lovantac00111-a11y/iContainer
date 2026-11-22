#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

@interface TPOpenCard : NSObject
@property(nonatomic) int rank;
// Conservative count of visible backs freed by removing only this card.
@property(nonatomic) int revealScore;
@property(nonatomic) CGRect rect;
// Four normalized clockwise corners; rect remains the axis-aligned hit bounds.
@property(nonatomic,strong) NSArray<NSValue *> *corners;
@end

@interface TPScan : NSObject
@property(nonatomic) int targetRank;
@property(nonatomic,strong) NSArray<TPOpenCard *> *cards;
@end

@interface LCTriPeaksRecognizer : NSObject
// Run on a worker queue. Input pixels are top-left RGBA, matching the upright image.
+ (TPScan *)scanImage:(CGImageRef)image pixels:(NSData *)pixels width:(NSInteger)width height:(NSInteger)height
           boardArea:(CGRect)board targetArea:(CGRect)target cardSize:(CGSize)cardSize error:(NSError **)error;
+ (BOOL)scan:(TPScan *)a matches:(TPScan *)b;
+ (BOOL)scan:(TPScan *)a matches:(TPScan *)b includingReveals:(BOOL)includingReveals;
+ (BOOL)stockBackVisibleInPixels:(NSData *)pixels width:(NSInteger)width height:(NSInteger)height point:(CGPoint)point;
@end
