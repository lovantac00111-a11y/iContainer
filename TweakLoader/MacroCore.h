#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "MacroMatcher.h"

NS_ASSUME_NONNULL_BEGIN

@interface LCMacroFrame : NSObject
@property (nonatomic, strong) UIImage *image;
@property (nonatomic, strong) NSData *rgbaPixels;
@property (nonatomic, assign) NSInteger width;
@property (nonatomic, assign) NSInteger height;
@property (nonatomic, assign) NSTimeInterval timestamp;
@end

@interface LCMacroOCRHit : NSObject
@property (nonatomic, copy) NSString *text;
@property (nonatomic, assign) float confidence;
@property (nonatomic, assign) CGRect normalizedRect; // Top-left normalized [0, 1] in full frame
@end

@interface LCMacroTemplateMatch : NSObject
@property (nonatomic, assign) CGRect normalizedRect; // Top-left normalized [0, 1] in full frame
@property (nonatomic, assign) float score;
@end

@interface LCMacroCaptureSession : NSObject
@property (nonatomic, readonly) BOOL usingReplayKit;
@property (nonatomic, copy, readonly, nullable) NSString *lastError;

// Captures a single RGBA8888 frame from window (direct drawViewHierarchy first, ReplayKit fallback).
// Always invokes completion on the main queue.
- (void)captureFrameFromWindow:(nullable UIWindow *)window
                    completion:(void (^)(LCMacroFrame * _Nullable frame, NSString * _Nullable errorMessage))completion;
- (void)stopReplayKitIfNeeded;
@end

@interface LCMacroVision : NSObject
+ (nullable NSData *)rgbaDataFromImage:(UIImage *)image outWidth:(NSInteger *)outW outHeight:(NSInteger *)outH;
+ (nullable UIImage *)cropImage:(UIImage *)image normalizedRect:(CGRect)rect;

// Matches template RGBA against frame (scales template proportionally when frame dimensions differ
// from captureWidth/captureHeight). Safe to call on a background queue.
+ (NSArray<LCMacroTemplateMatch *> *)findTemplateData:(NSData *)tmplRGBA
                                                width:(NSInteger)tw
                                               height:(NSInteger)th
                                         captureWidth:(NSInteger)capW
                                        captureHeight:(NSInteger)capH
                                              inFrame:(LCMacroFrame *)frame
                                     normalizedRegion:(CGRect)region
                                            threshold:(float)threshold
                                           maxResults:(NSInteger)maxResults
                                            sortOrder:(LCMSortOrder)sortOrder;

// Runs Apple Vision OCR on frame restricted to normalizedRegion (CGRectZero / empty = full frame).
// Safe to call on a background queue.
+ (nullable NSArray<LCMacroOCRHit *> *)recognizeTextInFrame:(LCMacroFrame *)frame
                                           normalizedRegion:(CGRect)region
                                                      error:(NSError * _Nullable * _Nullable)error;

+ (NSString *)foldText:(NSString *)text ignoreDiacritics:(BOOL)ignoreDiacritics caseSensitive:(BOOL)caseSensitive;
@end

@interface LCMacroStore : NSObject
@property (nonatomic, strong, readonly) NSMutableArray<NSMutableDictionary *> *macros;
@property (nonatomic, strong, readonly) NSMutableDictionary<NSString *, NSMutableDictionary *> *templates;

- (instancetype)init;
- (NSURL *)storageDirectoryURL;
- (void)reload;
- (BOOL)saveMacros:(NSError * _Nullable * _Nullable)error;
- (BOOL)saveTemplates:(NSError * _Nullable * _Nullable)error;

- (nullable NSMutableDictionary *)saveTemplateImage:(UIImage *)image
                                          fullImage:(nullable UIImage *)fullImage
                                           cropRect:(CGRect)cropRect
                                               name:(NSString *)name
                                          threshold:(float)threshold
                                       captureWidth:(NSInteger)capW
                                      captureHeight:(NSInteger)capH
                                              error:(NSError * _Nullable * _Nullable)error;
- (BOOL)updateTemplateId:(NSString *)templateId
            croppedImage:(UIImage *)croppedImage
               fullImage:(nullable UIImage *)fullImage
                cropRect:(CGRect)cropRect
            captureWidth:(NSInteger)capW
           captureHeight:(NSInteger)capH
                   error:(NSError * _Nullable * _Nullable)error;
- (BOOL)deleteTemplateWithId:(NSString *)templateId;
- (nullable UIImage *)imageForTemplateId:(NSString *)templateId;
- (nullable UIImage *)fullImageForTemplateId:(NSString *)templateId;
- (nullable NSData *)rgbaDataForTemplateId:(NSString *)templateId outWidth:(NSInteger *)outW outHeight:(NSInteger *)outH;

- (nullable NSString *)exportMacroAsJSON:(NSDictionary *)macro error:(NSError * _Nullable * _Nullable)error;
- (nullable NSMutableDictionary *)importMacroFromJSONString:(NSString *)jsonString error:(NSError * _Nullable * _Nullable)error;

+ (NSString *)newIdentifier;
+ (NSMutableDictionary *)newDefaultMacroWithName:(NSString *)name;
+ (NSMutableDictionary *)newStepWithType:(NSString *)type;
+ (NSString *)summaryForStep:(NSDictionary *)step templates:(NSDictionary<NSString *, NSDictionary *> *)templates;
+ (NSString *)summaryForCondition:(nullable NSDictionary *)condition templates:(NSDictionary<NSString *, NSDictionary *> *)templates;
+ (NSString *)summaryForStepConditions:(NSDictionary *)step templates:(NSDictionary<NSString *, NSDictionary *> *)templates;
+ (NSMutableArray<NSMutableDictionary *> *)mutableConditionsForStep:(NSMutableDictionary *)step;
+ (CGRect)effectiveRegionForItem:(NSDictionary *)item
                      templateId:(nullable NSString *)templateId
                       templates:(NSDictionary<NSString *, NSDictionary *> *)templates;
+ (NSString *)interpolateString:(NSString *)input variables:(NSDictionary<NSString *, NSString *> *)variables;
+ (BOOL)evaluateVariable:(NSString *)lhs operatorName:(NSString *)op target:(NSString *)rhs;
+ (CGRect)rectFromDictionary:(nullable NSDictionary *)dict;
+ (NSMutableDictionary *)dictionaryFromRect:(CGRect)rect;
@end

NS_ASSUME_NONNULL_END
