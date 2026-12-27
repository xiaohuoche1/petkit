#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <ImageIO/ImageIO.h>
#import <math.h>

// IslandGlow — 灵动岛音乐律动边框
// SpringBoard only. Tracks the real Dynamic Island (System Aperture)
// container like IslandPika; when other audio is playing it draws an
// animated gradient glow and/or simulated equalizer bars around the
// island's rounded-rect border. No island found -> hidden (no simulated
// island). Bars are a simulated rhythm (smoothed pseudo-random heights),
// NOT a real audio FFT — SpringBoard has no access to other apps' PCM.

static NSString * const kIGPreferencesPath =
    @"/var/mobile/Library/Preferences/com.jiboteng.islandglow.plist";
static NSString * const kIGPreferencesNotification =
    @"com.jiboteng.islandglow/preferences.changed";

static NSString * const kIGPreferencesDomain = @"com.jiboteng.islandglow";

// 设置 App 写的是 cfprefsd 里的域，plist 文件不一定马上落盘；两边合并读，
// 以 cfprefsd 为准，文件当兜底。这样改完设置立刻生效，不会读不到值。
static NSDictionary *IGMergedPreferences(void) {
    NSMutableDictionary *merged = [NSMutableDictionary dictionary];
    NSDictionary *filePrefs = [NSDictionary dictionaryWithContentsOfFile:kIGPreferencesPath];
    if ([filePrefs isKindOfClass:[NSDictionary class]]) {
        [merged addEntriesFromDictionary:filePrefs];
    }
    CFPropertyListRef copied = CFPreferencesCopyMultiple(
        NULL,
        (__bridge CFStringRef)kIGPreferencesDomain,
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


// Style: 0 = 流光 glow, 1 = 波形 bars, 2 = 流光 + 波形, -1 = 全关
static BOOL gIGEnabled = YES;
static BOOL gIGGlowEnabled = YES;
static BOOL gIGBarsEnabled = YES;
static NSInteger gIGStyle = 2;
static CGFloat gIGGlowWidth = 3.0;     // pt, 1.0–8.0
static CGFloat gIGGlowIntensity = 1.0; // 0.2–1.5
static CGFloat gIGSpeed = 1.0;         // multiplier, 0.3–3.0

static void IGReloadPreferences(void) {
    NSDictionary *prefs =
        IGMergedPreferences();
    if (![prefs isKindOfClass:[NSDictionary class]]) {
        gIGEnabled = YES;
        gIGStyle = 2;
        gIGGlowWidth = 3.0;
        gIGGlowIntensity = 1.0;
        gIGSpeed = 1.0;
        return;
    }
    NSNumber *enabled = prefs[@"enabled"];
    NSNumber *glowOn = prefs[@"glowEnabled"];
    NSNumber *barsOn = prefs[@"barsEnabled"];
    NSNumber *width = prefs[@"glowWidth"];
    NSNumber *intensity = prefs[@"glowIntensity"];
    NSNumber *speed = prefs[@"animationSpeed"];
    gIGEnabled = enabled ? enabled.boolValue : YES;
    gIGGlowEnabled = glowOn ? glowOn.boolValue : YES;
    gIGBarsEnabled = barsOn ? barsOn.boolValue : YES;
    if (gIGGlowEnabled && gIGBarsEnabled) gIGStyle = 2;
    else if (gIGGlowEnabled) gIGStyle = 0;
    else if (gIGBarsEnabled) gIGStyle = 1;
    else gIGStyle = -1;
    gIGGlowWidth = width ? MIN(MAX(width.doubleValue, 1.0), 8.0) : 3.0;
    gIGGlowIntensity =
        intensity ? MIN(MAX(intensity.doubleValue, 0.2), 1.5) : 1.0;
    gIGSpeed = speed ? MIN(MAX(speed.doubleValue, 0.3), 3.0) : 1.0;
}

#pragma mark - Glow / bars overlay view

// Padding around the island inside the overlay so glow and outward bars
// have room. The top side will partly run off the physical screen edge
// (the island sits ~11pt from the top); bars are therefore only placed
// along the bottom and the two sides.
static const CGFloat kIGOverlayPadding = 30.0;
static const NSUInteger kIGMaxBars = 96;

typedef struct {
    CGPoint base;    // point on the island border (overlay coordinates)
    CGPoint dir;     // outward unit direction
    CGFloat phase;   // per-bar pseudo-random phase
    CGFloat freq;    // per-bar bounce frequency factor
    CGFloat maxLen;  // max bar length
    CGFloat current; // smoothed current length
} IGBar;

@interface IGGlowView : UIView {
    IGBar _bars[kIGMaxBars];
    NSUInteger _barCount;
}
@property (nonatomic, strong) CAShapeLayer *haloLayer;
@property (nonatomic, strong) CAGradientLayer *gradientLayer;
@property (nonatomic, strong) CAShapeLayer *maskLayer;
@property (nonatomic, strong) CAShapeLayer *dashLayer;
@property (nonatomic, strong) CALayer *barsLayer;
@property (nonatomic, strong) NSMutableArray<CALayer *> *barLayers;
@property (nonatomic, assign) CGSize islandSize;
@property (nonatomic, assign) CGFloat islandCornerRadius;
@property (nonatomic, assign) CGFloat huePhase;   // 0..1, advances with time
@property (nonatomic, assign) CGFloat dashPhase;
@property (nonatomic, assign) NSTimeInterval elapsed;
- (void)layoutForIslandSize:(CGSize)size cornerRadius:(CGFloat)radius;
- (void)applyPreferences;
- (void)advanceWithDelta:(CFTimeInterval)dt;
@end

@implementation IGGlowView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.userInteractionEnabled = NO; // touches pass through
        self.alpha = 0.0;
        self.hidden = YES;
        self.layer.zPosition = 9999.0;

        _haloLayer = [CAShapeLayer layer];
        _haloLayer.fillColor = [UIColor clearColor].CGColor;
        _haloLayer.lineCap = kCALineCapRound;
        _haloLayer.shadowOffset = CGSizeZero;
        [self.layer addSublayer:_haloLayer];

        _gradientLayer = [CAGradientLayer layer];
        if (@available(iOS 12.0, *)) {
            _gradientLayer.type = kCAGradientLayerTypeConic;
        }
        _gradientLayer.startPoint = CGPointMake(0.5, 0.5);
        _gradientLayer.endPoint = CGPointMake(0.5, 0.0);
        _maskLayer = [CAShapeLayer layer];
        _maskLayer.fillColor = [UIColor clearColor].CGColor;
        _maskLayer.strokeColor = [UIColor whiteColor].CGColor;
        _maskLayer.lineCap = kCALineCapRound;
        _gradientLayer.mask = _maskLayer;
        [self.layer addSublayer:_gradientLayer];

        _dashLayer = [CAShapeLayer layer];
        _dashLayer.fillColor = [UIColor clearColor].CGColor;
        _dashLayer.lineCap = kCALineCapRound;
        _dashLayer.lineDashPattern = @[@18, @14];
        [self.layer addSublayer:_dashLayer];

        _barsLayer = [CALayer layer];
        [self.layer addSublayer:_barsLayer];
        _barLayers = [NSMutableArray array];
        _islandSize = CGSizeZero;
    }
    return self;
}

// The overlay itself never intercepts touches, even if a future change
// flips userInteractionEnabled back on.
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return NO;
}

- (CGRect)islandRectInOverlay {
    return CGRectMake(kIGOverlayPadding, kIGOverlayPadding,
                      self.islandSize.width, self.islandSize.height);
}

- (void)rebuildBars {
    for (CALayer *layer in self.barLayers) [layer removeFromSuperlayer];
    [self.barLayers removeAllObjects];
    _barCount = 0;

    CGRect r = [self islandRectInOverlay];
    CGFloat w = CGRectGetWidth(r), h = CGRectGetHeight(r);
    if (w < 40.0 || h < 20.0) return;

    // Spacing adapts so an expanded (music) island stays under the cap.
    CGFloat perimeterish = w + 2.0 * h;
    CGFloat step = MAX(10.0, perimeterish / 52.0);
    CGFloat inset = MIN(self.islandCornerRadius * 0.55, 22.0);

    // Bottom edge: vertical bars hanging below the island.
    for (CGFloat x = CGRectGetMinX(r) + inset;
         x <= CGRectGetMaxX(r) - inset && _barCount < kIGMaxBars;
         x += step) {
        IGBar *b = &_bars[_barCount];
        b->base = CGPointMake(x, CGRectGetMaxY(r));
        b->dir = CGPointMake(0, 1);
        b->maxLen = 16.0;
        _barCount++;
    }
    // Left and right edges: horizontal bars pointing outward.
    for (CGFloat y = CGRectGetMinY(r) + 9.0;
         y <= CGRectGetMaxY(r) - 7.0 && _barCount + 1 < kIGMaxBars;
         y += step) {
        IGBar *l = &_bars[_barCount];
        l->base = CGPointMake(CGRectGetMinX(r), y);
        l->dir = CGPointMake(-1, 0);
        l->maxLen = 13.0;
        _barCount++;
        IGBar *rt = &_bars[_barCount];
        rt->base = CGPointMake(CGRectGetMaxX(r), y);
        rt->dir = CGPointMake(1, 0);
        rt->maxLen = 13.0;
        _barCount++;
    }

    for (NSUInteger i = 0; i < _barCount; i++) {
        IGBar *b = &_bars[i];
        // Deterministic pseudo-random phase/frequency per bar.
        CGFloat s = sin((CGFloat)(i + 1) * 12.9898) * 43758.5453;
        CGFloat frac = s - floor(s);
        b->phase = frac * M_PI * 2.0;
        b->freq = 0.75 + frac * 0.9;
        b->current = b->maxLen * 0.3;

        CALayer *layer = [CALayer layer];
        layer.cornerRadius = 1.75;
        [self.barsLayer addSublayer:layer];
        [self.barLayers addObject:layer];
    }
}

- (void)layoutForIslandSize:(CGSize)size cornerRadius:(CGFloat)radius {
    self.islandSize = size;
    self.islandCornerRadius = radius;

    CGRect bounds = self.bounds;
    CGRect r = [self islandRectInOverlay];
    CGFloat cr = MIN(MAX(radius, 0.0), MIN(size.width, size.height) / 2.0);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:r
                                                    cornerRadius:cr];

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.haloLayer.frame = bounds;
    self.haloLayer.path = path.CGPath;
    self.gradientLayer.frame = bounds;
    self.maskLayer.frame = bounds;
    self.maskLayer.path = path.CGPath;
    self.dashLayer.frame = bounds;
    self.dashLayer.path = path.CGPath;
    self.barsLayer.frame = bounds;
    [CATransaction commit];

    [self rebuildBars];
    [self applyPreferences];
}

- (void)applyPreferences {
    BOOL showGlow = (gIGStyle == 0 || gIGStyle == 2);
    BOOL showBars = (gIGStyle == 1 || gIGStyle == 2);
    self.haloLayer.hidden = !showGlow;
    self.gradientLayer.hidden = !showGlow;
    self.dashLayer.hidden = !showGlow;
    self.barsLayer.hidden = !showBars;

    self.haloLayer.lineWidth = gIGGlowWidth * 2.4;
    self.haloLayer.opacity = 0.32 * gIGGlowIntensity;
    self.haloLayer.shadowRadius = gIGGlowWidth * 2.5;
    self.haloLayer.shadowOpacity = 0.85 * MIN(gIGGlowIntensity, 1.0);
    self.maskLayer.lineWidth = gIGGlowWidth;
    self.gradientLayer.opacity = MIN(0.95 * gIGGlowIntensity, 1.0);
    self.dashLayer.lineWidth = MAX(gIGGlowWidth * 0.65, 1.0);
    self.dashLayer.opacity = MIN(0.9 * gIGGlowIntensity, 1.0);
    self.barsLayer.opacity = MIN(0.95 * gIGGlowIntensity, 1.0);
}

static UIColor *IGHueColor(CGFloat hue, CGFloat sat, CGFloat bri, CGFloat a) {
    hue = hue - floor(hue);
    return [UIColor colorWithHue:hue saturation:sat brightness:bri alpha:a];
}

- (void)advanceWithDelta:(CFTimeInterval)dt {
    if (dt <= 0) return;
    self.elapsed += dt;
    // Full hue cycle ~12.5s at speed 1.0.
    self.huePhase += dt * 0.08 * gIGSpeed;
    self.huePhase -= floor(self.huePhase);
    self.dashPhase -= dt * 42.0 * gIGSpeed;

    BOOL showGlow = (gIGStyle == 0 || gIGStyle == 2);
    BOOL showBars = (gIGStyle == 1 || gIGStyle == 2);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    if (showGlow) {
        NSMutableArray *colors = [NSMutableArray arrayWithCapacity:7];
        for (NSInteger i = 0; i <= 6; i++) {
            UIColor *c = IGHueColor(self.huePhase + i / 6.0, 0.85, 1.0, 1.0);
            [colors addObject:(id)c.CGColor];
        }
        self.gradientLayer.colors = colors;
        UIColor *main = IGHueColor(self.huePhase, 0.85, 1.0, 1.0);
        self.haloLayer.strokeColor = main.CGColor;
        self.haloLayer.shadowColor = main.CGColor;
        self.dashLayer.strokeColor =
            IGHueColor(self.huePhase + 0.5, 0.25, 1.0, 1.0).CGColor;
        self.dashLayer.lineDashPhase = self.dashPhase;
    }

    if (showBars) {
        CGFloat t = (CGFloat)self.elapsed;
        CGFloat smooth = MIN(1.0, dt * 9.0 * MAX(gIGSpeed, 0.5));
        for (NSUInteger i = 0; i < _barCount && i < self.barLayers.count;
             i++) {
            IGBar *b = &_bars[i];
            // Simulated rhythm: two detuned sines per bar. This is not
            // derived from the actual audio signal (no FFT).
            CGFloat v = sin(t * 7.0 * gIGSpeed * b->freq + b->phase) * 0.62
                      + sin(t * 11.3 * gIGSpeed * b->freq
                            + b->phase * 1.7) * 0.38;
            CGFloat target = b->maxLen * (0.22 + 0.78 * fabs(v));
            b->current += (target - b->current) * smooth;

            CGFloat len = MAX(b->current, 2.5);
            CGFloat thick = 3.5;
            CGPoint center = CGPointMake(
                b->base.x + b->dir.x * (len / 2.0 + 2.0),
                b->base.y + b->dir.y * (len / 2.0 + 2.0));
            CALayer *layer = self.barLayers[i];
            layer.frame = (b->dir.y != 0)
                ? CGRectMake(center.x - thick / 2.0, center.y - len / 2.0,
                             thick, len)
                : CGRectMake(center.x - len / 2.0, center.y - thick / 2.0,
                             len, thick);
            layer.backgroundColor = IGHueColor(
                self.huePhase + (CGFloat)i * 0.018, 0.8, 1.0, 1.0).CGColor;
        }
    }

    [CATransaction commit];
}

@end

#pragma mark - Manager

@interface IGManager : NSObject
@property (nonatomic, strong) NSHashTable<UIView *> *candidates;
@property (nonatomic, strong) IGGlowView *overlay;
@property (nonatomic, strong) CADisplayLink *displayLink;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, assign) CFTimeInterval lastTimestamp;
@property (nonatomic, assign) NSTimeInterval lastScanTime;
@property (nonatomic, assign) BOOL audioPlaying;
@property (nonatomic, assign) BOOL trackingIsland;
+ (instancetype)sharedManager;
- (void)start;
- (void)registerCandidate:(UIView *)view;
- (void)scanForCandidates;
- (void)scanView:(UIView *)view depth:(NSUInteger)depth;
- (void)applyPreferences;
- (void)pollAudio;
@end

@implementation IGManager

+ (instancetype)sharedManager {
    static IGManager *manager;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        manager = [[IGManager alloc] init];
    });
    return manager;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _candidates = [NSHashTable weakObjectsHashTable];
        _overlay = [[IGGlowView alloc] initWithFrame:CGRectZero];
    }
    return self;
}

- (void)applyPreferences {
    [self.overlay applyPreferences];
}

- (void)start {
    IGReloadPreferences();
    [self applyPreferences];
    [self pollAudio];

    if (!self.displayLink) {
        self.displayLink = [CADisplayLink displayLinkWithTarget:self
                                                         selector:@selector(tick:)];
        if (@available(iOS 15.0, *)) {
            self.displayLink.preferredFrameRateRange =
                CAFrameRateRangeMake(30, 60, 60);
        } else {
            self.displayLink.preferredFramesPerSecond = 60;
        }
        [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop]
                               forMode:NSRunLoopCommonModes];
    }

    if (!self.pollTimer) {
        self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                            target:self
                                                          selector:@selector(pollTimerFired:)
                                                          userInfo:nil
                                                           repeats:YES];
    }
    [self scanForCandidates];
}

- (void)pollAudio {
    @try {
        self.audioPlaying =
            [AVAudioSession sharedInstance].isOtherAudioPlaying;
    } @catch (__unused NSException *exception) {
        self.audioPlaying = NO;
    }
}

- (void)pollTimerFired:(NSTimer *)timer {
    [self pollAudio];
    if (!gIGEnabled || !self.audioPlaying) return;
    // Rescan only while we should be visible but are not tracking, plus a
    // slow periodic rescan in case the aperture hierarchy was rebuilt.
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (!self.trackingIsland || now - self.lastScanTime > 10.0) {
        [self scanForCandidates];
    }
}

- (void)registerCandidate:(UIView *)view {
    if (![view isKindOfClass:[UIView class]]) return;
    if (view == self.overlay) return;
    if (![self.candidates containsObject:view]) {
        [self.candidates addObject:view];
    }
}

- (BOOL)isCandidateClassName:(NSString *)className {
    if (!className) return NO;
    BOOL aperture = [className containsString:@"SystemAperture"];
    BOOL container = [className containsString:@"Container"];
    BOOL content = [className containsString:@"ContainerViewContentView"];
    return aperture && (container || content);
}

- (void)scanView:(UIView *)view depth:(NSUInteger)depth {
    if (!view || depth > 14) return;
    NSString *className = NSStringFromClass([view class]);
    if ([self isCandidateClassName:className]) {
        [self registerCandidate:view];
    }
    for (UIView *subview in view.subviews) {
        [self scanView:subview depth:depth + 1];
    }
}

- (void)scanForCandidates {
    self.lastScanTime = [NSDate timeIntervalSinceReferenceDate];
    @try {
        for (UIWindow *window in [UIApplication sharedApplication].windows) {
            [self scanView:window depth:0];
        }
    } @catch (__unused NSException *exception) {
        // SpringBoard internals vary by iOS build; a failed scan must
        // never take SpringBoard down. The next scan can try again.
    }
}

// Adapted from IslandPika's currentIslandRect, minus the simulated /
// physical-geometry fallbacks: IslandGlow hides when no real island
// container is found.
- (BOOL)currentIslandRect:(CGRect *)outRect
                   window:(UIWindow **)outWindow
             cornerRadius:(CGFloat *)outRadius {
    NSMutableArray<UIView *> *validViews = [NSMutableArray array];
    NSMutableArray<NSValue *> *validRects = [NSMutableArray array];
    UIView *largestView = nil;
    CGRect largestRect = CGRectZero;
    CGFloat largestArea = 0;

    for (UIView *view in self.candidates.allObjects) {
        if (!view.window || view.hidden || view.alpha < 0.03 ||
            view.layer.opacity < 0.03) {
            continue;
        }
        CGRect rect = [view convertRect:view.bounds toView:view.window];
        CGFloat width = CGRectGetWidth(rect);
        CGFloat height = CGRectGetHeight(rect);
        if (!isfinite(rect.origin.x) || !isfinite(rect.origin.y) ||
            width < 18.0 || height < 18.0 ||
            width > CGRectGetWidth(view.window.bounds) + 2.0 ||
            height > 300.0) {
            continue;
        }
        if (width > CGRectGetWidth(view.window.bounds) * 0.98 &&
            height > CGRectGetHeight(view.window.bounds) * 0.55) {
            continue;
        }
        [validViews addObject:view];
        [validRects addObject:[NSValue valueWithCGRect:rect]];
        CGFloat area = width * height;
        if (area > largestArea) {
            largestArea = area;
            largestView = view;
            largestRect = rect;
        }
    }

    if (!largestView) return NO;

    CGRect unionRect = largestRect;
    for (NSUInteger i = 0; i < validViews.count; i++) {
        UIView *view = validViews[i];
        if (view.window != largestView.window) continue;
        CGRect rect = validRects[i].CGRectValue;
        if (CGRectGetMaxY(rect) < CGRectGetMinY(largestRect) - 90.0 ||
            CGRectGetMinY(rect) > CGRectGetMaxY(largestRect) + 90.0) {
            continue;
        }
        unionRect = CGRectUnion(unionRect, rect);
    }

    if (CGRectGetWidth(unionRect) < 70.0 ||
        CGRectGetHeight(unionRect) < 26.0 ||
        CGRectGetHeight(unionRect) > 300.0) {
        return NO;
    }

    CGFloat radius = largestView.layer.cornerRadius;
    if (radius <= 0.5 || CGRectGetHeight(unionRect) > 52.0) {
        radius = MIN(CGRectGetHeight(unionRect) / 2.0, 38.0);
    }
    if (outRect) *outRect = unionRect;
    if (outWindow) *outWindow = largestView.window;
    if (outRadius) *outRadius = radius;
    return YES;
}

- (void)tick:(CADisplayLink *)displayLink {
    CFTimeInterval dt = self.lastTimestamp > 0
        ? MIN(MAX(displayLink.timestamp - self.lastTimestamp, 0.0), 0.10)
        : 0.0;
    self.lastTimestamp = displayLink.timestamp;

    BOOL wantVisible = gIGEnabled && self.audioPlaying;
    if (!wantVisible && self.overlay.alpha <= 0.001) {
        self.overlay.hidden = YES;
        self.trackingIsland = NO;
        return; // cheap idle path: no island tracking while silent/off
    }

    CGRect islandRect = CGRectZero;
    UIWindow *window = nil;
    CGFloat cornerRadius = 0;
    BOOL found = wantVisible &&
        [self currentIslandRect:&islandRect
                         window:&window
                   cornerRadius:&cornerRadius];
    self.trackingIsland = found;

    if (found) {
        if (self.overlay.superview != window) {
            [self.overlay removeFromSuperview];
            [window addSubview:self.overlay];
        }
        if (window.subviews.lastObject != self.overlay) {
            [window bringSubviewToFront:self.overlay];
        }
        CGRect frame = CGRectInset(islandRect,
                                   -kIGOverlayPadding, -kIGOverlayPadding);
        BOOL sizeChanged =
            fabs(CGRectGetWidth(frame) - CGRectGetWidth(self.overlay.frame)) > 0.5 ||
            fabs(CGRectGetHeight(frame) - CGRectGetHeight(self.overlay.frame)) > 0.5;
        self.overlay.frame = frame;
        if (sizeChanged ||
            fabs(cornerRadius - self.overlay.islandCornerRadius) > 0.5) {
            [self.overlay layoutForIslandSize:islandRect.size
                                 cornerRadius:cornerRadius];
        }
    }

    CGFloat target = found ? 1.0 : 0.0;
    CGFloat alpha = self.overlay.alpha;
    CGFloat step = dt * 3.0; // ~0.33s fade in/out
    alpha += MIN(MAX(target - alpha, -step), step);
    self.overlay.alpha = MIN(MAX(alpha, 0.0), 1.0);
    self.overlay.hidden = self.overlay.alpha <= 0.001;

    if (!self.overlay.hidden) {
        [self.overlay advanceWithDelta:dt];
    }
}

@end

static void IGPreferencesChanged(CFNotificationCenterRef center,
                                 void *observer,
                                 CFStringRef name,
                                 const void *object,
                                 CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        IGReloadPreferences();
        [[IGManager sharedManager] applyPreferences];
        [[IGManager sharedManager] pollAudio];
    });
}

#pragma mark - Optional private-class hooks (guarded)

typedef void (*IGVoidIMP)(id, SEL);
static IGVoidIMP gIGOriginalContainerLayout = NULL;
static IGVoidIMP gIGOriginalContentLayout = NULL;
static IGVoidIMP gIGOriginalApertureVCLayout = NULL;

static void IGContainerLayoutSubviews(id self, SEL _cmd) {
    if (gIGOriginalContainerLayout) gIGOriginalContainerLayout(self, _cmd);
    [[IGManager sharedManager] registerCandidate:(UIView *)self];
}

static void IGContentLayoutSubviews(id self, SEL _cmd) {
    if (gIGOriginalContentLayout) gIGOriginalContentLayout(self, _cmd);
    [[IGManager sharedManager] registerCandidate:(UIView *)self];
}

static void IGApertureVCLayout(id self, SEL _cmd) {
    if (gIGOriginalApertureVCLayout) gIGOriginalApertureVCLayout(self, _cmd);
    UIView *view = nil;
    if ([self respondsToSelector:@selector(view)]) {
        view = [self view];
    }
    if (view) {
        [[IGManager sharedManager] scanView:view depth:0];
    }
}

static BOOL IGInstallHook(Class cls, SEL selector, IMP replacement,
                          IGVoidIMP *original) {
    if (!cls || !selector || !replacement || !original || *original) {
        return NO;
    }
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;

    IMP originalIMP = method_getImplementation(method);
    const char *types = method_getTypeEncoding(method);
    *original = (IGVoidIMP)originalIMP;

    // If the private class inherits the method, add an override to that
    // class only. Replacing the inherited Method would alter UIView.
    if (!class_addMethod(cls, selector, replacement, types)) {
        method_setImplementation(method, replacement);
    }
    return YES;
}

static void IGInstallHooks(void) {
    IGInstallHook(NSClassFromString(@"SBSystemApertureContainerView"),
                  @selector(layoutSubviews),
                  (IMP)IGContainerLayoutSubviews,
                  &gIGOriginalContainerLayout);
    IGInstallHook(NSClassFromString(@"_SBSystemApertureContainerViewContentView"),
                  @selector(layoutSubviews),
                  (IMP)IGContentLayoutSubviews,
                  &gIGOriginalContentLayout);
    IGInstallHook(NSClassFromString(@"SBSystemApertureViewController"),
                  @selector(viewDidLayoutSubviews),
                  (IMP)IGApertureVCLayout,
                  &gIGOriginalApertureVCLayout);
}

%ctor {
    @autoreleasepool {
        NSString *bundleID = [NSBundle mainBundle].bundleIdentifier;
        if (![bundleID isEqualToString:@"com.apple.springboard"]) return;

        IGReloadPreferences();
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            IGPreferencesChanged,
            (__bridge CFStringRef)kIGPreferencesNotification,
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);

        dispatch_async(dispatch_get_main_queue(), ^{
            IGInstallHooks();
            [[IGManager sharedManager] start];

            // Private classes / aperture window can appear a little after
            // SpringBoard starts; retry briefly.
            for (NSNumber *delay in @[@0.5, @1.5, @3.0, @6.0]) {
                dispatch_after(
                    dispatch_time(DISPATCH_TIME_NOW,
                                  (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
                        IGInstallHooks();
                        [[IGManager sharedManager] scanForCandidates];
                    });
            }
        });
    }
}
