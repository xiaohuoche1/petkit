#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <ImageIO/ImageIO.h>
#import <math.h>

// NotifyPet 通知叼信 0.1.0
// SpringBoard only. Every private class hook is guarded: the class is looked
// up by name at runtime, must exist and be a UIViewController subclass, and
// the method must exist. If a class is absent on this iOS build, that hook
// is simply not installed and the tweak stays silent (the settings-page test
// button still works). Nothing here may crash SpringBoard.

static NSString * const kNPPreferencesPath = @"/var/mobile/Library/Preferences/com.jiboteng.notifypet.plist";
static NSString * const kNPPreferencesNotification = @"com.jiboteng.notifypet/preferences.changed";

static NSString * const kNPPreferencesDomain = @"com.jiboteng.notifypet";

// 设置 App 写的是 cfprefsd 里的域，plist 文件不一定马上落盘；两边合并读，
// 以 cfprefsd 为准，文件当兜底。这样改完设置立刻生效，不会读不到值。
static NSDictionary *NPMergedPreferences(void) {
    NSMutableDictionary *merged = [NSMutableDictionary dictionary];
    NSDictionary *filePrefs = [NSDictionary dictionaryWithContentsOfFile:kNPPreferencesPath];
    if ([filePrefs isKindOfClass:[NSDictionary class]]) {
        [merged addEntriesFromDictionary:filePrefs];
    }
    CFPropertyListRef copied = CFPreferencesCopyMultiple(
        NULL,
        (__bridge CFStringRef)kNPPreferencesDomain,
        kCFPreferencesCurrentUser,
        kCFPreferencesAnyHost);
    if (copied) {
        NSDictionary *live = (__bridge_transfer NSDictionary *)copied;
        if ([live isKindOfClass:[NSDictionary class]]) {
            [merged addEntriesFromDictionary:live];
        }
    }
    return merged;
}

static NSString * const kNPTestNotification = @"com.jiboteng.notifypet/test";
// Reuse the IslandPika custom pet image when the user has set one.
static UIImage *gNPCustomImage = nil;
static NSTimeInterval gNPCustomImageModifiedTime = 0;

static NSString * const kNPCustomImagePaths[] = {
    @"/var/mobile/Library/IslandPika/custom.png",
    @"/var/mobile/Library/Preferences/IslandPika/custom.png",
};
static const int kNPCustomImagePathCount = 2;

static NSString *NPExistingCustomImagePath(NSTimeInterval *outModified) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (int i = 0; i < kNPCustomImagePathCount; i++) {
        NSDictionary *attributes = [fm attributesOfItemAtPath:kNPCustomImagePaths[i] error:nil];
        NSTimeInterval modified = [attributes[NSFileModificationDate] timeIntervalSince1970];
        if (modified > 0) {
            if (outModified) *outModified = modified;
            return kNPCustomImagePaths[i];
        }
    }
    if (outModified) *outModified = 0;
    return nil;
}

// 用 ImageIO 缩略图解码：用户塞多大的图，解码上限都只有 256px，
// 不会在 SpringBoard 里整图解码把内存撑爆进安全模式。
static UIImage *NPDecodeCustomImage(NSString *path) {
    if (path.length == 0) return nil;
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!source) return nil;
    NSDictionary *options = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(256),
        (id)kCGImageSourceShouldCacheImmediately: @YES,
    };
    CGImageRef thumbnail = CGImageSourceCreateThumbnailAtIndex(
        source, 0, (__bridge CFDictionaryRef)options);
    CFRelease(source);
    if (!thumbnail) return nil;
    UIImage *image = [UIImage imageWithCGImage:thumbnail
                                         scale:2.0
                                   orientation:UIImageOrientationUp];
    CGImageRelease(thumbnail);
    return image;
}

static void NPLoadCustomImageIfNeeded(BOOL force) {
    NSTimeInterval modified = 0;
    NSString *path = NPExistingCustomImagePath(&modified);
    if (!force && modified == gNPCustomImageModifiedTime) return;
    gNPCustomImageModifiedTime = modified;
    UIImage *image = nil;
    @try {
        image = NPDecodeCustomImage(path);
    } @catch (__unused NSException *exception) {
        image = nil;
    }
    gNPCustomImage = image;
}

static BOOL gNPEnabled = YES;
static CGFloat gNPSizeMultiplier = 1.0;
static BOOL gNPEnterFromRight = NO;

static void NPReloadPreferences(void) {
    NSDictionary *prefs = NPMergedPreferences();
    if (![prefs isKindOfClass:[NSDictionary class]]) {
        gNPEnabled = YES;
        gNPSizeMultiplier = 1.0;
        gNPEnterFromRight = NO;
        NPLoadCustomImageIfNeeded(YES);
        return;
    }
    NSNumber *enabled = prefs[@"enabled"];
    NSNumber *size = prefs[@"sizeMultiplier"];
    NSString *entrySide = prefs[@"entrySide"];
    gNPEnabled = enabled ? enabled.boolValue : YES;
    gNPSizeMultiplier = size ? MIN(MAX(size.doubleValue, 0.50), 2.00) : 1.0;
    gNPEnterFromRight = [entrySide isKindOfClass:[NSString class]] &&
                        [entrySide isEqualToString:@"right"];
    NPLoadCustomImageIfNeeded(YES);
}

static void NPTriggerRun(BOOL isTest);
static void NPCancelRun(void);

static void NPPreferencesChanged(CFNotificationCenterRef center,
                                 void *observer,
                                 CFStringRef name,
                                 const void *object,
                                 CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NPReloadPreferences();
        if (!gNPEnabled) NPCancelRun();
    });
}

static void NPTestRequested(CFNotificationCenterRef center,
                            void *observer,
                            CFStringRef name,
                            const void *object,
                            CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NPTriggerRun(YES);
    });
}

#pragma mark - Pet drawing (adapted from IslandPika)

static UIColor *NPColor(CGFloat r, CGFloat g, CGFloat b, CGFloat a) {
    return [UIColor colorWithRed:r green:g blue:b alpha:a];
}

static void NPDrawGradientEllipse(CGContextRef ctx, CGRect rect,
                                  UIColor *light, UIColor *base, UIColor *dark) {
    CGContextSaveGState(ctx);
    CGContextAddEllipseInRect(ctx, rect);
    CGContextClip(ctx);

    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    NSArray *colors = @[(id)light.CGColor, (id)base.CGColor, (id)dark.CGColor];
    CGFloat locations[] = {0.0, 0.55, 1.0};
    CGGradientRef gradient = CGGradientCreateWithColors(colorSpace,
                                                         (__bridge CFArrayRef)colors,
                                                         locations);
    CGPoint center = CGPointMake(CGRectGetMinX(rect) + CGRectGetWidth(rect) * 0.34,
                                 CGRectGetMinY(rect) + CGRectGetHeight(rect) * 0.28);
    CGFloat radius = MAX(CGRectGetWidth(rect), CGRectGetHeight(rect)) * 0.78;
    CGContextDrawRadialGradient(ctx, gradient, center, 1.0, center, radius,
                                kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(gradient);
    CGColorSpaceRelease(colorSpace);
    CGContextRestoreGState(ctx);

    CGContextSaveGState(ctx);
    CGContextSetStrokeColorWithColor(ctx, NPColor(0.72, 0.42, 0.03, 0.28).CGColor);
    CGContextSetLineWidth(ctx, 0.7);
    CGContextStrokeEllipseInRect(ctx, CGRectInset(rect, 0.35, 0.35));
    CGContextRestoreGState(ctx);
}

static void NPDrawCapsule(CGContextRef ctx, CGPoint center, CGFloat length,
                          CGFloat width, CGFloat angle, UIColor *fill) {
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, center.x, center.y);
    CGContextRotateCTM(ctx, angle);
    CGRect rect = CGRectMake(-length / 2.0, -width / 2.0, length, width);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect
                                                    cornerRadius:width / 2.0];
    [fill setFill];
    [path fill];
    [NPColor(0.45, 0.25, 0.02, 0.20) setStroke];
    path.lineWidth = 0.6;
    [path stroke];
    CGContextRestoreGState(ctx);
}

static void NPDrawPolygon(CGContextRef ctx, const CGPoint *points, NSUInteger count,
                          UIColor *fill, UIColor *stroke) {
    if (count < 3) return;
    CGContextSaveGState(ctx);
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, points[0].x, points[0].y);
    for (NSUInteger i = 1; i < count; i++) {
        CGContextAddLineToPoint(ctx, points[i].x, points[i].y);
    }
    CGContextClosePath(ctx);
    CGContextSetFillColorWithColor(ctx, fill.CGColor);
    CGContextFillPath(ctx);

    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, points[0].x, points[0].y);
    for (NSUInteger i = 1; i < count; i++) {
        CGContextAddLineToPoint(ctx, points[i].x, points[i].y);
    }
    CGContextClosePath(ctx);
    CGContextSetStrokeColorWithColor(ctx, stroke.CGColor);
    CGContextSetLineWidth(ctx, 0.7);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
}

@interface NPPetView : UIView
@property (nonatomic, assign) BOOL legPhase;
@property (nonatomic, strong) UIImage *customImage;
@end

@implementation NPPetView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.userInteractionEnabled = NO;
        self.contentMode = UIViewContentModeRedraw;
        self.layer.zPosition = 9999.0;
    }
    return self;
}

- (void)setLegPhase:(BOOL)legPhase {
    if (_legPhase == legPhase) return;
    _legPhase = legPhase;
    [self setNeedsDisplay];
}

- (void)setCustomImage:(UIImage *)customImage {
    if (_customImage == customImage) return;
    _customImage = customImage;
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    CGContextTranslateCTM(ctx, CGRectGetMidX(rect), CGRectGetMidY(rect));
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);

    if (self.customImage) {
        CGSize imageSize = self.customImage.size;
        if (imageSize.width > 0 && imageSize.height > 0) {
            CGFloat bob = self.legPhase ? -0.7 : 0.7;
            CGContextTranslateCTM(ctx, 0, bob);
            CGContextSaveGState(ctx);
            CGContextSetFillColorWithColor(ctx, NPColor(0, 0, 0, 0.24).CGColor);
            CGContextFillEllipseInRect(ctx, CGRectMake(-16, 13.5, 32, 5.5));
            CGContextRestoreGState(ctx);

            CGFloat scale = MIN(56.0 / imageSize.width, 40.0 / imageSize.height);
            CGSize drawSize = CGSizeMake(imageSize.width * scale,
                                         imageSize.height * scale);
            CGRect drawRect = CGRectMake(-drawSize.width / 2.0,
                                         -drawSize.height / 2.0,
                                         drawSize.width,
                                         drawSize.height);
            CGContextSaveGState(ctx);
            CGContextSetShadowWithColor(ctx, CGSizeMake(0, 1.5), 3.0,
                                        NPColor(0, 0, 0, 0.28).CGColor);
            [self.customImage drawInRect:drawRect];
            CGContextRestoreGState(ctx);
            return;
        }
    }

    UIColor *lightYellow = NPColor(1.00, 0.96, 0.58, 1.0);
    UIColor *yellow = NPColor(1.00, 0.82, 0.12, 1.0);
    UIColor *darkYellow = NPColor(0.92, 0.62, 0.04, 1.0);
    UIColor *farYellow = NPColor(0.88, 0.60, 0.05, 1.0);
    UIColor *brown = NPColor(0.48, 0.27, 0.08, 1.0);
    UIColor *black = NPColor(0.05, 0.04, 0.03, 1.0);
    UIColor *red = NPColor(0.94, 0.12, 0.10, 1.0);

    CGFloat swing = self.legPhase ? 0.48 : -0.48;
    CGFloat bob = self.legPhase ? -0.7 : 0.7;
    CGContextTranslateCTM(ctx, 0, bob);

    // Soft contact shadow: this plus the radial gradients gives the small
    // character a rounded, pseudo-3D look without a 3D engine in SpringBoard.
    CGContextSaveGState(ctx);
    CGContextSetFillColorWithColor(ctx, NPColor(0, 0, 0, 0.24).CGColor);
    CGContextFillEllipseInRect(ctx, CGRectMake(-17, 12.5, 34, 6));
    CGContextRestoreGState(ctx);

    // Lightning tail, behind the body and pointing backwards.
    CGPoint tail[] = {
        CGPointMake(-12, 1), CGPointMake(-24, -3), CGPointMake(-19, 3),
        CGPointMake(-30, 0), CGPointMake(-23, 11), CGPointMake(-18, 6),
        CGPointMake(-11, 9)
    };
    NPDrawPolygon(ctx, tail, 7, yellow, NPColor(0.55, 0.32, 0.02, 0.35));
    CGPoint tailBase[] = {
        CGPointMake(-14, 3), CGPointMake(-18, 6),
        CGPointMake(-13, 10), CGPointMake(-10, 7)
    };
    NPDrawPolygon(ctx, tailBase, 4, brown, NPColor(0.30, 0.16, 0.03, 0.35));

    // Far ear and far legs are darker for depth.
    NPDrawCapsule(ctx, CGPointMake(5, -12), 24, 6.0, 0.62, farYellow);
    NPDrawCapsule(ctx, CGPointMake(-2, -16.5), 9, 6.0, 0.62, black);
    NPDrawCapsule(ctx, CGPointMake(10, 10), 13, 5.0, M_PI_2 - swing, farYellow);
    NPDrawCapsule(ctx, CGPointMake(-11, 10), 13, 5.0, M_PI_2 + swing, farYellow);

    // Body.
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(1.5, 2.5), 3.0,
                                NPColor(0, 0, 0, 0.28).CGColor);
    NPDrawGradientEllipse(ctx, CGRectMake(-19, -9, 35, 21),
                          lightYellow, yellow, darkYellow);
    CGContextRestoreGState(ctx);

    // Back stripes.
    NPDrawCapsule(ctx, CGPointMake(-10, -6), 10, 3.0, 0.82, brown);
    NPDrawCapsule(ctx, CGPointMake(-15, -2.5), 9, 3.0, 0.82, brown);

    // Near ear.
    NPDrawCapsule(ctx, CGPointMake(8, -11), 23, 6.4, 0.55, yellow);
    NPDrawCapsule(ctx, CGPointMake(0.5, -15.5), 9, 6.4, 0.55, black);

    // Head faces +x, which is rotated to the direction of travel.
    NPDrawGradientEllipse(ctx, CGRectMake(3, -14, 23, 21),
                          lightYellow, yellow, darkYellow);
    NPDrawGradientEllipse(ctx, CGRectMake(15, -5, 13, 10),
                          NPColor(1.0, 0.98, 0.72, 1.0),
                          NPColor(1.0, 0.88, 0.28, 1.0),
                          yellow);

    // Red cheek, eye, nose and mouth.
    NPDrawGradientEllipse(ctx, CGRectMake(16, -1, 8.5, 8.5),
                          NPColor(1.0, 0.42, 0.34, 1.0), red,
                          NPColor(0.72, 0.05, 0.05, 1.0));
    CGContextSaveGState(ctx);
    CGContextSetFillColorWithColor(ctx, black.CGColor);
    CGContextFillEllipseInRect(ctx, CGRectMake(16.5, -8.5, 4.6, 5.2));
    CGContextSetFillColorWithColor(ctx, [UIColor whiteColor].CGColor);
    CGContextFillEllipseInRect(ctx, CGRectMake(18.4, -7.8, 1.5, 1.5));
    CGContextSetFillColorWithColor(ctx, black.CGColor);
    CGContextFillEllipseInRect(ctx, CGRectMake(26.2, -4.2, 2.2, 1.6));
    CGContextSetStrokeColorWithColor(ctx, black.CGColor);
    CGContextSetLineWidth(ctx, 0.9);
    CGContextBeginPath(ctx);
    CGContextAddArc(ctx, 24.5, -1.2, 2.4, 0.15, M_PI * 0.82, NO);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);

    // Near arm and legs. The feet end near local y = +17; the manager places
    // that line on, or just inside, the island border.
    NPDrawCapsule(ctx, CGPointMake(7, 5), 11, 4.2, M_PI_2 - swing * 0.55, yellow);
    NPDrawCapsule(ctx, CGPointMake(12, 11), 14, 5.4, M_PI_2 + swing, yellow);
    NPDrawCapsule(ctx, CGPointMake(-9, 11), 14, 5.4, M_PI_2 - swing, yellow);
}

@end

#pragma mark - Manager

@interface NPManager : NSObject
@property (nonatomic, strong) UIWindow *overlayWindow;
@property (nonatomic, strong) UIView *containerView;   // pet + bubble, moves as one
@property (nonatomic, strong) NPPetView *petView;
@property (nonatomic, strong) UILabel *bubbleLabel;
@property (nonatomic, strong) NSTimer *legTimer;
@property (nonatomic, assign) BOOL animating;
@property (nonatomic, assign) NSTimeInterval lastRunStart;
@property (nonatomic, assign) NSUInteger generation;
+ (instancetype)sharedManager;
- (void)triggerRun:(BOOL)isTest;
- (void)cancelRun;
@end

@implementation NPManager

+ (instancetype)sharedManager {
    static NPManager *manager;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        manager = [[NPManager alloc] init];
    });
    return manager;
}

- (UIWindow *)ensureOverlayWindow {
    if (self.overlayWindow) return self.overlayWindow;

    CGRect bounds = [UIScreen mainScreen].bounds;
    UIWindow *window = nil;
    if (@available(iOS 13.0, *)) {
        UIWindowScene *scene = [UIApplication sharedApplication].keyWindow.windowScene;
        if (!scene) {
            for (UIScene *candidate in [UIApplication sharedApplication].connectedScenes) {
                if ([candidate isKindOfClass:[UIWindowScene class]]) {
                    scene = (UIWindowScene *)candidate;
                    break;
                }
            }
        }
        if (scene) {
            window = [[UIWindow alloc] initWithWindowScene:scene];
            window.frame = bounds;
        }
    }
    if (!window) {
        window = [[UIWindow alloc] initWithFrame:bounds];
    }

    UIViewController *rootViewController = [[UIViewController alloc] init];
    rootViewController.view.backgroundColor = [UIColor clearColor];
    // Passthrough: the overlay must NEVER intercept notification taps.
    rootViewController.view.userInteractionEnabled = NO;
    window.rootViewController = rootViewController;
    window.backgroundColor = [UIColor clearColor];
    window.userInteractionEnabled = NO;
    window.windowLevel = UIWindowLevelStatusBar + 500.0;
    window.hidden = YES;
    self.overlayWindow = window;

    self.containerView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 180, 120)];
    self.containerView.backgroundColor = [UIColor clearColor];
    self.containerView.userInteractionEnabled = NO;
    [rootViewController.view addSubview:self.containerView];

    self.petView = [[NPPetView alloc] initWithFrame:CGRectMake(0, 0, 64, 44)];
    self.petView.center = CGPointMake(90, 88);
    self.petView.userInteractionEnabled = NO;
    [self.containerView addSubview:self.petView];

    self.bubbleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.bubbleLabel.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.95];
    self.bubbleLabel.textColor = [UIColor blackColor];
    self.bubbleLabel.font = [UIFont boldSystemFontOfSize:15.0];
    self.bubbleLabel.textAlignment = NSTextAlignmentCenter;
    self.bubbleLabel.layer.cornerRadius = 13.0;
    self.bubbleLabel.layer.masksToBounds = YES;
    self.bubbleLabel.layer.borderColor =
        [UIColor colorWithWhite:0.0 alpha:0.12].CGColor;
    self.bubbleLabel.layer.borderWidth = 0.5;
    self.bubbleLabel.userInteractionEnabled = NO;
    [self.containerView addSubview:self.bubbleLabel];

    return window;
}

- (void)setBubbleText:(NSString *)text {
    self.bubbleLabel.text = text;
    CGSize fit = [self.bubbleLabel sizeThatFits:CGSizeMake(170, 40)];
    CGFloat width = MIN(MAX(fit.width + 22.0, 44.0), 178.0);
    CGFloat height = MAX(fit.height + 10.0, 28.0);
    self.bubbleLabel.frame = CGRectMake((180.0 - width) / 2.0, 6.0, width, height);
}

- (void)startLegTimer {
    [self.legTimer invalidate];
    __weak NPManager *weakSelf = self;
    self.legTimer = [NSTimer scheduledTimerWithTimeInterval:0.12
                                                      repeats:YES
                                                        block:^(NSTimer *timer) {
        NPManager *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.petView.legPhase = !strongSelf.petView.legPhase;
    }];
}

- (void)finishRun:(NSUInteger)generation {
    if (generation != self.generation) return;
    [self.legTimer invalidate];
    self.legTimer = nil;
    self.animating = NO;
    [self.containerView.layer removeAllAnimations];
    self.overlayWindow.hidden = YES;
}

- (void)cancelRun {
    self.generation++;
    [self.legTimer invalidate];
    self.legTimer = nil;
    self.animating = NO;
    [self.containerView.layer removeAllAnimations];
    self.overlayWindow.hidden = YES;
}

- (void)triggerRun:(BOOL)isTest {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self triggerRun:isTest]; });
        return;
    }
    if (!gNPEnabled || self.animating) return;

    // Debounce: one notification = one run. Banner view controllers can
    // appear several times for a single notification (will/did appear,
    // multiple candidate classes, list cells), so ignore repeats for ~4s.
    // The settings test button bypasses the cooldown, not the master switch.
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (!isTest && now - self.lastRunStart < 4.0) return;
    self.lastRunStart = now;

    @try {
        [self runAnimation];
    } @catch (__unused NSException *exception) {
        // Never take SpringBoard down over a pet animation.
        [self cancelRun];
    }
}

- (void)runAnimation {
    NPLoadCustomImageIfNeeded(NO);
    UIWindow *window = [self ensureOverlayWindow];
    CGRect bounds = [UIScreen mainScreen].bounds;
    window.frame = bounds;
    window.hidden = NO;

    self.animating = YES;
    NSUInteger generation = ++self.generation;

    BOOL fromRight = gNPEnterFromRight;
    CGFloat scale = gNPSizeMultiplier;
    // Drawn pet faces +x. Entering from the right means running leftwards,
    // so flip only the pet view; the bubble stays readable.
    self.petView.customImage = gNPCustomImage;
    self.petView.transform = CGAffineTransformMakeScale(fromRight ? -scale : scale,
                                                        scale);
    [self setBubbleText:@"✉️"];

    // Near the top, below the island / banner area.
    CGFloat centerY = 122.0;
    CGFloat offscreen = 110.0;
    CGFloat startX = fromRight ? CGRectGetWidth(bounds) + offscreen : -offscreen;
    CGFloat stopX = CGRectGetMidX(bounds);
    CGFloat endX = fromRight ? -offscreen : CGRectGetWidth(bounds) + offscreen;

    [self.containerView.layer removeAllAnimations];
    self.containerView.transform = CGAffineTransformIdentity;
    self.containerView.center = CGPointMake(startX, centerY);
    [self startLegTimer];

    // Gentle bob for the whole run; transform is independent of center.
    [UIView animateWithDuration:0.28
                          delay:0
                        options:UIViewAnimationOptionAutoreverse |
                                UIViewAnimationOptionRepeat |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self.containerView.transform = CGAffineTransformMakeTranslation(0, -6.0);
    } completion:nil];

    __weak NPManager *weakSelf = self;
    // 1) Run in carrying the envelope.
    [UIView animateWithDuration:0.9
                          delay:0
                        options:UIViewAnimationOptionCurveEaseOut |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self.containerView.center = CGPointMake(stopX, centerY);
    } completion:^(BOOL finished) {
        NPManager *strongSelf = weakSelf;
        if (!strongSelf || generation != strongSelf.generation) return;
        if (!finished) { [strongSelf finishRun:generation]; return; }

        // 2) Pause ~2.5s, bobbing, with the message bubble.
        [strongSelf setBubbleText:@"有新消息！"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(2.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (generation != strongSelf.generation) return;
            // 3) Run off the opposite edge.
            [UIView animateWithDuration:0.9
                                  delay:0
                                options:UIViewAnimationOptionCurveEaseIn |
                                        UIViewAnimationOptionAllowUserInteraction
                             animations:^{
                strongSelf.containerView.center = CGPointMake(endX, centerY);
            } completion:^(BOOL finished2) {
                [strongSelf finishRun:generation];
            }];
        });
    }];
}

@end

static void NPTriggerRun(BOOL isTest) {
    [[NPManager sharedManager] triggerRun:isTest];
}

static void NPCancelRun(void) {
    [[NPManager sharedManager] cancelRun];
}

#pragma mark - Guarded private-class hooks
//
// Only viewWillAppear:/viewDidAppear: are hooked, whose signature
// (void, BOOL) is known from UIViewController. Guessed private selectors
// with unknown arguments are deliberately NOT hooked: calling such an
// original with the wrong arguments could crash SpringBoard.
//
// Candidate classes (all looked up by name; missing = silently skipped):
//   NCNotificationShortLookViewController - iOS 16 banner short-look content
//   NCNotificationBannerViewController    - possible banner container name
//   SBNotificationBannerViewController    - possible SpringBoard-side name
//   NCNotificationListViewController      - notification list / cover sheet
// The exact banner class on iOS 16.5 needs on-device verification; the
// settings test button verifies the animation independently of these hooks.

typedef void (*NPVoidBoolIMP)(id, SEL, BOOL);

#define NP_MAX_HOOKS 8
static NPVoidBoolIMP gNPOriginals[NP_MAX_HOOKS];
static NSUInteger gNPHookCount = 0;
static NSMutableSet<NSString *> *gNPInstalledHookKeys = nil;
static NSMutableArray<Class> *gNPInstalledClassesWill = nil;
static NSMutableArray<Class> *gNPInstalledClassesDid = nil;

#define NP_HOOK_TRAMPOLINE(N)                                                  \
    static void NPHookTrampoline##N(id self, SEL _cmd, BOOL animated) {        \
        if (gNPOriginals[N]) gNPOriginals[N](self, _cmd, animated);            \
        NPTriggerRun(NO);                                                      \
    }
NP_HOOK_TRAMPOLINE(0)
NP_HOOK_TRAMPOLINE(1)
NP_HOOK_TRAMPOLINE(2)
NP_HOOK_TRAMPOLINE(3)
NP_HOOK_TRAMPOLINE(4)
NP_HOOK_TRAMPOLINE(5)
NP_HOOK_TRAMPOLINE(6)
NP_HOOK_TRAMPOLINE(7)

static IMP NPTrampolineForSlot(NSUInteger slot) {
    switch (slot) {
        case 0: return (IMP)NPHookTrampoline0;
        case 1: return (IMP)NPHookTrampoline1;
        case 2: return (IMP)NPHookTrampoline2;
        case 3: return (IMP)NPHookTrampoline3;
        case 4: return (IMP)NPHookTrampoline4;
        case 5: return (IMP)NPHookTrampoline5;
        case 6: return (IMP)NPHookTrampoline6;
        case 7: return (IMP)NPHookTrampoline7;
        default: return NULL;
    }
}

// Same inherited-method handling as IslandPika's IPInstallHook: if the class
// inherits the method, add an override to that class only instead of
// replacing the inherited Method (which would alter the superclass).
static BOOL NPInstallHook(Class cls, SEL selector) {
    if (!cls || !selector || gNPHookCount >= NP_MAX_HOOKS) return NO;
    if (![cls isSubclassOfClass:[UIViewController class]]) return NO;

    NSString *key = [NSString stringWithFormat:@"%@/%@",
                     NSStringFromClass(cls), NSStringFromSelector(selector)];
    if ([gNPInstalledHookKeys containsObject:key]) return NO;

    // If a superclass/subclass already carries our override for this
    // selector, hooking both could chain into our own trampoline. The
    // already-installed hook will fire for this class too, so skip.
    BOOL isWill = selector == @selector(viewWillAppear:);
    NSMutableArray<Class> *installed = isWill ? gNPInstalledClassesWill
                                              : gNPInstalledClassesDid;
    for (Class other in installed) {
        if ([cls isSubclassOfClass:other] || [other isSubclassOfClass:cls]) {
            [gNPInstalledHookKeys addObject:key];
            return NO;
        }
    }

    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;

    NSUInteger slot = gNPHookCount;
    IMP replacement = NPTrampolineForSlot(slot);
    if (!replacement) return NO;
    gNPOriginals[slot] = (NPVoidBoolIMP)method_getImplementation(method);
    const char *types = method_getTypeEncoding(method);
    if (!class_addMethod(cls, selector, replacement, types)) {
        method_setImplementation(method, replacement);
    }
    gNPHookCount++;
    [gNPInstalledHookKeys addObject:key];
    [installed addObject:cls];
    return YES;
}

static void NPInstallHooks(void) {
    if (!gNPInstalledHookKeys) {
        gNPInstalledHookKeys = [NSMutableSet set];
        gNPInstalledClassesWill = [NSMutableArray array];
        gNPInstalledClassesDid = [NSMutableArray array];
    }
    NSArray<NSString *> *candidates = @[
        @"NCNotificationShortLookViewController",
        @"NCNotificationBannerViewController",
        @"SBNotificationBannerViewController",
        @"NCNotificationListViewController",
    ];
    for (NSString *name in candidates) {
        Class cls = NSClassFromString(name);
        if (!cls) continue;  // absent on this iOS build: silently off
        NPInstallHook(cls, @selector(viewWillAppear:));
        NPInstallHook(cls, @selector(viewDidAppear:));
    }
}

%ctor {
    @autoreleasepool {
        NSString *bundleID = [NSBundle mainBundle].bundleIdentifier;
        if (![bundleID isEqualToString:@"com.apple.springboard"]) return;

        NPReloadPreferences();
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        NPPreferencesChanged,
                                        (__bridge CFStringRef)kNPPreferencesNotification,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        NPTestRequested,
                                        (__bridge CFStringRef)kNPTestNotification,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);

        dispatch_async(dispatch_get_main_queue(), ^{
            NPInstallHooks();
            // Notification classes may load a little after SpringBoard
            // starts, so retry briefly. Already-installed hooks are
            // tracked and never installed twice.
            for (NSNumber *delay in @[@0.5, @1.5, @3.0, @6.0]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    NPInstallHooks();
                });
            }
        });
    }
}
