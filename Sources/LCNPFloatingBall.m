// LCNPFloatingBall.m
// LC原生插件（LC-iOSNative）
// 悬浮球：原液态玻璃白环红点外观（照三合一原球：内圈白环+中心红点，
// 默认 60pt，竖列图标跟随设置大小与球同大，大小/不透明度/贴边露半/
// 闲置隐藏/红点闪烁设置恢复，旧键名尊重旧存值）+ 新功能：
// - 单击展开/收起竖列（圆图标与球同大、同轴居中，默认排在球上方），
//   点当前软件留在该软件、点其他切换、首页回桌面，点后收起；
//   设置齿轮整链有意暂时隐藏（代码保留可恢复，当前竖列无齿轮）；
//   竖列应用图标右上角红叉、长按竖列应用图标都真关闭该应用
//   （长按只限竖列列表里的应用图标，别处长按不变）；
// - 双击只开应用切换卡、不展开竖列；长按 0.5 秒关闭全部应用回桌面（中等震动）；
// - 拖动松手按速度投影吸附左/右/上/下四边；
// - 闲置先贴边露半、再完全隐藏（0.25 秒淡出，Reduce Motion
//   时直接隐藏），摸屏幕任意处恢复。

#import "LCNPFloatingBall.h"
#import "LCNPCommon.h"
#import "LCNPDesktop.h"
#import "LCNPGuest.h"
#import "LCNPSettings.h"
#import "LCNPPet.h"
#import "LCNPLog.h"
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>


static const CGFloat LCNPFloatingButtonEdgeMargin = 8.0;
static const NSTimeInterval LCNPFloatingButtonLongPressDelay = 0.5;

typedef NS_ENUM(NSInteger, LCNPFloatingBallIdleStage) {
    LCNPFloatingBallIdleStageNormal = 0,
    LCNPFloatingBallIdleStageEdgePeek = 1,
    LCNPFloatingBallIdleStageHidden = 2,
};

typedef NS_ENUM(NSInteger, LCNPFloatingButtonEdge) {
    LCNPFloatingButtonEdgeLeft = 0,
    LCNPFloatingButtonEdgeRight = 1,
    LCNPFloatingButtonEdgeTop = 2,
    LCNPFloatingButtonEdgeBottom = 3,
};

#pragma mark - 触摸穿透窗口

/// 全屏悬浮窗口只在按钮/竖列处接触摸，其余穿透到客体，不挡应用操作。
/// 穿透前先旁听这一摸：闲置隐藏时窗口不真藏（球 alpha 为 0），
/// 摸任意处先经本窗口 hitTest 旁听唤回，再返回 nil 把触摸放给
/// 客体。这样多任务时宿主一侧就能唤回；单任务客体是独立
/// 进程，靠宿主同步到 global 的副本在客体内建球。
@interface LCNPFloatingWindow : UIWindow
@property (nonatomic, weak) UIView *ballView;
/// 球闲置完全隐藏（alpha 0）：球位触摸仍直达球本体，
/// 点击/长按一次到位（唤回+原手势），不被当球外触摸吞掉。
@property (nonatomic, assign) BOOL ballIdleHidden;
@property (nonatomic, weak) UIView *dockView;
@property (nonatomic, copy) void (^onOutsideTouch)(void);
@end

@implementation LCNPFloatingWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || self.alpha <= 0.01 || !self.userInteractionEnabled) {
        return nil;
    }
    for (UIView *candidate in @[self.dockView ?: [NSNull null],
                                 self.ballView ?: [NSNull null]]) {
        if (![candidate isKindOfClass:[UIView class]]) continue;
        UIView *view = (UIView *)candidate;
        BOOL hiddenBall = view == self.ballView && self.ballIdleHidden;
        if (view.hidden || (view.alpha <= 0.01 && !hiddenBall) ||
            view.superview == nil) continue;
        CGPoint local = [view convertPoint:point fromView:self];
        CGRect hitRect = CGRectInset(view.bounds, -6.0, -6.0);
        if (CGRectContainsPoint(hitRect, local)) {
            return [super hitTest:point withEvent:event] ?: view;
        }
    }
    // 球/竖列之外的触摸：旁听唤回/重置闲置计时，触摸照常穿透。
    // 只认真实触摸事件，布局/无障碍等无事件 hitTest 不误唤回。
    // 远程客体触摸路由时 hitTest 的 event 常为 nil，只认
    // UIEventTypeTouches 会永远旁听不到、球唤不回；放宽到
    // 无事件也登记，唤回侧只在闲置隐藏态动作防误触。
    if (self.onOutsideTouch != nil) {
        self.onOutsideTouch();
    }
    return nil;
}
@end

/// 竖列红叉：视觉 18pt 不变，命中区四周放大 10pt，
/// 手指点角上不落空（下方应用按钮不抢这一圈）。
@interface LCNPCloseButton : UIButton
@end

@implementation LCNPCloseButton
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return CGRectContainsPoint(CGRectInset(self.bounds, -10.0, -10.0),
                               point);
}
@end

#pragma mark - 按钮触摸视图（单一状态机入口）

@interface LCNPBallView : UIView
@property (nonatomic, copy) void (^onTouchesBegan)(NSSet<UITouch *> *touches, UIEvent *event);
@property (nonatomic, copy) void (^onTouchesMoved)(NSSet<UITouch *> *touches, UIEvent *event);
@property (nonatomic, copy) void (^onTouchesEnded)(NSSet<UITouch *> *touches, UIEvent *event);
@property (nonatomic, copy) void (^onTouchesCancelled)(NSSet<UITouch *> *touches, UIEvent *event);
@property (nonatomic, copy) void (^onAccessibilityActivate)(void);
@end

@implementation LCNPBallView
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.onTouchesBegan != nil) self.onTouchesBegan(touches, event);
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.onTouchesMoved != nil) self.onTouchesMoved(touches, event);
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.onTouchesEnded != nil) self.onTouchesEnded(touches, event);
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.onTouchesCancelled != nil) self.onTouchesCancelled(touches, event);
}
- (BOOL)accessibilityActivate {
    if (self.onAccessibilityActivate != nil) {
        self.onAccessibilityActivate();
        return YES;
    }
    return [super accessibilityActivate];
}
@end

/// 闲置隐藏后摸屏幕任意处唤回：全屏悬浮窗口 hitTest 旁听球外
/// 触摸后返回 nil 穿透客体（见 LCNPFloatingWindow），闲置隐藏
/// 时窗口不真藏、只把球淡到 alpha 0，宿主一侧即可唤回。
/// global 副本只为单任务客体内建球，多任务客体不靠它发
/// 通知。下面的 sendEvent 旁听与 Darwin 通知只作
/// 兜底：桌面触摸、经典客体、用户手动把插件放进客体文件夹时
/// 仍能唤回；不拦截、不改事件，不挡客体触摸。
@interface UIApplication (LCNPFloatingButtonTouch)
- (void)lcnp_floatingButtonSendEvent:(UIEvent *)event;
@end

static NSString *const LCNPFloatingBallGuestTouchNotification =
    @"com.boshao1996.LC-iOSNative.floatingBallGuestTouch";
/// 本进程是多任务客体：触摸只发跨进程通知，不在本进程找悬浮球。
static BOOL LCNPFloatingBallIsLiveProcessListener = NO;
/// sendEvent: 原实现（保存后直调，不用交换：重复装载交换会把钩子
/// 换回去失效，保存直调最多链式旁听两次，唤回幂等无害）。
static IMP LCNPFloatingBallOriginalSendEventIMP = NULL;

#pragma mark - 管理器

@interface LCNPFloatingBallManager () <UIGestureRecognizerDelegate>
@property (nonatomic, strong) LCNPFloatingWindow *window;
@property (nonatomic, strong) LCNPSceneRootViewController *rootViewController;
@property (nonatomic, strong) LCNPBallView *ball;
@property (nonatomic, assign) BOOL classicMode;
@property (nonatomic, assign) BOOL classicInstallRequested;
@property (nonatomic, assign) NSInteger classicInstallAttempts;
@property (nonatomic, assign) BOOL observingActive;
@property (nonatomic, assign) BOOL enabledCached;
@property (nonatomic, assign) BOOL idleHidden;
@property (nonatomic, assign) LCNPFloatingBallIdleStage idleStage;
@property (nonatomic, strong) UIVisualEffectView *ballGlassView;
@property (nonatomic, strong) CAShapeLayer *ballRingLayer;
@property (nonatomic, strong) UIView *ballRedDotView;
/// 宠物形象（选中宠物时盖住圆球外观，手势层不变）。
@property (nonatomic, strong) UIImageView *petImageView;
@property (nonatomic, strong) NSArray<UIImage *> *petFrames;
@property (nonatomic, strong) NSArray<NSNumber *> *petDelays;
@property (nonatomic, assign) NSUInteger petFrameIndex;
@property (nonatomic, strong) NSTimer *petTimer;
@property (nonatomic, assign) BOOL petActive;
@property (nonatomic, assign) BOOL petObserverInstalled;
@property (nonatomic, assign) CGFloat appliedBallDiameter;
@property (nonatomic, assign) NSInteger appliedRedDotBlink;
@property (nonatomic, strong) NSMutableArray<NSTimer *> *idleStageTimers;
@property (nonatomic, assign) LCNPFloatingButtonEdge edge;
/// 沿吸附边的中心位置比例（左/右边为 y/高，上/下边为 x/宽）。
@property (nonatomic, assign) CGFloat edgeRatio;
@property (nonatomic, strong) NSTimer *idleTimer;
@property (nonatomic, strong) NSTimer *longPressTimer;
@property (nonatomic, assign) BOOL longPressTriggered;
@property (nonatomic, assign) BOOL panning;
@property (nonatomic, assign) CGPoint panStartPoint;
@property (nonatomic, assign) CGPoint panOriginalCenter;
@property (nonatomic, assign) CGPoint panVelocity;
@property (nonatomic, assign) CGPoint lastMovePoint;
@property (nonatomic, assign) NSTimeInterval lastMoveTime;
@property (nonatomic, weak) UITouch *activeTouch;
@property (nonatomic, assign) CGPoint touchStartPoint;
@property (nonatomic, assign) BOOL touchMovedBeyondThreshold;
@property (nonatomic, assign) NSTimeInterval touchStartTime;
@property (nonatomic, strong) UIView *dockView;
@property (nonatomic, assign) BOOL dockExpanded;
@property (nonatomic, strong) NSArray<LCNPAppModel *> *dockApps;
@property (nonatomic, copy) NSString *dockSignature;
@property (nonatomic, strong) NSTimer *pendingSingleTapTimer;
@property (nonatomic, assign) NSTimeInterval lastDoubleTapTime;
/// 窗口 hitTest 旁听节流：一次触摸可能多次 hitTest，
/// 0.3 秒内只报一次，免反复重排闲置计时。
@property (nonatomic, assign) NSTimeInterval lastOutsideTouchNoteTime;
- (void)ballTouchesBegan:(NSSet<UITouch *> *)touches;
- (void)ballTouchesMoved:(NSSet<UITouch *> *)touches;
- (void)ballTouchesEnded:(NSSet<UITouch *> *)touches;
- (void)ballTouchesCancelled:(NSSet<UITouch *> *)touches;
- (void)performSingleTap;
- (void)performDoubleTap;
- (void)handleTap;
- (void)expandDock;
- (void)collapseDockAnimated:(BOOL)animated;
- (void)rebuildDockIfNeeded;
- (void)returnToDesktop;
- (void)noteScreenTouchBegan;
- (void)scheduleIdleHide;
- (void)cancelIdleTimers;
- (void)wakeFromIdleHidden;
- (CGFloat)ballDiameter;
- (void)applyBallAppearance;
- (void)refreshPetAppearance;
- (void)schedulePetFrame;
- (void)applyBallAlphaAnimated:(BOOL)animated;
- (void)startRedDotBlinkIfNeeded;
- (BOOL)ensureWindow;
- (void)installScreenTouchHook;
- (void)installWakeGestureOnHostWindows;
- (void)installWakeGestureOnView:(UIView *)view;
- (void)layoutBallAnimated:(BOOL)animated;
- (void)hideForIdle;
- (void)performLongPress;
- (void)ballActionFeedback;
- (void)refreshFloatingBallVisibility;
- (void)applyIdleWakeCaptureBackground;
@end

@implementation LCNPFloatingBallManager

- (void)setIdleHidden:(BOOL)idleHidden {
    _idleHidden = idleHidden;
    self.window.ballIdleHidden = idleHidden;
}

+ (instancetype)sharedManager {
    static LCNPFloatingBallManager *manager = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        manager = [[LCNPFloatingBallManager alloc] init];
        // 回前台恢复宠物帧（后台停帧省电，见 schedulePetFrame）。
        [[NSNotificationCenter defaultCenter]
            addObserver:manager
               selector:@selector(handleDidBecomeActive)
                   name:UIApplicationDidBecomeActiveNotification
                 object:nil];
        NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
        id edge = [defaults objectForKey:
            [LCNPDefaultsPrefix stringByAppendingString:@"floatingButton.edge"]];
        id ratio = [defaults objectForKey:
            [LCNPDefaultsPrefix stringByAppendingString:@"floatingButton.ratio"]];
        if ([edge isKindOfClass:[NSNumber class]]) {
            NSInteger value = [(NSNumber *)edge integerValue];
            manager.edge = (value >= LCNPFloatingButtonEdgeLeft &&
                            value <= LCNPFloatingButtonEdgeBottom)
                ? (LCNPFloatingButtonEdge)value
                : LCNPFloatingButtonEdgeRight;
            manager.edgeRatio = [ratio isKindOfClass:[NSNumber class]]
                ? LCNPClamp([ratio doubleValue], 0.08, 0.92) : 0.62;
        } else {
            // 旧球位置迁移：onLeft/centerY 换成新四边位置，旧键保存时清掉。
            BOOL onLeft = [defaults boolForKey:
                [LCNPDefaultsPrefix stringByAppendingString:@"floatingBall.onLeft"]];
            id oldRatio = [defaults objectForKey:
                [LCNPDefaultsPrefix stringByAppendingString:@"floatingBall.centerY"]];
            manager.edge = onLeft ? LCNPFloatingButtonEdgeLeft
                                  : LCNPFloatingButtonEdgeRight;
            manager.edgeRatio = [oldRatio isKindOfClass:[NSNumber class]]
                ? LCNPClamp([oldRatio doubleValue], 0.08, 0.92) : 0.62;
        }
    });
    return manager;
}

#pragma mark 安装与显隐

// 显隐只看开关+闲置态（桌面与应用内都显示），不看客体是否
// 可见：此入口只是客体轮询的定时刷新，改名说清语义。
- (void)refreshFloatingBallVisibility {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            [self refreshVisibility];
        } @catch (NSException *exception) {
        }
    });
}

- (void)installClassicFloatingBall {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            self.classicMode = YES;
            self.classicInstallRequested = YES;
            if (!self.observingActive) {
                self.observingActive = YES;
                [[NSNotificationCenter defaultCenter]
                    addObserver:self
                       selector:@selector(handleDidBecomeActive)
                           name:UIApplicationDidBecomeActiveNotification
                         object:nil];
            }
            [self refreshVisibility];
            if (self.window == nil && self.classicInstallAttempts < 20) {
                // 客体场景未激活时 ensureWindow 建不了窗，只靠
                // DidBecomeActive 可能错过：半秒一重试约 10 秒。
                self.classicInstallAttempts += 1;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(0.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    [self installClassicFloatingBall];
                });
            } else if (self.window != nil) {
                [LCNPLog breadcrumb:@"单任务客体悬浮球已显示"];
            }
        } @catch (NSException *exception) {
        }
    });
}

- (void)handleDidBecomeActive {
    if (self.classicMode && self.classicInstallRequested) {
        [self refreshVisibility];
    }
    if (self.petActive && !self.idleHidden) [self schedulePetFrame];
}

- (void)applyEnabledSetting {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            // 改任何悬浮设置先停旧闲置计时：不然旧计时器带着旧开关/旧等待
            // 时间继续跑，关了闲置/贴边、改了等待秒数都像没反应。
            // refreshVisibility 会按新设置重新排（闲置关则不排）。
            [self cancelIdleTimers];
            if ([LCNPSettings floatingBallEnabled]) {
                // 刚打开开关/改设置就露出来，不停留在闲置隐藏/露半态：
                // 立即恢复不透明度与正常贴边位置。
                self.idleHidden = NO;
                self.idleStage = LCNPFloatingBallIdleStageNormal;
            }
            [self refreshVisibility];
        } @catch (NSException *exception) {
        }
    });
}

- (BOOL)shouldShow {
    return [LCNPSettings floatingBallEnabled];
}

- (void)refreshVisibility {
    self.enabledCached = [self shouldShow];
    if (!self.enabledCached) {
        [self cancelIdleTimers];
        [self.longPressTimer invalidate];
        [self.pendingSingleTapTimer invalidate];
        self.pendingSingleTapTimer = nil;
        [self collapseDockAnimated:NO];
        [self cancelIdleTimers]; // 收竖列可能刚排了闲置计时，关球后一并停
        self.idleHidden = NO;
        self.idleStage = LCNPFloatingBallIdleStageNormal;
        [self applyIdleWakeCaptureBackground];
        self.window.hidden = YES;
        return;
    }
    if (![self ensureWindow]) {
        return;
    }
    [self installScreenTouchHook];
    [self installWakeGestureOnHostWindows];
    if (![LCNPSettings floatingBallIdleHideEnabled]) {
        // 闲置总开关关：任何路径（改设置/客体轮询/经典客体进程读到新值）
        // 都立即退出贴边露半/完全隐藏，计时停，不再排。
        [self cancelIdleTimers];
        self.idleHidden = NO;
        self.idleStage = LCNPFloatingBallIdleStageNormal;
    }
    // 先应用大小/不透明度/红点再判隐藏：闲置隐藏期间改这些设置也要生效，
    // 不能被下面的隐藏早退挡掉（alpha 仍按 idleHidden 为 0）。
    [self applyBallAppearance];
    if (self.idleHidden) {
        // 客体轮询不能把闲置隐藏的按钮顶回来，只有摸屏才唤回。
        // 窗口不真藏：球 alpha 为 0 看不见，窗口留着在 hitTest
        // 旁听摸任意处唤回（触摸穿透不挡客体），不靠客体进程
        // 加载本插件发通知。
        self.window.alpha = 1.0;
        [self applyIdleWakeCaptureBackground];
        self.window.hidden = NO;
        self.ball.accessibilityElementsHidden = YES;
        return;
    }
    [self applyIdleWakeCaptureBackground];
    self.window.hidden = NO;
    self.ball.hidden = NO;
    self.ball.accessibilityElementsHidden = NO;
    if (self.activeTouch != nil) return;
    if (self.dockExpanded) {
        [self cancelIdleTimers];
        [self rebuildDockIfNeeded];
    }
    [self layoutBallAnimated:NO];
    if (!self.dockExpanded && self.idleStageTimers.count == 0) {
        [self scheduleIdleHide];
    }
}

- (BOOL)ensureWindow {
    if (self.window != nil) {
        UIWindowScene *scene = [LCNPEnv foregroundWindowScene];
        if (scene != nil && self.window.windowScene != scene) {
            self.window.windowScene = scene;
        }
        if (scene != nil) {
            self.window.frame = scene.coordinateSpace.bounds;
        }
        [self applyIdleWakeCaptureBackground];
        return YES;
    }
    UIWindowScene *scene = [LCNPEnv foregroundWindowScene];
    if (scene == nil ||
        scene.activationState != UISceneActivationStateForegroundActive) {
        return NO;
    }
    LCNPFloatingWindow *window =
        [[LCNPFloatingWindow alloc] initWithWindowScene:scene];
    LCNPApplyAppearanceModeToWindow(window);
    window.frame = scene.coordinateSpace.bounds;
    window.windowLevel = UIWindowLevelStatusBar + 2.0;
    // 微透明底只在闲置完全隐藏时临时开启（见
    // applyIdleWakeCaptureBackground）：球可见时整面全透明，
    // 触摸直达客体，应用可点；球隐藏时靠 1% 底让 hitTest
    // 接到唤回这一摸，唤回瞬间立即撤底。上一版常开 1% 底
    // 把客体触摸全截走，应用没法点击（d4c992b）。
    window.backgroundColor = [UIColor clearColor];
    LCNPSceneRootViewController *root =
        [[LCNPSceneRootViewController alloc] init];
    root.view.backgroundColor = [UIColor clearColor];
    root.view.userInteractionEnabled = YES;
    __weak typeof(self) weakSelf = self;
    root.onSizeChange = ^(CGSize size) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil || strongSelf.activeTouch != nil ||
            strongSelf.panning) {
            return;
        }
        // 横竖屏切换后按吸附边/比例重排球；竖列展开中按
        // 新高度与球心重建，首页/设置位置不留在旧坐标。
        (void)size;
        UIWindowScene *scene = strongSelf.window.windowScene;
        if (scene != nil) {
            strongSelf.window.frame = scene.coordinateSpace.bounds;
        }
        [strongSelf layoutBallAnimated:NO];
        if (strongSelf.dockExpanded) {
            [strongSelf rebuildDock];
        }
    };
    window.rootViewController = root;
    self.rootViewController = root;
    self.window = window;
    window.ballIdleHidden = self.idleHidden;
    [self buildBall];
    window.ballView = self.ball;
    // 球外触摸旁听：hitTest 里只登记，唤回/重排计时延到下一
    // 轮 runloop，不在事件分发中途改视图层级，触摸照常穿透客体。
    window.onOutsideTouch = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        if (!strongSelf.idleHidden &&
            strongSelf.idleStage == LCNPFloatingBallIdleStageNormal) return;
        if (now - strongSelf.lastOutsideTouchNoteTime < 0.3) return;
        strongSelf.lastOutsideTouchNoteTime = now;
        // 同步撤掉微透明底再返回 nil：这一摸之后窗口整面
        // 全透明，后续触摸直达客体，应用恢复可点；桌面窗
        // 客体前台时已禁触摸，不会落到桌面抢这一摸。
        if (strongSelf.idleHidden) {
            strongSelf.window.backgroundColor = [UIColor clearColor];
            strongSelf.rootViewController.view.backgroundColor =
                [UIColor clearColor];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                [strongSelf noteScreenTouchBegan];
            } @catch (NSException *exception) {
            }
        });
    };
    // 不 makeKey：不抢客体键盘/焦点，只显示。
    window.hidden = NO;
    return YES;
}

#pragma mark 闲置隐藏与摸屏唤回

static void LCNPFloatingBallGuestTouchCallback(
    CFNotificationCenterRef center, void *observer, CFStringRef name,
    const void *object, CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            [[LCNPFloatingBallManager sharedManager] noteScreenTouchBegan];
        } @catch (NSException *exception) {
        }
    });
}

/// 装触摸旁听钩子（每进程一次）。observeGuestTouch=YES 时另收多任务
/// 客体进程发来的摸屏通知（宿主用；经典客体球在本进程不收免串扰）。
static void LCNPInstallScreenTouchHook(BOOL observeGuestTouch) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Method original = class_getInstanceMethod(
            [UIApplication class], @selector(sendEvent:));
        Method hooked = class_getInstanceMethod(
            [UIApplication class], @selector(lcnp_floatingButtonSendEvent:));
        if (original != NULL && hooked != NULL &&
            LCNPMethodSignaturesMatch(original, hooked) &&
            method_getImplementation(original) !=
                method_getImplementation(hooked)) {
            LCNPFloatingBallOriginalSendEventIMP =
                method_setImplementation(
                    original, method_getImplementation(hooked));
        }
    });
    // 跨进程观察独立注册：此前与钩子共用一个 dispatch_once，
    // 首次调用 observeGuestTouch=NO 时观察者永远装不上，
    // 客体摸屏通知发了宿主也收不到，隐藏后摸任意处不唤回。
    if (observeGuestTouch) {
        static dispatch_once_t observerOnceToken;
        dispatch_once(&observerOnceToken, ^{
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(), NULL,
                LCNPFloatingBallGuestTouchCallback,
                (__bridge CFStringRef)LCNPFloatingBallGuestTouchNotification,
                NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        });
    }
}

+ (void)installLiveProcessTouchListener {
    // 多任务客体进程：只旁听触摸发通知给宿主，不建管理器/界面。
    LCNPFloatingBallIsLiveProcessListener = YES;
    LCNPInstallScreenTouchHook(NO);
}

- (void)installScreenTouchHook {
    LCNPInstallScreenTouchHook(!self.classicMode);
}

/// 原设置「闲置隐藏后摸屏幕恢复」：新版宿主插件只在 UIAddOns，
/// 客体进程可能不加载本插件，跨进程摸屏通知发不回来。宿主侧
/// 在原生/桌面窗口上旁听触摸开始（不拦截、不取消客体触摸），
/// 摸任意处走原 noteScreenTouchBegan 唤回，不新增设置/触发区。
- (void)installWakeGestureOnView:(UIView *)view {
    if (view == nil || view == self.window) return;
    static const void *kWakeGestureKey = &kWakeGestureKey;
    if (objc_getAssociatedObject(view, kWakeGestureKey) != nil) return;
    UILongPressGestureRecognizer *recognizer =
        [[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(wakeGestureBegan:)];
    recognizer.minimumPressDuration = 0;
    recognizer.allowableMovement = CGFLOAT_MAX;
    recognizer.cancelsTouchesInView = NO;
    recognizer.delaysTouchesBegan = NO;
    recognizer.delaysTouchesEnded = NO;
    recognizer.delegate = self;
    [view addGestureRecognizer:recognizer];
    objc_setAssociatedObject(view, kWakeGestureKey, recognizer,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)installWakeGestureOnHostWindows {
    // 全部已连接场景的窗口都装：客体可能挂在与球不同的
    // 场景/窗口（新版虚拟窗口 hosting），只装球所在场景
    // 时应用内摸屏唤不回球（21570e6 真机仍不出来）。
    for (UIScene *scene in
         [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            [self installWakeGestureOnView:window];
        }
    }
    if (self.window.windowScene != nil) {
        for (UIWindow *window in self.window.windowScene.windows) {
            [self installWakeGestureOnView:window];
        }
    }
}

- (void)wakeGestureBegan:(UIGestureRecognizer *)recognizer {
    if (recognizer.state == UIGestureRecognizerStateBegan) {
        [self noteScreenTouchBegan];
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:
        (UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldReceiveTouch:(UITouch *)touch {
    return YES;
}

- (void)cancelIdleTimers {
    [self.idleTimer invalidate];
    self.idleTimer = nil;
    for (NSTimer *timer in self.idleStageTimers ?: @[]) [timer invalidate];
    self.idleStageTimers = nil;
}

- (void)noteScreenTouchBegan {
    if (!self.enabledCached &&
        (self.idleHidden ||
         self.idleStage != LCNPFloatingBallIdleStageNormal)) {
        // 缓存可能过期（设置在别处改过）：闲置态摸屏时复查真开关，
        // 别因缓存为关把唤回挡掉。
        self.enabledCached = [LCNPSettings floatingBallEnabled];
    }
    if (!self.enabledCached) return;
    if (!self.classicMode) [self installScreenTouchHook];
    if (self.idleHidden || self.idleStage != LCNPFloatingBallIdleStageNormal) {
        [self wakeFromIdleHidden];
    } else if (!self.dockExpanded) {
        // 摸屏即重新计闲置时间线；竖列展开期间暂停，不把球顶走。
        [self scheduleIdleHide];
    }
}

- (void)scheduleIdleHide {
    [self cancelIdleTimers];
    // 闲置隐藏是闲置总开关：关掉后贴边露半/完全隐藏整条时间线
    // 都不排、计时停。
    if (!self.enabledCached || self.window == nil || self.idleHidden ||
        self.dockExpanded ||
        ![LCNPSettings floatingBallIdleHideEnabled]) return;
    // 闲置时间线：贴边露半（贴边开关开时，设置秒）→ 完全隐藏
    // （设置秒，默认露半 5 秒、隐藏 10 秒；隐藏时 0.25 秒淡出，
    // Reduce Motion 直接隐藏）。隐藏等待比
    // 贴边短时至少排在贴边后 1 秒，不跳过露半；贴边关时按设置秒。
    NSTimeInterval edgeDelay = [LCNPSettings floatingBallEdgeSnapEnabled]
        ? [LCNPSettings floatingBallEdgeSnapDelay]
        : 0;
    NSTimeInterval hideDelay = [LCNPSettings floatingBallIdleHideDelay];
    if (edgeDelay > 0) hideDelay = MAX(hideDelay, edgeDelay + 1.0);
    self.idleStageTimers = [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    void (^addStageTimer)(NSTimeInterval, LCNPFloatingBallIdleStage) =
        ^(NSTimeInterval delay, LCNPFloatingBallIdleStage stage) {
        if (delay <= 0) return;
        NSTimer *timer = [NSTimer timerWithTimeInterval:delay repeats:NO
            block:^(NSTimer *firedTimer) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil || !strongSelf.enabledCached ||
                strongSelf.window.hidden || strongSelf.dockExpanded) return;
            // 触发时再核开关：排队期间关了闲置/贴边，旧计时器不许再推进。
            if (![LCNPSettings floatingBallIdleHideEnabled] ||
                (stage == LCNPFloatingBallIdleStageEdgePeek &&
                 ![LCNPSettings floatingBallEdgeSnapEnabled])) {
                return;
            }
            if (strongSelf.activeTouch != nil || strongSelf.panning) {
                [strongSelf scheduleIdleHide];
                return;
            }
            if (stage == LCNPFloatingBallIdleStageHidden) {
                [strongSelf hideForIdle];
                return;
            }
            if (stage > strongSelf.idleStage) {
                strongSelf.idleStage = stage;
                [strongSelf applyBallAlphaAnimated:YES];
                [strongSelf layoutBallAnimated:YES];
            }
        }];
        [[NSRunLoop mainRunLoop] addTimer:timer
                                  forMode:NSRunLoopCommonModes];
        [weakSelf.idleStageTimers addObject:timer];
        if (stage == LCNPFloatingBallIdleStageHidden) {
            weakSelf.idleTimer = timer;
        }
    };
    addStageTimer(edgeDelay, LCNPFloatingBallIdleStageEdgePeek);
    addStageTimer(hideDelay, LCNPFloatingBallIdleStageHidden);
}

/// 闲置完全隐藏时窗口/根视图留 1% 微透明底：整面全透明时
/// 窗口服务器整窗跳过、hitTest 不被调用，摸任意处唤不回；
/// 1% 底让这一摸先经 hitTest 旁听唤回。球可见/贴边露半/
/// 关球时立即恢复整面全透明，触摸直达客体，应用可点。
/// 两者只差闲置隐藏这一小段时间，不常开截触摸。
- (void)applyIdleWakeCaptureBackground {
    if (self.window == nil) return;
    UIColor *background = self.idleHidden
        ? [UIColor colorWithWhite:0.0 alpha:0.01]
        : [UIColor clearColor];
    self.window.backgroundColor = background;
    self.rootViewController.view.backgroundColor = background;
}

- (void)hideForIdle {
    if (![LCNPSettings floatingBallIdleHideEnabled]) return;
    self.idleHidden = YES;
    self.idleStage = LCNPFloatingBallIdleStageHidden;
    [self cancelIdleTimers];
    [self.pendingSingleTapTimer invalidate];
    self.pendingSingleTapTimer = nil;
    UIView *dock = self.dockView;
    self.dockExpanded = NO;
    self.dockView = nil;
    self.window.dockView = nil;
    self.dockSignature = nil;
    void (^finish)(void) = ^{
        [dock removeFromSuperview];
        // 窗口不真藏：球已淡到 alpha 0，窗口留着 hitTest 旁听
        // 摸任意处唤回，触摸穿透客体照常操作。
        if (self.idleHidden) {
            [self applyIdleWakeCaptureBackground];
            self.window.hidden = NO;
            self.ball.accessibilityElementsHidden = YES;
        }
    };
    if (UIAccessibilityIsReduceMotionEnabled()) {
        self.ball.alpha = 0.0;
        dock.alpha = 0.0;
        finish();
        return;
    }
    [UIView animateWithDuration:0.25 animations:^{
        self.ball.alpha = 0.0;
        dock.alpha = 0.0;
    } completion:^(BOOL finished) {
        finish();
    }];
}

- (void)wakeFromIdleHidden {
    if (!self.enabledCached) return;
    BOOL wasHidden = self.idleHidden;
    self.idleHidden = NO;
    self.idleStage = LCNPFloatingBallIdleStageNormal;
    if (![self ensureWindow]) return;
    [self applyIdleWakeCaptureBackground];
    self.window.hidden = NO;
    self.ball.hidden = NO;
    self.ball.accessibilityElementsHidden = NO;
    [self applyBallAppearance];
    [self layoutBallAnimated:NO];
    if (wasHidden) self.ball.alpha = 0.0;
    [self applyBallAlphaAnimated:YES];
    [self startRedDotBlinkIfNeeded];
    if (self.petActive) [self schedulePetFrame];
    if (!self.dockExpanded) [self scheduleIdleHide];
}

#pragma mark 按钮本体（原液态玻璃白环红点）

- (CGFloat)ballDiameter {
    return [LCNPSettings floatingBallDiameter];
}

- (void)buildBall {
    CGFloat diameter = [self ballDiameter];
    LCNPBallView *ball = [[LCNPBallView alloc]
        initWithFrame:CGRectMake(0, 0, diameter, diameter)];
    ball.isAccessibilityElement = YES;
    ball.accessibilityTraits = UIAccessibilityTraitButton;
    ball.accessibilityLabel = @"悬浮球";
    ball.accessibilityHint =
        @"单击展开竖列，双击应用切换卡，长按关闭全部应用，拖动移动";
    ball.layer.shadowColor = [UIColor blackColor].CGColor;
    ball.layer.shadowOpacity =
        ball.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark
            ? 0.30 : 0.18;
    ball.layer.shadowRadius = 10.0;
    ball.layer.shadowOffset = CGSizeMake(0, 3);

    // 原球：统一液态玻璃壳（同 Dock/设置通透度）+ 内圈白环 + 中心红点。
    UIVisualEffectView *glass =
        LCNPStyleGlass(LCNPCreateLiquidGlassViewOuterBorderOnly(diameter / 2.0));
    glass.frame = ball.bounds;
    glass.userInteractionEnabled = NO;
    [ball addSubview:glass];
    self.ballGlassView = glass;

    CAShapeLayer *ring = [CAShapeLayer layer];
    ring.fillColor = [UIColor clearColor].CGColor;
    // 白环在球内圈（直径 40%），不是贴外缘；半透明白、细线。
    ring.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.5].CGColor;
    ring.lineWidth = MAX(1.2, diameter * 0.03);
    [ball.layer addSublayer:ring];
    self.ballRingLayer = ring;

    UIView *redDot = [[UIView alloc] initWithFrame:CGRectZero];
    redDot.backgroundColor = [[UIColor colorWithRed:1.0
                                               green:0.23
                                                blue:0.19
                                               alpha:1.0]
        colorWithAlphaComponent:0.95];
    redDot.userInteractionEnabled = NO;
    redDot.layer.shadowColor = [UIColor blackColor].CGColor;
    redDot.layer.shadowOpacity =
        ball.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark
            ? 0.25 : 0.18;
    redDot.layer.shadowRadius = 1.5;
    redDot.layer.shadowOffset = CGSizeMake(0, 0.5);
    [ball addSubview:redDot];
    self.ballRedDotView = redDot;

    UIImageView *petView = [[UIImageView alloc] initWithFrame:ball.bounds];
    petView.contentMode = UIViewContentModeScaleAspectFit;
    petView.userInteractionEnabled = NO;
    petView.hidden = YES;
    [ball addSubview:petView];
    self.petImageView = petView;
    if (!self.petObserverInstalled) {
        self.petObserverInstalled = YES;
        [[NSNotificationCenter defaultCenter] addObserver:self
            selector:@selector(refreshPetAppearance)
                name:LCNPPetSelectionDidChangeNotification
              object:nil];
        // 客体进程收不到宿主的选择变更通知：回前台重读共享
        // defaults 与应用组形象，切换宠物后进应用即同步。
        [[NSNotificationCenter defaultCenter] addObserver:self
            selector:@selector(refreshPetAppearance)
                name:UIApplicationDidBecomeActiveNotification
              object:nil];
    }

    __weak typeof(self) weakSelf = self;
    ball.onTouchesBegan = ^(NSSet<UITouch *> *touches, UIEvent *event) {
        [weakSelf ballTouchesBegan:touches];
    };
    ball.onTouchesMoved = ^(NSSet<UITouch *> *touches, UIEvent *event) {
        [weakSelf ballTouchesMoved:touches];
    };
    ball.onTouchesEnded = ^(NSSet<UITouch *> *touches, UIEvent *event) {
        [weakSelf ballTouchesEnded:touches];
    };
    ball.onTouchesCancelled = ^(NSSet<UITouch *> *touches, UIEvent *event) {
        [weakSelf ballTouchesCancelled:touches];
    };
    ball.onAccessibilityActivate = ^{
        [weakSelf performSingleTap];
    };

    [self.rootViewController.view addSubview:ball];
    self.ball = ball;
    self.appliedBallDiameter = 0;
    [self applyBallAppearance];
}

- (void)applyBallAppearance {
    if (self.ball == nil) return;
    // 玻璃开关/通透度改后球壳即时跟随（幂等重套）。
    LCNPStyleGlass(self.ballGlassView);
    CGFloat diameter = [self ballDiameter];
    if (fabs(diameter - self.appliedBallDiameter) > 0.5) {
        CGPoint center = self.ball.center;
        self.ball.bounds = CGRectMake(0, 0, diameter, diameter);
        if (!CGPointEqualToPoint(center, CGPointZero)) {
            self.ball.center = center;
        }
        self.ballGlassView.frame = self.ball.bounds;
        self.ballGlassView.layer.cornerRadius = diameter / 2.0;
        CGFloat ringInset = diameter * 0.30; // 内圈白环直径 = 球的 40%
        self.ballRingLayer.frame = self.ball.bounds;
        self.ballRingLayer.path = [UIBezierPath bezierPathWithOvalInRect:
            CGRectInset(self.ball.bounds, ringInset, ringInset)].CGPath;
        self.ballRingLayer.lineWidth = MAX(1.2, diameter * 0.03);
        CGFloat dotDiameter = diameter * 0.15; // 中心红点 = 球的 15%
        self.ballRedDotView.frame = CGRectMake(
            (diameter - dotDiameter) / 2.0,
            (diameter - dotDiameter) / 2.0, dotDiameter, dotDiameter);
        self.ballRedDotView.layer.cornerRadius = dotDiameter / 2.0;
        self.petImageView.frame = self.ball.bounds;
        self.ball.layer.shadowPath = [UIBezierPath
            bezierPathWithOvalInRect:self.ball.bounds].CGPath;
        self.appliedBallDiameter = diameter;
        if (self.window != nil && self.activeTouch == nil && !self.panning) {
            [self layoutBallAnimated:NO];
        }
        // 竖列图标与球同大：展开中改大小即按新直径重建（签名含直径）。
        [self rebuildDockIfNeeded];
    }
    [self applyBallAlphaAnimated:NO];
    [self startRedDotBlinkIfNeeded];
    [self refreshPetAppearance];
}

/// 宠物形象：选中且帧可解码才盖住圆球（玻璃/白环/红点隐藏，
/// 红点闪烁一并停）；切回圆球/文件损坏恢复原外观。手势、吸附、
/// 闲置隐藏全走原状态机，这里只换显示层。
- (void)refreshPetAppearance {
    if (self.ball == nil) return;
    NSArray<UIImage *> *frames = nil;
    NSArray<NSNumber *> *delays = nil;
    BOOL active = [LCNPPet selectedPetFrames:&frames delays:&delays] &&
        frames.count > 0;
    BOOL changed = active != self.petActive ||
        (active && frames != self.petFrames);
    self.petActive = active;
    self.petImageView.hidden = !active;
    self.ballGlassView.hidden = active;
    self.ballRingLayer.hidden = active;
    self.ballRedDotView.hidden = active;
    if (!active) {
        [self.petTimer invalidate];
        self.petTimer = nil;
        self.petFrames = nil;
        self.petDelays = nil;
        [self startRedDotBlinkIfNeeded];
        return;
    }
    // 宠物态停红点闪烁动画，切回圆球时 startRedDotBlinkIfNeeded
    // 因 appliedRedDotBlink 已重置会重新挂上。
    [self.ballRedDotView.layer
        removeAnimationForKey:@"LCNPBallRedDotBlink"];
    self.appliedRedDotBlink = -1;
    if (changed) {
        self.petFrames = frames;
        self.petDelays = delays;
        self.petFrameIndex = 0;
        self.petImageView.image = frames.firstObject;
        [self schedulePetFrame];
    }
}

- (void)schedulePetFrame {
    [self.petTimer invalidate];
    self.petTimer = nil;
    if (!self.petActive || self.petFrames.count < 2 ||
        UIAccessibilityIsReduceMotionEnabled()) {
        return;
    }
    // 闲置隐藏/切后台停帧不排定时器：旧逻辑隐藏时仍按帧间隔
    // （最快 0.03 秒）整夜唤醒只为跳过换帧。唤回
    // wakeFromIdleHidden 与回前台 handleDidBecomeActive 会重排。
    if (self.idleHidden ||
        UIApplication.sharedApplication.applicationState !=
            UIApplicationStateActive) {
        return;
    }
    NSTimeInterval delay = self.petFrameIndex < self.petDelays.count
        ? self.petDelays[self.petFrameIndex].doubleValue : 0.12;
    __weak typeof(self) weakSelf = self;
    self.petTimer = [NSTimer scheduledTimerWithTimeInterval:
        MAX(delay, 0.03) repeats:NO block:^(NSTimer *timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil || !strongSelf.petActive) return;
        // 闲置隐藏/球不可见时不换帧，省电；唤回后从当前帧继续。
        if (!strongSelf.idleHidden && strongSelf.ball.alpha > 0.01) {
            strongSelf.petFrameIndex =
                (strongSelf.petFrameIndex + 1) %
                    strongSelf.petFrames.count;
            strongSelf.petImageView.image =
                strongSelf.petFrames[strongSelf.petFrameIndex];
        }
        [strongSelf schedulePetFrame];
    }];
}

- (void)applyBallAlphaAnimated:(BOOL)animated {
    if (self.ball == nil) return;
    CGFloat alpha = [LCNPSettings floatingBallOpacity];
    if (self.idleHidden) alpha = 0.0;
    if (animated && !UIAccessibilityIsReduceMotionEnabled()) {
        [UIView animateWithDuration:0.30 animations:^{
            self.ball.alpha = alpha;
        }];
    } else {
        self.ball.alpha = alpha;
    }
}

- (void)startRedDotBlinkIfNeeded {
    UIView *dot = self.ballRedDotView;
    if (dot == nil) return;
    BOOL blinkEnabled = [LCNPSettings floatingBallRedDotBlinkEnabled] &&
        !UIAccessibilityIsReduceMotionEnabled();
    // 客体轮询会反复刷新外观：闪烁状态没变且动画还在就不重启动画。
    if (self.appliedRedDotBlink == (blinkEnabled ? 1 : 0) &&
        (!blinkEnabled ||
         [dot.layer animationForKey:@"LCNPBallRedDotBlink"] != nil)) {
        return;
    }
    self.appliedRedDotBlink = blinkEnabled ? 1 : 0;
    [dot.layer removeAnimationForKey:@"LCNPBallRedDotBlink"];
    dot.alpha = 1.0;
    if (!blinkEnabled) return;
    CABasicAnimation *blink =
        [CABasicAnimation animationWithKeyPath:@"opacity"];
    blink.fromValue = @1.0;
    blink.toValue = @0.18;
    blink.duration = 0.75;
    blink.autoreverses = YES;
    blink.repeatCount = HUGE_VALF;
    blink.timingFunction = [CAMediaTimingFunction
        functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [dot.layer addAnimation:blink forKey:@"LCNPBallRedDotBlink"];
}

- (CGPoint)restCenterForEdge:(LCNPFloatingButtonEdge)edge
                       ratio:(CGFloat)ratio {
    CGRect bounds = self.window.bounds;
    UIEdgeInsets safe = self.window.safeAreaInsets;
    CGFloat half = [self ballDiameter] / 2.0;
    CGFloat margin = LCNPFloatingButtonEdgeMargin;
    CGFloat width = CGRectGetWidth(bounds);
    CGFloat height = CGRectGetHeight(bounds);
    CGFloat minX = safe.left + margin + half;
    CGFloat maxX = MAX(minX, width - safe.right - margin - half);
    CGFloat minY = safe.top + margin + half;
    CGFloat maxY = MAX(minY, height - safe.bottom - margin - half);
    switch (edge) {
        case LCNPFloatingButtonEdgeLeft:
            return CGPointMake(minX, LCNPClamp(height * ratio, minY, maxY));
        case LCNPFloatingButtonEdgeTop:
            return CGPointMake(LCNPClamp(width * ratio, minX, maxX), minY);
        case LCNPFloatingButtonEdgeBottom:
            return CGPointMake(LCNPClamp(width * ratio, minX, maxX), maxY);
        case LCNPFloatingButtonEdgeRight:
        default:
            return CGPointMake(maxX, LCNPClamp(height * ratio, minY, maxY));
    }
}

- (CGRect)ballRestFrame {
    CGPoint center = [self restCenterForEdge:self.edge ratio:self.edgeRatio];
    CGFloat diameter = [self ballDiameter];
    if (self.idleStage == LCNPFloatingBallIdleStageEdgePeek &&
        [LCNPSettings floatingBallIdleHideEnabled] &&
        [LCNPSettings floatingBallEdgeSnapEnabled] &&
        !self.dockExpanded && self.activeTouch == nil && !self.panning) {
        // 贴边露半：球心移到所在边上，只露半颗；摸屏/点球恢复。
        CGRect bounds = self.window.bounds;
        switch (self.edge) {
            case LCNPFloatingButtonEdgeLeft: center.x = 0; break;
            case LCNPFloatingButtonEdgeTop: center.y = 0; break;
            case LCNPFloatingButtonEdgeBottom:
                center.y = CGRectGetHeight(bounds); break;
            case LCNPFloatingButtonEdgeRight:
            default: center.x = CGRectGetWidth(bounds); break;
        }
    }
    return CGRectMake(center.x - diameter / 2.0,
                      center.y - diameter / 2.0, diameter, diameter);
}

- (void)layoutBallAnimated:(BOOL)animated {
    if (self.ball == nil || self.window == nil || self.panning) return;
    CGRect frame = [self ballRestFrame];
    if (animated && !UIAccessibilityIsReduceMotionEnabled()) {
        [UIView animateWithDuration:0.42 delay:0
             usingSpringWithDamping:0.82 initialSpringVelocity:0.25
                            options:UIViewAnimationOptionBeginFromCurrentState |
                                    UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            self.ball.frame = frame;
            self.ball.transform = CGAffineTransformIdentity;
        } completion:nil];
    } else {
        self.ball.frame = frame;
        if (self.activeTouch == nil) {
            self.ball.transform = CGAffineTransformIdentity;
        }
    }
}

- (void)saveBallPosition {
    NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
    [defaults setObject:@(self.edge) forKey:
        [LCNPDefaultsPrefix stringByAppendingString:@"floatingButton.edge"]];
    [defaults setObject:@(self.edgeRatio) forKey:
        [LCNPDefaultsPrefix stringByAppendingString:@"floatingButton.ratio"]];
    // 旧球位置键一并清掉，不留旧功能残留。
    [defaults removeObjectForKey:
        [LCNPDefaultsPrefix stringByAppendingString:@"floatingBall.onLeft"]];
    [defaults removeObjectForKey:
        [LCNPDefaultsPrefix stringByAppendingString:@"floatingBall.centerY"]];
    [defaults synchronize];
}

#pragma mark 手势状态机（单击/双击/长按/拖动）

static const CGFloat LCNPBallDragThreshold = 10.0;
static const NSTimeInterval LCNPBallMaximumTapDuration = 0.55;
static const NSTimeInterval LCNPBallDoubleTapWindow = 0.32;

- (void)setBallPressed:(BOOL)pressed {
    CGAffineTransform transform = pressed
        ? CGAffineTransformMakeScale(0.9, 0.9)
        : CGAffineTransformIdentity;
    if (UIAccessibilityIsReduceMotionEnabled()) {
        self.ball.transform = transform;
        return;
    }
    [UIView animateWithDuration:0.14 delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self.ball.transform = transform;
    } completion:nil];
}

- (void)ballTouchesBegan:(NSSet<UITouch *> *)touches {
    if (self.activeTouch != nil || touches.count == 0) return;
    UITouch *touch = touches.anyObject;
    self.activeTouch = touch;
    self.touchStartPoint = [touch locationInView:self.rootViewController.view];
    self.touchStartTime = [NSDate timeIntervalSinceReferenceDate];
    self.touchMovedBeyondThreshold = NO;
    self.longPressTriggered = NO;
    self.panVelocity = CGPointZero;
    self.lastMovePoint = self.touchStartPoint;
    self.lastMoveTime = self.touchStartTime;
    [self cancelIdleTimers];
    if (self.idleHidden) {
        // 停靠完全隐藏时点/长按球位：先探头唤回给反馈，
        // 同一次触摸继续走单击/双击/长按状态机，不吞手势。
        [self wakeFromIdleHidden];
        [self ballActionFeedback];
    } else if (self.idleStage != LCNPFloatingBallIdleStageNormal) {
        // 贴边露半停靠：点/长按立即探头回完整位置+轻震反馈，
        // 按下缩放随后叠加，不被探头动画的 transform 吞掉。
        self.idleStage = LCNPFloatingBallIdleStageNormal;
        [self layoutBallAnimated:YES];
        [self applyBallAlphaAnimated:YES];
        [self ballActionFeedback];
    }
    [self setBallPressed:YES];

    [self.longPressTimer invalidate];
    __weak typeof(self) weakSelf = self;
    NSTimer *timer = [NSTimer
        timerWithTimeInterval:LCNPFloatingButtonLongPressDelay
                      repeats:NO
                        block:^(NSTimer *firedTimer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil || strongSelf.activeTouch == nil ||
            strongSelf.panning ||
            strongSelf.touchMovedBeyondThreshold) return;
        [strongSelf performLongPress];
    }];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    self.longPressTimer = timer;
}

- (void)ballTouchesMoved:(NSSet<UITouch *> *)touches {
    UITouch *touch = self.activeTouch;
    if (touch == nil || ![touches containsObject:touch]) return;
    if (self.longPressTriggered) return;
    CGPoint point = [touch locationInView:self.rootViewController.view];
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSTimeInterval delta = now - self.lastMoveTime;
    if (delta > 0.001) {
        CGPoint instant = CGPointMake(
            (point.x - self.lastMovePoint.x) / delta,
            (point.y - self.lastMovePoint.y) / delta);
        // 指数平滑，松手投影不被最后一帧抖动带偏。
        self.panVelocity = CGPointMake(
            self.panVelocity.x * 0.65 + instant.x * 0.35,
            self.panVelocity.y * 0.65 + instant.y * 0.35);
    }
    self.lastMovePoint = point;
    self.lastMoveTime = now;
    if (!self.panning) {
        CGFloat distance = hypot(point.x - self.touchStartPoint.x,
                                 point.y - self.touchStartPoint.y);
        if (distance <= LCNPBallDragThreshold) return;
        self.touchMovedBeyondThreshold = YES;
        [self beginPanAtPoint:self.touchStartPoint];
    }
    [self movePanToPoint:point];
}

- (void)ballTouchesEnded:(NSSet<UITouch *> *)touches {
    UITouch *touch = self.activeTouch;
    if (touch == nil || ![touches containsObject:touch]) return;
    CGPoint point = [touch locationInView:self.rootViewController.view];
    self.activeTouch = nil;
    [self.longPressTimer invalidate];
    self.longPressTimer = nil;
    if (self.longPressTriggered) {
        self.longPressTriggered = NO;
        [self setBallPressed:NO];
        [self scheduleIdleHide];
        return;
    }
    if (self.panning) {
        [self movePanToPoint:point];
        [self endPanCancelled:NO];
        return;
    }
    [self setBallPressed:NO];
    CGFloat distance = hypot(point.x - self.touchStartPoint.x,
                             point.y - self.touchStartPoint.y);
    NSTimeInterval duration =
        [NSDate timeIntervalSinceReferenceDate] - self.touchStartTime;
    if (self.touchMovedBeyondThreshold ||
        distance > LCNPBallDragThreshold ||
        duration > LCNPBallMaximumTapDuration) {
        [self scheduleIdleHide];
        return;
    }
    [self handleTap];
}

- (void)ballTouchesCancelled:(NSSet<UITouch *> *)touches {
    if (self.activeTouch == nil ||
        ![touches containsObject:self.activeTouch]) return;
    self.activeTouch = nil;
    [self.longPressTimer invalidate];
    self.longPressTimer = nil;
    self.longPressTriggered = NO;
    if (self.panning) {
        self.panVelocity = CGPointZero;
        [self endPanCancelled:YES];
    } else {
        [self setBallPressed:NO];
        [self scheduleIdleHide];
    }
}

- (void)ballActionFeedback {
    [[[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
}

- (void)performSingleTap {
    [self ballActionFeedback];
    if (self.dockExpanded) {
        [self collapseDockAnimated:YES];
    } else {
        [self expandDock];
    }
    [self scheduleIdleHide];
}

- (void)handleTap {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    // 双击后的第三下（三击）忽略，不误触单击或再次双击。
    if (now - self.lastDoubleTapTime < LCNPBallDoubleTapWindow) {
        [self scheduleIdleHide];
        return;
    }
    if (self.pendingSingleTapTimer != nil) {
        [self.pendingSingleTapTimer invalidate];
        self.pendingSingleTapTimer = nil;
        self.lastDoubleTapTime = now;
        [self performDoubleTap];
        return;
    }
    __weak typeof(self) weakSelf = self;
    NSTimer *timer = [NSTimer
        timerWithTimeInterval:LCNPBallDoubleTapWindow
                      repeats:NO
                        block:^(NSTimer *firedTimer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        strongSelf.pendingSingleTapTimer = nil;
        [strongSelf performSingleTap];
    }];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    self.pendingSingleTapTimer = timer;
}

- (void)performDoubleTap {
    [self ballActionFeedback];
    // 双击只开切换卡，不展开竖列；竖列已展开时一并收起。
    [self collapseDockAnimated:YES];
    if (self.classicMode ||
        ![[LCNPGuestManager sharedManager] presentAppSwitcher]) {
        // 没有运行应用时不展开竖列，也不回桌面抢用户当前画面。
    }
    [self scheduleIdleHide];
}

- (void)performLongPress {
    // 长按始终先探头反馈：停靠露半/完全隐藏都先回完整可见态，
    // 再关全部回桌面，两者不冲突。
    if (self.idleHidden) {
        [self wakeFromIdleHidden];
    } else if (self.idleStage != LCNPFloatingBallIdleStageNormal) {
        self.idleStage = LCNPFloatingBallIdleStageNormal;
        [self layoutBallAnimated:YES];
        [self applyBallAlphaAnimated:YES];
    }
    self.longPressTriggered = YES;
    [self.pendingSingleTapTimer invalidate];
    self.pendingSingleTapTimer = nil;
    [self collapseDockAnimated:YES];
    [[[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    if (self.classicMode) {
        // 经典客体进程只能回宿主首页，关全部由宿主侧长按完成。
        [self returnToDesktop];
        return;
    }
    if (![[LCNPGuestManager sharedManager] closeAllGuestsAndReturnDesktop]) {
        [[LCNPDesktopManager sharedManager] showDesktopFromFloatingBall];
    }
}

- (void)beginPanAtPoint:(CGPoint)point {
    [self collapseDockAnimated:YES];
    [self.pendingSingleTapTimer invalidate];
    self.pendingSingleTapTimer = nil;
    [self.longPressTimer invalidate];
    self.longPressTimer = nil;
    self.panning = YES;
    self.panStartPoint = point;
    self.panOriginalCenter = self.ball.center;
    [self cancelIdleTimers];
}

- (void)movePanToPoint:(CGPoint)point {
    if (!self.panning) return;
    CGRect bounds = self.window.bounds;
    UIEdgeInsets safe = self.window.safeAreaInsets;
    CGFloat half = [self ballDiameter] / 2.0;
    CGFloat minX = safe.left + half + 2.0;
    CGFloat maxX = MAX(minX,
        CGRectGetWidth(bounds) - safe.right - half - 2.0);
    CGFloat minY = safe.top + half + 2.0;
    CGFloat maxY = MAX(minY,
        CGRectGetHeight(bounds) - safe.bottom - half - 2.0);
    self.ball.center = CGPointMake(
        LCNPClamp(self.panOriginalCenter.x + point.x - self.panStartPoint.x,
                  minX, maxX),
        LCNPClamp(self.panOriginalCenter.y + point.y - self.panStartPoint.y,
                  minY, maxY));
}

- (void)endPanCancelled:(BOOL)cancelled {
    BOOL wasPanning = self.panning;
    self.panning = NO;
    if (!wasPanning) return;
    if (!cancelled) {
        // 速度投影：落点加速度外推后，吸到离投影点最近的一边，
        // 沿边位置同样取投影坐标（甩向哪边就贴哪边）。
        CGPoint center = self.ball.center;
        CGPoint projected = CGPointMake(
            center.x + self.panVelocity.x * 0.22,
            center.y + self.panVelocity.y * 0.22);
        CGRect bounds = self.window.bounds;
        CGFloat width = CGRectGetWidth(bounds);
        CGFloat height = CGRectGetHeight(bounds);
        CGFloat distances[4] = {
            projected.x,
            width - projected.x,
            projected.y,
            height - projected.y,
        };
        LCNPFloatingButtonEdge nearest = LCNPFloatingButtonEdgeRight;
        CGFloat nearestDistance = CGFLOAT_MAX;
        for (NSInteger index = 0; index < 4; index++) {
            if (distances[index] < nearestDistance) {
                nearestDistance = distances[index];
                nearest = (LCNPFloatingButtonEdge)index;
            }
        }
        self.edge = nearest;
        if (nearest == LCNPFloatingButtonEdgeLeft ||
            nearest == LCNPFloatingButtonEdgeRight) {
            self.edgeRatio = height > 0
                ? LCNPClamp(projected.y / height, 0.08, 0.92) : 0.62;
        } else {
            self.edgeRatio = width > 0
                ? LCNPClamp(projected.x / width, 0.08, 0.92) : 0.5;
        }
        [self saveBallPosition];
    }
    [self layoutBallAnimated:YES];
    [self scheduleIdleHide];
}

#pragma mark 竖列

// 竖列：圆图标大小跟随悬浮球设置（球多大图标多大），中心与悬浮球中心
// 同轴，默认排在球上方（上方连首页都放不下才排下方），不与球重叠；
// 球展开时保持原大小不放大。点当前软件留在该软件、点其他切换、
// 首页回插件桌面，首页下方同尺寸齿轮设置进插件设置页，点后立即收起。
// 应用图标右上角红叉、长按应用图标
// 真关闭该应用（长按只挂竖列应用图标，别处长按不变），关完竖列刷新。
static const CGFloat LCNPdockItemSpacing = 10.0;

- (CGFloat)dockItemDiameter {
    return [self ballDiameter];
}

- (BOOL)dockOnLeft {
    return self.ball != nil &&
        self.ball.center.x < CGRectGetWidth(self.window.bounds) / 2.0;
}

- (NSArray<LCNPAppModel *> *)currentDockApps {
    if (self.classicMode) return @[];
    NSArray<LCNPAppModel *> *apps =
        [[LCNPGuestManager sharedManager] floatingDockRunningApps];
    // 可显示数默认按球上方空间算，竖列不因下方更长就改排下方；
    // 上方连首页都放不下时才按下方算。竖列绝不压到球上。
    CGRect bounds = self.window.bounds;
    UIEdgeInsets safe = self.window.safeAreaInsets;
    CGFloat top = MAX(safe.top + 8.0, 24.0);
    CGFloat bottom = CGRectGetHeight(bounds) - MAX(safe.bottom + 8.0, 24.0);
    CGRect ballFrame = self.ball != nil ? self.ball.frame
                                        : [self ballRestFrame];
    CGFloat below = bottom - (CGRectGetMaxY(ballFrame) + 10.0);
    CGFloat above = (CGRectGetMinY(ballFrame) - 10.0) - top;
    CGFloat itemDiameter = [self dockItemDiameter];
    CGFloat directionSpace = above >= itemDiameter + 12.0 ? above : below;
    CGFloat available = MAX(0.0, directionSpace - 12.0);
    NSInteger maxItems = (NSInteger)floor(
        (available + LCNPdockItemSpacing) /
        (itemDiameter + LCNPdockItemSpacing));
    // 设置齿轮暂时隐藏（大哥要求，以后需要再恢复）：只留首页一位。
    NSInteger maxApps = MAX(0, maxItems - 1); // 首页（设置隐藏）
    if ((NSInteger)apps.count > maxApps) {
        apps = [apps subarrayWithRange:NSMakeRange(0, (NSUInteger)maxApps)];
    }
    return apps;
}

- (NSString *)signatureForDockApps:(NSArray<LCNPAppModel *> *)apps {
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    for (LCNPAppModel *app in apps) {
        // 名字/自定义图标版本/应用版本入签名：展开期间改名、
        // 换图标、更新换图标都要重建，不显示旧图标旧名。
        [keys addObject:[NSString stringWithFormat:@"%@#%@#%.0f#%@",
            app.folderName ?: app.bundleId ?: @"",
            app.effectiveDisplayName ?: @"",
            app.customIconVersion,
            app.versionString ?: @""]];
    }
    // 直径与窗口几何入签名：球大小或横竖屏改了，展开中的
    // 竖列也要按新大小/新高度/新球心重建。
    [keys addObject:[NSString stringWithFormat:@"d%.0f-%.0fx%.0f-%.0f,%.0f",
                     [self dockItemDiameter],
                     CGRectGetWidth(self.window.bounds),
                     CGRectGetHeight(self.window.bounds),
                     self.ball.center.x, self.ball.center.y]];
    return [keys componentsJoinedByString:@"|"];
}

- (UIButton *)dockCircleButtonWithSymbol:(NSString *)symbol
                                   label:(NSString *)label
                                  action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    button.accessibilityLabel = label;
    button.layer.shadowColor = [UIColor blackColor].CGColor;
    button.layer.shadowOpacity = 0.16;
    button.layer.shadowRadius = 10.0;
    button.layer.shadowOffset = CGSizeMake(0, 4);
    CGFloat itemDiameter = [self dockItemDiameter];
    UIVisualEffectView *glass =
        LCNPStyleGlass(LCNPCreateLiquidGlassViewOuterBorderOnly(itemDiameter / 2.0));
    glass.frame = CGRectMake(0, 0, itemDiameter, itemDiameter);
    glass.userInteractionEnabled = NO;
    // 清透液态玻璃：不加深灰/黑 tint，背景色彩透出来。
    [button addSubview:glass];
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration
        configurationWithPointSize:itemDiameter * 18.0 / 44.0
                           weight:UIImageSymbolWeightSemibold];
    UIImageView *symbolView = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:symbol withConfiguration:config]];
    symbolView.tintColor = [UIColor labelColor];
    symbolView.contentMode = UIViewContentModeCenter;
    symbolView.frame = glass.bounds;
    symbolView.userInteractionEnabled = NO;
    [button addSubview:symbolView];
    [button addTarget:self action:action
     forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (void)rebuildDock {
    [self.dockView removeFromSuperview];
    self.dockView = nil;
    self.window.dockView = nil;
    if (self.window == nil || self.rootViewController == nil) return;
    NSArray<LCNPAppModel *> *apps = [self currentDockApps];
    self.dockApps = apps;
    self.dockSignature = [self signatureForDockApps:apps];
    NSUInteger itemCount = apps.count + 1; // 应用 + 首页（设置齿轮隐藏，代码保留可恢复）
    CGFloat itemDiameter = [self dockItemDiameter];
    // 四周留 6pt 给右上角红叉跨角显示、不被竖列边界裁掉。
    CGFloat dockPadding = 6.0;
    CGFloat totalHeight = itemCount * itemDiameter +
        (itemCount - 1) * LCNPdockItemSpacing + dockPadding * 2.0;
    CGRect bounds = self.window.bounds;
    UIEdgeInsets safe = self.window.safeAreaInsets;
    CGFloat top = MAX(safe.top + 8.0, 24.0);
    CGFloat bottom = CGRectGetHeight(bounds) - MAX(safe.bottom + 8.0, 24.0);
    CGRect ballFrame = self.ball != nil ? self.ball.frame
                                        : [self ballRestFrame];
    // 竖列图标与悬浮球同轴：按球心定位，不再固定贴边，
    // 图标与球同大（36–72），球大小或吸附边变化时中心都对齐。
    CGFloat ballCenterX = self.ball != nil ? self.ball.center.x
                                           : CGRectGetMidX(ballFrame);
    CGFloat x = ballCenterX - itemDiameter / 2.0 - dockPadding;
    // 默认排球上方；上方连首页都放不下才排下方。应用数已按上方
    // 空间截断，正常不会走到 clamp 与球重叠。
    CGFloat yBelow = CGRectGetMaxY(ballFrame) + 10.0;
    CGFloat yAbove = CGRectGetMinY(ballFrame) - 10.0 - totalHeight;
    CGFloat y;
    if (yAbove >= top) {
        y = yAbove;
    } else if (yBelow + totalHeight <= bottom) {
        y = yBelow;
    } else {
        y = LCNPClamp(yAbove, top, MAX(top, bottom - totalHeight));
    }
    UIView *dock = [[UIView alloc] initWithFrame:CGRectMake(
        x, y, itemDiameter + dockPadding * 2.0, totalHeight)];
    dock.backgroundColor = [UIColor clearColor];
    CGFloat itemY = dockPadding;
    for (NSUInteger index = 0; index < itemCount; index++) {
        UIButton *button = nil;
        if (index < apps.count) {
            LCNPAppModel *app = apps[index];
            button = [UIButton buttonWithType:UIButtonTypeCustom];
            button.tag = (NSInteger)index;
            button.accessibilityLabel = app.effectiveDisplayName ?: @"应用";
            button.layer.shadowColor = [UIColor blackColor].CGColor;
            button.layer.shadowOpacity = 0.16;
            button.layer.shadowRadius = 10.0;
            button.layer.shadowOffset = CGSizeMake(0, 4);
            UIVisualEffectView *glass =
                LCNPStyleGlass(LCNPCreateLiquidGlassViewOuterBorderOnly(itemDiameter / 2.0));
            glass.frame = CGRectMake(0, 0, itemDiameter, itemDiameter);
            glass.userInteractionEnabled = NO;
            [button addSubview:glass];
            UIImage *icon = [app cachedIconImage] ?: [app iconImage]
                ?: [app placeholderIconImage];
            UIImageView *iconView =
                [[UIImageView alloc] initWithImage:icon];
            iconView.frame = CGRectMake(0, 0, itemDiameter,
                                        itemDiameter);
            iconView.contentMode = UIViewContentModeScaleAspectFill;
            iconView.layer.cornerRadius = itemDiameter / 2.0;
            iconView.layer.cornerCurve = kCACornerCurveContinuous;
            // 只留玻璃外层白边，图标不再叠一圈内边。
            iconView.clipsToBounds = YES;
            iconView.userInteractionEnabled = NO;
            [button addSubview:iconView];
            [button addTarget:self action:@selector(handleDockAppTap:)
             forControlEvents:UIControlEventTouchUpInside];
            // 长按关闭只挂竖列列表里的应用图标，别处长按不变。
            UILongPressGestureRecognizer *longPress =
                [[UILongPressGestureRecognizer alloc]
                    initWithTarget:self
                            action:@selector(handleDockAppLongPress:)];
            longPress.minimumPressDuration = 0.45;
            longPress.allowableMovement = 20.0;
            // 认出长按就取消按钮点按，松手不误进应用。
            longPress.cancelsTouchesInView = YES;
            [button addGestureRecognizer:longPress];
        } else if (index == apps.count) {
            button = [self dockCircleButtonWithSymbol:@"house.fill"
                                                label:@"回桌面"
                                               action:@selector(handleDockHomeTap)];
        } else {
            // 设置在首页正下方：同圆按钮、同尺寸、同玻璃样式，齿轮图标。
            button = [self dockCircleButtonWithSymbol:@"gearshape.fill"
                                                label:@"设置"
                                               action:@selector(handleDockSettingsTap)];
        }
        button.frame = CGRectMake(dockPadding, itemY, itemDiameter,
                                  itemDiameter);
        [dock addSubview:button];
        if (index < apps.count) {
            // 右上角红色 x：跨在图标角上，点它真关闭该应用。
            UIButton *closeButton =
                [LCNPCloseButton buttonWithType:UIButtonTypeCustom];
            closeButton.tag = 1000 + (NSInteger)index;
            closeButton.accessibilityLabel = [NSString stringWithFormat:
                @"关闭%@", apps[index].effectiveDisplayName ?: @"应用"];
            closeButton.backgroundColor = [UIColor systemRedColor];
            closeButton.layer.cornerRadius = 9.0;
            closeButton.layer.cornerCurve = kCACornerCurveContinuous;
            closeButton.layer.borderWidth = 1.5;
            closeButton.layer.borderColor = [UIColor whiteColor].CGColor;
            closeButton.layer.shadowColor = [UIColor blackColor].CGColor;
            closeButton.layer.shadowOpacity = 0.25;
            closeButton.layer.shadowRadius = 3.0;
            closeButton.layer.shadowOffset = CGSizeMake(0, 1);
            UIImageSymbolConfiguration *closeConfig =
                [UIImageSymbolConfiguration
                    configurationWithPointSize:8.0
                                        weight:UIImageSymbolWeightBold];
            [closeButton setImage:
                [UIImage systemImageNamed:@"xmark"
                        withConfiguration:closeConfig]
                         forState:UIControlStateNormal];
            closeButton.tintColor = [UIColor whiteColor];
            closeButton.frame = CGRectMake(
                dockPadding + itemDiameter - 13.0, itemY - 5.0, 18.0, 18.0);
            [closeButton addTarget:self
                            action:@selector(handleDockCloseTap:)
                  forControlEvents:UIControlEventTouchUpInside];
            [dock addSubview:closeButton];
        }
        if (index + 1 < itemCount) {
            UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(
                dockPadding + itemDiameter / 2.0 - 2.0,
                itemY + itemDiameter +
                    LCNPdockItemSpacing / 2.0 - 2.0, 4.0, 4.0)];
            dot.backgroundColor =
                [UIColor colorWithWhite:1.0 alpha:0.75];
            dot.layer.cornerRadius = 2.0;
            dot.userInteractionEnabled = NO;
            [dock addSubview:dot];
        }
        itemY += itemDiameter + LCNPdockItemSpacing;
    }
    [self.rootViewController.view addSubview:dock];
    self.dockView = dock;
    self.window.dockView = dock;
    // 竖列在按钮之下，按钮始终可见可按收起。
    [self.rootViewController.view bringSubviewToFront:self.ball];
}

- (void)rebuildDockIfNeeded {
    if (!self.dockExpanded) return;
    NSArray<LCNPAppModel *> *apps = [self currentDockApps];
    if (![[self signatureForDockApps:apps]
            isEqualToString:self.dockSignature ?: @""]) {
        [self rebuildDock];
    }
}

- (void)expandDock {
    if (![self ensureWindow]) return;
    self.dockExpanded = YES;
    [self cancelIdleTimers];
    if (self.idleStage != LCNPFloatingBallIdleStageNormal) {
        self.idleStage = LCNPFloatingBallIdleStageNormal;
        [self layoutBallAnimated:NO];
        [self applyBallAlphaAnimated:NO];
    }
    [self rebuildDock];
    if (self.dockView == nil) return;
    if (UIAccessibilityIsReduceMotionEnabled()) return;
    CGFloat shift = [self dockOnLeft] ? -10.0 : 10.0;
    NSUInteger order = 0;
    for (UIView *subview in self.dockView.subviews) {
        // 红叉/分隔点跟所属图标同批入场，不先于图标全显。
        BOOL isItemButton = [subview isKindOfClass:[UIButton class]] &&
            subview.tag < 1000;
        NSUInteger itemOrder = isItemButton ? order : (order > 0 ? order - 1 : 0);
        subview.alpha = 0.0;
        subview.transform = CGAffineTransformConcat(
            CGAffineTransformMakeScale(0.7, 0.7),
            CGAffineTransformMakeTranslation(shift, 0));
        [UIView animateWithDuration:0.34
                              delay:itemOrder * 0.045
             usingSpringWithDamping:0.72
              initialSpringVelocity:0.4
                            options:UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            subview.alpha = 1.0;
            subview.transform = CGAffineTransformIdentity;
        } completion:nil];
        if (isItemButton) order++;
    }
}

- (void)collapseVerticalListAnimated:(BOOL)animated {
    [self collapseDockAnimated:animated];
}

- (void)collapseDockAnimated:(BOOL)animated {
    if (!self.dockExpanded && self.dockView == nil) return;
    self.dockExpanded = NO;
    if (self.enabledCached && !self.idleHidden &&
        self.activeTouch == nil && !self.panning) {
        [self scheduleIdleHide];
    }
    UIView *dock = self.dockView;
    self.dockView = nil;
    self.window.dockView = nil;
    self.dockSignature = nil;
    if (dock == nil) return;
    if (animated && !UIAccessibilityIsReduceMotionEnabled()) {
        [UIView animateWithDuration:0.20 animations:^{
            dock.alpha = 0.0;
            dock.transform = CGAffineTransformMakeScale(0.92, 0.92);
        } completion:^(BOOL finished) {
            [dock removeFromSuperview];
        }];
    } else {
        [dock removeFromSuperview];
    }
}

- (void)handleDockAppTap:(UIButton *)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)self.dockApps.count) {
        return;
    }
    LCNPAppModel *app = self.dockApps[sender.tag];
    [self ballActionFeedback];
    // 立即移除，不留淡出残影盖在应用/桌面上。
    [self collapseDockAnimated:NO];
    [[LCNPGuestManager sharedManager] activateFloatingDockApp:app];
    [self scheduleIdleHide];
}

/// 红叉/长按竖列应用图标：真关闭该应用（closeWindow），
/// 关完竖列原地刷新去掉它；其他应用与首页不受影响。
- (void)closeDockAppAtIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)self.dockApps.count) return;
    LCNPAppModel *app = self.dockApps[index];
    [self ballActionFeedback];
    __weak typeof(self) weakSelf = self;
    BOOL closed = [[LCNPGuestManager sharedManager]
        closeFloatingDockApp:app
                  completion:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf != nil && strongSelf.dockExpanded) {
            [strongSelf rebuildDock];
        }
    }];
    if (!closed && self.dockExpanded) {
        // 没找到客体（列表已过期）：刷新竖列，不假装已关闭。
        [self rebuildDock];
    }
}

- (void)handleDockCloseTap:(UIButton *)sender {
    [self closeDockAppAtIndex:sender.tag - 1000];
}

- (void)handleDockAppLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    [self closeDockAppAtIndex:gesture.view.tag];
}

- (void)handleDockHomeTap {
    [self ballActionFeedback];
    [self collapseDockAnimated:NO];
    [self returnToDesktop];
    [self scheduleIdleHide];
}

- (void)handleDockSettingsTap {
    [self ballActionFeedback];
    [self collapseDockAnimated:NO];
    [self openPluginSettings];
    [self scheduleIdleHide];
}

#pragma mark 核心动作

- (void)returnToDesktop {
    [[LCNPGuestManager sharedManager] dismissAppSwitcher];
    if (self.classicMode) {
        [[LCNPGuestManager sharedManager] classicReturnHomeFromFloatingBall];
        return;
    }
    BOOL returned =
        [[LCNPGuestManager sharedManager] returnVisibleGuestToDesktop];
    if (!returned) {
        [[LCNPDesktopManager sharedManager] showDesktopFromFloatingBall];
    }
}

/// 竖列设置：进插件设置页。先记 pendingTab=3，客体收起/经典回宿主
/// 完成时桌面消费它切到设置页；无客体时直接露设置页。
- (void)openPluginSettings {
    [[LCNPGuestManager sharedManager] dismissAppSwitcher];
    @try {
        NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
        [defaults setInteger:3 forKey:[LCNPDefaultsPrefix
            stringByAppendingString:@"pendingTab"]];
        [defaults synchronize];
    } @catch (NSException *exception) {
    }
    if (self.classicMode) {
        [[LCNPGuestManager sharedManager] classicReturnHomeFromFloatingBall];
        return;
    }
    BOOL returned =
        [[LCNPGuestManager sharedManager] returnVisibleGuestToDesktop];
    if (!returned) {
        [[LCNPDesktopManager sharedManager] showSettingsFromFloatingBall];
    }
    // 有客体时 returnVisibleGuest... 完成会 showDesktopFromFloatingBall
    // 并消费 pendingTab 切设置页，不在此抢先露桌面盖住收起动画。
}

@end

#pragma mark - 摸屏任意处唤回（事件旁听）

@implementation UIApplication (LCNPFloatingButtonTouch)

- (void)lcnp_floatingButtonSendEvent:(UIEvent *)event {
    @try {
        if (event.type == UIEventTypeTouches) {
            for (UITouch *touch in event.allTouches) {
                if (touch.phase == UITouchPhaseBegan) {
                    if (LCNPFloatingBallIsLiveProcessListener) {
                        // 多任务客体进程：节流发跨进程通知给宿主唤回，
                        // 本进程不建球、不读设置、不改事件。
                        static NSTimeInterval lastPostTime = 0;
                        NSTimeInterval now =
                            [NSDate timeIntervalSinceReferenceDate];
                        if (now - lastPostTime >= 0.25) {
                            lastPostTime = now;
                            CFNotificationCenterPostNotification(
                                CFNotificationCenterGetDarwinNotifyCenter(),
                                (__bridge CFStringRef)
                                    LCNPFloatingBallGuestTouchNotification,
                                NULL, NULL, YES);
                        }
                    } else {
                        [[LCNPFloatingBallManager sharedManager]
                            noteScreenTouchBegan];
                    }
                    break;
                }
            }
        }
    } @catch (NSException *exception) {
    }
    // 原实现已保存，直调不拦截、不改事件，客体触摸照常走。
    if (LCNPFloatingBallOriginalSendEventIMP != NULL) {
        ((void (*)(id, SEL, UIEvent *))
            LCNPFloatingBallOriginalSendEventIMP)(
                self, @selector(sendEvent:), event);
    }
}

@end
