#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <ImageIO/ImageIO.h>
#import <math.h>
#import <stdlib.h>

// DesktopPet — a pet that wanders around the home screen.
// SpringBoard only (see DesktopPet.plist filter + the bundle check in %ctor).
// Everything private is looked up by name, checked with respondsToSelector:,
// and wrapped in @try/@catch so a changed SpringBoard internal can at worst
// make the pet stay visible, never crash SpringBoard.

static NSString * const kDPPreferencesPath = @"/var/mobile/Library/Preferences/com.jiboteng.desktoppet.plist";
static NSString * const kDPPreferencesNotification = @"com.jiboteng.desktoppet/preferences.changed";

static NSString * const kDPPreferencesDomain = @"com.jiboteng.desktoppet";

// 设置 App 写的是 cfprefsd 里的域，plist 文件不一定马上落盘；两边合并读，
// 以 cfprefsd 为准，文件当兜底。这样改完设置立刻生效，不会读不到值。
static NSDictionary *DPMergedPreferences(void) {
    NSMutableDictionary *merged = [NSMutableDictionary dictionary];
    NSDictionary *filePrefs = [NSDictionary dictionaryWithContentsOfFile:kDPPreferencesPath];
    if ([filePrefs isKindOfClass:[NSDictionary class]]) {
        [merged addEntriesFromDictionary:filePrefs];
    }
    CFPropertyListRef copied = CFPreferencesCopyMultiple(
        NULL,
        (__bridge CFStringRef)kDPPreferencesDomain,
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

// Shared with IslandPika: if the user picked a custom pet image there, reuse it.
static UIImage *gDPCustomImage = nil;
static NSTimeInterval gDPCustomImageModifiedTime = -1;

static NSString * const kDPCustomImagePaths[] = {
    @"/var/mobile/Library/IslandPika/custom.png",
    @"/var/mobile/Library/Preferences/IslandPika/custom.png",
};
static const int kDPCustomImagePathCount = 2;

static NSString *DPExistingCustomImagePath(NSTimeInterval *outModified) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (int i = 0; i < kDPCustomImagePathCount; i++) {
        NSDictionary *attributes = [fm attributesOfItemAtPath:kDPCustomImagePaths[i] error:nil];
        NSTimeInterval modified = [attributes[NSFileModificationDate] timeIntervalSince1970];
        if (modified > 0) {
            if (outModified) *outModified = modified;
            return kDPCustomImagePaths[i];
        }
    }
    if (outModified) *outModified = 0;
    return nil;
}

// 用 ImageIO 缩略图解码：用户塞多大的图，解码上限都只有 256px，
// 不会在 SpringBoard 里整图解码把内存撑爆进安全模式。
static UIImage *DPDecodeCustomImage(NSString *path) {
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

static void DPLoadCustomImageIfNeeded(BOOL force) {
    NSTimeInterval modified = 0;
    NSString *path = DPExistingCustomImagePath(&modified);
    if (!force && modified == gDPCustomImageModifiedTime) return;
    gDPCustomImageModifiedTime = modified;
    UIImage *image = nil;
    @try {
        image = DPDecodeCustomImage(path);
    } @catch (__unused NSException *exception) {
        image = nil;
    }
    gDPCustomImage = image;
}

static BOOL gDPEnabled = YES;
static BOOL gDPTapInteraction = YES;
static CGFloat gDPSizeMultiplier = 1.0;
static CGFloat gDPSpeedMultiplier = 1.0;

static void DPReloadPreferences(void) {
    NSDictionary *prefs = DPMergedPreferences();
    if (![prefs isKindOfClass:[NSDictionary class]]) {
        gDPEnabled = YES;
        gDPTapInteraction = YES;
        gDPSizeMultiplier = 1.0;
        gDPSpeedMultiplier = 1.0;
        DPLoadCustomImageIfNeeded(YES);
        return;
    }
    NSNumber *enabled = prefs[@"enabled"];
    NSNumber *tap = prefs[@"tapInteraction"];
    NSNumber *size = prefs[@"sizeMultiplier"];
    NSNumber *speed = prefs[@"speedMultiplier"];
    gDPEnabled = enabled ? enabled.boolValue : YES;
    gDPTapInteraction = tap ? tap.boolValue : YES;
    gDPSizeMultiplier = size ? MIN(MAX(size.doubleValue, 0.5), 2.0) : 1.0;
    gDPSpeedMultiplier = speed ? MIN(MAX(speed.doubleValue, 0.4), 2.5) : 1.0;
    DPLoadCustomImageIfNeeded(YES);
}

@class DPManager;
static void DPPreferencesChanged(CFNotificationCenterRef center,
                                 void *observer,
                                 CFStringRef name,
                                 const void *object,
                                 CFDictionaryRef userInfo);

#pragma mark - Pet drawing (adapted from IslandPika's drawn fallback pet)

static UIColor *DPColor(CGFloat r, CGFloat g, CGFloat b, CGFloat a) {
    return [UIColor colorWithRed:r green:g blue:b alpha:a];
}

static void DPDrawGradientEllipse(CGContextRef ctx, CGRect rect,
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
    CGContextSetStrokeColorWithColor(ctx, DPColor(0.72, 0.42, 0.03, 0.28).CGColor);
    CGContextSetLineWidth(ctx, 0.7);
    CGContextStrokeEllipseInRect(ctx, CGRectInset(rect, 0.35, 0.35));
    CGContextRestoreGState(ctx);
}

static void DPDrawCapsule(CGContextRef ctx, CGPoint center, CGFloat length,
                          CGFloat width, CGFloat angle, UIColor *fill) {
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, center.x, center.y);
    CGContextRotateCTM(ctx, angle);
    CGRect rect = CGRectMake(-length / 2.0, -width / 2.0, length, width);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect
                                                    cornerRadius:width / 2.0];
    [fill setFill];
    [path fill];
    [DPColor(0.45, 0.25, 0.02, 0.20) setStroke];
    path.lineWidth = 0.6;
    [path stroke];
    CGContextRestoreGState(ctx);
}

static void DPDrawPolygon(CGContextRef ctx, const CGPoint *points, NSUInteger count,
                          UIColor *fill, UIColor *stroke) {
    if (count < 3) return;
    for (int pass = 0; pass < 2; pass++) {
        CGContextSaveGState(ctx);
        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, points[0].x, points[0].y);
        for (NSUInteger i = 1; i < count; i++) {
            CGContextAddLineToPoint(ctx, points[i].x, points[i].y);
        }
        CGContextClosePath(ctx);
        if (pass == 0) {
            CGContextSetFillColorWithColor(ctx, fill.CGColor);
            CGContextFillPath(ctx);
        } else {
            CGContextSetStrokeColorWithColor(ctx, stroke.CGColor);
            CGContextSetLineWidth(ctx, 0.7);
            CGContextStrokePath(ctx);
        }
        CGContextRestoreGState(ctx);
    }
}

// The pet faces +x in local coordinates; the manager flips it horizontally
// with the view transform when it walks left.
@interface DPPetView : UIView
@property (nonatomic, assign) BOOL legPhase;
@property (nonatomic, strong) UIImage *customImage;
@end

@implementation DPPetView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.userInteractionEnabled = YES;
        self.contentMode = UIViewContentModeRedraw;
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
            CGFloat bob = self.legPhase ? -1.2 : 1.2;
            CGContextTranslateCTM(ctx, 0, bob);
            CGContextSaveGState(ctx);
            CGContextSetFillColorWithColor(ctx, DPColor(0, 0, 0, 0.22).CGColor);
            CGContextFillEllipseInRect(ctx, CGRectMake(-18, 20, 36, 6));
            CGContextRestoreGState(ctx);
            CGFloat scale = MIN(62.0 / imageSize.width, 52.0 / imageSize.height);
            CGSize drawSize = CGSizeMake(imageSize.width * scale,
                                         imageSize.height * scale);
            CGRect drawRect = CGRectMake(-drawSize.width / 2.0,
                                         -drawSize.height / 2.0,
                                         drawSize.width, drawSize.height);
            CGContextSaveGState(ctx);
            CGContextSetShadowWithColor(ctx, CGSizeMake(0, 1.5), 3.0,
                                        DPColor(0, 0, 0, 0.28).CGColor);
            [self.customImage drawInRect:drawRect];
            CGContextRestoreGState(ctx);
            return;
        }
    }

    UIColor *lightYellow = DPColor(1.00, 0.96, 0.58, 1.0);
    UIColor *yellow = DPColor(1.00, 0.82, 0.12, 1.0);
    UIColor *darkYellow = DPColor(0.92, 0.62, 0.04, 1.0);
    UIColor *farYellow = DPColor(0.88, 0.60, 0.05, 1.0);
    UIColor *brown = DPColor(0.48, 0.27, 0.08, 1.0);
    UIColor *black = DPColor(0.05, 0.04, 0.03, 1.0);
    UIColor *red = DPColor(0.94, 0.12, 0.10, 1.0);

    CGFloat swing = self.legPhase ? 0.48 : -0.48;
    CGFloat bob = self.legPhase ? -1.0 : 1.0;
    CGContextTranslateCTM(ctx, 0, bob);

    CGContextSaveGState(ctx);
    CGContextSetFillColorWithColor(ctx, DPColor(0, 0, 0, 0.22).CGColor);
    CGContextFillEllipseInRect(ctx, CGRectMake(-19, 17, 38, 6.5));
    CGContextRestoreGState(ctx);

    CGPoint tail[] = {
        CGPointMake(-12, 1), CGPointMake(-24, -3), CGPointMake(-19, 3),
        CGPointMake(-30, 0), CGPointMake(-23, 11), CGPointMake(-18, 6),
        CGPointMake(-11, 9)
    };
    DPDrawPolygon(ctx, tail, 7, yellow, DPColor(0.55, 0.32, 0.02, 0.35));
    CGPoint tailBase[] = {
        CGPointMake(-14, 3), CGPointMake(-18, 6),
        CGPointMake(-13, 10), CGPointMake(-10, 7)
    };
    DPDrawPolygon(ctx, tailBase, 4, brown, DPColor(0.30, 0.16, 0.03, 0.35));

    DPDrawCapsule(ctx, CGPointMake(5, -12), 24, 6.0, 0.62, farYellow);
    DPDrawCapsule(ctx, CGPointMake(-2, -16.5), 9, 6.0, 0.62, black);
    DPDrawCapsule(ctx, CGPointMake(10, 10), 13, 5.0, M_PI_2 - swing, farYellow);
    DPDrawCapsule(ctx, CGPointMake(-11, 10), 13, 5.0, M_PI_2 + swing, farYellow);

    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(1.5, 2.5), 3.0,
                                DPColor(0, 0, 0, 0.28).CGColor);
    DPDrawGradientEllipse(ctx, CGRectMake(-19, -9, 35, 21),
                          lightYellow, yellow, darkYellow);
    CGContextRestoreGState(ctx);

    DPDrawCapsule(ctx, CGPointMake(-10, -6), 10, 3.0, 0.82, brown);
    DPDrawCapsule(ctx, CGPointMake(-15, -2.5), 9, 3.0, 0.82, brown);

    DPDrawCapsule(ctx, CGPointMake(8, -11), 23, 6.4, 0.55, yellow);
    DPDrawCapsule(ctx, CGPointMake(0.5, -15.5), 9, 6.4, 0.55, black);

    DPDrawGradientEllipse(ctx, CGRectMake(3, -14, 23, 21),
                          lightYellow, yellow, darkYellow);
    DPDrawGradientEllipse(ctx, CGRectMake(15, -5, 13, 10),
                          DPColor(1.0, 0.98, 0.72, 1.0),
                          DPColor(1.0, 0.88, 0.28, 1.0), yellow);

    DPDrawGradientEllipse(ctx, CGRectMake(16, -1, 8.5, 8.5),
                          DPColor(1.0, 0.42, 0.34, 1.0), red,
                          DPColor(0.72, 0.05, 0.05, 1.0));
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

    DPDrawCapsule(ctx, CGPointMake(7, 5), 11, 4.2, M_PI_2 - swing * 0.55, yellow);
    DPDrawCapsule(ctx, CGPointMake(12, 11), 14, 5.4, M_PI_2 + swing, yellow);
    DPDrawCapsule(ctx, CGPointMake(-9, 11), 14, 5.4, M_PI_2 - swing, yellow);
}

@end

#pragma mark - Passthrough overlay window

// Touches pass through everywhere except on the pet itself, so the home
// screen underneath stays fully usable.
@interface DPPassthroughWindow : UIWindow
@property (nonatomic, weak) UIView *petView;
@property (nonatomic, assign) BOOL petInteractive;
@end

@implementation DPPassthroughWindow

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!self.petInteractive || !self.petView || self.petView.hidden) return nil;
    CGPoint inPet = [self.petView convertPoint:point fromView:self];
    // Slightly generous hit area so a small pet is still easy to grab.
    CGRect hitBounds = CGRectInset(self.petView.bounds, -10.0, -10.0);
    if (CGRectContainsPoint(hitBounds, inPet)) return self.petView;
    return nil;
}

@end

#pragma mark - Guarded private-state queries

typedef BOOL (*DPBoolIMP)(id, SEL);
typedef id (*DPIdIMP)(id, SEL);

static BOOL DPCallBool(id target, SEL selector, BOOL *outValue) {
    if (!target || !selector) return NO;
    @try {
        if (![target respondsToSelector:selector]) return NO;
        DPBoolIMP imp = (DPBoolIMP)[target methodForSelector:selector];
        if (!imp) return NO;
        if (outValue) *outValue = imp(target, selector);
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

static id DPCallId(id target, SEL selector) {
    if (!target || !selector) return nil;
    @try {
        if (![target respondsToSelector:selector]) return nil;
        DPIdIMP imp = (DPIdIMP)[target methodForSelector:selector];
        if (!imp) return nil;
        return imp(target, selector);
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

// YES only when we positively detect the lock screen. If the private class
// or selectors are missing we return NO (pet may show on the lock screen).
static BOOL DPIsLocked(void) {
    Class cls = NSClassFromString(@"SBLockScreenManager");
    if (!cls) return NO;
    id manager = DPCallId(cls, NSSelectorFromString(@"sharedInstance"));
    if (!manager) return NO;
    BOOL value = NO;
    if (DPCallBool(manager, NSSelectorFromString(@"isUILocked"), &value) && value) {
        return YES;
    }
    if (DPCallBool(manager, NSSelectorFromString(@"isLockScreenActive"), &value) && value) {
        return YES;
    }
    return NO;
}

// Bundle id of the frontmost app, or nil when SpringBoard itself is frontmost
// (home screen) or when detection is unavailable. Callers must treat nil as
// "probably home screen" — that is the honest limitation of this approach.
static NSString *DPFrontmostBundleID(void) {
    UIApplication *app = [UIApplication sharedApplication];
    id front = DPCallId(app, NSSelectorFromString(@"_accessibilityFrontMostApplication"));
    if (!front) front = DPCallId(app, NSSelectorFromString(@"frontmostApplication"));
    if (!front) return nil;
    id bundleID = DPCallId(front, NSSelectorFromString(@"bundleIdentifier"));
    if (![bundleID isKindOfClass:[NSString class]]) {
        bundleID = DPCallId(front, NSSelectorFromString(@"displayIdentifier"));
    }
    return [bundleID isKindOfClass:[NSString class]] ? bundleID : nil;
}

#pragma mark - Manager

typedef NS_ENUM(NSInteger, DPState) {
    DPStateWalking,
    DPStatePaused,    // sitting still for a bit
    DPStateJumpSpin,  // tap reaction
    DPStateDragging,
    DPStateFalling,   // dropped, bouncing
};

static CGFloat DPRandom(CGFloat min, CGFloat max) {
    if (max <= min) return min;
    return min + (max - min) * (arc4random_uniform(10001) / 10000.0);
}

@interface DPManager : NSObject
@property (nonatomic, strong) DPPassthroughWindow *window;
@property (nonatomic, strong) DPPetView *petView;
@property (nonatomic, strong) UILabel *bubbleLabel;
@property (nonatomic, strong) CADisplayLink *displayLink;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, assign) CFTimeInterval lastTimestamp;
@property (nonatomic, assign) NSTimeInterval lastVisibilityCheck;
@property (nonatomic, assign) BOOL shouldBeVisible;
@property (nonatomic, assign) DPState state;
@property (nonatomic, assign) CGPoint petCenter;
@property (nonatomic, assign) CGPoint waypoint;
@property (nonatomic, assign) CGFloat facing;        // +1 right, -1 left
@property (nonatomic, assign) CGFloat distanceWalked;
@property (nonatomic, assign) CGFloat speedBoost;    // >1 while running off after a drop
@property (nonatomic, assign) NSTimeInterval stateEndsAt;
@property (nonatomic, assign) NSTimeInterval jumpStartedAt;
@property (nonatomic, assign) CGPoint dragOffset;
@property (nonatomic, assign) CGFloat fallVelocityY;
@property (nonatomic, assign) CGFloat fallFloorY;
@property (nonatomic, assign) NSTimeInterval bubbleUntil;
@property (nonatomic, assign) CGSize lastBoundsSize;
+ (instancetype)sharedManager;
- (void)start;
- (void)refreshVisibility;
- (void)applyPreferences;
@end

@implementation DPManager

+ (instancetype)sharedManager {
    static DPManager *manager;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        manager = [[DPManager alloc] init];
    });
    return manager;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _state = DPStateWalking;
        _facing = 1.0;
        _speedBoost = 1.0;
        _petCenter = CGPointMake(120, 320);
        _waypoint = CGPointMake(280, 420);
    }
    return self;
}

#pragma mark Setup

- (DPPassthroughWindow *)ensureWindow {
    if (self.window) return self.window;

    CGRect bounds = [UIScreen mainScreen].bounds;
    DPPassthroughWindow *window = nil;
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
        window = [[DPPassthroughWindow alloc] initWithWindowScene:scene];
        window.frame = bounds;
    } else {
        window = [[DPPassthroughWindow alloc] initWithFrame:bounds];
    }

    UIViewController *root = [[UIViewController alloc] init];
    root.view.backgroundColor = [UIColor clearColor];
    window.rootViewController = root;
    window.backgroundColor = [UIColor clearColor];
    window.opaque = NO;
    // Above the status bar and home screen, below alerts. We never make it
    // key, so it cannot steal keyboard/first-responder status.
    window.windowLevel = UIWindowLevelStatusBar + 100.0;
    window.hidden = YES;

    self.petView = [[DPPetView alloc] initWithFrame:CGRectMake(0, 0, 72, 56)];
    self.petView.center = self.petCenter;
    [root.view addSubview:self.petView];
    window.petView = self.petView;

    self.bubbleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.bubbleLabel.font = [UIFont systemFontOfSize:19.0];
    self.bubbleLabel.textAlignment = NSTextAlignmentCenter;
    self.bubbleLabel.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.88];
    self.bubbleLabel.layer.cornerRadius = 13.0;
    self.bubbleLabel.layer.masksToBounds = YES;
    self.bubbleLabel.alpha = 0.0;
    self.bubbleLabel.userInteractionEnabled = NO;
    [root.view addSubview:self.bubbleLabel];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleTap:)];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(handlePan:)];
    [tap requireGestureRecognizerToFail:pan];
    [self.petView addGestureRecognizer:tap];
    [self.petView addGestureRecognizer:pan];

    self.window = window;
    self.lastBoundsSize = bounds.size;
    return window;
}

- (void)start {
    DPReloadPreferences();
    [self ensureWindow];

    if (!self.displayLink) {
        self.displayLink = [CADisplayLink displayLinkWithTarget:self
                                                         selector:@selector(tick:)];
        if (@available(iOS 15.0, *)) {
            self.displayLink.preferredFrameRateRange = CAFrameRateRangeMake(30, 60, 60);
        } else {
            self.displayLink.preferredFramesPerSecond = 60;
        }
        [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop]
                               forMode:NSRunLoopCommonModes];
    }
    if (!self.pollTimer) {
        // Cheap 2 Hz poll: visibility (lock screen / in-app), custom image
        // changes, and resuming the display link after it was paused.
        self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                          target:self
                                                        selector:@selector(pollTimerFired:)
                                                        userInfo:nil
                                                         repeats:YES];
    }
    [self refreshVisibility];
}

- (void)applyPreferences {
    DPReloadPreferences();
    if (self.petView) self.petView.customImage = gDPCustomImage;
    [self refreshVisibility];
}

#pragma mark Visibility

- (void)refreshVisibility {
    self.lastVisibilityCheck = [NSDate timeIntervalSinceReferenceDate];
    BOOL visible = gDPEnabled;
    if (visible && DPIsLocked()) visible = NO;
    if (visible) {
        NSString *front = DPFrontmostBundleID();
        if (front.length > 0 && ![front isEqualToString:@"com.apple.springboard"]) {
            visible = NO; // a real app is frontmost: hide inside apps
        }
    }
    self.shouldBeVisible = visible;

    DPPassthroughWindow *window = [self ensureWindow];
    if (!window.windowScene) {
        // Created before SpringBoard had a scene: attach to one now, or the
        // window would never appear on screen.
        for (UIScene *candidate in [UIApplication sharedApplication].connectedScenes) {
            if ([candidate isKindOfClass:[UIWindowScene class]]) {
                window.windowScene = (UIWindowScene *)candidate;
                break;
            }
        }
    }
    window.petInteractive = gDPTapInteraction;
    window.frame = [UIScreen mainScreen].bounds;
    if (window.hidden == visible) {
        window.hidden = !visible;
    }
    if (self.displayLink) self.displayLink.paused = !visible;
    if (visible) {
        self.lastTimestamp = 0; // avoid a huge dt after being hidden
        if (self.petView) self.petView.customImage = gDPCustomImage;
    }
}

- (void)pollTimerFired:(NSTimer *)timer {
    DPLoadCustomImageIfNeeded(NO);
    [self refreshVisibility];
}

#pragma mark Geometry helpers

- (CGRect)safeAreaForPet {
    CGRect bounds = [UIScreen mainScreen].bounds;
    CGFloat halfW = 36.0 * gDPSizeMultiplier + 6.0;
    CGFloat halfH = 28.0 * gDPSizeMultiplier + 6.0;
    // Keep clear of the Dynamic Island / status bar at the very top and the
    // home indicator at the very bottom.
    CGFloat minY = MAX(96.0, halfH + 56.0);
    CGFloat maxY = CGRectGetHeight(bounds) - halfH - 24.0;
    if (maxY < minY) maxY = minY;
    return CGRectMake(halfW, minY,
                      MAX(CGRectGetWidth(bounds) - halfW * 2.0, 1.0),
                      maxY - minY);
}

- (CGPoint)randomWaypoint {
    CGRect safe = [self safeAreaForPet];
    return CGPointMake(DPRandom(CGRectGetMinX(safe), CGRectGetMaxX(safe)),
                       DPRandom(CGRectGetMinY(safe), CGRectGetMaxY(safe)));
}

- (CGPoint)clampToSafeArea:(CGPoint)point {
    CGRect safe = [self safeAreaForPet];
    point.x = MIN(MAX(point.x, CGRectGetMinX(safe)), CGRectGetMaxX(safe));
    point.y = MIN(MAX(point.y, CGRectGetMinY(safe)), CGRectGetMaxY(safe));
    return point;
}

- (void)showBubble:(NSString *)text duration:(NSTimeInterval)duration {
    if (!self.bubbleLabel) return;
    self.bubbleLabel.text = text;
    [self.bubbleLabel sizeToFit];
    CGRect frame = self.bubbleLabel.frame;
    frame.size.width += 16.0;
    frame.size.height += 8.0;
    self.bubbleLabel.frame = frame;
    self.bubbleUntil = [NSDate timeIntervalSinceReferenceDate] + duration;
}

#pragma mark Gestures

- (void)handleTap:(UITapGestureRecognizer *)recognizer {
    if (!gDPTapInteraction || recognizer.state != UIGestureRecognizerStateEnded) return;
    if (self.state == DPStateDragging || self.state == DPStateFalling) return;
    self.state = DPStateJumpSpin;
    self.jumpStartedAt = [NSDate timeIntervalSinceReferenceDate];
    self.stateEndsAt = self.jumpStartedAt + 0.72;
    [self showBubble:(arc4random_uniform(2) == 0 ? @"⚡" : @"❤️") duration:0.9];
}

- (void)handlePan:(UIPanGestureRecognizer *)recognizer {
    if (!gDPTapInteraction || !self.window) return;
    CGPoint touch = [recognizer locationInView:self.window];
    switch (recognizer.state) {
        case UIGestureRecognizerStateBegan:
            self.state = DPStateDragging;
            self.dragOffset = CGPointMake(self.petCenter.x - touch.x,
                                          self.petCenter.y - touch.y);
            [self showBubble:@"💢" duration:0.8];
            break;
        case UIGestureRecognizerStateChanged: {
            CGRect bounds = [UIScreen mainScreen].bounds;
            CGPoint center = CGPointMake(touch.x + self.dragOffset.x,
                                         touch.y + self.dragOffset.y);
            center.x = MIN(MAX(center.x, 30.0), CGRectGetWidth(bounds) - 30.0);
            center.y = MIN(MAX(center.y, 60.0), CGRectGetHeight(bounds) - 30.0);
            self.petCenter = center;
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            // Drop a little, bounce, then run off.
            CGRect safe = [self safeAreaForPet];
            self.fallFloorY = MIN(self.petCenter.y + 90.0, CGRectGetMaxY(safe));
            self.fallFloorY = MAX(self.fallFloorY, CGRectGetMinY(safe));
            if (self.petCenter.y > self.fallFloorY) {
                CGPoint floorCenter = self.petCenter;
                floorCenter.y = self.fallFloorY;
                self.petCenter = floorCenter;
            }
            CGFloat velocityY = [recognizer velocityInView:self.window].y;
            self.fallVelocityY = MIN(MAX(velocityY, -200.0), 500.0);
            self.state = DPStateFalling;
            break;
        }
        default:
            break;
    }
}

#pragma mark Tick

- (void)tick:(CADisplayLink *)displayLink {
    if (!self.shouldBeVisible) return;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - self.lastVisibilityCheck > 0.4) {
        [self refreshVisibility];
        if (!self.shouldBeVisible) return;
    }

    CFTimeInterval dt = self.lastTimestamp > 0
        ? MIN(MAX(displayLink.timestamp - self.lastTimestamp, 0.0), 0.05)
        : 0.0;
    self.lastTimestamp = displayLink.timestamp;

    CGRect bounds = [UIScreen mainScreen].bounds;
    if (!CGSizeEqualToSize(bounds.size, self.lastBoundsSize)) {
        self.lastBoundsSize = bounds.size;
        self.window.frame = bounds;
        self.petCenter = [self clampToSafeArea:self.petCenter];
        self.waypoint = [self randomWaypoint];
    }

    CGFloat rotation = 0.0;
    CGFloat squash = 0.0;
    CGFloat yOffset = 0.0;

    switch (self.state) {
        case DPStateWalking: {
            CGFloat dx = self.waypoint.x - self.petCenter.x;
            CGFloat dy = self.waypoint.y - self.petCenter.y;
            CGFloat distance = hypot(dx, dy);
            CGFloat speed = 58.0 * gDPSpeedMultiplier * self.speedBoost;
            if (distance < 4.0) {
                self.speedBoost = 1.0;
                if (arc4random_uniform(100) < 38) {
                    // Sit down for a while, sometimes with a bubble.
                    self.state = DPStatePaused;
                    self.stateEndsAt = now + DPRandom(1.6, 4.2);
                    if (arc4random_uniform(100) < 55) {
                        [self showBubble:(arc4random_uniform(2) == 0 ? @"💤" : @"♪")
                                duration:1.6];
                    }
                } else {
                    self.waypoint = [self randomWaypoint];
                }
                break;
            }
            if (fabs(dx) > 2.0) self.facing = dx > 0 ? 1.0 : -1.0;
            CGFloat step = MIN(speed * dt, distance);
            CGPoint moved = self.petCenter;
            moved.x += dx / distance * step;
            moved.y += dy / distance * step;
            self.petCenter = moved;
            self.distanceWalked += step;
            self.petView.legPhase = ((NSInteger)floor(self.distanceWalked / 8.0) % 2) == 0;
            yOffset = sin(self.distanceWalked / 8.0 * M_PI) * 1.4; // leg bob
            rotation = sin(self.distanceWalked / 8.0 * M_PI) * 0.03;
            break;
        }
        case DPStatePaused:
            squash = 0.06; // settled, slightly squashed sitting pose
            if (now >= self.stateEndsAt) {
                self.state = DPStateWalking;
                self.waypoint = [self randomWaypoint];
            }
            break;
        case DPStateJumpSpin: {
            CGFloat t = MIN(MAX((now - self.jumpStartedAt) / 0.72, 0.0), 1.0);
            yOffset = -52.0 * sin(t * M_PI);
            rotation = self.facing * t * M_PI * 2.0;
            squash = (t < 0.12 || t > 0.88) ? 0.10 : -0.05;
            if (now >= self.stateEndsAt) {
                self.state = DPStateWalking;
                self.waypoint = [self randomWaypoint];
            }
            break;
        }
        case DPStateDragging:
            // Struggle wiggle while held.
            rotation = sin(now * 26.0) * 0.20;
            squash = sin(now * 26.0) * 0.05;
            self.petView.legPhase = ((NSInteger)floor(now * 10.0) % 2) == 0;
            break;
        case DPStateFalling: {
            self.fallVelocityY += 1900.0 * dt; // gravity pt/s^2
            CGPoint falling = self.petCenter;
            falling.y += self.fallVelocityY * dt;
            self.petCenter = falling;
            if (self.petCenter.y >= self.fallFloorY) {
                CGPoint floorCenter = self.petCenter;
                floorCenter.y = self.fallFloorY;
                self.petCenter = floorCenter;
                if (fabs(self.fallVelocityY) > 260.0) {
                    self.fallVelocityY = -self.fallVelocityY * 0.42;
                    squash = 0.16;
                } else {
                    // Landed: run off to a far waypoint, faster than usual.
                    self.state = DPStateWalking;
                    self.speedBoost = 2.3;
                    CGRect safe = [self safeAreaForPet];
                    CGFloat farX = self.petCenter.x < CGRectGetMidX(safe)
                        ? DPRandom(CGRectGetMidX(safe), CGRectGetMaxX(safe))
                        : DPRandom(CGRectGetMinX(safe), CGRectGetMidX(safe));
                    self.waypoint = CGPointMake(farX,
                        DPRandom(CGRectGetMinY(safe), CGRectGetMaxY(safe)));
                    [self showBubble:@"💨" duration:0.7];
                }
            }
            break;
        }
    }

    CGFloat size = gDPSizeMultiplier;
    self.petView.center = CGPointMake(self.petCenter.x, self.petCenter.y + yOffset);
    self.petView.transform = CGAffineTransformScale(
        CGAffineTransformMakeRotation(rotation),
        self.facing * size * (1.0 + squash),
        size * (1.0 - squash));

    // Bubble follows above the pet and fades out.
    NSTimeInterval bubbleLeft = self.bubbleUntil - now;
    if (bubbleLeft > 0) {
        self.bubbleLabel.alpha = MIN(bubbleLeft / 0.3, 1.0);
        self.bubbleLabel.center = CGPointMake(
            MIN(MAX(self.petCenter.x, 34.0), CGRectGetWidth(bounds) - 34.0),
            self.petCenter.y + yOffset - 34.0 * size - 14.0);
    } else if (self.bubbleLabel.alpha != 0.0) {
        self.bubbleLabel.alpha = 0.0;
    }
}

@end

static void DPPreferencesChanged(CFNotificationCenterRef center,
                                 void *observer,
                                 CFStringRef name,
                                 const void *object,
                                 CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[DPManager sharedManager] applyPreferences];
    });
}

#pragma mark - Optional guarded private hooks

// These only nudge a visibility re-check when the home screen / lock screen
// appears; the 2 Hz poll is the real mechanism. If the private classes do
// not exist on this iOS build, nothing is hooked and polling still works.
typedef void (*DPAppearIMP)(id, SEL, BOOL);
static DPAppearIMP gDPOriginalIconControllerAppear = NULL;
static DPAppearIMP gDPOriginalLockScreenAppear = NULL;

static void DPVisibilityNudge(id self, SEL _cmd, BOOL animated, DPAppearIMP original) {
    if (original) original(self, _cmd, animated);
    dispatch_async(dispatch_get_main_queue(), ^{
        [[DPManager sharedManager] refreshVisibility];
    });
}

static void DPIconControllerAppear(id self, SEL _cmd, BOOL animated) {
    DPVisibilityNudge(self, _cmd, animated, gDPOriginalIconControllerAppear);
}

static void DPLockScreenAppear(id self, SEL _cmd, BOOL animated) {
    DPVisibilityNudge(self, _cmd, animated, gDPOriginalLockScreenAppear);
}

static BOOL DPInstallHook(Class cls, SEL selector, IMP replacement, DPAppearIMP *original) {
    if (!cls || !selector || !replacement || !original || *original) return NO;
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;
    *original = (DPAppearIMP)method_getImplementation(method);
    const char *types = method_getTypeEncoding(method);
    // Add an override on the private class itself when the method is
    // inherited, so we never rewrite UIViewController's implementation.
    if (!class_addMethod(cls, selector, replacement, types)) {
        method_setImplementation(method, replacement);
    }
    return YES;
}

static void DPInstallHooks(void) {
    SEL appear = NSSelectorFromString(@"viewDidAppear:");
    DPInstallHook(NSClassFromString(@"SBIconController"), appear,
                  (IMP)DPIconControllerAppear, &gDPOriginalIconControllerAppear);
    DPInstallHook(NSClassFromString(@"SBLockScreenViewController"), appear,
                  (IMP)DPLockScreenAppear, &gDPOriginalLockScreenAppear);
}

%ctor {
    @autoreleasepool {
        NSString *bundleID = [NSBundle mainBundle].bundleIdentifier;
        if (![bundleID isEqualToString:@"com.apple.springboard"]) return;

        DPReloadPreferences();
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        DPPreferencesChanged,
                                        (__bridge CFStringRef)kDPPreferencesNotification,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);

        dispatch_async(dispatch_get_main_queue(), ^{
            DPInstallHooks();
            [[DPManager sharedManager] start];
            for (NSNumber *delay in @[@1.0, @3.0]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    DPInstallHooks();
                    [[DPManager sharedManager] refreshVisibility];
                });
            }
        });
    }
}
