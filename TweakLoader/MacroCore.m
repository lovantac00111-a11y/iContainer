#import "MacroCore.h"
#import <ReplayKit/ReplayKit.h>
#import <Vision/Vision.h>
#import <CoreImage/CoreImage.h>
#import <math.h>
#import <stdlib.h>

@implementation LCMacroFrame
@end

@implementation LCMacroOCRHit
@end

@implementation LCMacroTemplateMatch
@end

#pragma mark - Helpers

static NSString *LCMSanitizeId(NSString *raw) {
    if (!raw.length) return @"";
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"];
    NSMutableString *out = [NSMutableString stringWithCapacity:raw.length];
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar c = [raw characterAtIndex:i];
        if ([allowed characterIsMember:c]) {
            [out appendFormat:@"%C", c];
        }
    }
    return out;
}

static BOOL LCMFrameHasContent(NSData *rgba, NSInteger w, NSInteger h) {
    if (!rgba || w <= 0 || h <= 0 || rgba.length < (NSUInteger)(w * h * 4)) return NO;
    const uint8_t *px = rgba.bytes;
    int low[3] = {255, 255, 255};
    int high[3] = {0, 0, 0};
    NSInteger stepY = MAX(1, h / 36);
    NSInteger stepX = MAX(1, w / 28);
    for (NSInteger y = h / 10; y < h * 9 / 10; y += stepY) {
        for (NSInteger x = w / 10; x < w * 9 / 10; x += stepX) {
            const uint8_t *p = px + (y * w + x) * 4;
            for (int c = 0; c < 3; c++) {
                if (p[c] < low[c]) low[c] = p[c];
                if (p[c] > high[c]) high[c] = p[c];
            }
        }
    }
    int spread = MAX(high[0] - low[0], MAX(high[1] - low[1], high[2] - low[2]));
    return spread >= 12;
}

static LCMacroFrame *LCMBuildFrameFromCGImage(CGImageRef cgImage, NSTimeInterval timestamp, BOOL requireNonFlat) {
    if (!cgImage) return nil;
    NSInteger w = (NSInteger)CGImageGetWidth(cgImage);
    NSInteger h = (NSInteger)CGImageGetHeight(cgImage);
    if (w <= 0 || h <= 0) return nil;

    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)w * (NSUInteger)h * 4u];
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        data.mutableBytes, (size_t)w, (size_t)h, 8, (size_t)w * 4u,
        rgb, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big
    );
    CGColorSpaceRelease(rgb);
    if (!ctx) return nil;
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), cgImage);
    CGContextRelease(ctx);

    if (requireNonFlat && !LCMFrameHasContent(data, w, h)) {
        return nil;
    }

    LCMacroFrame *frame = [LCMacroFrame new];
    frame.image = [UIImage imageWithCGImage:cgImage];
    frame.rgbaPixels = data;
    frame.width = w;
    frame.height = h;
    frame.timestamp = timestamp;
    return frame;
}

#pragma mark - LCMacroCaptureSession

@interface LCMacroCaptureSession ()
@property (nonatomic, strong) CIContext *ciContext;
@property (nonatomic, strong) dispatch_queue_t decodeQueue;
@property (nonatomic, strong, nullable) LCMacroFrame *latestReplayFrame;
@property (nonatomic, assign) BOOL replayActive;
@property (nonatomic, assign) BOOL replayStarting;
@property (nonatomic, assign) NSUInteger replayGeneration;
@property (nonatomic, assign) NSTimeInterval lastReplayDecode;
@property (nonatomic, copy, readwrite, nullable) NSString *lastError;
@end

@implementation LCMacroCaptureSession

- (instancetype)init {
    self = [super init];
    if (self) {
        _ciContext = [CIContext contextWithOptions:@{kCIContextUseSoftwareRenderer: @YES}];
        _decodeQueue = dispatch_queue_create("com.icontainer.macro.capture", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (BOOL)usingReplayKit {
    return self.replayActive;
}

- (void)dealloc {
    if (_replayActive) {
        [RPScreenRecorder.sharedRecorder stopCaptureWithHandler:^(NSError * _Nullable error) {}];
    }
}

- (void)stopReplayKitIfNeeded {
    self.replayGeneration++;
    self.replayStarting = NO;
    self.latestReplayFrame = nil;
    if (self.replayActive) {
        self.replayActive = NO;
        [RPScreenRecorder.sharedRecorder stopCaptureWithHandler:^(NSError * _Nullable error) {}];
    }
}

- (nullable UIImage *)renderWindowImageOnMainThread:(UIWindow *)window {
    if (!window || window.hidden || window.bounds.size.width <= 0 || window.bounds.size.height <= 0) {
        return nil;
    }
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    CGFloat maxDim = 1280.0;
    CGFloat longest = MAX(window.bounds.size.width, window.bounds.size.height);
    format.scale = MIN(window.screen.scale, maxDim / MAX(1.0, longest));
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithBounds:window.bounds format:format];
    __block BOOL drawn = NO;
    UIImage *shot = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        drawn = [window drawViewHierarchyInRect:window.bounds afterScreenUpdates:NO];
    }];
    return (drawn && shot.CGImage) ? shot : nil;
}

- (void)captureFrameFromWindow:(nullable UIWindow *)window
                    completion:(void (^)(LCMacroFrame * _Nullable, NSString * _Nullable))completion {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self captureFrameFromWindow:window completion:completion];
        });
        return;
    }

    // If ReplayKit already has a fresh frame (< 0.8s old), use it immediately.
    if (self.replayActive && self.latestReplayFrame) {
        NSTimeInterval age = NSProcessInfo.processInfo.systemUptime - self.latestReplayFrame.timestamp;
        if (age < 0.8) {
            completion(self.latestReplayFrame, nil);
            return;
        }
    }

    // Primary path: direct window snapshot (no ReplayKit permission prompt, excludes our overlay).
    if (!self.replayActive) {
        UIImage *shot = window ? [self renderWindowImageOnMainThread:window] : nil;
        if (shot.CGImage) {
            CGImageRef cg = CGImageRetain(shot.CGImage);
            NSTimeInterval ts = NSProcessInfo.processInfo.systemUptime;
            dispatch_async(self.decodeQueue, ^{
                @autoreleasepool {
                    LCMacroFrame *frame = LCMBuildFrameFromCGImage(cg, ts, YES);
                    CGImageRelease(cg);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (frame) {
                            self.lastError = nil;
                            completion(frame, nil);
                        } else {
                            // Flat/black Metal surface: fall back to ReplayKit.
                            [self startReplayKitAndWaitWithCompletion:completion];
                        }
                    });
                }
            });
            return;
        }
    }

    [self startReplayKitAndWaitWithCompletion:completion];
}

- (void)startReplayKitAndWaitWithCompletion:(void (^)(LCMacroFrame * _Nullable, NSString * _Nullable))completion {
    if (self.replayActive) {
        [self waitForReplayFrameAttempts:15 generation:self.replayGeneration completion:completion];
        return;
    }
    if (self.replayStarting) {
        [self waitForReplayFrameAttempts:20 generation:self.replayGeneration completion:completion];
        return;
    }

    RPScreenRecorder *recorder = RPScreenRecorder.sharedRecorder;
    if (!recorder.available || recorder.recording) {
        NSString *msg = recorder.recording
            ? @"Không chụp được cửa sổ game (đang có bản ghi màn hình khác)."
            : @"Không chụp được ảnh game và ReplayKit chưa sẵn sàng.";
        self.lastError = msg;
        completion(nil, msg);
        return;
    }

    self.replayStarting = YES;
    recorder.microphoneEnabled = NO;
    recorder.cameraEnabled = NO;
    NSUInteger session = ++self.replayGeneration;
    __weak typeof(self) weakSelf = self;

    [recorder startCaptureWithHandler:^(CMSampleBufferRef sampleBuffer, RPSampleBufferType bufferType, NSError * _Nullable error) {
        LCMacroCaptureSession *strongSelf = weakSelf;
        if (!strongSelf) return;
        if (error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (session != strongSelf.replayGeneration) return;
                strongSelf.replayActive = NO;
                strongSelf.replayStarting = NO;
                strongSelf.latestReplayFrame = nil;
                strongSelf.lastError = error.localizedDescription;
            });
            return;
        }
        if (bufferType != RPSampleBufferTypeVideo) return;
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        @synchronized(strongSelf) {
            if (now - strongSelf.lastReplayDecode < 0.15) return;
            strongSelf.lastReplayDecode = now;
        }
        @autoreleasepool {
            CVPixelBufferRef pixel = CMSampleBufferGetImageBuffer(sampleBuffer);
            if (!pixel) return;
            CIImage *image = [CIImage imageWithCVPixelBuffer:pixel];
            NSNumber *orient = (__bridge NSNumber *)CMGetAttachment(sampleBuffer, (__bridge CFStringRef)RPVideoSampleOrientationKey, NULL);
            if (orient) {
                image = [image imageByApplyingOrientation:orient.intValue];
            }
            CGRect extent = image.extent;
            if (extent.size.width <= 0 || extent.size.height <= 0) return;
            CGFloat scale = MIN(1.0, 1280.0 / MAX(extent.size.width, extent.size.height));
            if (scale < 1.0) {
                image = [image imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
            }
            CGImageRef cg = [strongSelf.ciContext createCGImage:image fromRect:image.extent];
            if (!cg) return;
            LCMacroFrame *frame = LCMBuildFrameFromCGImage(cg, now, NO);
            CGImageRelease(cg);
            if (!frame) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (session != strongSelf.replayGeneration) return;
                strongSelf.latestReplayFrame = frame;
                strongSelf.lastError = nil;
            });
        }
    } completionHandler:^(NSError * _Nullable error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            LCMacroCaptureSession *strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.replayStarting = NO;
            if (session != strongSelf.replayGeneration) {
                if (!error) [recorder stopCaptureWithHandler:^(NSError * _Nullable stopErr) {}];
                return;
            }
            if (error) {
                strongSelf.replayActive = NO;
                strongSelf.lastError = error.localizedDescription;
                completion(nil, error.localizedDescription);
                return;
            }
            strongSelf.replayActive = YES;
            [strongSelf waitForReplayFrameAttempts:15 generation:session completion:completion];
        });
    }];
}

- (void)waitForReplayFrameAttempts:(NSInteger)attempts
                        generation:(NSUInteger)generation
                        completion:(void (^)(LCMacroFrame * _Nullable, NSString * _Nullable))completion {
    if (generation != self.replayGeneration) {
        completion(nil, @"Phiên chụp ảnh đã dừng.");
        return;
    }
    if (self.latestReplayFrame) {
        completion(self.latestReplayFrame, nil);
        return;
    }
    if (attempts <= 0) {
        completion(nil, self.lastError ?: @"Chưa nhận được khung hình từ ReplayKit.");
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        [self waitForReplayFrameAttempts:attempts - 1 generation:generation completion:completion];
    });
}

@end

#pragma mark - LCMacroVision

@implementation LCMacroVision

+ (nullable NSData *)rgbaDataFromImage:(UIImage *)image outWidth:(NSInteger *)outW outHeight:(NSInteger *)outH {
    CGImageRef cg = image.CGImage;
    if (!cg) return nil;
    NSInteger w = (NSInteger)CGImageGetWidth(cg);
    NSInteger h = (NSInteger)CGImageGetHeight(cg);
    if (w <= 0 || h <= 0) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)w * (NSUInteger)h * 4u];
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        data.mutableBytes, (size_t)w, (size_t)h, 8, (size_t)w * 4u,
        rgb, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big
    );
    CGColorSpaceRelease(rgb);
    if (!ctx) return nil;
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), cg);
    CGContextRelease(ctx);
    if (outW) *outW = w;
    if (outH) *outH = h;
    return data;
}

+ (nullable UIImage *)cropImage:(UIImage *)image normalizedRect:(CGRect)rect {
    CGImageRef cg = image.CGImage;
    if (!cg) return nil;
    CGFloat w = (CGFloat)CGImageGetWidth(cg);
    CGFloat h = (CGFloat)CGImageGetHeight(cg);
    CGRect bounds = CGRectMake(0, 0, w, h);
    CGRect pxRect = CGRectIntegral(CGRectMake(rect.origin.x * w, rect.origin.y * h, rect.size.width * w, rect.size.height * h));
    pxRect = CGRectIntersection(bounds, pxRect);
    if (CGRectIsNull(pxRect) || pxRect.size.width < 4 || pxRect.size.height < 4) return nil;
    CGImageRef cropped = CGImageCreateWithImageInRect(cg, pxRect);
    if (!cropped) return nil;
    UIImage *result = [UIImage imageWithCGImage:cropped];
    CGImageRelease(cropped);
    return result;
}

+ (NSArray<LCMacroTemplateMatch *> *)findTemplateData:(NSData *)tmplRGBA
                                                width:(NSInteger)tw
                                               height:(NSInteger)th
                                         captureWidth:(NSInteger)capW
                                        captureHeight:(NSInteger)capH
                                              inFrame:(LCMacroFrame *)frame
                                     normalizedRegion:(CGRect)region
                                            threshold:(float)threshold
                                           maxResults:(NSInteger)maxResults
                                            sortOrder:(LCMSortOrder)sortOrder {
    if (!tmplRGBA || tw <= 1 || th <= 1 || !frame || !frame.rgbaPixels || frame.width <= 0 || frame.height <= 0) {
        return @[];
    }
    NSData *effectiveData = tmplRGBA;
    NSInteger effW = tw;
    NSInteger effH = th;

    // Proportionally rescale template when the game window changed size (e.g. multitask resize).
    if (capW > 0 && capH > 0 && (labs(capW - frame.width) > 4 || labs(capH - frame.height) > 4)) {
        double scaleX = (double)frame.width / (double)capW;
        double scaleY = (double)frame.height / (double)capH;
        NSInteger scaledW = (NSInteger)llround((double)tw * scaleX);
        NSInteger scaledH = (NSInteger)llround((double)th * scaleY);
        if (scaledW >= 4 && scaledH >= 4 && scaledW <= frame.width && scaledH <= frame.height) {
            NSMutableData *scaledBuf = [NSMutableData dataWithLength:(NSUInteger)scaledW * (NSUInteger)scaledH * 4u];
            if (LCMScaleRGBA(tmplRGBA.bytes, (int)tw, (int)th, scaledBuf.mutableBytes, (int)scaledW, (int)scaledH)) {
                effectiveData = scaledBuf;
                effW = scaledW;
                effH = scaledH;
            }
        }
    }

    LCMPixelRect roi = {0, 0, 0, 0};
    if (region.size.width > 0.005 && region.size.height > 0.005) {
        int rx = (int)floor(MAX(0.0, region.origin.x) * (double)frame.width);
        int ry = (int)floor(MAX(0.0, region.origin.y) * (double)frame.height);
        int rw = (int)ceil(MIN(1.0, region.size.width) * (double)frame.width);
        int rh = (int)ceil(MIN(1.0, region.size.height) * (double)frame.height);
        roi = (LCMPixelRect){rx, ry, rw, rh};
    }

    NSInteger capMax = MAX(1, MIN(maxResults, 32));
    LCMMatchResult results[32];
    int found = LCMFindTemplateRGBA(
        frame.rgbaPixels.bytes, (int)frame.width, (int)frame.height,
        effectiveData.bytes, (int)effW, (int)effH,
        roi, threshold, 0, sortOrder, results, (int)capMax
    );
    if (found <= 0) return @[];

    NSMutableArray<LCMacroTemplateMatch *> *out = [NSMutableArray arrayWithCapacity:(NSUInteger)found];
    for (int i = 0; i < found; i++) {
        LCMacroTemplateMatch *m = [LCMacroTemplateMatch new];
        m.normalizedRect = CGRectMake(results[i].x, results[i].y, results[i].width, results[i].height);
        m.score = results[i].score;
        [out addObject:m];
    }
    return out;
}

+ (nullable NSArray<LCMacroOCRHit *> *)recognizeTextInFrame:(LCMacroFrame *)frame
                                           normalizedRegion:(CGRect)region
                                                      error:(NSError * _Nullable * _Nullable)error {
    if (error) *error = nil;
    CGImageRef baseImage = frame.image.CGImage;
    if (!baseImage) {
        if (error) *error = [NSError errorWithDomain:@"LCMacroOCR" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Không có ảnh để đọc chữ."}];
        return nil;
    }

    CGRect area = (region.size.width > 0.005 && region.size.height > 0.005)
        ? CGRectIntersection(CGRectMake(0, 0, 1, 1), region)
        : CGRectMake(0, 0, 1, 1);
    if (CGRectIsEmpty(area)) area = CGRectMake(0, 0, 1, 1);

    CGFloat w = (CGFloat)CGImageGetWidth(baseImage);
    CGFloat h = (CGFloat)CGImageGetHeight(baseImage);
    CGRect cropPx = CGRectIntersection(
        CGRectMake(0, 0, w, h),
        CGRectIntegral(CGRectMake(area.origin.x * w, area.origin.y * h, area.size.width * w, area.size.height * h))
    );
    if (CGRectIsEmpty(cropPx)) {
        if (error) *error = [NSError errorWithDomain:@"LCMacroOCR" code:2 userInfo:@{NSLocalizedDescriptionKey: @"Vùng OCR nằm ngoài ảnh."}];
        return nil;
    }

    CGImageRef targetCG = CGImageCreateWithImageInRect(baseImage, cropPx);
    if (!targetCG) {
        if (error) *error = [NSError errorWithDomain:@"LCMacroOCR" code:3 userInfo:@{NSLocalizedDescriptionKey: @"Không cắt được vùng ảnh OCR."}];
        return nil;
    }

    NSMutableArray<LCMacroOCRHit *> *hits = [NSMutableArray array];
    NSError *lastError = nil;
    BOOL performed = NO;

    for (int attempt = 0; attempt < 3; attempt++) {
        VNRecognizeTextRequest *request = [VNRecognizeTextRequest new];
        request.recognitionLevel = (attempt == 2) ? VNRequestTextRecognitionLevelFast : VNRequestTextRecognitionLevelAccurate;
        request.recognitionLanguages = @[@"vi-VN", @"en-US"];
        request.usesLanguageCorrection = NO;
        if (attempt > 0) {
            #pragma clang diagnostic push
            #pragma clang diagnostic ignored "-Wdeprecated-declarations"
            request.usesCPUOnly = YES;
            #pragma clang diagnostic pop
        }
        VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:targetCG options:@{}];
        NSError *reqErr = nil;
        BOOL ok = [handler performRequests:@[request] error:&reqErr];
        if (!ok) {
            lastError = reqErr;
            continue;
        }
        performed = YES;
        for (VNRecognizedTextObservation *obs in request.results ?: @[]) {
            VNRecognizedText *top = [obs topCandidates:1].firstObject;
            if (!top.string.length) continue;
            CGRect vb = obs.boundingBox;
            // Vision boundingBox uses bottom-left origin; convert to UIKit top-left full-frame normalized coords.
            CGRect screenRect = CGRectMake(
                area.origin.x + vb.origin.x * area.size.width,
                area.origin.y + (1.0 - vb.origin.y - vb.size.height) * area.size.height,
                vb.size.width * area.size.width,
                vb.size.height * area.size.height
            );
            LCMacroOCRHit *hit = [LCMacroOCRHit new];
            hit.text = top.string;
            hit.confidence = top.confidence;
            hit.normalizedRect = screenRect;
            [hits addObject:hit];
        }
        break;
    }

    CGImageRelease(targetCG);
    if (!performed) {
        if (error) {
            *error = lastError ?: [NSError errorWithDomain:@"LCMacroOCR" code:4 userInfo:@{NSLocalizedDescriptionKey: @"Vision OCR thất bại."}];
        }
        return nil;
    }

    [hits sortUsingComparator:^NSComparisonResult(LCMacroOCRHit *a, LCMacroOCRHit *b) {
        if (fabs(a.normalizedRect.origin.y - b.normalizedRect.origin.y) > 0.015) {
            return a.normalizedRect.origin.y < b.normalizedRect.origin.y ? NSOrderedAscending : NSOrderedDescending;
        }
        return a.normalizedRect.origin.x < b.normalizedRect.origin.x ? NSOrderedAscending : NSOrderedDescending;
    }];
    return hits;
}

+ (NSString *)foldText:(NSString *)text ignoreDiacritics:(BOOL)ignoreDiacritics caseSensitive:(BOOL)caseSensitive {
    if (!text.length) return @"";
    NSString *result = text;
    if (ignoreDiacritics) {
        result = [result stringByReplacingOccurrencesOfString:@"đ" withString:@"d"];
        result = [result stringByReplacingOccurrencesOfString:@"Đ" withString:@"D"];
        NSStringCompareOptions opts = NSDiacriticInsensitiveSearch;
        if (!caseSensitive) opts |= NSCaseInsensitiveSearch;
        result = [result stringByFoldingWithOptions:opts locale:nil];
    } else if (!caseSensitive) {
        result = [result lowercaseString];
    }
    return result;
}

@end

#pragma mark - LCMacroStore

@interface LCMacroStore ()
@property (nonatomic, strong, readwrite) NSMutableArray<NSMutableDictionary *> *macros;
@property (nonatomic, strong, readwrite) NSMutableDictionary<NSString *, NSMutableDictionary *> *templates;
@property (nonatomic, strong) NSCache<NSString *, NSDictionary *> *rgbaCache;
@end

@implementation LCMacroStore

- (instancetype)init {
    self = [super init];
    if (self) {
        _macros = [NSMutableArray array];
        _templates = [NSMutableDictionary dictionary];
        _rgbaCache = [NSCache new];
        _rgbaCache.countLimit = 48;
        [self reload];
    }
    return self;
}

- (NSURL *)storageDirectoryURL {
    const char *guestHome = getenv("HOME");
    NSString *home = guestHome ? [NSString stringWithUTF8String:guestHome] : NSHomeDirectory();
    return [NSURL fileURLWithPath:[home stringByAppendingPathComponent:@"Library/Application Support/iContainer/Macros"]];
}

- (NSURL *)templatesDirectoryURL {
    return [[self storageDirectoryURL] URLByAppendingPathComponent:@"templates"];
}

- (NSURL *)macrosFileURL {
    return [[self storageDirectoryURL] URLByAppendingPathComponent:@"macros.json"];
}

- (NSURL *)templatesFileURL {
    return [[self storageDirectoryURL] URLByAppendingPathComponent:@"templates.json"];
}

- (void)ensureDirectories {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtURL:[self templatesDirectoryURL] withIntermediateDirectories:YES attributes:nil error:nil];
}

- (void)reload {
    [self.macros removeAllObjects];
    [self.templates removeAllObjects];
    [self.rgbaCache removeAllObjects];

    NSData *macroData = [NSData dataWithContentsOfURL:[self macrosFileURL]];
    if (macroData) {
        id parsed = [NSJSONSerialization JSONObjectWithData:macroData options:NSJSONReadingMutableContainers error:nil];
        if ([parsed isKindOfClass:NSArray.class]) {
            for (id item in (NSArray *)parsed) {
                if ([item isKindOfClass:NSMutableDictionary.class]) {
                    [self.macros addObject:item];
                }
            }
        }
    }

    NSData *tmplData = [NSData dataWithContentsOfURL:[self templatesFileURL]];
    if (tmplData) {
        id parsed = [NSJSONSerialization JSONObjectWithData:tmplData options:NSJSONReadingMutableContainers error:nil];
        if ([parsed isKindOfClass:NSDictionary.class]) {
            [(NSDictionary *)parsed enumerateKeysAndObjectsUsingBlock:^(id key, id obj, BOOL *stop) {
                if ([key isKindOfClass:NSString.class] && [obj isKindOfClass:NSMutableDictionary.class]) {
                    self.templates[key] = obj;
                }
            }];
        }
    }
}

- (BOOL)saveMacros:(NSError * _Nullable * _Nullable)error {
    [self ensureDirectories];
    NSData *data = [NSJSONSerialization dataWithJSONObject:self.macros options:NSJSONWritingPrettyPrinted error:error];
    if (!data) return NO;
    return [data writeToURL:[self macrosFileURL] options:NSDataWritingAtomic error:error];
}

- (BOOL)saveTemplates:(NSError * _Nullable * _Nullable)error {
    [self ensureDirectories];
    NSData *data = [NSJSONSerialization dataWithJSONObject:self.templates options:NSJSONWritingPrettyPrinted error:error];
    if (!data) return NO;
    return [data writeToURL:[self templatesFileURL] options:NSDataWritingAtomic error:error];
}

- (nullable NSMutableDictionary *)saveTemplateImage:(UIImage *)image
                                          fullImage:(nullable UIImage *)fullImage
                                           cropRect:(CGRect)cropRect
                                               name:(NSString *)name
                                          threshold:(float)threshold
                                       captureWidth:(NSInteger)capW
                                      captureHeight:(NSInteger)capH
                                              error:(NSError * _Nullable * _Nullable)error {
    NSData *png = UIImagePNGRepresentation(image);
    if (!png) {
        if (error) *error = [NSError errorWithDomain:@"LCMacroStore" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Không nén được ảnh mẫu sang PNG."}];
        return nil;
    }
    [self ensureDirectories];
    NSString *tid = [LCMacroStore newIdentifier];
    NSURL *fileURL = [[self templatesDirectoryURL] URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.png", tid]];
    if (![png writeToURL:fileURL options:NSDataWritingAtomic error:error]) {
        return nil;
    }
    if (fullImage) {
        NSData *fullPng = UIImagePNGRepresentation(fullImage);
        if (fullPng) {
            NSURL *fullURL = [[self templatesDirectoryURL] URLByAppendingPathComponent:[NSString stringWithFormat:@"%@_full.png", tid]];
            [fullPng writeToURL:fullURL options:NSDataWritingAtomic error:nil];
        }
    }

    NSInteger imgW = image.CGImage ? (NSInteger)CGImageGetWidth(image.CGImage) : (NSInteger)image.size.width;
    NSInteger imgH = image.CGImage ? (NSInteger)CGImageGetHeight(image.CGImage) : (NSInteger)image.size.height;
    NSMutableDictionary *meta = [@{
        @"id": tid,
        @"name": name.length ? name : @"Ảnh mẫu",
        @"threshold": @(MAX(0.5f, MIN(0.99f, threshold))),
        @"width": @(imgW),
        @"height": @(imgH),
        @"captureWidth": @(capW),
        @"captureHeight": @(capH),
        @"cropRect": [LCMacroStore dictionaryFromRect:cropRect],
        @"createdAt": @((long long)([[NSDate date] timeIntervalSince1970] * 1000.0))
    } mutableCopy];
    self.templates[tid] = meta;
    [self.rgbaCache removeObjectForKey:tid];
    if (![self saveTemplates:error]) {
        return nil;
    }
    return meta;
}

- (BOOL)updateTemplateId:(NSString *)templateId
            croppedImage:(UIImage *)croppedImage
               fullImage:(nullable UIImage *)fullImage
                cropRect:(CGRect)cropRect
            captureWidth:(NSInteger)capW
           captureHeight:(NSInteger)capH
                   error:(NSError * _Nullable * _Nullable)error {
    NSString *safe = LCMSanitizeId(templateId);
    NSMutableDictionary *meta = safe.length ? self.templates[safe] : nil;
    if (!meta) {
        if (error) *error = [NSError errorWithDomain:@"LCMacroStore" code:2 userInfo:@{NSLocalizedDescriptionKey: @"Không tìm thấy ảnh mẫu để cập nhật."}];
        return NO;
    }
    NSData *png = UIImagePNGRepresentation(croppedImage);
    if (!png) {
        if (error) *error = [NSError errorWithDomain:@"LCMacroStore" code:3 userInfo:@{NSLocalizedDescriptionKey: @"Không nén được ảnh cắt sang PNG."}];
        return NO;
    }
    [self ensureDirectories];
    NSURL *fileURL = [[self templatesDirectoryURL] URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.png", safe]];
    if (![png writeToURL:fileURL options:NSDataWritingAtomic error:error]) {
        return NO;
    }
    if (fullImage) {
        NSData *fullPng = UIImagePNGRepresentation(fullImage);
        if (fullPng) {
            NSURL *fullURL = [[self templatesDirectoryURL] URLByAppendingPathComponent:[NSString stringWithFormat:@"%@_full.png", safe]];
            [fullPng writeToURL:fullURL options:NSDataWritingAtomic error:nil];
        }
    }
    NSInteger imgW = croppedImage.CGImage ? (NSInteger)CGImageGetWidth(croppedImage.CGImage) : (NSInteger)croppedImage.size.width;
    NSInteger imgH = croppedImage.CGImage ? (NSInteger)CGImageGetHeight(croppedImage.CGImage) : (NSInteger)croppedImage.size.height;
    meta[@"width"] = @(imgW);
    meta[@"height"] = @(imgH);
    if (capW > 0 && capH > 0) {
        meta[@"captureWidth"] = @(capW);
        meta[@"captureHeight"] = @(capH);
    }
    meta[@"cropRect"] = [LCMacroStore dictionaryFromRect:cropRect];
    [self.rgbaCache removeObjectForKey:safe];
    return [self saveTemplates:error];
}

- (BOOL)deleteTemplateWithId:(NSString *)templateId {
    NSString *safe = LCMSanitizeId(templateId);
    if (!safe.length) return NO;
    [self.templates removeObjectForKey:safe];
    [self.rgbaCache removeObjectForKey:safe];
    NSURL *fileURL = [[self templatesDirectoryURL] URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.png", safe]];
    NSURL *fullURL = [[self templatesDirectoryURL] URLByAppendingPathComponent:[NSString stringWithFormat:@"%@_full.png", safe]];
    [NSFileManager.defaultManager removeItemAtURL:fileURL error:nil];
    [NSFileManager.defaultManager removeItemAtURL:fullURL error:nil];
    return [self saveTemplates:nil];
}

- (nullable UIImage *)imageForTemplateId:(NSString *)templateId {
    NSString *safe = LCMSanitizeId(templateId);
    if (!safe.length) return nil;
    NSURL *fileURL = [[self templatesDirectoryURL] URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.png", safe]];
    NSData *png = [NSData dataWithContentsOfURL:fileURL];
    if (!png) return nil;
    return [UIImage imageWithData:png];
}

- (nullable UIImage *)fullImageForTemplateId:(NSString *)templateId {
    NSString *safe = LCMSanitizeId(templateId);
    if (!safe.length) return nil;
    NSURL *fullURL = [[self templatesDirectoryURL] URLByAppendingPathComponent:[NSString stringWithFormat:@"%@_full.png", safe]];
    NSData *png = [NSData dataWithContentsOfURL:fullURL];
    if (!png) return nil;
    return [UIImage imageWithData:png];
}

- (nullable NSData *)rgbaDataForTemplateId:(NSString *)templateId outWidth:(NSInteger *)outW outHeight:(NSInteger *)outH {
    NSString *safe = LCMSanitizeId(templateId);
    if (!safe.length) return nil;
    NSDictionary *cached = [self.rgbaCache objectForKey:safe];
    if (cached) {
        if (outW) *outW = [cached[@"w"] integerValue];
        if (outH) *outH = [cached[@"h"] integerValue];
        return cached[@"data"];
    }
    UIImage *img = [self imageForTemplateId:safe];
    if (!img) return nil;
    NSInteger w = 0, h = 0;
    NSData *rgba = [LCMacroVision rgbaDataFromImage:img outWidth:&w outHeight:&h];
    if (!rgba) return nil;
    [self.rgbaCache setObject:@{@"data": rgba, @"w": @(w), @"h": @(h)} forKey:safe];
    if (outW) *outW = w;
    if (outH) *outH = h;
    return rgba;
}

- (nullable NSString *)exportMacroAsJSON:(NSDictionary *)macro error:(NSError * _Nullable * _Nullable)error {
    if (!macro) return nil;
    NSMutableSet<NSString *> *usedTemplates = [NSMutableSet set];
    NSArray *actions = [macro[@"actions"] isKindOfClass:NSArray.class] ? macro[@"actions"] : @[];
    for (id item in actions) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *tid = item[@"templateId"];
        if ([tid isKindOfClass:NSString.class] && tid.length) [usedTemplates addObject:tid];
        NSDictionary *cond = [item[@"condition"] isKindOfClass:NSDictionary.class] ? item[@"condition"] : nil;
        NSString *ctid = cond[@"templateId"];
        if ([ctid isKindOfClass:NSString.class] && ctid.length) [usedTemplates addObject:ctid];
        NSArray *conds = [item[@"conditions"] isKindOfClass:NSArray.class] ? item[@"conditions"] : @[];
        for (id cItem in conds) {
            if (![cItem isKindOfClass:NSDictionary.class]) continue;
            NSString *mtid = cItem[@"templateId"];
            if ([mtid isKindOfClass:NSString.class] && mtid.length) [usedTemplates addObject:mtid];
        }
    }

    NSMutableArray *bundledTemplates = [NSMutableArray array];
    for (NSString *tid in usedTemplates) {
        NSDictionary *meta = self.templates[tid];
        if (!meta) continue;
        NSString *safe = LCMSanitizeId(tid);
        NSURL *fileURL = [[self templatesDirectoryURL] URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.png", safe]];
        NSData *png = [NSData dataWithContentsOfURL:fileURL];
        NSMutableDictionary *entry = [meta mutableCopy];
        if (png) {
            entry[@"pngBase64"] = [png base64EncodedStringWithOptions:0];
        }
        [bundledTemplates addObject:entry];
    }

    NSDictionary *bundle = @{
        @"schema": @"icontainer.macro.v1",
        @"macro": macro,
        @"templates": bundledTemplates
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:bundle options:NSJSONWritingPrettyPrinted error:error];
    if (!data) return nil;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

- (nullable NSMutableDictionary *)importMacroFromJSONString:(NSString *)jsonString error:(NSError * _Nullable * _Nullable)error {
    NSData *data = [jsonString dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) {
        if (error) *error = [NSError errorWithDomain:@"LCMacroStore" code:10 userInfo:@{NSLocalizedDescriptionKey: @"Chuỗi JSON không hợp lệ."}];
        return nil;
    }
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:error];
    if (![parsed isKindOfClass:NSMutableDictionary.class]) {
        if (error && !*error) *error = [NSError errorWithDomain:@"LCMacroStore" code:11 userInfo:@{NSLocalizedDescriptionKey: @"JSON phải là đối tượng macro hợp lệ."}];
        return nil;
    }
    NSMutableDictionary *root = parsed;
    NSMutableDictionary *macro = [root[@"macro"] isKindOfClass:NSMutableDictionary.class] ? root[@"macro"] : root;
    if (![macro[@"actions"] isKindOfClass:NSArray.class]) {
        if (error) *error = [NSError errorWithDomain:@"LCMacroStore" code:12 userInfo:@{NSLocalizedDescriptionKey: @"Không tìm thấy danh sách bước (actions) trong JSON."}];
        return nil;
    }

    [self ensureDirectories];
    NSArray *bundledTemplates = [root[@"templates"] isKindOfClass:NSArray.class] ? root[@"templates"] : @[];
    for (id item in bundledTemplates) {
        if (![item isKindOfClass:NSMutableDictionary.class]) continue;
        NSMutableDictionary *entry = item;
        NSString *tid = LCMSanitizeId([entry[@"id"] isKindOfClass:NSString.class] ? entry[@"id"] : @"");
        if (!tid.length) continue;
        NSString *b64 = [entry[@"pngBase64"] isKindOfClass:NSString.class] ? entry[@"pngBase64"] : nil;
        if (b64.length) {
            NSData *png = [[NSData alloc] initWithBase64EncodedString:b64 options:NSDataBase64DecodingIgnoreUnknownCharacters];
            if (png.length) {
                NSURL *fileURL = [[self templatesDirectoryURL] URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.png", tid]];
                [png writeToURL:fileURL options:NSDataWritingAtomic error:nil];
            }
        }
        [entry removeObjectForKey:@"pngBase64"];
        entry[@"id"] = tid;
        self.templates[tid] = entry;
        [self.rgbaCache removeObjectForKey:tid];
    }
    [self saveTemplates:nil];

    macro[@"id"] = [LCMacroStore newIdentifier];
    if (![macro[@"name"] isKindOfClass:NSString.class] || !((NSString *)macro[@"name"]).length) {
        macro[@"name"] = @"Macro nhập";
    }
    if (![macro[@"loopCount"] isKindOfClass:NSNumber.class]) macro[@"loopCount"] = @1;
    if (![macro[@"loopDelayMs"] isKindOfClass:NSNumber.class]) macro[@"loopDelayMs"] = @500;
    if (![macro[@"stopOnError"] isKindOfClass:NSNumber.class]) macro[@"stopOnError"] = @NO;

    [self.macros addObject:macro];
    if (![self saveMacros:error]) return nil;
    return macro;
}

#pragma mark - Model & Expression Helpers

+ (NSString *)newIdentifier {
    NSString *uuid = [[NSUUID UUID].UUIDString lowercaseString];
    return [uuid substringToIndex:MIN(12u, uuid.length)];
}

+ (NSMutableDictionary *)newDefaultMacroWithName:(NSString *)name {
    return [@{
        @"id": [self newIdentifier],
        @"name": name.length ? name : @"Kịch bản mới",
        @"loopCount": @1,
        @"loopDelayMs": @500,
        @"stopOnError": @NO,
        @"actions": [NSMutableArray array]
    } mutableCopy];
}

+ (NSMutableDictionary *)newStepWithType:(NSString *)type {
    NSMutableDictionary *step = [@{
        @"id": [self newIdentifier],
        @"type": type,
        @"delayMs": @0,
        @"postDelayMs": @250
    } mutableCopy];

    if ([type isEqualToString:@"tap"]) {
        step[@"x"] = @0.5;
        step[@"y"] = @0.5;
        step[@"coordVar"] = @"";
    } else if ([type isEqualToString:@"swipe"]) {
        step[@"fromX"] = @0.5;
        step[@"fromY"] = @0.7;
        step[@"toX"] = @0.5;
        step[@"toY"] = @0.3;
        step[@"durationMs"] = @350;
    } else if ([type isEqualToString:@"wait"]) {
        step[@"durationMs"] = @1000;
        step[@"postDelayMs"] = @0;
    } else if ([type isEqualToString:@"tapTemplate"]) {
        step[@"templateId"] = @"";
        step[@"threshold"] = @0.0; // 0 = use template's threshold
        step[@"timeoutMs"] = @3000;
        step[@"offsetX"] = @0.0;
        step[@"offsetY"] = @0.0;
        step[@"saveVar"] = @"";
    } else if ([type isEqualToString:@"findTemplate"]) {
        step[@"templateId"] = @"";
        step[@"threshold"] = @0.0;
        step[@"timeoutMs"] = @1500;
        step[@"variableName"] = @"pos";
    } else if ([type isEqualToString:@"tapText"]) {
        step[@"text"] = @"";
        step[@"timeoutMs"] = @3000;
        step[@"ignoreDiacritics"] = @YES;
        step[@"caseSensitive"] = @NO;
        step[@"saveVar"] = @"";
    } else if ([type isEqualToString:@"findText"]) {
        step[@"text"] = @"";
        step[@"timeoutMs"] = @2000;
        step[@"ignoreDiacritics"] = @YES;
        step[@"caseSensitive"] = @NO;
        step[@"variableName"] = @"pos";
    } else if ([type isEqualToString:@"readText"]) {
        step[@"variableName"] = @"ocr";
    } else if ([type isEqualToString:@"setVariable"]) {
        step[@"variableName"] = @"count";
        step[@"operation"] = @"set";
        step[@"value"] = @"0";
        step[@"postDelayMs"] = @0;
    } else if ([type isEqualToString:@"loopStart"]) {
        step[@"maxCount"] = @5;
        step[@"postDelayMs"] = @0;
    } else if ([type isEqualToString:@"loopEnd"]) {
        step[@"postDelayMs"] = @0;
    } else if ([type isEqualToString:@"runMacro"]) {
        step[@"macroId"] = @"";
        step[@"postDelayMs"] = @0;
    } else if ([type isEqualToString:@"httpRequest"]) {
        step[@"method"] = @"GET";
        step[@"url"] = @"https://";
        step[@"body"] = @"";
        step[@"saveVar"] = @"";
    } else if ([type isEqualToString:@"endMacro"]) {
        step[@"postDelayMs"] = @0;
    }
    return step;
}

+ (NSString *)summaryForStep:(NSDictionary *)step templates:(NSDictionary<NSString *, NSDictionary *> *)templates {
    NSString *type = [step[@"type"] isKindOfClass:NSString.class] ? step[@"type"] : @"";
    if ([type isEqualToString:@"tap"]) {
        NSString *cv = [step[@"coordVar"] isKindOfClass:NSString.class] ? step[@"coordVar"] : @"";
        if (cv.length) return [NSString stringWithFormat:@"Chạm tọa độ biến $%@", cv];
        return [NSString stringWithFormat:@"Chạm (%.0f%%, %.0f%%)", [step[@"x"] doubleValue] * 100.0, [step[@"y"] doubleValue] * 100.0];
    }
    if ([type isEqualToString:@"swipe"]) {
        return [NSString stringWithFormat:@"Vuốt (%.0f%%,%.0f%%) → (%.0f%%,%.0f%%) · %ldms",
                [step[@"fromX"] doubleValue] * 100.0, [step[@"fromY"] doubleValue] * 100.0,
                [step[@"toX"] doubleValue] * 100.0, [step[@"toY"] doubleValue] * 100.0,
                (long)[step[@"durationMs"] integerValue]];
    }
    if ([type isEqualToString:@"wait"]) {
        return [NSString stringWithFormat:@"Chờ %ld ms", (long)[step[@"durationMs"] integerValue]];
    }
    if ([type isEqualToString:@"tapTemplate"]) {
        NSString *tid = step[@"templateId"] ?: @"";
        NSString *tname = templates[tid][@"name"] ?: (tid.length ? tid : @"chưa chọn");
        return [NSString stringWithFormat:@"Tìm & chạm ảnh [%@] · chờ %ldms", tname, (long)[step[@"timeoutMs"] integerValue]];
    }
    if ([type isEqualToString:@"findTemplate"]) {
        NSString *tid = step[@"templateId"] ?: @"";
        NSString *tname = templates[tid][@"name"] ?: (tid.length ? tid : @"chưa chọn");
        return [NSString stringWithFormat:@"Tìm ảnh [%@] → biến %@", tname, step[@"variableName"] ?: @"pos"];
    }
    if ([type isEqualToString:@"tapText"]) {
        return [NSString stringWithFormat:@"Chạm chữ \"%@\" · chờ %ldms", step[@"text"] ?: @"", (long)[step[@"timeoutMs"] integerValue]];
    }
    if ([type isEqualToString:@"findText"]) {
        return [NSString stringWithFormat:@"Tìm chữ \"%@\" → biến %@", step[@"text"] ?: @"", step[@"variableName"] ?: @"pos"];
    }
    if ([type isEqualToString:@"readText"]) {
        return [NSString stringWithFormat:@"Đọc chữ OCR → biến %@", step[@"variableName"] ?: @"ocr"];
    }
    if ([type isEqualToString:@"setVariable"]) {
        return [NSString stringWithFormat:@"Biến %@ [%@] %@", step[@"variableName"] ?: @"x", step[@"operation"] ?: @"set", step[@"value"] ?: @""];
    }
    if ([type isEqualToString:@"loopStart"]) {
        NSInteger maxC = [step[@"maxCount"] integerValue];
        return maxC > 0 ? [NSString stringWithFormat:@"Bắt đầu vòng lặp (%ld lần)", (long)maxC] : @"Bắt đầu vòng lặp (vô hạn)";
    }
    if ([type isEqualToString:@"loopEnd"]) {
        return @"Kết thúc vòng lặp";
    }
    if ([type isEqualToString:@"runMacro"]) {
        return [NSString stringWithFormat:@"Gọi kịch bản con [%@]", step[@"macroId"] ?: @""];
    }
    if ([type isEqualToString:@"httpRequest"]) {
        return [NSString stringWithFormat:@"HTTP %@ %@", step[@"method"] ?: @"GET", step[@"url"] ?: @""];
    }
    if ([type isEqualToString:@"endMacro"]) {
        return @"Dừng kịch bản";
    }
    return type.length ? type : @"Bước chưa rõ";
}

+ (NSString *)summaryForCondition:(nullable NSDictionary *)condition templates:(NSDictionary<NSString *, NSDictionary *> *)templates {
    if (![condition isKindOfClass:NSDictionary.class]) return @"";
    NSString *type = [condition[@"type"] isKindOfClass:NSString.class] ? condition[@"type"] : @"none";
    if (!type.length || [type isEqualToString:@"none"]) return @"";
    BOOL inv = [condition[@"invert"] boolValue];
    NSString *neg = inv ? @"KHÔNG " : @"";
    NSString *onFalse = [condition[@"onFalse"] isKindOfClass:NSString.class] ? condition[@"onFalse"] : @"skip";
    NSString *falseLabel = [onFalse isEqualToString:@"stop"] ? @"→ dừng" : ([onFalse isEqualToString:@"breakLoop"] ? @"→ thoát lặp" : @"→ bỏ qua");

    if ([type isEqualToString:@"templateVisible"]) {
        NSString *tid = condition[@"templateId"] ?: @"";
        NSString *tname = templates[tid][@"name"] ?: tid;
        return [NSString stringWithFormat:@"Nếu %@thấy ảnh [%@] (%@)", neg, tname, falseLabel];
    }
    if ([type isEqualToString:@"textVisible"]) {
        return [NSString stringWithFormat:@"Nếu %@thấy chữ \"%@\" (%@)", neg, condition[@"text"] ?: @"", falseLabel];
    }
    if ([type isEqualToString:@"checkVariable"]) {
        return [NSString stringWithFormat:@"Nếu %@(%@ %@ %@)%@ (%@)",
                neg, condition[@"variableName"] ?: @"", condition[@"operator"] ?: @"==", condition[@"targetValue"] ?: @"",
                [condition[@"skipOnPass"] boolValue] ? @" [bỏ qua khi đúng]" : @"", falseLabel];
    }
    return @"";
}

+ (NSMutableArray<NSMutableDictionary *> *)mutableConditionsForStep:(NSMutableDictionary *)step {
    NSMutableArray *arr = nil;
    if ([step[@"conditions"] isKindOfClass:NSMutableArray.class]) {
        arr = step[@"conditions"];
    } else if ([step[@"conditions"] isKindOfClass:NSArray.class]) {
        arr = [NSMutableArray array];
        for (id item in (NSArray *)step[@"conditions"]) {
            if ([item isKindOfClass:NSDictionary.class]) [arr addObject:[item mutableCopy]];
        }
        step[@"conditions"] = arr;
    } else {
        arr = [NSMutableArray array];
        step[@"conditions"] = arr;
    }
    if ([step[@"condition"] isKindOfClass:NSDictionary.class]) {
        NSDictionary *legacy = step[@"condition"];
        NSString *t = legacy[@"type"];
        if ([t isKindOfClass:NSString.class] && t.length && ![t isEqualToString:@"none"]) {
            [arr addObject:[legacy mutableCopy]];
        }
        [step removeObjectForKey:@"condition"];
    }
    return arr;
}

+ (NSString *)summaryForStepConditions:(NSDictionary *)step templates:(NSDictionary<NSString *, NSDictionary *> *)templates {
    NSMutableArray<NSDictionary *> *all = [NSMutableArray array];
    if ([step[@"conditions"] isKindOfClass:NSArray.class]) {
        for (id c in (NSArray *)step[@"conditions"]) {
            if ([c isKindOfClass:NSDictionary.class]) [all addObject:c];
        }
    }
    if (all.count == 0 && [step[@"condition"] isKindOfClass:NSDictionary.class]) {
        [all addObject:step[@"condition"]];
    }
    if (all.count == 0) return @"";
    if (all.count == 1) return [self summaryForCondition:all.firstObject templates:templates];
    NSString *first = [self summaryForCondition:all.firstObject templates:templates];
    return [NSString stringWithFormat:@"%@ (+%lu ĐK)", first, (unsigned long)(all.count - 1)];
}

+ (CGRect)effectiveRegionForItem:(NSDictionary *)item
                      templateId:(nullable NSString *)templateId
                       templates:(NSDictionary<NSString *, NSDictionary *> *)templates {
    if (![item isKindOfClass:NSDictionary.class]) return CGRectZero;
    NSString *mode = [item[@"regionMode"] isKindOfClass:NSString.class] ? item[@"regionMode"] : nil;
    if (!mode.length) {
        CGRect custom = [self rectFromDictionary:item[@"region"]];
        return custom;
    }
    if ([mode isEqualToString:@"full"]) {
        return CGRectZero;
    }
    if ([mode isEqualToString:@"templateArea"]) {
        NSString *tid = templateId.length ? templateId : ([item[@"templateId"] isKindOfClass:NSString.class] ? item[@"templateId"] : @"");
        NSDictionary *meta = tid.length ? templates[tid] : nil;
        CGRect crop = [self rectFromDictionary:meta[@"cropRect"]];
        if (CGRectIsEmpty(crop)) return CGRectZero;
        double capW = MAX(320.0, [meta[@"captureWidth"] doubleValue]);
        double capH = MAX(480.0, [meta[@"captureHeight"] doubleValue]);
        double padX = 50.0 / capW;
        double padY = 50.0 / capH;
        CGRect expanded = CGRectInset(crop, -padX, -padY);
        return CGRectIntersection(CGRectMake(0, 0, 1, 1), expanded);
    }
    return [self rectFromDictionary:item[@"region"]];
}

+ (NSString *)interpolateString:(NSString *)input variables:(NSDictionary<NSString *, NSString *> *)variables {
    if (!input.length || !variables.count || [input rangeOfString:@"${"].location == NSNotFound) {
        return input ?: @"";
    }
    NSMutableString *out = [input mutableCopy];
    [variables enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *val, BOOL *stop) {
        NSString *token = [NSString stringWithFormat:@"${%@}", key];
        [out replaceOccurrencesOfString:token withString:val ?: @"" options:0 range:NSMakeRange(0, out.length)];
    }];
    return out;
}

+ (BOOL)evaluateVariable:(NSString *)lhs operatorName:(NSString *)op target:(NSString *)rhs {
    NSString *a = lhs ?: @"";
    NSString *b = rhs ?: @"";
    if ([op isEqualToString:@"=="]) return [a isEqualToString:b];
    if ([op isEqualToString:@"!="]) return ![a isEqualToString:b];
    if ([op isEqualToString:@"contains"]) return [a rangeOfString:b options:NSCaseInsensitiveSearch].location != NSNotFound;

    NSScanner *sa = [NSScanner scannerWithString:a];
    NSScanner *sb = [NSScanner scannerWithString:b];
    double da = 0.0, db = 0.0;
    BOOL numA = [sa scanDouble:&da] && sa.isAtEnd;
    BOOL numB = [sb scanDouble:&db] && sb.isAtEnd;
    if (!numA || !numB) {
        NSComparisonResult cmp = [a compare:b options:NSNumericSearch];
        if ([op isEqualToString:@">"]) return cmp == NSOrderedDescending;
        if ([op isEqualToString:@">="]) return cmp == NSOrderedDescending || cmp == NSOrderedSame;
        if ([op isEqualToString:@"<"]) return cmp == NSOrderedAscending;
        if ([op isEqualToString:@"<="]) return cmp == NSOrderedAscending || cmp == NSOrderedSame;
        return NO;
    }
    if ([op isEqualToString:@">"]) return da > db;
    if ([op isEqualToString:@">="]) return da >= db;
    if ([op isEqualToString:@"<"]) return da < db;
    if ([op isEqualToString:@"<="]) return da <= db;
    return NO;
}

+ (CGRect)rectFromDictionary:(nullable NSDictionary *)dict {
    if (![dict isKindOfClass:NSDictionary.class]) return CGRectZero;
    double x = [dict[@"x"] doubleValue];
    double y = [dict[@"y"] doubleValue];
    double w = [dict[@"width"] doubleValue];
    double h = [dict[@"height"] doubleValue];
    if (!isfinite(x + y + w + h) || w <= 0.005 || h <= 0.005) return CGRectZero;
    return CGRectIntersection(CGRectMake(0, 0, 1, 1), CGRectMake(x, y, w, h));
}

+ (NSMutableDictionary *)dictionaryFromRect:(CGRect)rect {
    if (CGRectIsEmpty(rect) || rect.size.width <= 0.005 || rect.size.height <= 0.005) {
        return [@{@"x": @0, @"y": @0, @"width": @0, @"height": @0} mutableCopy];
    }
    return [@{
        @"x": @(MAX(0.0, MIN(1.0, rect.origin.x))),
        @"y": @(MAX(0.0, MIN(1.0, rect.origin.y))),
        @"width": @(MAX(0.0, MIN(1.0, rect.size.width))),
        @"height": @(MAX(0.0, MIN(1.0, rect.size.height)))
    } mutableCopy];
}

@end
