#include "ios_bridge.h"

#import <GameController/GameController.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

static NSString *const kPrefSwipeCamera = @"tlou.controls.swipeCamera";
static NSString *const kPrefSensitivity = @"tlou.controls.sensitivity";
static NSString *const kPrefAimToggle = @"tlou.controls.aimToggle";
static NSString *const kPrefOpacity = @"tlou.controls.opacity";
static NSString *const kPrefScale = @"tlou.controls.scale";
static NSString *const kPrefHaptics = @"tlou.controls.haptics";
static NSString *const kPrefShowFpsHud = @"tlou.controls.showFpsHud";
static NSString *const kPrefCustomLayout = @"tlou.controls.customLayout";

@interface MetalCanvasView : UIView
@end

@implementation MetalCanvasView
+ (Class)layerClass {
    return [CAMetalLayer class];
}
- (CAMetalLayer *)metalLayer {
    return (CAMetalLayer *)self.layer;
}
@end

// Glassmorphic translucent touch button with optional PlayStation color accent & latch state.
@interface PadButton : UIView
@property(nonatomic, copy) NSString *key;
@property(nonatomic, assign) uint32_t mask;
@property(nonatomic, assign) BOOL held;
@property(nonatomic, assign) BOOL latched;
@property(nonatomic, assign) BOOL isAimToggleButton;
@property(nonatomic, assign) BOOL allowDragAim;
@property(nonatomic, assign) BOOL isPill;
@property(nonatomic, assign) CGSize baseSize;
@property(nonatomic, strong) UIColor *accentColor;
@property(nonatomic, strong) UILabel *label;
@property(nonatomic, strong) UILabel *subLabel;
@property(nonatomic, weak) UITouch *activeTouch;
@end

@implementation PadButton

- (instancetype)initWithKey:(NSString *)key
                      title:(NSString *)title
                   subtitle:(NSString *)subtitle
                       mask:(uint32_t)mask
                       size:(CGSize)size
                     accent:(UIColor *)accent
                     isPill:(BOOL)isPill {
    if ((self = [super initWithFrame:CGRectMake(0, 0, size.width, size.height)])) {
        self.key = key;
        self.mask = mask;
        self.baseSize = size;
        self.accentColor = accent ?: [UIColor whiteColor];
        self.isPill = isPill;
        self.userInteractionEnabled = NO;

        self.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.09 alpha:0.42];
        self.layer.cornerRadius = isPill ? (size.height * 0.45) : (MIN(size.width, size.height) * 0.5);
        self.layer.borderWidth = 1.5;
        self.layer.borderColor = [self.accentColor colorWithAlphaComponent:0.55].CGColor;

        UILabel *lbl = [[UILabel alloc] init];
        lbl.text = title;
        lbl.textAlignment = NSTextAlignmentCenter;
        lbl.textColor = [UIColor colorWithWhite:0.97 alpha:0.95];
        lbl.font = [UIFont systemFontOfSize:(subtitle.length > 0 ? 15 : (size.height >= 50 ? 20 : 13))
                                     weight:UIFontWeightBold];
        [self addSubview:lbl];
        self.label = lbl;

        if (subtitle.length > 0) {
            UILabel *sub = [[UILabel alloc] init];
            sub.text = subtitle;
            sub.textAlignment = NSTextAlignmentCenter;
            sub.textColor = [UIColor colorWithWhite:0.85 alpha:0.75];
            sub.font = [UIFont systemFontOfSize:9 weight:UIFontWeightSemibold];
            [self addSubview:sub];
            self.subLabel = sub;
        }
        [self updateAppearance];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.layer.cornerRadius = self.isPill ? (self.bounds.size.height * 0.45)
                                          : (MIN(self.bounds.size.width, self.bounds.size.height) * 0.5);
    if (self.subLabel) {
        CGFloat h = self.bounds.size.height;
        self.label.frame = CGRectMake(2, h * 0.14, self.bounds.size.width - 4, h * 0.46);
        self.subLabel.frame = CGRectMake(2, h * 0.58, self.bounds.size.width - 4, h * 0.28);
    } else {
        self.label.frame = self.bounds;
    }
}

- (void)updateAppearance {
    BOOL active = self.held || self.latched;
    if (self.latched && !self.held) {
        UIColor *amber = [UIColor colorWithRed:1.0 green:0.72 blue:0.18 alpha:1.0];
        self.backgroundColor = [amber colorWithAlphaComponent:0.38];
        self.layer.borderColor = [amber colorWithAlphaComponent:0.95].CGColor;
        self.layer.borderWidth = 2.0;
    } else if (active) {
        self.backgroundColor = [self.accentColor colorWithAlphaComponent:0.40];
        self.layer.borderColor = [self.accentColor colorWithAlphaComponent:0.95].CGColor;
        self.layer.borderWidth = 2.0;
    } else {
        self.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.09 alpha:0.42];
        self.layer.borderColor = [self.accentColor colorWithAlphaComponent:0.50].CGColor;
        self.layer.borderWidth = 1.4;
    }
    self.transform = self.held ? CGAffineTransformMakeScale(0.92, 0.92) : CGAffineTransformIdentity;
}

- (void)setHeld:(BOOL)held {
    if (_held == held) return;
    _held = held;
    [self updateAppearance];
}

- (void)setLatched:(BOOL)latched {
    if (_latched == latched) return;
    _latched = latched;
    [self updateAppearance];
}

@end

@class TouchOverlayView;
@protocol TouchOverlayDelegate <NSObject>
- (void)touchOverlayDidRequestMenu:(TouchOverlayView *)overlay;
- (void)touchOverlay:(TouchOverlayView *)overlay didChangeFpsHud:(BOOL)visible;
@end

// Compact live FPS / GPU / RAM performance HUD bar with mini frame-time graph.
@interface PerfHudView : UIView {
    double _lastTime;
    uint64_t _lastFlips;
    uint64_t _lastGpuBusyNs;
    BOOL _hasSample;
    float _history[24];
    int _histPos;
}
@property(nonatomic, strong) UILabel *fpsLabel;
@property(nonatomic, strong) UILabel *detailLabel;
@property(nonatomic, strong) NSMutableArray<CALayer *> *bars;
- (void)tickWithTimestamp:(CFTimeInterval)timestamp;
@end

@implementation PerfHudView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor colorWithRed:0.04 green:0.05 blue:0.07 alpha:0.72];
        self.layer.cornerRadius = 11.0;
        self.layer.borderWidth = 0.8;
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
        self.clipsToBounds = YES;

        UILabel *fps = [[UILabel alloc] init];
        fps.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightBold];
        fps.textColor = [UIColor colorWithRed:0.35 green:0.92 blue:0.55 alpha:1.0];
        fps.text = @"--.- FPS";
        [self addSubview:fps];
        self.fpsLabel = fps;

        UILabel *det = [[UILabel alloc] init];
        det.font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightMedium];
        det.textColor = [UIColor colorWithWhite:0.86 alpha:0.92];
        det.text = @"--ms  GPU --ms  ---MB";
        [self addSubview:det];
        self.detailLabel = det;

        self.bars = [NSMutableArray arrayWithCapacity:24];
        for (int i = 0; i < 24; ++i) {
            CALayer *bar = [CALayer layer];
            bar.cornerRadius = 0.8;
            bar.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.15].CGColor;
            [self.layer addSublayer:bar];
            [self.bars addObject:bar];
            _history[i] = 0.0f;
        }
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    self.fpsLabel.frame = CGRectMake(9, 0, 62, h);
    CGFloat graphW = 24 * 3.0;
    CGFloat detailX = 71;
    self.detailLabel.frame = CGRectMake(detailX, 0, w - detailX - graphW - 10, h);
    [self layoutBars];
}

- (void)layoutBars {
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat graphRight = w - 8;
    CGFloat maxBarH = h - 8;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (int i = 0; i < 24; ++i) {
        int idx = (_histPos + i) % 24;
        float ms = _history[idx];
        float norm = ms <= 0.0f ? 0.08f : fminf(1.0f, ms / 100.0f);
        CGFloat bh = fmaxf(2.0f, (CGFloat)norm * maxBarH);
        CGFloat bx = graphRight - (24 - i) * 3.0;
        CALayer *bar = self.bars[(NSUInteger)i];
        bar.frame = CGRectMake(bx, h - 4 - bh, 2.0, bh);
        if (ms <= 0.0f) {
            bar.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
        } else if (ms <= 40.0f) {
            bar.backgroundColor = [UIColor colorWithRed:0.30 green:0.90 blue:0.52 alpha:0.92].CGColor;
        } else if (ms <= 70.0f) {
            bar.backgroundColor = [UIColor colorWithRed:1.00 green:0.74 blue:0.22 alpha:0.92].CGColor;
        } else {
            bar.backgroundColor = [UIColor colorWithRed:0.98 green:0.34 blue:0.32 alpha:0.92].CGColor;
        }
    }
    [CATransaction commit];
}

- (void)tickWithTimestamp:(CFTimeInterval)timestamp {
    if (self.hidden) return;
    if (!_hasSample) {
        IOSPerfStats st = {};
        ios_get_perf_stats(&st);
        _lastTime = timestamp;
        _lastFlips = st.flips;
        _lastGpuBusyNs = st.gpu_busy_ns;
        _hasSample = YES;
        return;
    }
    double dt = timestamp - _lastTime;
    if (dt < 0.25) return;

    IOSPerfStats st = {};
    ios_get_perf_stats(&st);
    uint64_t df = st.flips >= _lastFlips ? (st.flips - _lastFlips) : 0;
    uint64_t dg = st.gpu_busy_ns >= _lastGpuBusyNs ? (st.gpu_busy_ns - _lastGpuBusyNs) : 0;
    _lastTime = timestamp;
    _lastFlips = st.flips;
    _lastGpuBusyNs = st.gpu_busy_ns;

    double fps = (double)df / dt;
    double frameMs = df > 0 ? (dt * 1000.0 / (double)df) : (dt * 1000.0);
    double gpuMs = df > 0 ? ((double)dg / 1e6 / (double)df) : 0.0;

    if (fps >= 25.0) {
        self.fpsLabel.textColor = [UIColor colorWithRed:0.32 green:0.92 blue:0.54 alpha:1.0];
    } else if (fps >= 15.0) {
        self.fpsLabel.textColor = [UIColor colorWithRed:1.00 green:0.74 blue:0.22 alpha:1.0];
    } else {
        self.fpsLabel.textColor = [UIColor colorWithRed:0.98 green:0.36 blue:0.34 alpha:1.0];
    }

    self.fpsLabel.text = [NSString stringWithFormat:@"%4.1f FPS", fps];
    if (st.ram_mb >= 1024) {
        self.detailLabel.text = [NSString stringWithFormat:@"%4.0fms  GPU %4.1fms  %.2fGB",
                                 frameMs, gpuMs, (double)st.ram_mb / 1024.0];
    } else {
        self.detailLabel.text = [NSString stringWithFormat:@"%4.0fms  GPU %4.1fms  %lluMB",
                                 frameMs, gpuMs, (unsigned long long)st.ram_mb];
    }

    _history[_histPos] = (float)frameMs;
    _histPos = (_histPos + 1) % 24;
    [self layoutBars];
}

@end

// Ergonomic AAA-style mobile touch overlay:
// - Floating dynamic left stick (entire open left half)
// - Full-area right-half swipe camera (or optional floating virtual right stick)
// - Toggleable Aim (L2) + Fire (R2) with drag-to-aim while firing
// - PlayStation face buttons, D-pad, claw shoulders, haptics, and drag-to-customize layout
@interface TouchOverlayView : UIView
@property(nonatomic, weak) id<TouchOverlayDelegate> delegate;
@property(nonatomic, strong) NSMutableArray<PadButton *> *buttons;
@property(nonatomic, strong) UIButton *menuButton;
@property(nonatomic, strong) UIView *editBanner;
@property(nonatomic, strong) UIView *leftStickBase;
@property(nonatomic, strong) UIView *leftStickKnob;
@property(nonatomic, strong) UIView *rightStickBase;
@property(nonatomic, strong) UIView *rightStickKnob;
@property(nonatomic, strong) UIImpactFeedbackGenerator *haptic;

@property(nonatomic, weak) UITouch *leftTouch;
@property(nonatomic, weak) UITouch *cameraTouch;
@property(nonatomic, weak) UITouch *editDragTouch;
@property(nonatomic, weak) PadButton *editDragButton;
@property(nonatomic, assign) CGPoint leftOrigin;
@property(nonatomic, assign) CGPoint leftRestCenter;
@property(nonatomic, assign) CGPoint camOrigin;
@property(nonatomic, assign) CGPoint camLastPoint;
@property(nonatomic, assign) CGFloat camDeltaX;
@property(nonatomic, assign) CGFloat camDeltaY;
@property(nonatomic, assign) CGFloat camVelX;
@property(nonatomic, assign) CGFloat camVelY;

@property(nonatomic, assign) uint8_t lx, ly, rx, ry;
@property(nonatomic, assign) BOOL aimLatched;
@property(nonatomic, assign) uint32_t pulseMask;
@property(nonatomic, assign) BOOL editingLayout;

// User-configurable settings
@property(nonatomic, assign) BOOL swipeCameraMode;
@property(nonatomic, assign) float cameraSensitivity;
@property(nonatomic, assign) BOOL aimToggleMode;
@property(nonatomic, assign) float hudOpacity;
@property(nonatomic, assign) float buttonScale;
@property(nonatomic, assign) BOOL hapticsEnabled;
@property(nonatomic, assign) BOOL showFpsHud;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *customCenters;

- (void)tickFrame;
- (void)savePreferences;
- (void)applyPreferences;
- (void)setEditingLayout:(BOOL)editing;
- (void)resetCustomLayout;
- (void)pulsePortSettingsCombo;
@end

@implementation TouchOverlayView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.multipleTouchEnabled = YES;
        self.backgroundColor = [UIColor clearColor];
        self.buttons = [NSMutableArray array];
        self.lx = self.ly = self.rx = self.ry = 128;

        self.haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [self.haptic prepare];

        [self loadPreferences];

        self.leftStickBase = [self makeStickRing:120];
        self.leftStickKnob = [self makeStickKnob:50];
        [self.leftStickBase addSubview:self.leftStickKnob];
        [self addSubview:self.leftStickBase];

        self.rightStickBase = [self makeStickRing:116];
        self.rightStickKnob = [self makeStickKnob:48];
        [self.rightStickBase addSubview:self.rightStickKnob];
        self.rightStickBase.hidden = YES;
        [self addSubview:self.rightStickBase];

        [self buildButtons];
        [self buildMenuButton];
        [self applyPreferences];
    }
    return self;
}

- (void)loadPreferences {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    self.swipeCameraMode = ([ud objectForKey:kPrefSwipeCamera] != nil) ? [ud boolForKey:kPrefSwipeCamera] : YES;
    self.cameraSensitivity = ([ud objectForKey:kPrefSensitivity] != nil) ? [ud floatForKey:kPrefSensitivity] : 1.25f;
    self.aimToggleMode = ([ud objectForKey:kPrefAimToggle] != nil) ? [ud boolForKey:kPrefAimToggle] : YES;
    self.hudOpacity = ([ud objectForKey:kPrefOpacity] != nil) ? [ud floatForKey:kPrefOpacity] : 0.78f;
    self.buttonScale = ([ud objectForKey:kPrefScale] != nil) ? [ud floatForKey:kPrefScale] : 1.0f;
    self.hapticsEnabled = ([ud objectForKey:kPrefHaptics] != nil) ? [ud boolForKey:kPrefHaptics] : YES;
    self.showFpsHud = ([ud objectForKey:kPrefShowFpsHud] != nil) ? [ud boolForKey:kPrefShowFpsHud] : YES;

    NSDictionary *saved = [ud dictionaryForKey:kPrefCustomLayout];
    self.customCenters = saved ? [saved mutableCopy] : [NSMutableDictionary dictionary];
}

- (void)savePreferences {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setBool:self.swipeCameraMode forKey:kPrefSwipeCamera];
    [ud setFloat:self.cameraSensitivity forKey:kPrefSensitivity];
    [ud setBool:self.aimToggleMode forKey:kPrefAimToggle];
    [ud setFloat:self.hudOpacity forKey:kPrefOpacity];
    [ud setFloat:self.buttonScale forKey:kPrefScale];
    [ud setBool:self.hapticsEnabled forKey:kPrefHaptics];
    [ud setBool:self.showFpsHud forKey:kPrefShowFpsHud];
    [ud setObject:self.customCenters forKey:kPrefCustomLayout];
}

- (void)applyPreferences {
    for (PadButton *b in self.buttons) {
        b.alpha = self.hudOpacity;
        if (!self.aimToggleMode && b.isAimToggleButton) {
            self.aimLatched = NO;
            b.latched = NO;
        }
    }
    self.leftStickBase.alpha = self.leftTouch ? self.hudOpacity : (self.hudOpacity * 0.55f);
    self.rightStickBase.alpha = self.hudOpacity * 0.85f;
    self.menuButton.alpha = fmaxf(0.45f, self.hudOpacity);
    [self.delegate touchOverlay:self didChangeFpsHud:self.showFpsHud];
    [self setNeedsLayout];
    [self pushInputState];
}

- (UIView *)makeStickRing:(CGFloat)size {
    UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, size, size)];
    v.backgroundColor = [UIColor colorWithRed:0.05 green:0.06 blue:0.08 alpha:0.25];
    v.layer.cornerRadius = size * 0.5;
    v.layer.borderWidth = 1.5;
    v.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    v.userInteractionEnabled = NO;
    return v;
}

- (UIView *)makeStickKnob:(CGFloat)size {
    UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, size, size)];
    v.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.32];
    v.layer.cornerRadius = size * 0.5;
    v.layer.borderWidth = 1.2;
    v.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.65].CGColor;
    v.userInteractionEnabled = NO;
    return v;
}

- (PadButton *)addButtonKey:(NSString *)key
                      title:(NSString *)title
                   subtitle:(NSString *)subtitle
                       mask:(uint32_t)mask
                       size:(CGSize)size
                     accent:(UIColor *)accent
                     isPill:(BOOL)isPill {
    PadButton *btn = [[PadButton alloc] initWithKey:key
                                              title:title
                                           subtitle:subtitle
                                               mask:mask
                                               size:size
                                             accent:accent
                                             isPill:isPill];
    [self.buttons addObject:btn];
    [self addSubview:btn];
    return btn;
}

- (void)buildButtons {
    UIColor *psBlue = [UIColor colorWithRed:0.38 green:0.68 blue:1.0 alpha:1.0];
    UIColor *psRed = [UIColor colorWithRed:1.0 green:0.42 blue:0.42 alpha:1.0];
    UIColor *psPink = [UIColor colorWithRed:0.95 green:0.52 blue:0.85 alpha:1.0];
    UIColor *psGreen = [UIColor colorWithRed:0.35 green:0.90 blue:0.62 alpha:1.0];
    UIColor *amber = [UIColor colorWithRed:1.0 green:0.74 blue:0.25 alpha:1.0];
    UIColor *crimson = [UIColor colorWithRed:1.0 green:0.36 blue:0.32 alpha:1.0];
    UIColor *neutral = [UIColor colorWithWhite:0.92 alpha:1.0];

    // 0..3: PlayStation face buttons
    [self addButtonKey:@"cross" title:@"×" subtitle:nil mask:0x4000u size:CGSizeMake(52, 52) accent:psBlue isPill:NO];
    [self addButtonKey:@"circle" title:@"○" subtitle:nil mask:0x2000u size:CGSizeMake(52, 52) accent:psRed isPill:NO];
    [self addButtonKey:@"square" title:@"□" subtitle:nil mask:0x8000u size:CGSizeMake(52, 52) accent:psPink isPill:NO];
    [self addButtonKey:@"triangle" title:@"△" subtitle:nil mask:0x1000u size:CGSizeMake(52, 52) accent:psGreen isPill:NO];

    // 4..5: Ergonomic thumb Combat buttons (Aim L2 toggle + Fire R2 with drag-aim)
    PadButton *aimThumb = [self addButtonKey:@"aim"
                                       title:@"AIM"
                                    subtitle:@"L2"
                                        mask:0x100u
                                        size:CGSizeMake(56, 56)
                                      accent:amber
                                      isPill:NO];
    aimThumb.isAimToggleButton = YES;

    PadButton *fireThumb = [self addButtonKey:@"fire"
                                        title:@"FIRE"
                                     subtitle:@"R2"
                                         mask:0x200u
                                         size:CGSizeMake(62, 62)
                                       accent:crimson
                                       isPill:NO];
    fireThumb.allowDragAim = YES;

    // 6..9: Top shoulder/trigger pills (claw-friendly)
    [self addButtonKey:@"l2_top" title:@"L2" subtitle:nil mask:0x100u size:CGSizeMake(58, 34) accent:amber isPill:YES];
    [self addButtonKey:@"l1_top" title:@"L1 RUN" subtitle:nil mask:0x400u size:CGSizeMake(68, 34) accent:neutral isPill:YES];
    [self addButtonKey:@"r1_top" title:@"R1" subtitle:nil mask:0x800u size:CGSizeMake(56, 34) accent:neutral isPill:YES];
    PadButton *r2Top = [self addButtonKey:@"r2_top" title:@"R2" subtitle:nil mask:0x200u size:CGSizeMake(58, 34) accent:crimson isPill:YES];
    r2Top.allowDragAim = YES;

    // 10..13: D-pad (weapons / medkit / throwables)
    [self addButtonKey:@"dpad_up" title:@"▲" subtitle:nil mask:0x10u size:CGSizeMake(38, 38) accent:neutral isPill:NO];
    [self addButtonKey:@"dpad_right" title:@"▶" subtitle:nil mask:0x20u size:CGSizeMake(38, 38) accent:neutral isPill:NO];
    [self addButtonKey:@"dpad_down" title:@"▼" subtitle:nil mask:0x40u size:CGSizeMake(38, 38) accent:neutral isPill:NO];
    [self addButtonKey:@"dpad_left" title:@"◀" subtitle:nil mask:0x80u size:CGSizeMake(38, 38) accent:neutral isPill:NO];

    // 14..17: Utility buttons (L3, R3 Flashlight, Options, Touchpad/Backpack)
    [self addButtonKey:@"l3" title:@"L3" subtitle:nil mask:0x2u size:CGSizeMake(44, 32) accent:neutral isPill:YES];
    [self addButtonKey:@"r3" title:@"R3 ☀" subtitle:nil mask:0x4u size:CGSizeMake(54, 32) accent:neutral isPill:YES];
    [self addButtonKey:@"opt" title:@"OPT" subtitle:nil mask:0x8u size:CGSizeMake(52, 30) accent:neutral isPill:YES];
    [self addButtonKey:@"pad" title:@"BAG" subtitle:nil mask:0x100000u size:CGSizeMake(52, 30) accent:neutral isPill:YES];

    // 18: Thumb Sprint shortcut next to left stick
    [self addButtonKey:@"run_thumb" title:@"RUN" subtitle:nil mask:0x400u size:CGSizeMake(54, 34) accent:neutral isPill:YES];
}

- (void)buildMenuButton {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    [btn setTitle:@"⚙ HUD" forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor colorWithWhite:0.95 alpha:0.92] forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    btn.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.09 alpha:0.48];
    btn.layer.cornerRadius = 14;
    btn.layer.borderWidth = 1.2;
    btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    [btn addTarget:self action:@selector(onMenuButtonTap) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:btn];
    self.menuButton = btn;
}

- (void)onMenuButtonTap {
    if (self.editingLayout) {
        [self setEditingLayout:NO];
        [self savePreferences];
        return;
    }
    [self.delegate touchOverlayDidRequestMenu:self];
}

- (void)setEditingLayout:(BOOL)editing {
    _editingLayout = editing;
    [self.menuButton setTitle:(editing ? @"✓ DONE" : @"⚙ HUD") forState:UIControlStateNormal];
    self.menuButton.layer.borderColor =
        editing ? [UIColor colorWithRed:0.35 green:0.90 blue:0.62 alpha:0.95].CGColor
                : [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    for (PadButton *b in self.buttons) {
        b.held = NO;
        b.activeTouch = nil;
        b.layer.borderWidth = editing ? 2.2 : 1.4;
        if (editing) {
            b.layer.borderColor = [UIColor colorWithRed:0.35 green:0.90 blue:0.62 alpha:0.95].CGColor;
        } else {
            [b updateAppearance];
        }
    }
    if (editing) {
        self.leftTouch = nil;
        self.cameraTouch = nil;
        self.lx = self.ly = self.rx = self.ry = 128;
        [self pushInputState];
    }
    if (!self.editBanner && editing) {
        UILabel *banner = [[UILabel alloc] init];
        banner.text = @"Drag any button to reposition • Tap ✓ DONE to save";
        banner.textColor = [UIColor whiteColor];
        banner.backgroundColor = [UIColor colorWithRed:0.08 green:0.35 blue:0.22 alpha:0.88];
        banner.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        banner.textAlignment = NSTextAlignmentCenter;
        banner.layer.cornerRadius = 12;
        banner.clipsToBounds = YES;
        [self addSubview:banner];
        self.editBanner = banner;
    }
    if (self.editBanner) {
        self.editBanner.hidden = !editing;
        [self setNeedsLayout];
    }
    [self.delegate touchOverlay:self didChangeFpsHud:(!editing && self.showFpsHud)];
}

- (void)resetCustomLayout {
    [self.customCenters removeAllObjects];
    [self savePreferences];
    [self setNeedsLayout];
}

- (void)pulsePortSettingsCombo {
    self.pulseMask = (0x400u | 0x800u | 0x100000u);
    [self pushInputState];
    __weak TouchOverlayView *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(160 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        __strong TouchOverlayView *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.pulseMask = 0;
        [strongSelf pushInputState];
    });
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    if (w < 10 || h < 10) return;

    UIEdgeInsets safe = self.safeAreaInsets;
    CGFloat left = safe.left + 12;
    CGFloat right = w - safe.right - 12;
    CGFloat top = safe.top + 10;
    CGFloat bottom = h - safe.bottom - 12;
    CGFloat s = self.buttonScale;

    // Resting left stick position (floating origin snaps to thumb on touch)
    self.leftRestCenter = CGPointMake(left + 78, bottom - 78);
    if (!self.leftTouch) {
        self.leftStickBase.center = self.leftRestCenter;
        self.leftStickKnob.center = CGPointMake(self.leftStickBase.bounds.size.width * 0.5,
                                                self.leftStickBase.bounds.size.height * 0.5);
    }

    auto place = ^(NSUInteger idx, CGFloat defaultCx, CGFloat defaultCy) {
        PadButton *b = self.buttons[idx];
        CGFloat bw = round(b.baseSize.width * s);
        CGFloat bh = round(b.baseSize.height * s);
        CGFloat cx = defaultCx;
        CGFloat cy = defaultCy;
        NSArray<NSNumber *> *custom = self.customCenters[b.key];
        if (custom.count == 2) {
            cx = (CGFloat)custom[0].doubleValue * w;
            cy = (CGFloat)custom[1].doubleValue * h;
        }
        b.transform = CGAffineTransformIdentity;
        b.frame = CGRectMake(cx - bw * 0.5, cy - bh * 0.5, bw, bh);
        if (b.held) b.transform = CGAffineTransformMakeScale(0.92, 0.92);
    };

    // Face diamond (bottom-right, spacious & ergonomic)
    CGFloat fx = right - 78 * s, fy = bottom - 92 * s, fstep = 52 * s;
    place(0, fx, fy + fstep);              // Cross
    place(1, fx + fstep, fy);              // Circle
    place(2, fx - fstep, fy);              // Square
    place(3, fx, fy - fstep);              // Triangle

    // Combat Aim (L2) + Fire (R2) right next to face diamond for 2-thumb play
    place(4, right - 186 * s, bottom - 52 * s);   // AIM (L2 toggle)
    place(5, right - 186 * s, bottom - 124 * s);  // FIRE (R2 + drag aim)

    // Top-left claw row
    place(6, left + 36, top + 20);                // L2 hold
    place(7, left + 106, top + 20);               // L1 sprint
    place(14, left + 170, top + 20);              // L3

    // Top-right claw row
    place(9, right - 36, top + 20);               // R2
    place(8, right - 102, top + 20);              // R1 (Listen)
    place(15, right - 166, top + 20);             // R3 (Flashlight)

    // D-pad (mid-left, above left stick)
    CGFloat dx = left + 56, dy = top + 106, dstep = 38 * s;
    place(10, dx, dy - dstep);                    // Up
    place(11, dx + dstep, dy);                    // Right
    place(12, dx, dy + dstep);                    // Down
    place(13, dx - dstep, dy);                    // Left

    // Top-center utility bar: BAG (PAD) | ⚙ HUD | OPT
    self.menuButton.frame = CGRectMake(w * 0.5 - 32, top + 5, 64, 28);
    place(17, w * 0.5 - 66, top + 19);            // BAG (Touchpad)
    place(16, w * 0.5 + 66, top + 19);            // OPT (Pause)

    // Thumb Sprint pill beside left stick
    place(18, left + 162, bottom - 34);           // RUN (L1)

    if (self.editBanner) {
        self.editBanner.frame = CGRectMake(w * 0.5 - 190, top + 40, 380, 28);
    }
}

- (PadButton *)hitTestButtonAt:(CGPoint)p excludeActive:(BOOL)excludeActive {
    PadButton *best = nil;
    CGFloat bestDist = 1e9;
    for (PadButton *b in self.buttons) {
        if (excludeActive && b.activeTouch != nil) continue;
        CGRect hitRect = CGRectInset(b.frame, -8, -8);
        if (CGRectContainsPoint(hitRect, p)) {
            CGFloat d = hypot(p.x - b.center.x, p.y - b.center.y);
            if (d < bestDist) {
                bestDist = d;
                best = b;
            }
        }
    }
    return best;
}

- (void)triggerHaptic {
    if (!self.hapticsEnabled) return;
    [self.haptic impactOccurredWithIntensity:0.55];
    [self.haptic prepare];
}

- (void)updateLeftStickWithPoint:(CGPoint)p {
    CGFloat dx = p.x - self.leftOrigin.x;
    CGFloat dy = p.y - self.leftOrigin.y;
    CGFloat radius = 52.0;
    CGFloat dist = hypot(dx, dy);
    if (dist > radius) {
        dx = dx / dist * radius;
        dy = dy / dist * radius;
        dist = radius;
    }
    CGFloat half = self.leftStickBase.bounds.size.width * 0.5;
    self.leftStickKnob.center = CGPointMake(half + dx, half + dy);

    // Subtle deadzone + non-linear precision curve for stealth walking
    CGFloat deadzone = 4.0;
    if (dist <= deadzone) {
        self.lx = 128;
        self.ly = 128;
        return;
    }
    CGFloat norm = (dist - deadzone) / (radius - deadzone);
    CGFloat curved = 0.35 * norm + 0.65 * norm * norm;
    CGFloat nx = (dx / dist) * curved;
    CGFloat ny = (dy / dist) * curved;
    self.lx = (uint8_t)lround(128.0 + nx * 127.0);
    self.ly = (uint8_t)lround(128.0 + ny * 127.0);
}

- (void)updateRightVirtualStickWithPoint:(CGPoint)p {
    CGFloat dx = p.x - self.camOrigin.x;
    CGFloat dy = p.y - self.camOrigin.y;
    CGFloat radius = 50.0;
    CGFloat dist = hypot(dx, dy);
    if (dist > radius) {
        dx = dx / dist * radius;
        dy = dy / dist * radius;
        dist = radius;
    }
    CGFloat half = self.rightStickBase.bounds.size.width * 0.5;
    self.rightStickKnob.center = CGPointMake(half + dx, half + dy);

    CGFloat deadzone = 4.0;
    if (dist <= deadzone) {
        self.rx = 128;
        self.ry = 128;
        return;
    }
    CGFloat norm = (dist - deadzone) / (radius - deadzone);
    CGFloat curved = (0.30 * norm + 0.70 * norm * norm) * fminf(1.5f, self.cameraSensitivity);
    if (curved > 1.0) curved = 1.0;
    CGFloat nx = (dx / dist) * curved;
    CGFloat ny = (dy / dist) * curved;
    self.rx = (uint8_t)lround(128.0 + nx * 127.0);
    self.ry = (uint8_t)lround(128.0 + ny * 127.0);
}

- (void)pushInputState {
    uint32_t mask = self.pulseMask;
    for (PadButton *b in self.buttons) {
        if (b.held || b.latched) mask |= b.mask;
    }
    if (self.aimLatched) mask |= 0x100u;

    ios_touch_set_buttons(mask);
    ios_touch_set_sticks(self.lx, self.ly, self.rx, self.ry);
    ios_touch_set_triggers((mask & 0x100u) ? 255 : 0, (mask & 0x200u) ? 255 : 0);
}

- (void)tickFrame {
    if (self.editingLayout || !self.swipeCameraMode) return;

    if (self.cameraTouch) {
        // Convert accumulated touch delta per frame into DualShock 4 right-stick velocity
        CGFloat dx = self.camDeltaX;
        CGFloat dy = self.camDeltaY;
        self.camDeltaX = 0;
        self.camDeltaY = 0;

        // ~16 pt per 60Hz frame at 1.0x sensitivity = full stick deflection
        CGFloat gain = 7.8 * (CGFloat)self.cameraSensitivity;
        // Slightly finer precision while aiming (L2)
        BOOL aiming = self.aimLatched;
        if (!aiming) {
            for (PadButton *b in self.buttons) {
                if (b.held && (b.mask & 0x100u)) {
                    aiming = YES;
                    break;
                }
            }
        }
        if (aiming) gain *= 0.65;

        CGFloat targetX = dx * gain;
        CGFloat targetY = dy * gain;
        self.camVelX = self.camVelX * 0.35 + targetX * 0.65;
        self.camVelY = self.camVelY * 0.35 + targetY * 0.65;

        if (fabs(self.camVelX) < 0.7) self.camVelX = 0;
        if (fabs(self.camVelY) < 0.7) self.camVelY = 0;

        CGFloat cx = fmax(-127.0, fmin(127.0, self.camVelX));
        CGFloat cy = fmax(-127.0, fmin(127.0, self.camVelY));
        uint8_t newRx = (uint8_t)lround(128.0 + cx);
        uint8_t newRy = (uint8_t)lround(128.0 + cy);
        if (newRx != self.rx || newRy != self.ry) {
            self.rx = newRx;
            self.ry = newRy;
            [self pushInputState];
        }
    } else if (self.rx != 128 || self.ry != 128) {
        self.camVelX = 0;
        self.camVelY = 0;
        self.rx = 128;
        self.ry = 128;
        [self pushInputState];
    }
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (self.editingLayout) {
        UITouch *t = touches.anyObject;
        if (!t || self.editDragTouch) return;
        CGPoint p = [t locationInView:self];
        PadButton *hit = [self hitTestButtonAt:p excludeActive:NO];
        if (hit) {
            self.editDragTouch = t;
            self.editDragButton = hit;
            hit.center = p;
        }
        return;
    }

    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    UIEdgeInsets safe = self.safeAreaInsets;

    for (UITouch *t in touches) {
        CGPoint p = [t locationInView:self];
        PadButton *hit = [self hitTestButtonAt:p excludeActive:YES];
        if (hit) {
            [self triggerHaptic];
            if (hit.isAimToggleButton && self.aimToggleMode) {
                self.aimLatched = !self.aimLatched;
                hit.latched = self.aimLatched;
                hit.activeTouch = t;
                hit.held = YES;
            } else {
                hit.activeTouch = t;
                hit.held = YES;
                if (hit.mask == 0x8u || hit.mask == 0x100000u) {
                    self.aimLatched = NO;
                    for (PadButton *b in self.buttons) {
                        if (b.isAimToggleButton) b.latched = NO;
                    }
                }
            }
            // Allow dragging the Fire button to steer camera while shooting
            if (hit.allowDragAim && !self.cameraTouch && self.swipeCameraMode) {
                self.cameraTouch = t;
                self.camOrigin = p;
                self.camLastPoint = p;
                self.camDeltaX = 0;
                self.camDeltaY = 0;
            }
            continue;
        }

        // Open left half -> Floating dynamic left stick
        if (p.x < w * 0.45 && !self.leftTouch) {
            self.leftTouch = t;
            CGFloat pad = 64.0;
            CGFloat ox = fmax(safe.left + pad, fmin(w * 0.45 - 20, p.x));
            CGFloat oy = fmax(safe.top + pad, fmin(h - safe.bottom - pad, p.y));
            self.leftOrigin = CGPointMake(ox, oy);
            self.leftStickBase.center = self.leftOrigin;
            self.leftStickBase.alpha = self.hudOpacity;
            [self updateLeftStickWithPoint:p];
            continue;
        }

        // Open right half -> Full-area swipe camera or floating virtual right stick
        if (!self.cameraTouch) {
            self.cameraTouch = t;
            self.camOrigin = p;
            self.camLastPoint = p;
            self.camDeltaX = 0;
            self.camDeltaY = 0;
            if (!self.swipeCameraMode) {
                self.rightStickBase.hidden = NO;
                self.rightStickBase.center = p;
                [self updateRightVirtualStickWithPoint:p];
            }
        }
    }

    [self pushInputState];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (self.editingLayout) {
        if (self.editDragTouch && self.editDragButton && [touches containsObject:self.editDragTouch]) {
            CGPoint p = [self.editDragTouch locationInView:self];
            CGFloat w = self.bounds.size.width;
            CGFloat h = self.bounds.size.height;
            p.x = fmax(24, fmin(w - 24, p.x));
            p.y = fmax(24, fmin(h - 24, p.y));
            self.editDragButton.center = p;
            self.customCenters[self.editDragButton.key] = @[ @(p.x / w), @(p.y / h) ];
        }
        return;
    }

    BOOL changed = NO;
    for (UITouch *t in touches) {
        CGPoint p = [t locationInView:self];
        if (t == self.leftTouch) {
            [self updateLeftStickWithPoint:p];
            changed = YES;
        }
        if (t == self.cameraTouch) {
            if (self.swipeCameraMode) {
                self.camDeltaX += (p.x - self.camLastPoint.x);
                self.camDeltaY += (p.y - self.camLastPoint.y);
                self.camLastPoint = p;
            } else {
                [self updateRightVirtualStickWithPoint:p];
                changed = YES;
            }
        }
    }
    if (changed) [self pushInputState];
}

- (void)endTouches:(NSSet<UITouch *> *)touches {
    if (self.editingLayout) {
        if (self.editDragTouch && [touches containsObject:self.editDragTouch]) {
            self.editDragTouch = nil;
            self.editDragButton = nil;
        }
        return;
    }

    for (UITouch *t in touches) {
        for (PadButton *b in self.buttons) {
            if (b.activeTouch == t) {
                b.activeTouch = nil;
                b.held = NO;
            }
        }
        if (t == self.leftTouch) {
            self.leftTouch = nil;
            self.lx = 128;
            self.ly = 128;
            self.leftStickBase.center = self.leftRestCenter;
            self.leftStickBase.alpha = self.hudOpacity * 0.55f;
            self.leftStickKnob.center = CGPointMake(self.leftStickBase.bounds.size.width * 0.5,
                                                    self.leftStickBase.bounds.size.height * 0.5);
        }
        if (t == self.cameraTouch) {
            self.cameraTouch = nil;
            self.camDeltaX = 0;
            self.camDeltaY = 0;
            self.camVelX = 0;
            self.camVelY = 0;
            self.rx = 128;
            self.ry = 128;
            self.rightStickBase.hidden = YES;
        }
    }
    [self pushInputState];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    [self endTouches:touches];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    [self endTouches:touches];
}

@end

// In-game translucent settings card for tuning touch controls on the fly.
@interface ControlsMenuView : UIView
@property(nonatomic, weak) TouchOverlayView *overlay;
@property(nonatomic, strong) UISegmentedControl *camModeSeg;
@property(nonatomic, strong) UISegmentedControl *aimModeSeg;
@property(nonatomic, strong) UISlider *sensSlider;
@property(nonatomic, strong) UILabel *sensValue;
@property(nonatomic, strong) UISlider *opacitySlider;
@property(nonatomic, strong) UILabel *opacityValue;
@property(nonatomic, strong) UISlider *scaleSlider;
@property(nonatomic, strong) UILabel *scaleValue;
@property(nonatomic, strong) UISwitch *hapticsSwitch;
@property(nonatomic, strong) UISwitch *fpsHudSwitch;
@end

@implementation ControlsMenuView

- (instancetype)initWithOverlay:(TouchOverlayView *)overlay frame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.overlay = overlay;
        self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        self.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.62];

        UIView *card = [[UIView alloc] init];
        card.translatesAutoresizingMaskIntoConstraints = NO;
        card.backgroundColor = [UIColor colorWithRed:0.10 green:0.11 blue:0.14 alpha:0.96];
        card.layer.cornerRadius = 18;
        card.layer.borderWidth = 1.0;
        card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
        [self addSubview:card];

        UIScrollView *scroll = [[UIScrollView alloc] init];
        scroll.translatesAutoresizingMaskIntoConstraints = NO;
        [card addSubview:scroll];

        UIStackView *stack = [[UIStackView alloc] init];
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        stack.axis = UILayoutConstraintAxisVertical;
        stack.spacing = 10;
        [scroll addSubview:stack];

        UILabel *title = [[UILabel alloc] init];
        title.text = @"Touch Controls Settings";
        title.textColor = [UIColor whiteColor];
        title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
        title.textAlignment = NSTextAlignmentCenter;
        [stack addArrangedSubview:title];

        // Camera Mode
        self.camModeSeg = [[UISegmentedControl alloc] initWithItems:@[ @"Swipe Look", @"Virtual Stick" ]];
        self.camModeSeg.selectedSegmentIndex = overlay.swipeCameraMode ? 0 : 1;
        [self.camModeSeg addTarget:self action:@selector(onSettingChanged) forControlEvents:UIControlEventValueChanged];
        [stack addArrangedSubview:[self rowWithLabel:@"Camera" control:self.camModeSeg]];

        // Aim L2 Mode
        self.aimModeSeg = [[UISegmentedControl alloc] initWithItems:@[ @"Toggle Aim", @"Hold Aim" ]];
        self.aimModeSeg.selectedSegmentIndex = overlay.aimToggleMode ? 0 : 1;
        [self.aimModeSeg addTarget:self action:@selector(onSettingChanged) forControlEvents:UIControlEventValueChanged];
        [stack addArrangedSubview:[self rowWithLabel:@"Aim (L2)" control:self.aimModeSeg]];

        // Sensitivity
        UILabel *sv = nil;
        self.sensSlider = [self sliderMin:0.4f max:2.5f value:overlay.cameraSensitivity valueLabel:&sv format:@"%.2fx"];
        self.sensValue = sv;
        [stack addArrangedSubview:[self sliderRow:@"Sensitivity" slider:self.sensSlider valueLabel:sv]];

        // Opacity
        UILabel *ov = nil;
        self.opacitySlider = [self sliderMin:0.2f max:1.0f value:overlay.hudOpacity valueLabel:&ov format:@"%.0f%%"];
        self.opacityValue = ov;
        [stack addArrangedSubview:[self sliderRow:@"HUD Opacity" slider:self.opacitySlider valueLabel:ov]];

        // Button Scale
        UILabel *scv = nil;
        self.scaleSlider = [self sliderMin:0.8f max:1.3f value:overlay.buttonScale valueLabel:&scv format:@"%.0f%%"];
        self.scaleValue = scv;
        [stack addArrangedSubview:[self sliderRow:@"Button Size" slider:self.scaleSlider valueLabel:scv]];

        // Haptics
        self.hapticsSwitch = [[UISwitch alloc] init];
        self.hapticsSwitch.on = overlay.hapticsEnabled;
        [self.hapticsSwitch addTarget:self action:@selector(onSettingChanged) forControlEvents:UIControlEventValueChanged];
        [stack addArrangedSubview:[self rowWithLabel:@"Touch Haptics" control:self.hapticsSwitch]];

        // FPS HUD Bar
        self.fpsHudSwitch = [[UISwitch alloc] init];
        self.fpsHudSwitch.on = overlay.showFpsHud;
        [self.fpsHudSwitch addTarget:self action:@selector(onSettingChanged) forControlEvents:UIControlEventValueChanged];
        [stack addArrangedSubview:[self rowWithLabel:@"FPS HUD Bar" control:self.fpsHudSwitch]];

        // Action Buttons Row 1: Edit Layout & Reset Layout
        UIStackView *layoutRow = [[UIStackView alloc] init];
        layoutRow.axis = UILayoutConstraintAxisHorizontal;
        layoutRow.distribution = UIStackViewDistributionFillEqually;
        layoutRow.spacing = 8;
        [layoutRow addArrangedSubview:[self actionButton:@"Move Buttons"
                                                   color:[UIColor colorWithRed:0.20 green:0.55 blue:0.95 alpha:1.0]
                                                  action:@selector(onEditLayout)]];
        [layoutRow addArrangedSubview:[self actionButton:@"Reset Layout"
                                                   color:[UIColor colorWithWhite:0.28 alpha:1.0]
                                                  action:@selector(onResetLayout)]];
        [stack addArrangedSubview:layoutRow];

        // Action Buttons Row 2: TLOU Port Settings & Close
        UIStackView *bottomRow = [[UIStackView alloc] init];
        bottomRow.axis = UILayoutConstraintAxisHorizontal;
        bottomRow.distribution = UIStackViewDistributionFillEqually;
        bottomRow.spacing = 8;
        [bottomRow addArrangedSubview:[self actionButton:@"Port Menu (FPS)"
                                                   color:[UIColor colorWithRed:0.32 green:0.30 blue:0.45 alpha:1.0]
                                                  action:@selector(onPortMenu)]];
        [bottomRow addArrangedSubview:[self actionButton:@"Close"
                                                   color:[UIColor colorWithRed:0.22 green:0.68 blue:0.44 alpha:1.0]
                                                  action:@selector(onClose)]];
        [stack addArrangedSubview:bottomRow];

        [NSLayoutConstraint activateConstraints:@[
            [card.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [card.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [card.widthAnchor constraintEqualToConstant:430],
            [card.heightAnchor constraintLessThanOrEqualToAnchor:self.heightAnchor multiplier:0.90],
            [card.heightAnchor constraintGreaterThanOrEqualToConstant:310],

            [scroll.topAnchor constraintEqualToAnchor:card.topAnchor constant:12],
            [scroll.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12],
            [scroll.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
            [scroll.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],

            [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
            [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
            [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
            [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
            [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
        ]];

        [self updateLabels];
    }
    return self;
}

- (UIView *)rowWithLabel:(NSString *)text control:(UIView *)ctrl {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 10;
    UILabel *lbl = [[UILabel alloc] init];
    lbl.text = text;
    lbl.textColor = [UIColor colorWithWhite:0.90 alpha:1.0];
    lbl.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    [lbl setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [row addArrangedSubview:lbl];
    [row addArrangedSubview:ctrl];
    return row;
}

- (UISlider *)sliderMin:(float)minV max:(float)maxV value:(float)val valueLabel:(UILabel *__strong *)outLbl format:(NSString *)fmt {
    (void)fmt;
    UISlider *sl = [[UISlider alloc] init];
    sl.minimumValue = minV;
    sl.maximumValue = maxV;
    sl.value = val;
    [sl addTarget:self action:@selector(onSettingChanged) forControlEvents:UIControlEventValueChanged];
    UILabel *lbl = [[UILabel alloc] init];
    lbl.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    lbl.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
    lbl.textAlignment = NSTextAlignmentRight;
    [lbl.widthAnchor constraintEqualToConstant:48].active = YES;
    if (outLbl) *outLbl = lbl;
    return sl;
}

- (UIView *)sliderRow:(NSString *)text slider:(UISlider *)sl valueLabel:(UILabel *)valLbl {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 8;
    UILabel *lbl = [[UILabel alloc] init];
    lbl.text = text;
    lbl.textColor = [UIColor colorWithWhite:0.90 alpha:1.0];
    lbl.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    [lbl.widthAnchor constraintEqualToConstant:96].active = YES;
    [row addArrangedSubview:lbl];
    [row addArrangedSubview:sl];
    [row addArrangedSubview:valLbl];
    return row;
}

- (UIButton *)actionButton:(NSString *)title color:(UIColor *)color action:(SEL)sel {
    UIButtonConfiguration *cfg = [UIButtonConfiguration filledButtonConfiguration];
    cfg.title = title;
    cfg.baseBackgroundColor = color;
    cfg.baseForegroundColor = [UIColor whiteColor];
    cfg.cornerStyle = UIButtonConfigurationCornerStyleMedium;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(8, 10, 8, 10);
    UIButton *btn = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    [btn addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)updateLabels {
    self.sensValue.text = [NSString stringWithFormat:@"%.2fx", self.sensSlider.value];
    self.opacityValue.text = [NSString stringWithFormat:@"%.0f%%", self.opacitySlider.value * 100.0f];
    self.scaleValue.text = [NSString stringWithFormat:@"%.0f%%", self.scaleSlider.value * 100.0f];
}

- (void)onSettingChanged {
    [self updateLabels];
    TouchOverlayView *ov = self.overlay;
    if (!ov) return;
    ov.swipeCameraMode = (self.camModeSeg.selectedSegmentIndex == 0);
    ov.aimToggleMode = (self.aimModeSeg.selectedSegmentIndex == 0);
    ov.cameraSensitivity = self.sensSlider.value;
    ov.hudOpacity = self.opacitySlider.value;
    ov.buttonScale = self.scaleSlider.value;
    ov.hapticsEnabled = self.hapticsSwitch.on;
    ov.showFpsHud = self.fpsHudSwitch.on;
    [ov applyPreferences];
    [ov savePreferences];
}

- (void)onEditLayout {
    [self.overlay setEditingLayout:YES];
    [self removeFromSuperview];
}

- (void)onResetLayout {
    [self.overlay resetCustomLayout];
}

- (void)onPortMenu {
    TouchOverlayView *ov = self.overlay;
    [self removeFromSuperview];
    [ov pulsePortSettingsCombo];
}

- (void)onClose {
    [self removeFromSuperview];
}

@end

static __weak UIView *g_touch_overlay;
static __weak UILabel *g_status_label;

extern "C" void ios_controller_connected_callback(bool connected) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_touch_overlay) g_touch_overlay.hidden = connected;
    });
}

extern "C" void ios_report_status(const char *message) {
    NSString *text = message ? [NSString stringWithUTF8String:message] : @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_status_label) g_status_label.text = text;
    });
}

static void *game_bootstrap_thread(void *arg) {
    (void)arg;
    pthread_setname_np("tlou_boot");
    static char arg0[] = "tlou-ios";
    static char *argv[] = {arg0, nullptr};
    tlou_main(1, argv);
    return nullptr;
}

@interface GameViewController : UIViewController <TouchOverlayDelegate>
@property(nonatomic, strong) MetalCanvasView *canvas;
@property(nonatomic, strong) TouchOverlayView *overlay;
@property(nonatomic, strong) PerfHudView *perfHud;
@property(nonatomic, strong) UIView *setupPanel;
@property(nonatomic, strong) UILabel *setupText;
@property(nonatomic, strong) CADisplayLink *displayLink;
@property(nonatomic, assign) BOOL started;
@end

@implementation GameViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];

    self.canvas = [[MetalCanvasView alloc] initWithFrame:self.view.bounds];
    self.canvas.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    CAMetalLayer *layer = (CAMetalLayer *)self.canvas.layer;
    layer.device = MTLCreateSystemDefaultDevice();
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = YES;
    CGFloat initialScale = self.traitCollection.displayScale > 0 ? self.traitCollection.displayScale : 3.0;
    layer.contentsScale = initialScale;
    [self.view addSubview:self.canvas];
    ios_set_metal_layer((__bridge void *)layer);

    self.overlay = [[TouchOverlayView alloc] initWithFrame:self.view.bounds];
    self.overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.overlay.delegate = self;
    [self.view addSubview:self.overlay];
    g_touch_overlay = self.overlay;

    self.perfHud = [[PerfHudView alloc] initWithFrame:CGRectZero];
    self.perfHud.hidden = !self.overlay.showFpsHud;
    [self.view addSubview:self.perfHud];

    self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(onDisplayLink:)];
    self.displayLink.preferredFrameRateRange = CAFrameRateRangeMake(60, 60, 60);
    [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];

    [self checkAndStart];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CAMetalLayer *layer = (CAMetalLayer *)self.canvas.layer;
    CGFloat scale = self.view.window.screen.nativeScale;
    if (scale <= 0) scale = self.traitCollection.displayScale;
    if (scale <= 0) scale = 3.0;
    layer.contentsScale = scale;
    layer.drawableSize = CGSizeMake(round(self.canvas.bounds.size.width * scale),
                                    round(self.canvas.bounds.size.height * scale));
    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGFloat hudW = MIN(318.0, self.view.bounds.size.width - safe.left - safe.right - 24.0);
    self.perfHud.frame = CGRectMake(round((self.view.bounds.size.width - hudW) * 0.5),
                                    safe.top + 48.0, hudW, 24.0);
}

- (void)onDisplayLink:(CADisplayLink *)link {
    [self.overlay tickFrame];
    [self.perfHud tickWithTimestamp:link.timestamp];
    ios_vsync_signal();
}

- (void)touchOverlayDidRequestMenu:(TouchOverlayView *)overlay {
    ControlsMenuView *menu = [[ControlsMenuView alloc] initWithOverlay:overlay frame:self.view.bounds];
    [self.view addSubview:menu];
}

- (void)touchOverlay:(TouchOverlayView *)overlay didChangeFpsHud:(BOOL)visible {
    (void)overlay;
    if (self.perfHud) self.perfHud.hidden = !visible || (self.setupPanel && !self.setupPanel.hidden);
}

- (BOOL)hasGameFiles {
    NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *docs = paths.firstObject ?: @"";
    NSString *gameDir = [docs stringByAppendingPathComponent:@"game"];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:gameDir withIntermediateDirectories:YES attributes:nil error:nil];

    BOOL hasData = [fm fileExistsAtPath:[gameDir stringByAppendingPathComponent:@"data.psarc"]] ||
                   [fm fileExistsAtPath:[gameDir stringByAppendingPathComponent:@"data.psarc.lz4b"]];
    const char *img = host_image_file();
    BOOL hasImage = img && [fm fileExistsAtPath:[NSString stringWithUTF8String:img]];
    return hasData && hasImage;
}

- (void)showSetupUI {
    if (!self.setupPanel) {
        UIView *panel = [[UIView alloc] initWithFrame:self.view.bounds];
        panel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        panel.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.96];

        UILabel *title = [[UILabel alloc] init];
        title.translatesAutoresizingMaskIntoConstraints = NO;
        title.text = @"The Last of Us (tlou-ios)";
        title.textColor = [UIColor whiteColor];
        title.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBold];
        title.textAlignment = NSTextAlignmentCenter;

        UILabel *body = [[UILabel alloc] init];
        body.translatesAutoresizingMaskIntoConstraints = NO;
        body.numberOfLines = 0;
        body.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
        body.font = [UIFont systemFontOfSize:15];
        body.textAlignment = NSTextAlignmentCenter;
        body.text = @"Game files not found yet.\n\n"
                     "1. Open the iOS Files app -> On My iPhone -> tlou-ios -> game/\n"
                     "2. Copy your packed PS4 (CUSA00557 v1.11) game folder into game/\n"
                     "   (data.psarc / data.psarc.lz4b, patch.psarc, build/ps4/main/)\n"
                     "3. If image.bin was not bundled inside the IPA, place image.bin into game/\n\n"
                     "Logs will be written to Documents/log.txt.";
        self.setupText = body;
        g_status_label = body;

        UIButtonConfiguration *cfg = [UIButtonConfiguration filledButtonConfiguration];
        cfg.title = @"Check Files & Launch";
        cfg.baseBackgroundColor = [UIColor whiteColor];
        cfg.baseForegroundColor = [UIColor blackColor];
        cfg.cornerStyle = UIButtonConfigurationCornerStyleMedium;
        cfg.contentInsets = NSDirectionalEdgeInsetsMake(12, 24, 12, 24);
        UIButton *btn = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
        btn.translatesAutoresizingMaskIntoConstraints = NO;
        [btn addTarget:self action:@selector(checkAndStart) forControlEvents:UIControlEventTouchUpInside];

        [panel addSubview:title];
        [panel addSubview:body];
        [panel addSubview:btn];
        [NSLayoutConstraint activateConstraints:@[
            [title.centerXAnchor constraintEqualToAnchor:panel.centerXAnchor],
            [title.topAnchor constraintEqualToAnchor:panel.safeAreaLayoutGuide.topAnchor constant:36],
            [body.centerXAnchor constraintEqualToAnchor:panel.centerXAnchor],
            [body.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:18],
            [body.widthAnchor constraintLessThanOrEqualToAnchor:panel.widthAnchor multiplier:0.82],
            [btn.centerXAnchor constraintEqualToAnchor:panel.centerXAnchor],
            [btn.topAnchor constraintEqualToAnchor:body.bottomAnchor constant:24],
        ]];
        [self.view addSubview:panel];
        self.setupPanel = panel;
    }
    self.setupPanel.hidden = NO;
    self.overlay.hidden = YES;
    self.perfHud.hidden = YES;
}

- (void)checkAndStart {
    if (self.started) return;
    if (![self hasGameFiles]) {
        [self showSetupUI];
        return;
    }
    self.started = YES;
    if (self.setupPanel) self.setupPanel.hidden = YES;
    self.overlay.hidden = ([GCController controllers].count > 0);
    self.perfHud.hidden = !self.overlay.showFpsHud;

    pthread_t th;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, -2);
    pthread_attr_setstacksize(&attr, 4u << 20);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_create(&th, &attr, game_bootstrap_thread, nullptr);
    pthread_attr_destroy(&attr);
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
- (BOOL)shouldAutorotate { return YES; }

@end

@interface TLOUSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

@implementation TLOUSceneDelegate

- (void)scene:(UIScene *)scene
    willConnectToSession:(UISceneSession *)session
                 options:(UISceneConnectionOptions *)connectionOptions {
    (void)session;
    (void)connectionOptions;
    if (![scene isKindOfClass:[UIWindowScene class]]) return;
    UIWindowScene *windowScene = (UIWindowScene *)scene;
    UIApplication.sharedApplication.idleTimerDisabled = YES;
    self.window = [[UIWindow alloc] initWithWindowScene:windowScene];
    self.window.rootViewController = [[GameViewController alloc] init];
    [self.window makeKeyAndVisible];
}

- (void)sceneWillResignActive:(UIScene *)scene {
    (void)scene;
    ios_set_focused(false);
}

- (void)sceneDidBecomeActive:(UIScene *)scene {
    (void)scene;
    ios_set_focused(true);
}

@end

@interface TLOUAppDelegate : UIResponder <UIApplicationDelegate>
@end

@implementation TLOUAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    (void)launchOptions;
    application.idleTimerDisabled = YES;
    return YES;
}

- (UISceneConfiguration *)application:(UIApplication *)application
    configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession
                                   options:(UISceneConnectionOptions *)options {
    (void)application;
    (void)options;
    UISceneConfiguration *cfg = [[UISceneConfiguration alloc] initWithName:@"Default Configuration"
                                                              sessionRole:connectingSceneSession.role];
    cfg.delegateClass = [TLOUSceneDelegate class];
    return cfg;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([TLOUAppDelegate class]));
    }
}
