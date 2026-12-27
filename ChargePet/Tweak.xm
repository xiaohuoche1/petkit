// ChargePet 0.1.0 — 锁屏充电宠物
// SpringBoard-only. Plug in: pet swims up from the bottom of the screen and
// bobs around with a battery bubble. Unplug: it swims away. Full: "充满啦".
// Reuses the IslandPika custom image when present; otherwise draws a simple
// Pikachu-ish pet. All private-class hooks are guarded: missing class or
// method simply means that extra never installs — it must never crash.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <ImageIO/ImageIO.h>
#import <math.h>

static NSString * const kCPPreferencesPath = @"/var/mobile/Library/Preferences/com.jiboteng.chargepet.plist";
static NSString * const kCPPreferencesNotification = @"com.jiboteng.chargepet/preferences.changed";

static NSString * const kCPPreferencesDomain = @"com.jiboteng.chargepet";

// 设置 App 写的是 cfprefsd 里的域，plist 文件不一定马上落盘；两边合并读，
// 以 cfprefsd 为准，文件当兜底。这样改完设置立刻生效，不会读不到值。
static NSDictionary *CPMergedPreferences(void) {
    NSMutableDictionary *merged = [NSMutableDictionary dictionary];
    NSDictionary *filePrefs = [NSDictionary dictionaryWithContentsOfFile:kCPPreferencesPath];
    if ([filePrefs isKindOfClass:[NSDictionary class]]) {
        [merged addEntriesFromDictionary:filePrefs];
    }
    CFPropertyListRef copied = CFPreferencesCopyMultiple(
        NULL,
        (__bridge CFStringRef)kCPPreferencesDomain,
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

static UIImage *gCPCustomImage = nil;
static NSTimeInterval gCPCustomImageModifiedTime = 0;

static NSString * const kCPCustomImagePaths[] = {
    @"/var/mobile/Library/IslandPika/custom.png",
    @"/var/mobile/Library/Preferences/IslandPika/custom.png",
};
static const int kCPCustomImagePathCount = 2;

static NSString *CPExistingCustomImagePath(NSTimeInterval *outModified) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (int i = 0; i < kCPCustomImagePathCount; i++) {
        NSDictionary *attributes = [fm attributesOfItemAtPath:kCPCustomImagePaths[i] error:nil];
        NSTimeInterval modified = [attributes[NSFileModificationDate] timeIntervalSince1970];
        if (modified > 0) {
            if (outModified) *outModified = modified;
            return kCPCustomImagePaths[i];
        }
    }
    if (outModified) *outModified = 0;
    return nil;
}

// 用 ImageIO 缩略图解码：用户塞多大的图，解码上限都只有 256px，
// 不会在 SpringBoard 里整图解码把内存撑爆进安全模式。
static UIImage *CPDecodeCustomImage(NSString *path) {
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

static void CPLoadCustomImageIfNeeded(BOOL force) {
    NSTimeInterval modified = 0;
    NSString *path = CPExistingCustomImagePath(&modified);
    if (!force && modified == gCPCustomImageModifiedTime) return;
    gCPCustomImageModifiedTime = modified;
    UIImage *image = nil;
    @try {
        image = CPDecodeCustomImage(path);
    } @catch (__unused NSException *exception) {
        image = nil;
    }
    gCPCustomImage = image;
}

static BOOL gCPEnabled = YES;
static BOOL gCPShowPercent = YES;
static CGFloat gCPSizeMultiplier = 1.0;

static void CPReloadPreferences(void) {
    NSDictionary *prefs = CPMergedPreferences();
    if (![prefs isKindOfClass:[NSDictionary class]]) {
        gCPEnabled = YES;
        gCPShowPercent = YES;
        gCPSizeMultiplier = 1.0;
        CPLoadCustomImageIfNeeded(YES);
        return;
    }
    NSNumber *enabled = prefs[@"enabled"];
    NSNumber *showPercent = prefs[@"showPercent"];
    NSNumber *size = prefs[@"sizeMultiplier"];
    gCPEnabled = enabled ? enabled.boolValue : YES;
    gCPShowPercent = showPercent ? showPercent.boolValue : YES;
    gCPSizeMultiplier = size ? MIN(MAX(size.doubleValue, 0.50), 2.00) : 1.0;
    CPLoadCustomImageIfNeeded(YES);
}

#pragma mark - Pet drawing (simplified, front-facing)

static UIColor *CPColor(CGFloat r, CGFloat g, CGFloat b, CGFloat a) {
    return [UIColor colorWithRed:r green:g blue:b alpha:a];
}

static void CPFillEllipse(CGContextRef ctx, CGRect rect, UIColor *fill) {
    CGContextSetFillColorWithColor(ctx, fill.CGColor);
    CGContextFillEllipseInRect(ctx, rect);
}

static void CPFillPolygon(CGContextRef ctx, const CGPoint *points,
                          NSUInteger count, UIColor *fill) {
    if (count < 3) return;
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, points[0].x, points[0].y);
    for (NSUInteger i = 1; i < count; i++) {
        CGContextAddLineToPoint(ctx, points[i].x, points[i].y);
    }
    CGContextClosePath(ctx);
    CGContextSetFillColorWithColor(ctx, fill.CGColor);
    CGContextFillPath(ctx);
}

// Draws one ear: a rotated capsule, yellow with a black tip.
static void CPDrawEar(CGContextRef ctx, CGPoint base, CGFloat length,
                      CGFloat width, CGFloat angle) {
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, base.x, base.y);
    CGContextRotateCTM(ctx, angle);
    CGRect ear = CGRectMake(-width / 2.0, -length, width, length);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:ear
                                                    cornerRadius:width / 2.0];
    [CPColor(1.0, 0.84, 0.10, 1.0) setFill];
    [path fill];
    CGContextAddPath(ctx, path.CGPath);
    CGContextClip(ctx);
    CGContextSetFillColorWithColor(ctx, CPColor(0.10, 0.08, 0.08, 1.0).CGColor);
    CGContextFillRect(ctx, CGRectMake(-width / 2.0, -length, width, length * 0.38));
    CGContextRestoreGState(ctx);
}

@interface CPPetView : UIView
@property (nonatomic, strong) UIImage *customImage;
@property (nonatomic, assign) BOOL happy;
@end

@implementation CPPetView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.userInteractionEnabled = NO;
        self.contentMode = UIViewContentModeRedraw;
    }
    return self;
}

- (void)setCustomImage:(UIImage *)customImage {
    if (_customImage == customImage) return;
    _customImage = customImage;
    [self setNeedsDisplay];
}

- (void)setHappy:(BOOL)happy {
    if (_happy == happy) return;
    _happy = happy;
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    CGFloat w = CGRectGetWidth(rect);
    CGFloat h = CGRectGetHeight(rect);
    if (w <= 0 || h <= 0) return;

    if (self.customImage) {
        CGSize imageSize = self.customImage.size;
        if (imageSize.width > 0 && imageSize.height > 0) {
            CGFloat scale = MIN(w / imageSize.width, h / imageSize.height);
            CGSize drawSize = CGSizeMake(imageSize.width * scale,
                                         imageSize.height * scale);
            CGRect drawRect = CGRectMake((w - drawSize.width) / 2.0,
                                         h - drawSize.height,
                                         drawSize.width, drawSize.height);
            [self.customImage drawInRect:drawRect];
            return;
        }
    }

    // Work in a 100x100 design space, scaled to fit, anchored to the bottom.
    CGFloat s = MIN(w, h) / 100.0;
    CGContextTranslateCTM(ctx, (w - 100.0 * s) / 2.0, h - 100.0 * s);
    CGContextScaleCTM(ctx, s, s);

    UIColor *yellow = CPColor(1.0, 0.84, 0.10, 1.0);
    UIColor *yellowDark = CPColor(0.93, 0.68, 0.05, 1.0);
    UIColor *brown = CPColor(0.45, 0.26, 0.05, 1.0);
    UIColor *black = CPColor(0.10, 0.08, 0.08, 1.0);
    UIColor *red = CPColor(0.92, 0.16, 0.14, 1.0);

    // Soft ground shadow.
    CPFillEllipse(ctx, CGRectMake(22, 90, 56, 8), CPColor(0, 0, 0, 0.16));

    // Lightning tail, peeking out on the right.
    const CGPoint tail[] = {{66, 78}, {88, 62}, {79, 60}, {95, 40},
                            {72, 56}, {80, 58}, {60, 70}};
    CPFillPolygon(ctx, tail, 7, yellowDark);
    const CGPoint tailBase[] = {{66, 78}, {76, 70}, {60, 70}};
    CPFillPolygon(ctx, tailBase, 3, brown);

    // Ears (behind the head).
    CPDrawEar(ctx, CGPointMake(34, 34), 34, 11, -0.62);
    CPDrawEar(ctx, CGPointMake(66, 34), 34, 11, 0.62);

    // Feet.
    CPFillEllipse(ctx, CGRectMake(28, 86, 20, 9), yellowDark);
    CPFillEllipse(ctx, CGRectMake(52, 86, 20, 9), yellowDark);

    // Body + head (one chubby blob, head wider).
    CPFillEllipse(ctx, CGRectMake(28, 58, 44, 34), yellow);
    CPFillEllipse(ctx, CGRectMake(20, 22, 60, 52), yellow);
    // Belly highlight.
    CPFillEllipse(ctx, CGRectMake(38, 64, 24, 22), CPColor(1.0, 0.93, 0.55, 0.85));
    // Head highlight.
    CPFillEllipse(ctx, CGRectMake(30, 27, 20, 12), CPColor(1.0, 1.0, 1.0, 0.35));

    // Arms.
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 27, 66);
    CGContextRotateCTM(ctx, 0.7);
    CPFillEllipse(ctx, CGRectMake(-4, -11, 8, 22), yellowDark);
    CGContextRestoreGState(ctx);
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 73, 66);
    CGContextRotateCTM(ctx, -0.7);
    CPFillEllipse(ctx, CGRectMake(-4, -11, 8, 22), yellowDark);
    CGContextRestoreGState(ctx);

    // Red cheeks (bigger when full/happy).
    CGFloat cheek = self.happy ? 9.0 : 7.5;
    CPFillEllipse(ctx, CGRectMake(23, 52, cheek * 2, cheek * 2), red);
    CPFillEllipse(ctx, CGRectMake(77 - cheek * 2, 52, cheek * 2, cheek * 2), red);

    // Eyes.
    if (self.happy) {
        // ^ ^ happy arcs.
        CGContextSetStrokeColorWithColor(ctx, black.CGColor);
        CGContextSetLineWidth(ctx, 2.6);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextBeginPath(ctx);
        CGContextAddArc(ctx, 38, 47, 4.5, M_PI * 1.08, M_PI * 1.92, NO);
        CGContextStrokePath(ctx);
        CGContextBeginPath(ctx);
        CGContextAddArc(ctx, 62, 47, 4.5, M_PI * 1.08, M_PI * 1.92, NO);
        CGContextStrokePath(ctx);
    } else {
        CPFillEllipse(ctx, CGRectMake(34.5, 42, 7, 9), black);
        CPFillEllipse(ctx, CGRectMake(58.5, 42, 7, 9), black);
        CPFillEllipse(ctx, CGRectMake(36, 43.5, 2.6, 3.2),
                      CPColor(1, 1, 1, 0.95));
        CPFillEllipse(ctx, CGRectMake(60, 43.5, 2.6, 3.2),
                      CPColor(1, 1, 1, 0.95));
    }

    // Nose + mouth.
    CPFillEllipse(ctx, CGRectMake(48.6, 52, 2.8, 1.8), black);
    CGContextSetStrokeColorWithColor(ctx, black.CGColor);
    CGContextSetLineWidth(ctx, 1.8);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    if (self.happy) {
        // Open smile.
        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, 43, 57);
        CGContextAddQuadCurveToPoint(ctx, 50, 66, 57, 57);
        CGContextClosePath(ctx);
        CGContextSetFillColorWithColor(ctx, CPColor(0.55, 0.16, 0.12, 1.0).CGColor);
        CGContextFillPath(ctx);
        CPFillEllipse(ctx, CGRectMake(46, 60.5, 8, 3.6),
                      CPColor(0.95, 0.45, 0.45, 1.0));
    } else {
        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, 50, 55.5);
        CGContextAddQuadCurveToPoint(ctx, 46, 59, 43, 57.5);
        CGContextMoveToPoint(ctx, 50, 55.5);
        CGContextAddQuadCurveToPoint(ctx, 54, 59, 57, 57.5);
        CGContextStrokePath(ctx);
    }
}

@end

#pragma mark - Bubble label

@interface CPBubbleLabel : UILabel
@end

@implementation CPBubbleLabel

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = CPColor(0.08, 0.08, 0.12, 0.82);
        self.textColor = [UIColor whiteColor];
        self.font = [UIFont boldSystemFontOfSize:15.0];
        self.textAlignment = NSTextAlignmentCenter;
        self.userInteractionEnabled = NO;
        self.layer.cornerRadius = 14.0;
        self.layer.masksToBounds = YES;
        self.layer.borderWidth = 1.0;
        self.layer.borderColor = CPColor(1, 1, 1, 0.25).CGColor;
    }
    return self;
}

- (CGSize)intrinsicContentSize {
    CGSize size = [super intrinsicContentSize];
    return CGSizeMake(size.width + 22.0, size.height + 10.0);
}

- (void)drawTextInRect:(CGRect)rect {
    [super drawTextInRect:CGRectInset(rect, 11.0, 5.0)];
}

@end

#pragma mark - Passthrough window

@interface CPPassthroughWindow : UIWindow
@end

@implementation CPPassthroughWindow

// Touches pass everywhere: the pet is decoration, never interactive.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    return nil;
}

@end

#pragma mark - Manager

typedef NS_ENUM(NSInteger, CPVisibility) {
    CPVisibilityHidden = 0,
    CPVisibilityEntering,
    CPVisibilityShown,
    CPVisibilityLeaving,
};

@interface CPManager : NSObject
@property (nonatomic, strong) CPPassthroughWindow *window;
@property (nonatomic, strong) UIView *container;
@property (nonatomic, strong) CPPetView *petView;
@property (nonatomic, strong) CPBubbleLabel *bubble;
@property (nonatomic, strong) NSTimer *bubbleTimer;
@property (nonatomic, assign) CPVisibility visibility;
@property (nonatomic, assign) BOOL emojiFlashing;
@property (nonatomic, assign) BOOL flashUsesBolt;
@property (nonatomic, assign) CGRect lastBounds;
+ (instancetype)sharedManager;
- (void)start;
- (void)preferencesChanged;
- (void)evaluateBatteryAnimated:(BOOL)animated;
- (void)lockScreenAppeared;
@end

@implementation CPManager

+ (instancetype)sharedManager {
    static CPManager *manager;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        manager = [[CPManager alloc] init];
    });
    return manager;
}

- (void)start {
    CPReloadPreferences();
    [UIDevice currentDevice].batteryMonitoringEnabled = YES;

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self
               selector:@selector(batteryStateChanged:)
                   name:UIDeviceBatteryStateDidChangeNotification
                 object:nil];
    [center addObserver:self
               selector:@selector(batteryLevelChanged:)
                   name:UIDeviceBatteryLevelDidChangeNotification
                 object:nil];

    // Battery state can read Unknown/-1 for a moment after SpringBoard
    // starts (or right after enabling monitoring), so re-check a few times.
    for (NSNumber *delay in @[@0.5, @2.0, @5.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self evaluateBatteryAnimated:YES];
        });
    }
    [self evaluateBatteryAnimated:YES];
}

- (void)preferencesChanged {
    CPReloadPreferences();
    self.petView.customImage = gCPCustomImage;
    if (self.visibility == CPVisibilityShown ||
        self.visibility == CPVisibilityEntering) {
        [self layoutContainerKeepingBottomAnchor];
    }
    [self evaluateBatteryAnimated:YES];
}

#pragma mark Battery

- (BOOL)isChargingOrFull {
    UIDeviceBatteryState state = [UIDevice currentDevice].batteryState;
    return state == UIDeviceBatteryStateCharging ||
           state == UIDeviceBatteryStateFull;
}

- (BOOL)isFull {
    UIDevice *device = [UIDevice currentDevice];
    if (device.batteryState == UIDeviceBatteryStateFull) return YES;
    return device.batteryState == UIDeviceBatteryStateCharging &&
           device.batteryLevel >= 0.999f;
}

- (void)batteryStateChanged:(NSNotification *)note {
    [self evaluateBatteryAnimated:YES];
}

- (void)batteryLevelChanged:(NSNotification *)note {
    if (self.visibility == CPVisibilityShown ||
        self.visibility == CPVisibilityEntering) {
        [self refreshBubble];
    } else {
        [self evaluateBatteryAnimated:YES];
    }
}

- (void)evaluateBatteryAnimated:(BOOL)animated {
    @try {
        if (!gCPEnabled) {
            [self hideAnimated:animated];
            return;
        }
        UIDeviceBatteryState state = [UIDevice currentDevice].batteryState;
        if (state == UIDeviceBatteryStateCharging ||
            state == UIDeviceBatteryStateFull) {
            [self showAnimated:animated];
            [self refreshBubble];
        } else if (state == UIDeviceBatteryStateUnplugged) {
            [self hideAnimated:animated];
        }
        // Unknown: leave things as they are; a later notification or the
        // startup re-checks will settle it.
    } @catch (__unused NSException *exception) {
        // Never take SpringBoard down over a battery read.
    }
}

- (void)lockScreenAppeared {
    // Cover sheet came up: if we should be visible, make sure the window
    // is actually on screen (it can get buried across lock/unlock cycles).
    if (!gCPEnabled || ![self isChargingOrFull]) return;
    if (self.visibility == CPVisibilityHidden ||
        self.visibility == CPVisibilityLeaving) {
        [self showAnimated:YES];
    } else if (self.window) {
        self.window.hidden = NO;
        [self layoutContainerKeepingBottomAnchor];
    }
    [self refreshBubble];
}

#pragma mark Window / layout

- (CPPassthroughWindow *)ensureWindow {
    if (self.window) return self.window;

    CGRect bounds = [UIScreen mainScreen].bounds;
    CPPassthroughWindow *window = nil;
    if (@available(iOS 13.0, *)) {
        UIWindowScene *scene = nil;
        for (UIScene *candidate in [UIApplication sharedApplication].connectedScenes) {
            if ([candidate isKindOfClass:[UIWindowScene class]]) {
                scene = (UIWindowScene *)candidate;
                break;
            }
        }
        if (scene) {
            window = [[CPPassthroughWindow alloc] initWithWindowScene:scene];
            window.frame = bounds;
        }
    }
    if (!window) {
        window = [[CPPassthroughWindow alloc] initWithFrame:bounds];
    }

    UIViewController *rootViewController = [[UIViewController alloc] init];
    rootViewController.view.backgroundColor = [UIColor clearColor];
    rootViewController.view.userInteractionEnabled = NO;
    window.rootViewController = rootViewController;
    window.backgroundColor = [UIColor clearColor];
    window.userInteractionEnabled = NO;
    // Above the cover sheet / lock screen so the pet shows while locked,
    // but the window is fully passthrough so nothing is ever blocked.
    window.windowLevel = UIWindowLevelAlert + 100.0;
    window.hidden = YES;

    self.container = [[UIView alloc] initWithFrame:CGRectZero];
    self.container.backgroundColor = [UIColor clearColor];
    self.container.userInteractionEnabled = NO;
    self.petView = [[CPPetView alloc] initWithFrame:CGRectZero];
    self.petView.customImage = gCPCustomImage;
    self.bubble = [[CPBubbleLabel alloc] initWithFrame:CGRectZero];
    [self.container addSubview:self.petView];
    [self.container addSubview:self.bubble];
    [rootViewController.view addSubview:self.container];

    self.window = window;
    self.lastBounds = bounds;
    return window;
}

- (CGFloat)petSide {
    return 96.0 * gCPSizeMultiplier;
}

// Sizes the container (bubble on top, pet below) and places its center at
// the resting spot: bottom-center, above the home indicator.
- (void)layoutContainerKeepingBottomAnchor {
    CPPassthroughWindow *window = [self ensureWindow];
    CGRect bounds = window.bounds;
    if (CGRectIsEmpty(bounds)) bounds = [UIScreen mainScreen].bounds;
    self.lastBounds = bounds;

    CGFloat petSide = [self petSide];
    CGSize bubbleSize = self.bubble.hidden
        ? CGSizeZero
        : [self.bubble intrinsicContentSize];
    CGFloat bubbleGap = self.bubble.hidden ? 0 : 6.0;
    CGFloat containerWidth = MAX(petSide, bubbleSize.width);
    CGFloat containerHeight = bubbleSize.height + bubbleGap + petSide;

    self.bubble.frame = CGRectMake((containerWidth - bubbleSize.width) / 2.0,
                                   0, bubbleSize.width, bubbleSize.height);
    self.petView.frame = CGRectMake((containerWidth - petSide) / 2.0,
                                    bubbleSize.height + bubbleGap,
                                    petSide, petSide);
    self.container.bounds = CGRectMake(0, 0, containerWidth, containerHeight);

    CGFloat safeBottom = 0;
    if (@available(iOS 11.0, *)) {
        safeBottom = window.safeAreaInsets.bottom;
    }
    CGFloat restingCenterY = CGRectGetHeight(bounds) - safeBottom - 14.0
                             - containerHeight / 2.0;
    self.container.center = CGPointMake(CGRectGetWidth(bounds) / 2.0,
                                        restingCenterY);
}

#pragma mark Show / hide

- (void)startBobbing {
    [self.petView.layer removeAnimationForKey:@"cp.bob"];
    CABasicAnimation *bob = [CABasicAnimation animationWithKeyPath:@"transform.translation.y"];
    bob.fromValue = @(-4.0);
    bob.toValue = @(4.0);
    bob.duration = 1.1;
    bob.autoreverses = YES;
    bob.repeatCount = HUGE_VALF;
    bob.timingFunction = [CAMediaTimingFunction
        functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [self.petView.layer addAnimation:bob forKey:@"cp.bob"];

    [self.petView.layer removeAnimationForKey:@"cp.sway"];
    CABasicAnimation *sway = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
    sway.fromValue = @(-0.045);
    sway.toValue = @(0.045);
    sway.duration = 1.6;
    sway.autoreverses = YES;
    sway.repeatCount = HUGE_VALF;
    sway.timingFunction = [CAMediaTimingFunction
        functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [self.petView.layer addAnimation:sway forKey:@"cp.sway"];
}

- (void)stopBobbing {
    [self.petView.layer removeAnimationForKey:@"cp.bob"];
    [self.petView.layer removeAnimationForKey:@"cp.sway"];
}

- (void)showAnimated:(BOOL)animated {
    if (self.visibility == CPVisibilityShown ||
        self.visibility == CPVisibilityEntering) {
        return;
    }
    CPPassthroughWindow *window = [self ensureWindow];
    self.petView.customImage = gCPCustomImage;
    [self refreshBubbleTextOnly];
    [self layoutContainerKeepingBottomAnchor];

    CGPoint restingCenter = self.container.center;
    CGFloat belowY = CGRectGetHeight(window.bounds)
                     + CGRectGetHeight(self.container.bounds) / 2.0 + 8.0;
    self.container.transform = CGAffineTransformIdentity;
    self.container.alpha = 1.0;
    window.hidden = NO;
    [self startBobbing];
    [self startBubbleTimer];

    if (!animated) {
        self.container.center = restingCenter;
        self.visibility = CPVisibilityShown;
        return;
    }

    self.visibility = CPVisibilityEntering;
    self.container.center = CGPointMake(restingCenter.x, belowY);
    [UIView animateWithDuration:0.75
                          delay:0
         usingSpringWithDamping:0.72
          initialSpringVelocity:0.6
                        options:UIViewAnimationOptionCurveEaseOut |
                                UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self.container.center = restingCenter;
    } completion:^(BOOL finished) {
        if (self.visibility == CPVisibilityEntering) {
            self.visibility = CPVisibilityShown;
        }
    }];
}

- (void)hideAnimated:(BOOL)animated {
    if (self.visibility == CPVisibilityHidden ||
        self.visibility == CPVisibilityLeaving) {
        return;
    }
    [self stopBubbleTimer];
    self.emojiFlashing = NO;

    if (!animated || !self.window) {
        self.visibility = CPVisibilityHidden;
        [self stopBobbing];
        self.window.hidden = YES;
        return;
    }

    self.visibility = CPVisibilityLeaving;
    CGFloat belowY = CGRectGetHeight(self.window.bounds)
                     + CGRectGetHeight(self.container.bounds) / 2.0 + 8.0;
    // Swim away: sink below the bottom edge with a little wiggle.
    [UIView animateKeyframesWithDuration:0.65
                                   delay:0
                                 options:UIViewKeyframeAnimationOptionCalculationModeLinear
                              animations:^{
        [UIView addKeyframeWithRelativeStartTime:0
                                relativeDuration:1.0
                                      animations:^{
            self.container.center = CGPointMake(self.container.center.x, belowY);
        }];
        [UIView addKeyframeWithRelativeStartTime:0
                                relativeDuration:0.33
                                      animations:^{
            self.container.transform = CGAffineTransformMakeRotation(-0.14);
        }];
        [UIView addKeyframeWithRelativeStartTime:0.33
                                relativeDuration:0.34
                                      animations:^{
            self.container.transform = CGAffineTransformMakeRotation(0.14);
        }];
        [UIView addKeyframeWithRelativeStartTime:0.67
                                relativeDuration:0.33
                                      animations:^{
            self.container.transform = CGAffineTransformIdentity;
        }];
    } completion:^(BOOL finished) {
        if (self.visibility == CPVisibilityLeaving) {
            self.visibility = CPVisibilityHidden;
            [self stopBobbing];
            self.window.hidden = YES;
            self.container.transform = CGAffineTransformIdentity;
        }
    }];
}

#pragma mark Bubble

- (void)refreshBubble {
    [self refreshBubbleTextOnly];
    if (self.visibility == CPVisibilityShown ||
        self.visibility == CPVisibilityEntering) {
        [self layoutContainerKeepingBottomAnchor];
    }
}

- (void)refreshBubbleTextOnly {
    BOOL full = [self isFull];
    self.petView.happy = full;

    if (self.emojiFlashing) return; // flash timer restores the text

    if (full) {
        self.bubble.text = @"充满啦 🎉";
        self.bubble.hidden = NO;
    } else if (gCPShowPercent) {
        float level = [UIDevice currentDevice].batteryLevel;
        if (level >= 0) {
            self.bubble.text = [NSString stringWithFormat:@"⚡ %d%%",
                                (int)lroundf(level * 100.0f)];
        } else {
            self.bubble.text = @"⚡ …";
        }
        self.bubble.hidden = NO;
    } else {
        self.bubble.hidden = YES;
    }
}

- (void)startBubbleTimer {
    if (self.bubbleTimer) return;
    self.bubbleTimer = [NSTimer scheduledTimerWithTimeInterval:6.0
                                                          target:self
                                                        selector:@selector(bubbleTimerFired:)
                                                        userInfo:nil
                                                         repeats:YES];
}

- (void)stopBubbleTimer {
    [self.bubbleTimer invalidate];
    self.bubbleTimer = nil;
}

- (void)bubbleTimerFired:(NSTimer *)timer {
    // Cheap orientation/resize check while visible.
    if (self.window && !CGRectEqualToRect(self.window.bounds, self.lastBounds)) {
        [self layoutContainerKeepingBottomAnchor];
    }
    CPLoadCustomImageIfNeeded(NO);
    if (self.petView.customImage != gCPCustomImage) {
        self.petView.customImage = gCPCustomImage;
    }

    if (self.visibility != CPVisibilityShown || self.emojiFlashing) return;
    if ([self isFull]) return; // keep "充满啦" steady

    self.flashUsesBolt = !self.flashUsesBolt;
    self.emojiFlashing = YES;
    self.bubble.text = self.flashUsesBolt ? @"⚡⚡" : @"💧";
    self.bubble.hidden = NO;
    [self layoutContainerKeepingBottomAnchor];

    // Little bubble pop.
    self.bubble.transform = CGAffineTransformMakeScale(0.7, 0.7);
    [UIView animateWithDuration:0.35
                          delay:0
         usingSpringWithDamping:0.55
          initialSpringVelocity:0.8
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
        self.bubble.transform = CGAffineTransformIdentity;
    } completion:nil];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(1.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        self.emojiFlashing = NO;
        [self refreshBubble];
    });
}

@end

#pragma mark - Preferences notification

static void CPPreferencesChanged(CFNotificationCenterRef center,
                                 void *observer,
                                 CFStringRef name,
                                 const void *object,
                                 CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[CPManager sharedManager] preferencesChanged];
    });
}

#pragma mark - Optional guarded lock-screen hook

// Re-assert visibility when the cover sheet (lock screen) appears, so the
// pet is there on wake while charging. Fully guarded: if the private class
// or method is absent on this iOS build, nothing installs and the battery
// notifications alone drive show/hide.
typedef void (*CPViewWillAppearIMP)(id, SEL, BOOL);
static CPViewWillAppearIMP gCPOriginalCoverSheetWillAppear = NULL;
static BOOL gCPCoverSheetHookInstalled = NO;

static void CPCoverSheetViewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (gCPOriginalCoverSheetWillAppear) {
        gCPOriginalCoverSheetWillAppear(self, _cmd, animated);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [[CPManager sharedManager] lockScreenAppeared];
    });
}

static void CPInstallCoverSheetHook(void) {
    if (gCPCoverSheetHookInstalled) return;
    @try {
        Class cls = NSClassFromString(@"CSCoverSheetViewController");
        if (!cls) cls = NSClassFromString(@"SBLockScreenViewController");
        if (!cls) return;
        SEL selector = @selector(viewWillAppear:);
        if (![cls instancesRespondToSelector:selector]) return;
        Method method = class_getInstanceMethod(cls, selector);
        if (!method) return;

        gCPOriginalCoverSheetWillAppear =
            (CPViewWillAppearIMP)method_getImplementation(method);
        const char *types = method_getTypeEncoding(method);
        // If inherited, add an override on this class only — never touch
        // UIViewController's own implementation.
        if (!class_addMethod(cls, selector,
                             (IMP)CPCoverSheetViewWillAppear, types)) {
            method_setImplementation(method, (IMP)CPCoverSheetViewWillAppear);
        }
        gCPCoverSheetHookInstalled = YES;
    } @catch (__unused NSException *exception) {
        gCPOriginalCoverSheetWillAppear = NULL;
    }
}

%ctor {
    @autoreleasepool {
        NSString *bundleID = [NSBundle mainBundle].bundleIdentifier;
        if (![bundleID isEqualToString:@"com.apple.springboard"]) return;

        CPReloadPreferences();
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        CPPreferencesChanged,
                                        (__bridge CFStringRef)kCPPreferencesNotification,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);

        dispatch_async(dispatch_get_main_queue(), ^{
            CPInstallCoverSheetHook();
            [[CPManager sharedManager] start];

            // Private classes can appear a little after SpringBoard starts.
            for (NSNumber *delay in @[@0.5, @1.5, @3.0, @6.0]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    CPInstallCoverSheetHook();
                });
            }
        });
    }
}
