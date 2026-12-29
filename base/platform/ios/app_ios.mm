#include "ios_bridge.h"

#import <GameController/GameController.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>

#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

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

// Simple translucent virtual button for touch controls.
@interface PadButton : UIView
@property(nonatomic, assign) uint32_t mask;
@property(nonatomic, assign) BOOL held;
@property(nonatomic, strong) UILabel *label;
@end

@implementation PadButton
- (instancetype)initWithTitle:(NSString *)title mask:(uint32_t)mask frame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.mask = mask;
        self.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
        self.layer.cornerRadius = MIN(frame.size.width, frame.size.height) * 0.5;
        self.layer.borderWidth = 1.2;
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
        self.userInteractionEnabled = NO;

        UILabel *lbl = [[UILabel alloc] initWithFrame:self.bounds];
        lbl.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        lbl.text = title;
        lbl.textAlignment = NSTextAlignmentCenter;
        lbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.85];
        lbl.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        [self addSubview:lbl];
        self.label = lbl;
    }
    return self;
}
- (void)setHeld:(BOOL)held {
    if (_held == held) return;
    _held = held;
    self.backgroundColor = [UIColor colorWithWhite:1.0 alpha:held ? 0.38 : 0.14];
}
@end

// Full-screen multi-touch overlay: left thumbstick, right look-stick, and PS4 buttons.
@interface TouchOverlayView : UIView
@property(nonatomic, strong) NSMutableArray<PadButton *> *buttons;
@property(nonatomic, strong) UIView *leftStickBase;
@property(nonatomic, strong) UIView *leftStickKnob;
@property(nonatomic, strong) UIView *rightStickBase;
@property(nonatomic, strong) UIView *rightStickKnob;
@property(nonatomic, strong) UITouch *leftTouch;
@property(nonatomic, strong) UITouch *rightTouch;
@property(nonatomic, assign) CGPoint leftOrigin;
@property(nonatomic, assign) CGPoint rightOrigin;
@property(nonatomic, assign) uint8_t lx, ly, rx, ry;
@end

@implementation TouchOverlayView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.multipleTouchEnabled = YES;
        self.backgroundColor = [UIColor clearColor];
        self.buttons = [NSMutableArray array];
        self.lx = self.ly = self.rx = self.ry = 128;

        self.leftStickBase = [self makeStickRing:110];
        self.leftStickKnob = [self makeStickKnob:48];
        [self.leftStickBase addSubview:self.leftStickKnob];
        [self addSubview:self.leftStickBase];

        self.rightStickBase = [self makeStickRing:110];
        self.rightStickKnob = [self makeStickKnob:48];
        [self.rightStickBase addSubview:self.rightStickKnob];
        [self addSubview:self.rightStickBase];

        [self buildButtons];
    }
    return self;
}

- (UIView *)makeStickRing:(CGFloat)size {
    UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, size, size)];
    v.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    v.layer.cornerRadius = size * 0.5;
    v.layer.borderWidth = 1.5;
    v.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
    v.userInteractionEnabled = NO;
    return v;
}

- (UIView *)makeStickKnob:(CGFloat)size {
    UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, size, size)];
    v.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.28];
    v.layer.cornerRadius = size * 0.5;
    v.userInteractionEnabled = NO;
    return v;
}

- (void)addPadButton:(NSString *)title mask:(uint32_t)mask {
    PadButton *btn = [[PadButton alloc] initWithTitle:title mask:mask frame:CGRectMake(0, 0, 50, 50)];
    [self.buttons addObject:btn];
    [self addSubview:btn];
}

- (void)buildButtons {
    // Face buttons (Cross, Circle, Square, Triangle)
    [self addPadButton:@"×" mask:0x4000u];
    [self addPadButton:@"○" mask:0x2000u];
    [self addPadButton:@"□" mask:0x8000u];
    [self addPadButton:@"△" mask:0x1000u];

    // Shoulders & Triggers
    [self addPadButton:@"L2" mask:0x100u];
    [self addPadButton:@"L1" mask:0x400u];
    [self addPadButton:@"R1" mask:0x800u];
    [self addPadButton:@"R2" mask:0x200u];

    // D-pad
    [self addPadButton:@"▲" mask:0x10u];
    [self addPadButton:@"▶" mask:0x20u];
    [self addPadButton:@"▼" mask:0x40u];
    [self addPadButton:@"◀" mask:0x80u];

    // L3, R3, Options, Touchpad, Settings combo (L1 + R1 + Touch)
    [self addPadButton:@"L3" mask:0x2u];
    [self addPadButton:@"R3" mask:0x4u];
    [self addPadButton:@"OPT" mask:0x8u];
    [self addPadButton:@"PAD" mask:0x100000u];
    [self addPadButton:@"⚙" mask:(0x400u | 0x800u | 0x100000u)];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    UIEdgeInsets safe = self.safeAreaInsets;
    CGFloat left = safe.left + 16;
    CGFloat right = w - safe.right - 16;
    CGFloat top = safe.top + 12;
    CGFloat bottom = h - safe.bottom - 16;

    // Sticks
    self.leftStickBase.center = CGPointMake(left + 72, bottom - 72);
    self.leftStickKnob.center = CGPointMake(55, 55);
    self.rightStickBase.center = CGPointMake(right - 165, bottom - 68);
    self.rightStickKnob.center = CGPointMake(55, 55);

    auto place = ^(NSUInteger idx, CGFloat cx, CGFloat cy, CGFloat bw, CGFloat bh) {
        PadButton *b = self.buttons[idx];
        b.frame = CGRectMake(cx - bw * 0.5, cy - bh * 0.5, bw, bh);
        b.layer.cornerRadius = MIN(bw, bh) * 0.5;
    };

    // Face diamond on right side
    CGFloat fx = right - 68, fy = bottom - 95, step = 46;
    place(0, fx, fy + step, 48, 48);        // Cross
    place(1, fx + step, fy, 48, 48);        // Circle
    place(2, fx - step, fy, 48, 48);        // Square
    place(3, fx, fy - step, 48, 48);        // Triangle

    // Top shoulders/triggers
    place(4, left + 36, top + 24, 62, 36);  // L2
    place(5, left + 108, top + 24, 58, 36); // L1
    place(6, right - 108, top + 24, 58, 36);// R1
    place(7, right - 36, top + 24, 62, 36); // R2

    // Compact D-pad above left stick
    CGFloat dx = left + 56, dy = top + 102, dstep = 34;
    place(8, dx, dy - dstep, 36, 36);       // Up
    place(9, dx + dstep, dy, 36, 36);       // Right
    place(10, dx, dy + dstep, 36, 36);      // Down
    place(11, dx - dstep, dy, 36, 36);      // Left

    // L3 / R3
    place(12, left + 150, bottom - 32, 42, 34);  // L3
    place(13, right - 242, bottom - 32, 42, 34); // R3

    // Center-top Options, Touchpad, Settings
    place(14, w * 0.5 + 56, top + 22, 54, 30);   // OPT
    place(15, w * 0.5 - 56, top + 22, 54, 30);   // PAD
    place(16, w * 0.5, top + 22, 38, 30);        // Settings menu
}

- (void)updateStateWithEvent:(UIEvent *)event {
    NSSet<UITouch *> *all = [event allTouches];
    uint32_t mask = 0;

    for (PadButton *b in self.buttons) b.held = NO;

    for (UITouch *t in all) {
        if (t.phase == UITouchPhaseEnded || t.phase == UITouchPhaseCancelled) {
            if (t == self.leftTouch) {
                self.leftTouch = nil;
                self.lx = 128;
                self.ly = 128;
                self.leftStickKnob.center = CGPointMake(55, 55);
            }
            if (t == self.rightTouch) {
                self.rightTouch = nil;
                self.rx = 128;
                self.ry = 128;
                self.rightStickKnob.center = CGPointMake(55, 55);
            }
            continue;
        }

        CGPoint p = [t locationInView:self];

        // Check buttons first unless already bound to a stick
        BOOL hitButton = NO;
        if (t != self.leftTouch && t != self.rightTouch) {
            for (PadButton *b in self.buttons) {
                if (CGRectContainsPoint(CGRectInset(b.frame, -6, -6), p)) {
                    b.held = YES;
                    mask |= b.mask;
                    hitButton = YES;
                    break;
                }
            }
        }
        if (hitButton) continue;

        if (t == self.leftTouch || (!self.leftTouch && CGRectContainsPoint(CGRectInset(self.leftStickBase.frame, -28, -28), p))) {
            if (!self.leftTouch) {
                self.leftTouch = t;
                self.leftOrigin = self.leftStickBase.center;
            }
            CGFloat dx = p.x - self.leftOrigin.x;
            CGFloat dy = p.y - self.leftOrigin.y;
            CGFloat radius = 48.0;
            CGFloat dist = hypot(dx, dy);
            if (dist > radius) {
                dx = dx / dist * radius;
                dy = dy / dist * radius;
            }
            self.leftStickKnob.center = CGPointMake(55 + dx, 55 + dy);
            self.lx = (uint8_t)lround(128.0 + (dx / radius) * 127.0);
            self.ly = (uint8_t)lround(128.0 + (dy / radius) * 127.0);
        } else if (t == self.rightTouch || (!self.rightTouch && CGRectContainsPoint(CGRectInset(self.rightStickBase.frame, -34, -34), p))) {
            if (!self.rightTouch) {
                self.rightTouch = t;
                self.rightOrigin = self.rightStickBase.center;
            }
            CGFloat dx = p.x - self.rightOrigin.x;
            CGFloat dy = p.y - self.rightOrigin.y;
            CGFloat radius = 48.0;
            CGFloat dist = hypot(dx, dy);
            if (dist > radius) {
                dx = dx / dist * radius;
                dy = dy / dist * radius;
            }
            self.rightStickKnob.center = CGPointMake(55 + dx, 55 + dy);
            self.rx = (uint8_t)lround(128.0 + (dx / radius) * 127.0);
            self.ry = (uint8_t)lround(128.0 + (dy / radius) * 127.0);
        }
    }

    ios_touch_set_buttons(mask);
    ios_touch_set_sticks(self.lx, self.ly, self.rx, self.ry);
    ios_touch_set_triggers((mask & 0x100u) ? 255 : 0, (mask & 0x200u) ? 255 : 0);
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self updateStateWithEvent:event]; }
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self updateStateWithEvent:event]; }
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self updateStateWithEvent:event]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [self updateStateWithEvent:event]; }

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

@interface GameViewController : UIViewController
@property(nonatomic, strong) MetalCanvasView *canvas;
@property(nonatomic, strong) TouchOverlayView *overlay;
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
    layer.framebufferOnly = NO;
    CGFloat initialScale = self.traitCollection.displayScale > 0 ? self.traitCollection.displayScale : 3.0;
    layer.contentsScale = initialScale;
    [self.view addSubview:self.canvas];
    ios_set_metal_layer((__bridge void *)layer);

    self.overlay = [[TouchOverlayView alloc] initWithFrame:self.view.bounds];
    self.overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.overlay];
    g_touch_overlay = self.overlay;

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
}

- (void)onDisplayLink:(CADisplayLink *)link {
    (void)link;
    ios_vsync_signal();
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

    pthread_t th;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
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
