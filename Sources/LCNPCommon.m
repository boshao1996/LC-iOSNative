// LCNPCommon.m
// LC原生插件（LC-iOSNative）

#import "LCNPCommon.h"
#import "LCNPLog.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <QuartzCore/QuartzCore.h>
#import <LocalAuthentication/LocalAuthentication.h>
#import <ImageIO/ImageIO.h>
#import <CommonCrypto/CommonDigest.h>
#include <string.h>
#include <stdlib.h>

NSString *const LCNPVersion = @"1.5";
NSString *const LCNPDisplayName = @"LC原生插件（LC-iOSNative）";
NSString *const LCNPDefaultsPrefix = @"LCNP.";
NSString *const LCNPAppearanceModeChangedNotification =
    @"LCNPAppearanceModeChanged";

#pragma mark - 日夜间模式（外观）

static const void *LCNPAppearanceWindowTagKey =
    &LCNPAppearanceWindowTagKey;
static UIInterfaceOrientationMask LCNPDesiredOrientationMask = 0;
static UIInterfaceOrientationMask LCNPLastOrientationRequestMask = 0;
static NSTimeInterval LCNPLastOrientationRequestAt = 0;
static NSUInteger LCNPDesiredOrientationGeneration = 0;

LCNPAppearanceMode LCNPAppearanceModeCurrent(void) {
    // 不缓存：宿主改了选择，经典客体进程下次建窗也要读到新值。
    @try {
        NSString *key = [LCNPDefaultsPrefix
            stringByAppendingString:@"appearance.mode"];
        for (NSUserDefaults *defaults in
             @[[LCNPEnv pluginDefaults],
               [NSUserDefaults standardUserDefaults]]) {
            id value = [defaults objectForKey:key];
            if ([value isKindOfClass:[NSNumber class]]) {
                NSInteger mode = [value integerValue];
                if (mode >= LCNPAppearanceModeSystem &&
                    mode <= LCNPAppearanceModeDark) {
                    return (LCNPAppearanceMode)mode;
                }
            }
        }
    } @catch (NSException *exception) {
    }
    return LCNPAppearanceModeSystem;
}

NSString *LCNPAppearanceModeName(LCNPAppearanceMode mode) {
    switch (mode) {
        case LCNPAppearanceModeLight: return @"浅色";
        case LCNPAppearanceModeDark: return @"深色";
        case LCNPAppearanceModeSystem:
        default: return @"跟随系统";
    }
}

static UIUserInterfaceStyle LCNPAppearanceOverrideStyle(void) {
    switch (LCNPAppearanceModeCurrent()) {
        case LCNPAppearanceModeLight: return UIUserInterfaceStyleLight;
        case LCNPAppearanceModeDark: return UIUserInterfaceStyleDark;
        case LCNPAppearanceModeSystem:
        default: return UIUserInterfaceStyleUnspecified;
    }
}

void LCNPApplyAppearanceModeToWindow(UIWindow *window) {
    if (window == nil) return;
    @try {
        objc_setAssociatedObject(window, LCNPAppearanceWindowTagKey,
                                 @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        window.overrideUserInterfaceStyle =
            LCNPAppearanceOverrideStyle();
    } @catch (NSException *exception) {
    }
}

static void LCNPApplyAppearanceModeToPluginWindows(void) {
    @try {
        for (UIWindow *window in [LCNPEnv allWindows]) {
            if (objc_getAssociatedObject(window,
                    LCNPAppearanceWindowTagKey) != nil) {
                window.overrideUserInterfaceStyle =
                    LCNPAppearanceOverrideStyle();
            }
        }
    } @catch (NSException *exception) {
    }
}

void LCNPSetAppearanceMode(LCNPAppearanceMode mode) {
    LCNPAppearanceMode valid =
        (mode >= LCNPAppearanceModeSystem &&
         mode <= LCNPAppearanceModeDark)
            ? mode : LCNPAppearanceModeSystem;
    @try {
        NSString *key = [LCNPDefaultsPrefix
            stringByAppendingString:@"appearance.mode"];
        // 双写：appGroup 与 standard 都存，任一进程读路径都拿到。
        for (NSUserDefaults *defaults in
             @[[LCNPEnv pluginDefaults],
               [NSUserDefaults standardUserDefaults]]) {
            [defaults setInteger:valid forKey:key];
            [defaults synchronize];
        }
    } @catch (NSException *exception) {
    }
    LCNPApplyAppearanceModeToPluginWindows();
    [[NSNotificationCenter defaultCenter]
        postNotificationName:LCNPAppearanceModeChangedNotification
                      object:nil];
}

BOOL LCNPAppearanceIsDark(UITraitCollection *traits) {
    switch (LCNPAppearanceModeCurrent()) {
        case LCNPAppearanceModeDark: return YES;
        case LCNPAppearanceModeLight: return NO;
        case LCNPAppearanceModeSystem:
        default: break;
    }
    if (traits != nil) {
        return traits.userInterfaceStyle == UIUserInterfaceStyleDark;
    }
    if ([NSThread isMainThread]) {
        @try {
            return UIScreen.mainScreen.traitCollection
                       .userInterfaceStyle == UIUserInterfaceStyleDark;
        } @catch (NSException *exception) {
        }
    }
    return NO;
}

#pragma mark - 全局外观风格（统一实现，各文件勿再复制）

// 外观助手统一导出：Desktop/Guest/Settings/FloatingBall 共用这一份，
// 键名/默认值/遮罩逻辑只维护此处。头文件未同步前，各文件用同签名
// extern 声明兼容（签名以本处为准）。
// 玻璃与圆角设置已删：固定默认液态玻璃（开、通透度 50
// 基准清透档）、圆角固定标准，旧存值一律忽略。
extern NSInteger LCNPLaunchAnimationStyle(void);

id LCNPStyleStored(NSString *suffix) {
    NSString *key = [LCNPDefaultsPrefix stringByAppendingString:suffix];
    id value = [[LCNPEnv pluginDefaults] objectForKey:key];
    if (![value isKindOfClass:[NSNumber class]]) {
        value = [[NSUserDefaults standardUserDefaults] objectForKey:key];
    }
    return [value isKindOfClass:[NSNumber class]] ? value : nil;
}
BOOL LCNPStyleGlassEnabled(void) { return YES; }
CGFloat LCNPStyleTransparency(void) { return 50; }
CGFloat LCNPStyleCorner(CGFloat radius) { return radius; }
// 进应用动画样式：0 原生展开（默认）/ 1 淡入淡出 / 2 关闭。
// 新键双写应用组+standard；无新键时按旧开关迁移：
// 原开=原生展开，原关=关闭，旧用户观感不变。旧开关与
// LCNPSettings launchAnimationEnabled 同口径（只读应用组域、
// 未存默认开），此处直读免 Common 反向依赖 Settings。
NSInteger LCNPLaunchAnimationStyle(void) {
    @try {
        for (NSUserDefaults *defaults in
             @[[LCNPEnv pluginDefaults],
               [NSUserDefaults standardUserDefaults]]) {
            id value = [defaults
                objectForKey:@"LCNP.launchAnimation.style"];
            if ([value isKindOfClass:[NSNumber class]]) {
                NSInteger style = [value integerValue];
                return (style >= 0 && style <= 2) ? style : 0;
            }
        }
        id legacy = [[LCNPEnv pluginDefaults] objectForKey:
            [LCNPDefaultsPrefix
                stringByAppendingString:@"module.launchAnimation"]];
        if ([legacy isKindOfClass:[NSNumber class]]) {
            return [legacy boolValue] ? 0 : 2;
        }
    } @catch (NSException *exception) {
    }
    return 0;
}

static const void *LCNPStyleGlassOriginalBackgroundKey =
    &LCNPStyleGlassOriginalBackgroundKey;
static const void *LCNPStyleGlassOriginalBorderKey =
    &LCNPStyleGlassOriginalBorderKey;

// 幂等：常驻玻璃视图改设置后可重套。遮罩先摘旧层再插，
// 通透度按首次套用前的原始底色/边框色重算，不叠乘越套越透。
UIVisualEffectView *LCNPStyleGlass(UIVisualEffectView *view) {
    if (!view) return view;
    @try {
        id originalBackground = objc_getAssociatedObject(
            view, LCNPStyleGlassOriginalBackgroundKey);
        if (originalBackground == nil) {
            originalBackground = view.backgroundColor ?: [NSNull null];
            objc_setAssociatedObject(
                view, LCNPStyleGlassOriginalBackgroundKey,
                originalBackground, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            id originalBorder = view.layer.borderColor != NULL
                ? [UIColor colorWithCGColor:view.layer.borderColor]
                : [NSNull null];
            objc_setAssociatedObject(
                view, LCNPStyleGlassOriginalBorderKey, originalBorder,
                OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        id originalBorder = objc_getAssociatedObject(
            view, LCNPStyleGlassOriginalBorderKey);
        UIView *oldOverlay = [view.contentView viewWithTag:9104];
        [oldOverlay removeFromSuperview];
        view.backgroundColor =
            [originalBackground isKindOfClass:[UIColor class]]
                ? originalBackground : nil;
        view.layer.borderColor =
            [originalBorder isKindOfClass:[UIColor class]]
                ? [(UIColor *)originalBorder CGColor] : NULL;
    } @catch (NSException *exception) {
    }
    return view;
}


BOOL LCNPMethodSignaturesMatch(Method target, Method hook) {
    if (target == NULL || hook == NULL) return NO;
    const char *a = method_getTypeEncoding(target);
    const char *b = method_getTypeEncoding(hook);
    if (a == NULL || b == NULL) return NO;
    // 类型编码含参数偏移数字（v16@0:8），跨版本/编译器偏移可不同，
    // 只比类型序列本身；任一类型不同（返回值/参数个数/参数类型）即不钩。
    while (*a != '\0' && *b != '\0') {
        while (*a >= '0' && *a <= '9') a++;
        while (*b >= '0' && *b <= '9') b++;
        if (*a != *b) return NO;
        if (*a == '\0') break;
        a++; b++;
    }
    while (*a >= '0' && *a <= '9') a++;
    while (*b >= '0' && *b <= '9') b++;
    return *a == '\0' && *b == '\0';
}

BOOL LCNPTypeEncodingMatches(const char *encoding, const char *expected) {
    if (encoding == NULL || expected == NULL) return NO;
    // expected 可用 | 给多选一，逐个比对去偏移后的类型序列。
    const char *candidate = expected;
    while (candidate != NULL) {
        const char *bar = strchr(candidate, '|');
        size_t length = bar != NULL ? (size_t)(bar - candidate)
                                    : strlen(candidate);
        const char *a = encoding;
        size_t i = 0;
        BOOL ok = YES;
        while (i < length) {
            while (*a >= '0' && *a <= '9') a++;
            if (*a != candidate[i]) { ok = NO; break; }
            a++; i++;
        }
        if (ok) {
            while (*a >= '0' && *a <= '9') a++;
            if (*a == '\0') return YES;
        }
        candidate = bar != NULL ? bar + 1 : NULL;
    }
    return NO;
}

BOOL LCNPClassMethodSignatureMatches(Class cls, SEL selector,
                                     const char *expected) {
    if (cls == Nil || selector == NULL) return NO;
    Method method = class_getClassMethod(cls, selector);
    return method != NULL &&
        LCNPTypeEncodingMatches(method_getTypeEncoding(method), expected);
}
BOOL LCNPInstanceMethodSignatureMatches(Class cls, SEL selector,
                                        const char *expected) {
    if (cls == Nil || selector == NULL) return NO;
    Method method = class_getInstanceMethod(cls, selector);
    return method != NULL &&
        LCNPTypeEncodingMatches(method_getTypeEncoding(method), expected);
}

#pragma mark - 防御式私有调用工具

BOOL LCNPClassExists(NSString *className) {
    if (className.length == 0) {
        return NO;
    }
    return NSClassFromString(className) != Nil;
}

BOOL LCNPCallBoolClassMethod(NSString *className, NSString *selectorName, BOOL fallback) {
    @try {
        Class cls = NSClassFromString(className);
        if (cls == Nil || selectorName.length == 0) {
            return fallback;
        }
        SEL selector = NSSelectorFromString(selectorName);
        if (![cls respondsToSelector:selector] ||
            !LCNPClassMethodSignatureMatches(cls, selector, "B@:|c@:")) {
            return fallback;
        }
        BOOL (*function)(id, SEL) = (BOOL (*)(id, SEL))objc_msgSend;
        return function((id)cls, selector);
    } @catch (NSException *exception) {
        return fallback;
    }
}

id LCNPCallObjectClassMethod(NSString *className, NSString *selectorName) {
    @try {
        Class cls = NSClassFromString(className);
        if (cls == Nil || selectorName.length == 0) {
            return nil;
        }
        SEL selector = NSSelectorFromString(selectorName);
        if (![cls respondsToSelector:selector] ||
            !LCNPClassMethodSignatureMatches(cls, selector, "@@:")) {
            return nil;
        }
        id (*function)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
        return function((id)cls, selector);
    } @catch (NSException *exception) {
        return nil;
    }
}

id LCNPCallObjectInstanceMethod(id target, NSString *selectorName) {
    @try {
        if (target == nil || selectorName.length == 0) {
            return nil;
        }
        SEL selector = NSSelectorFromString(selectorName);
        if (![target respondsToSelector:selector] ||
            !LCNPInstanceMethodSignatureMatches([target class], selector, "@@:")) {
            return nil;
        }
        id (*function)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
        return function(target, selector);
    } @catch (NSException *exception) {
        return nil;
    }
}

BOOL LCNPCallVoidInstanceMethod(id target, NSString *selectorName) {
    @try {
        if (target == nil || selectorName.length == 0) {
            return NO;
        }
        SEL selector = NSSelectorFromString(selectorName);
        if (![target respondsToSelector:selector] ||
            !LCNPInstanceMethodSignatureMatches([target class], selector, "v@:")) {
            return NO;
        }
        void (*function)(id, SEL) = (void (*)(id, SEL))objc_msgSend;
        function(target, selector);
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

id LCNPValueForKeySafe(id target, NSString *key) {
    @try {
        if (target == nil || key.length == 0) {
            return nil;
        }
        return [target valueForKey:key];
    } @catch (NSException *exception) {
        return nil;
    }
}

NSString *LCNPStringFromObject(id object) {
    @try {
        if ([object isKindOfClass:[NSString class]]) {
            NSString *string = (NSString *)object;
            return string.length > 0 ? string : nil;
        }
        if ([object isKindOfClass:[NSURL class]]) {
            NSString *path = [(NSURL *)object path];
            return path.length > 0 ? path : nil;
        }
        return nil;
    } @catch (NSException *exception) {
        return nil;
    }
}

#pragma mark - 插件页面左边缘右滑返回

static char LCNPEdgeSwipeBackGestureKey;
static char LCNPEdgeSwipeBackTargetKey;
static char LCNPEdgeSwipeBackActionKey;
static char LCNPEdgeSwipeBackTriggeredKey;

@implementation UIViewController (LCNPEdgeSwipeBack)

- (void)lcnp_performEdgeSwipeBack {
    // 只让当前最上层页面响应：被子页盖住、已弹弹窗或转场中都不动。
    if (self.presentedViewController != nil ||
        self.transitionCoordinator != nil) {
        return;
    }
    UINavigationController *navigation = self.navigationController;
    if (navigation != nil && navigation.topViewController != self) return;

    NSValue *targetValue =
        objc_getAssociatedObject(self, &LCNPEdgeSwipeBackTargetKey);
    NSString *actionName =
        objc_getAssociatedObject(self, &LCNPEdgeSwipeBackActionKey);
    id target = targetValue.nonretainedObjectValue;
    SEL action = actionName.length > 0
        ? NSSelectorFromString(actionName) : NULL;
    if (target != nil && action != NULL &&
        [target respondsToSelector:action]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        [target performSelector:action];
#pragma clang diagnostic pop
        return;
    }
    if (navigation.viewControllers.count > 1) {
        [navigation popViewControllerAnimated:YES];
    } else if (self.presentingViewController != nil ||
               navigation.presentingViewController != nil) {
        [self dismissViewControllerAnimated:YES completion:nil];
    }
}

- (void)lcnp_handleEdgeSwipeBack:(UIScreenEdgePanGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        objc_setAssociatedObject(self, &LCNPEdgeSwipeBackTriggeredKey, @NO,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    if ([objc_getAssociatedObject(self, &LCNPEdgeSwipeBackTriggeredKey)
            boolValue]) {
        return;
    }
    CGPoint translation = [gesture translationInView:self.view];
    CGPoint velocity = [gesture velocityInView:self.view];
    BOOL horizontal = translation.x > fabs(translation.y) * 1.2;
    BOOL shouldReturn = NO;
    if (gesture.state == UIGestureRecognizerStateChanged) {
        // 滑够距离立即返回，不必等手指抬起。
        shouldReturn = horizontal && translation.x >= 72.0;
    } else if (gesture.state == UIGestureRecognizerStateEnded) {
        shouldReturn = horizontal &&
            (translation.x >= 44.0 ||
             (translation.x >= 24.0 && velocity.x >= 650.0));
    }
    if (!shouldReturn) return;
    objc_setAssociatedObject(self, &LCNPEdgeSwipeBackTriggeredKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self lcnp_performEdgeSwipeBack];
}

- (void)lcnp_installEdgeSwipeBackWithTarget:(id)target action:(SEL)action {
    // 自定义返回与系统 interactive pop 只留一套：设置根页、源、
    // 模块等页面返回去向是桌面而非导航栈上一级，两套同开会双重返回。
    self.navigationController.interactivePopGestureRecognizer.enabled = NO;
    objc_setAssociatedObject(self, &LCNPEdgeSwipeBackTargetKey,
        target != nil ? [NSValue valueWithNonretainedObject:target] : nil,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, &LCNPEdgeSwipeBackActionKey,
        action != NULL ? NSStringFromSelector(action) : nil,
        OBJC_ASSOCIATION_COPY_NONATOMIC);

    UIScreenEdgePanGestureRecognizer *gesture =
        objc_getAssociatedObject(self, &LCNPEdgeSwipeBackGestureKey);
    if (gesture != nil) {
        if (gesture.view != self.view) {
            [gesture.view removeGestureRecognizer:gesture];
            [self.view addGestureRecognizer:gesture];
        }
        return;
    }
    gesture = [[UIScreenEdgePanGestureRecognizer alloc]
        initWithTarget:self action:@selector(lcnp_handleEdgeSwipeBack:)];
    gesture.edges = UIRectEdgeLeft;
    gesture.maximumNumberOfTouches = 1;
    // 不吞页面原有触摸：列表滚动、按钮点按照常；只有从左边缘明显
    // 向右滑才返回。边缘手势本身已把触发范围限制在屏幕左缘。
    gesture.cancelsTouchesInView = NO;
    gesture.delaysTouchesBegan = NO;
    gesture.delaysTouchesEnded = NO;
    [self.view addGestureRecognizer:gesture];
    objc_setAssociatedObject(self, &LCNPEdgeSwipeBackGestureKey, gesture,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

@end

#pragma mark - 液态玻璃材质

/// 液态玻璃视图：UIVisualEffectView + 内侧折射高光渐变层。
/// 高光只贴上缘/左上，像参考图文件夹面板的边缘反光，不糊成灰蒙蒙一层。
@interface LCNPLiquidGlassView : UIVisualEffectView
@property (nonatomic, strong) CAGradientLayer *highlightLayer;
@property (nonatomic, strong) CAShapeLayer *edgeLayer;
@property (nonatomic, strong) CAShapeLayer *specularLayer;
@property (nonatomic, strong) CAShapeLayer *refractionLayer;
@property (nonatomic, assign) CGFloat glassCornerRadius;
@property (nonatomic, assign) BOOL folderGlass;
@end

@implementation LCNPLiquidGlassView
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.bounds;
    self.highlightLayer.frame = bounds;
    self.highlightLayer.cornerRadius = self.glassCornerRadius;
    self.edgeLayer.frame = bounds;
    CGFloat inset = 0.75;
    CGRect edgeRect = CGRectInset(bounds, inset, inset);
    CGFloat radius = MAX(0.0, self.glassCornerRadius - inset);
    CGPathRef edgePath = [UIBezierPath
        bezierPathWithRoundedRect:edgeRect cornerRadius:radius].CGPath;
    self.edgeLayer.path = edgePath;
    if (self.specularLayer != nil) {
        // 亮边不是整圈同亮（文件夹/Dock/悬浮球同一口径）：上缘接住光、下缘只有
        // 一线折射回光，左右自然衰减。圆角矩形路径自左上起笔，
        // 前半段约合上/右缘，后半段约合下/左缘。
        self.specularLayer.frame = bounds;
        self.specularLayer.path = edgePath;
        self.refractionLayer.frame = bounds;
        self.refractionLayer.path = edgePath;
    }
}
@end

static UIVisualEffect *LCNPLiquidGlassEffect(BOOL backdrop, BOOL folder) {
    // 背景层要强模糊压住壁纸细节，与普通玻璃的清透分开：
    // 直接走系统薄材质（比超薄更实），不套 UIGlass 清透档。
    if (backdrop) {
        return [UIBlurEffect
            effectWithStyle:UIBlurEffectStyleSystemThinMaterial];
    }
    @try {
        Class glassClass = NSClassFromString(@"UIGlassEffect");
        SEL factory = NSSelectorFromString(@"effectWithStyle:");
        if (glassClass != Nil && [glassClass respondsToSelector:factory]) {
            // UIGlassEffectStyleRegular = 0；iOS 26+ 才有此类，
            // 18 及更旧取不到类直接走下面超薄材质退路。
            id effect = ((id (*)(id, SEL, NSInteger))objc_msgSend)(
                glassClass, factory, 0);
            // UIGlassEffect 属性跨版本防御设置：清透、不要灰 tint。
            @try {
                [effect setValue:[UIColor colorWithWhite:1.0
                                                   alpha:folder ? 0.01 : 0.025]
                          forKey:@"tintColor"];
            } @catch (NSException *exception) {
            }
            @try {
                [effect setValue:@NO forKey:@"interactive"];
            } @catch (NSException *exception) {
            }
            if ([effect isKindOfClass:[UIVisualEffect class]]) {
                return (UIVisualEffect *)effect;
            }
        }
    } @catch (NSException *exception) {
    }
    // 旧系统退回：超薄材质本身最透，色彩能透出来。
    // 全部用自适应超薄材质跟随日夜间：浅色透亮、深色压暗，
    // 不再写死浅色材质（深色模式下玻璃发白刺眼）。
    (void)folder;
    return [UIBlurEffect effectWithStyle:
        UIBlurEffectStyleSystemUltraThinMaterial];
}

static void LCNPDecorateLiquidGlassView(LCNPLiquidGlassView *view,
                                        CGFloat cornerRadius,
                                        BOOL withBorder,
                                        BOOL folder,
                                        BOOL innerEdge) {
    view.glassCornerRadius = cornerRadius;
    view.folderGlass = folder;
    view.backgroundColor = [UIColor colorWithWhite:1.0
                                             alpha:folder ? 0.01 : 0.025];
    view.layer.cornerRadius = cornerRadius;
    view.layer.cornerCurve = kCACornerCurveContinuous;
    view.clipsToBounds = YES;
    if (withBorder) {
        view.layer.borderWidth = 0.75;
        view.layer.borderColor = [UIColor colorWithWhite:1.0
                                                   alpha:folder ? 0.55 : 0.75].CGColor;
    }

    CAGradientLayer *highlight = [CAGradientLayer layer];
    if (folder) {
        // 文件夹只在上缘留薄光、底部留极淡回光，中部完全清透，
        // 壁纸和迷你图标颜色不被斜向白雾洗掉。
        highlight.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.15].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.025].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.07].CGColor,
        ];
        highlight.locations = @[@0.0, @0.16, @0.78, @1.0];
        highlight.startPoint = CGPointMake(0.5, 0.0);
        highlight.endPoint = CGPointMake(0.5, 1.0);
    } else if (withBorder && !innerEdge) {
        // 只留外层白边时高光压到细微一层，不再在内侧糊出第二圈白。
        highlight.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.16].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.04].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.05].CGColor,
        ];
        highlight.locations = @[@0.0, @0.22, @0.62, @1.0];
        highlight.startPoint = CGPointMake(0.08, 0.0);
        highlight.endPoint = CGPointMake(0.92, 1.0);
    } else {
        highlight.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.42].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.12].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.16].CGColor,
        ];
        highlight.locations = @[@0.0, @0.22, @0.62, @1.0];
        highlight.startPoint = CGPointMake(0.08, 0.0);
        highlight.endPoint = CGPointMake(0.92, 1.0);
    }
    highlight.cornerCurve = kCACornerCurveContinuous;
    highlight.masksToBounds = YES;
    [view.contentView.layer insertSublayer:highlight atIndex:0];
    view.highlightLayer = highlight;

    if (withBorder && innerEdge) {
        CAShapeLayer *edge = [CAShapeLayer layer];
        edge.fillColor = [UIColor clearColor].CGColor;
        edge.strokeColor = [UIColor colorWithWhite:1.0
                                             alpha:folder ? 0.45 : 0.78].CGColor;
        edge.lineWidth = 1.0;
        [view.contentView.layer addSublayer:edge];
        view.edgeLayer = edge;
    }
    if (withBorder && innerEdge) {
        CAShapeLayer *specular = [CAShapeLayer layer];
        specular.fillColor = [UIColor clearColor].CGColor;
        specular.strokeColor = [UIColor colorWithWhite:1.0 alpha:folder ? 0.72 : 0.88].CGColor;
        specular.lineWidth = 1.0;
        specular.strokeStart = 0.03;
        specular.strokeEnd = 0.47;
        specular.lineCap = kCALineCapRound;
        [view.contentView.layer addSublayer:specular];
        view.specularLayer = specular;
        CAShapeLayer *refraction = [CAShapeLayer layer];
        refraction.fillColor = [UIColor clearColor].CGColor;
        refraction.strokeColor = [UIColor colorWithWhite:1.0 alpha:folder ? 0.26 : 0.34].CGColor;
        refraction.lineWidth = 0.75;
        refraction.strokeStart = 0.55;
        refraction.strokeEnd = 0.96;
        refraction.lineCap = kCALineCapRound;
        [view.contentView.layer addSublayer:refraction];
        view.refractionLayer = refraction;
    }
}

UIVisualEffectView *LCNPCreateLiquidGlassView(CGFloat cornerRadius) {
    LCNPLiquidGlassView *view = [[LCNPLiquidGlassView alloc]
        initWithEffect:LCNPLiquidGlassEffect(NO, NO)];
    LCNPDecorateLiquidGlassView(view, cornerRadius, YES, NO, YES);
    return view;
}

UIVisualEffectView *LCNPCreateLiquidGlassViewOuterBorderOnly(CGFloat cornerRadius) {
    LCNPLiquidGlassView *view = [[LCNPLiquidGlassView alloc]
        initWithEffect:LCNPLiquidGlassEffect(NO, NO)];
    // 外层 layer.border 白边保留；内侧 edge/specular/refraction
    // 三条线全不加，只剩压低的高光渐变，不再双层白框。
    LCNPDecorateLiquidGlassView(view, cornerRadius, YES, NO, NO);
    return view;
}

UIVisualEffectView *LCNPCreateLiquidGlassViewWithoutBorder(CGFloat cornerRadius) {
    LCNPLiquidGlassView *view = [[LCNPLiquidGlassView alloc]
        initWithEffect:LCNPLiquidGlassEffect(NO, NO)];
    LCNPDecorateLiquidGlassView(view, cornerRadius, NO, NO, NO);
    return view;
}

UIVisualEffectView *LCNPCreateFolderLiquidGlassView(CGFloat cornerRadius) {
    LCNPLiquidGlassView *view = [[LCNPLiquidGlassView alloc]
        initWithEffect:LCNPLiquidGlassEffect(NO, YES)];
    LCNPDecorateLiquidGlassView(view, cornerRadius, YES, YES, YES);
    return view;
}

UIVisualEffectView *LCNPCreateLiquidGlassBackdropView(void) {
    LCNPLiquidGlassView *view = [[LCNPLiquidGlassView alloc]
        initWithEffect:LCNPLiquidGlassEffect(YES, NO)];
    // 背景只强模糊透色：不加灰/黑 tint，壁纸与应用色彩透出来。
    view.glassCornerRadius = 0.0;
    view.backgroundColor = [UIColor clearColor];
    view.clipsToBounds = YES;
    return view;
}

UIColor *LCNPAverageColorForImage(UIImage *image) {
    CGImageRef cgImage = image.CGImage;
    if (cgImage == NULL) return [UIColor systemBackgroundColor];
    unsigned char pixel[4] = {0, 0, 0, 0};
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(
        pixel, 1, 1, 8, 4, space,
        (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (context == NULL) return [UIColor systemBackgroundColor];
    CGContextDrawImage(context, CGRectMake(0, 0, 1, 1), cgImage);
    CGContextRelease(context);
    return [UIColor colorWithRed:pixel[0] / 255.0
                           green:pixel[1] / 255.0
                            blue:pixel[2] / 255.0 alpha:1.0];
}

LCNPOpenEffectParams LCNPOpenEffectParamsCurrent(void) {
    // 贴近原生 App Switcher / 打开：稍长时长、稍软阻尼、初速适中，
    // 图标路径仅用于「从图标打开」；切换器点卡走大卡展开不走图标淡出。
    return (LCNPOpenEffectParams){0.42, 0.88, 0.28, 1.15, 0.0, 0.18, 1.02, 0.90};
}

LCNPSwitcherEffectParams LCNPSwitcherEffectParamsCurrent(void) {
    // 原生堆叠：邻卡轻微缩小、变淡、下沉，轻甩最多两张、快甩最多三张。
    return (LCNPSwitcherEffectParams){0.990, 0.035, 0.10, 6.0,
        0.012, 0.06, 4.0, 0.55, 2, 3};
}

void LCNPApplyLiquidGlassEdge(UIView *view, CGFloat cornerRadius) {
    if (view == nil) return;
    view.layer.cornerRadius = cornerRadius;
    view.layer.cornerCurve = kCACornerCurveContinuous;
    view.layer.borderWidth = 0.5;
    view.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.72].CGColor;
    view.clipsToBounds = YES;
    for (CALayer *sublayer in view.layer.sublayers) {
        if ([sublayer.name
                isEqualToString:@"LCNPLiquidGlassHighlight"]) {
            sublayer.frame = view.bounds;
            sublayer.cornerRadius = cornerRadius;
            // iOS CALayer 无 autoresizingMask，frame 已在上面按 bounds 重设
            return;
        }
    }
    CAGradientLayer *highlight = [CAGradientLayer layer];
    highlight.name = @"LCNPLiquidGlassHighlight";
    highlight.frame = view.bounds;
    highlight.colors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:0.38].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.08].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
    ];
    highlight.locations = @[@0.0, @0.30, @0.72];
    highlight.startPoint = CGPointMake(0.0, 0.0);
    highlight.endPoint = CGPointMake(1.0, 1.0);
    highlight.cornerRadius = cornerRadius;
    highlight.cornerCurve = kCACornerCurveContinuous;
    highlight.masksToBounds = YES;
    [view.layer insertSublayer:highlight atIndex:0];
}


#pragma mark - 图标缓存

// 图标缓存用强引用字典不用 NSCache：切到别的 App 再切回 LC 时
// NSCache 会被系统清空，前台重扫重建后全部图标先变紫色占位、
// 再逐批回填（真机视频实证）。强缓存切回直接命中、不闪占位；
// 上限 200 个先入先出，防无限涨内存。
static NSMutableDictionary<NSString *, UIImage *> *LCNPIconCache(void) {
    static NSMutableDictionary<NSString *, UIImage *> *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSMutableDictionary dictionary];
    });
    return cache;
}

static UIImage *LCNPCachedIconForKey(NSString *key) {
    if (key.length == 0) return nil;
    @synchronized (LCNPIconCache()) {
        return LCNPIconCache()[key];
    }
}

static void LCNPStoreIconForKey(UIImage *image, NSString *key) {
    if (image == nil || key.length == 0) return;
    static NSMutableArray<NSString *> *order = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        order = [NSMutableArray array];
    });
    @synchronized (LCNPIconCache()) {
        if (LCNPIconCache()[key] == nil) {
            [order addObject:key];
        }
        LCNPIconCache()[key] = image;
        while (order.count > 200) {
            NSString *oldest = order.firstObject;
            [order removeObjectAtIndex:0];
            [LCNPIconCache() removeObjectForKey:oldest];
        }
    }
}

// 磁盘图标缓存：强内存缓存只救切回前台，LC 进程被杀/重启后冷启动
// 仍是空的，桌面首帧全是紫色占位图再逐批填（真机视频实证约 1.7 秒）。
// 生成过的真图标落一份 PNG 到应用组 LC-iOSNative/IconCache（取不到
// 应用组退回 Documents，与自定义图标同一口径），冷启动首帧前同步
// 解码小图进内存缓存，首帧就是真图标；应用更新后键随版本/安装时间
// 变，旧文件成孤儿由写入时顺带修剪。
/// 应用组容器优先、Documents 兜底的基目录（图标缓存/自定义
/// 图标共用同一口径，免两处推导漂移）。
static NSURL *LCNPAppGroupOrDocumentsBaseURL(void) {
    @try {
        NSString *groupID = LCNPStringFromObject(
            LCNPCallObjectClassMethod(@"LCSharedUtils", @"appGroupID"));
        if (groupID.length > 0) {
            NSURL *base = [[NSFileManager defaultManager]
                containerURLForSecurityApplicationGroupIdentifier:groupID];
            if (base != nil) return base;
        }
    } @catch (NSException *exception) {
    }
    return [[[NSFileManager defaultManager]
        URLsForDirectory:NSDocumentDirectory
               inDomains:NSUserDomainMask] firstObject];
}

static NSURL *LCNPDiskIconCacheDirectoryURL(BOOL creating) {
    static NSURL *cachedDirectory = nil;
    @synchronized ([LCNPAppModel class]) {
        if (cachedDirectory != nil) {
            if (creating) {
                [[NSFileManager defaultManager]
                    createDirectoryAtURL:cachedDirectory
                    withIntermediateDirectories:YES
                                     attributes:nil
                                          error:NULL];
            }
            return cachedDirectory;
        }
    }
    NSURL *directory = nil;
    @try {
        NSURL *base = LCNPAppGroupOrDocumentsBaseURL();
        if (base != nil) {
            directory = [[base URLByAppendingPathComponent:@"LC-iOSNative"
                                                isDirectory:YES]
                URLByAppendingPathComponent:@"IconCache" isDirectory:YES];
        }
    } @catch (NSException *exception) {
        directory = nil;
    }
    if (directory != nil) {
        @synchronized ([LCNPAppModel class]) {
            if (cachedDirectory == nil) cachedDirectory = directory;
            directory = cachedDirectory;
        }
        if (creating) {
            [[NSFileManager defaultManager]
                createDirectoryAtURL:directory
                withIntermediateDirectories:YES
                                 attributes:nil
                                      error:NULL];
        }
    }
    return directory;
}

static NSString *LCNPSHA256HexString(NSString *string) {
    NSData *data = [string dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString
        stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (NSInteger i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

/// 后台串行写磁盘缓存：PNG 编码与写文件不占主线程；顺带修剪
/// 超过 320 份的旧文件（删应用/更新留下的孤儿），防无限涨。
static void LCNPWriteIconToDiskCache(UIImage *image, NSURL *fileURL) {
    if (image == nil || fileURL == nil) return;
    static dispatch_queue_t writeQueue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        writeQueue = dispatch_queue_create(
            "com.lcnp.icon-disk-cache", DISPATCH_QUEUE_SERIAL);
    });
    dispatch_async(writeQueue, ^{
        @try {
            NSData *data = UIImagePNGRepresentation(image);
            if (data.length == 0 || data.length > 2 * 1024 * 1024) return;
            NSURL *directory = [fileURL URLByDeletingLastPathComponent];
            [[NSFileManager defaultManager]
                createDirectoryAtURL:directory
                withIntermediateDirectories:YES
                                 attributes:nil
                                      error:NULL];
            [data writeToURL:fileURL options:NSDataWritingAtomic error:NULL];
            NSArray<NSURL *> *files = [[NSFileManager defaultManager]
                contentsOfDirectoryAtURL:directory
              includingPropertiesForKeys:@[NSURLContentModificationDateKey]
                                 options:0
                                   error:NULL];
            if (files.count > 320) {
                NSArray<NSURL *> *sorted = [files
                    sortedArrayUsingComparator:^NSComparisonResult(
                        NSURL *left, NSURL *right) {
                        NSDate *leftDate = nil;
                        NSDate *rightDate = nil;
                        [left getResourceValue:&leftDate
                                        forKey:NSURLContentModificationDateKey
                                         error:NULL];
                        [right getResourceValue:&rightDate
                                         forKey:NSURLContentModificationDateKey
                                          error:NULL];
                        return [leftDate ?: [NSDate distantPast]
                            compare:rightDate ?: [NSDate distantPast]];
                    }];
                NSUInteger excess = files.count - 320;
                for (NSUInteger i = 0; i < excess; i++) {
                    [[NSFileManager defaultManager]
                        removeItemAtURL:sorted[i] error:NULL];
                }
            }
        } @catch (NSException *exception) {
            // 写不进磁盘只影响下次冷启动首帧，不挡本次显示。
        }
    });
}

/// 主线程同步解码磁盘缓存小图：缩略图封顶 216px 并当场解码，
/// 首帧渲染不再二次解码；文件坏/过大返回 nil 落回同步生成。
static UIImage *LCNPReadIconFromDiskCache(NSURL *fileURL) {
    if (fileURL == nil) return nil;
    @try {
        NSDictionary *attrs = [[NSFileManager defaultManager]
            attributesOfItemAtPath:fileURL.path error:NULL];
        if (attrs == nil || [attrs fileSize] == 0 ||
            [attrs fileSize] > 2 * 1024 * 1024) {
            return nil;
        }
        CGImageSourceRef source = CGImageSourceCreateWithURL(
            (__bridge CFURLRef)fileURL, NULL);
        if (source == NULL) return nil;
        NSDictionary *options = @{
            (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (id)kCGImageSourceThumbnailMaxPixelSize: @216,
            (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (id)kCGImageSourceShouldCacheImmediately: @YES,
        };
        CGImageRef thumb = CGImageSourceCreateThumbnailAtIndex(
            source, 0, (__bridge CFDictionaryRef)options);
        CFRelease(source);
        if (thumb == NULL) return nil;
        UIImage *image = [UIImage imageWithCGImage:thumb
                                             scale:UIScreen.mainScreen.scale
                                       orientation:UIImageOrientationUp];
        CGImageRelease(thumb);
        return image.size.width > 0 && image.size.height > 0 ? image : nil;
    } @catch (NSException *exception) {
        return nil;
    }
}

static NSInteger LCNPPreferredIconStyle(void) {
    // style 0 浅色、1 深色。桌面壁纸偏深，深色模式下用深色图标，其余浅色。
    // UIScreen/traitCollection 是 UIKit，只在主线程读并缓存；后台只用上次主线程取好的值，
    // 还没取过时按浅色 0 处理，绝不在后台碰 UIKit。
    static NSInteger cachedStyle = 0;
    static BOOL hasCachedStyle = NO;
    @synchronized ([LCNPAppModel class]) {
        if ([NSThread isMainThread]) {
            @try {
                // 图标明暗跟插件日夜间模式走（强制深色时用深色图标，
                // 不再只看系统）；跟随系统时看屏幕 trait。
                cachedStyle = LCNPAppearanceIsDark(
                    UIScreen.mainScreen.traitCollection) ? 1 : 0;
                hasCachedStyle = YES;
            } @catch (NSException *exception) {
                if (!hasCachedStyle) {
                    cachedStyle = 0;
                }
            }
        }
        return cachedStyle;
    }
}

@interface LCNPAppModel ()
- (NSString *)iconCacheKey;
- (nullable NSURL *)diskIconCacheFileURL;
- (nullable UIImage *)loadIconImage;
- (nullable UIImage *)iconImageFromBundleFiles;
- (nullable UIImage *)generatePlaceholderIconImage;
@end

#pragma mark - LCNPAppModel

@implementation LCNPAppModel

- (BOOL)isPluginPseudoApp {
return self.isPluginSettings || self.isPluginAppStore ||
           self.isPluginSources || self.isPluginModules;
}

- (NSString *)effectiveDisplayName {
    NSString *custom = [self.customDisplayName
        stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return custom.length > 0 ? custom : (self.displayName ?: @"");
}

- (NSString *)iconCacheKey {
    // 用应用包完整路径作键：同名/同 bundleId 多份拷贝也不能串图标，
    // App 更新页曾全显示成同一个应用的图标。键再并入版本/build/
    // 安装时间（与磁盘键同材料）：原地覆盖更新换图标后内存缓存
    // 不再命中旧图，不用等进程重启或 FIFO 挤掉。
    NSString *identity = self.appURL.path.length > 0
        ? self.appURL.path
        : [NSString stringWithFormat:@"%@|%@",
              self.folderName ?: @"", self.bundleId ?: @""];
    return [NSString stringWithFormat:@"%@|%ld|%@|%@|%.0f", identity,
            (long)LCNPPreferredIconStyle(), self.versionString ?: @"",
            self.buildVersion ?: @"",
            [self.installationDate timeIntervalSince1970]];
}

- (UIImage *)cachedIconImage {
    if (self.customIconImage != nil) return self.customIconImage;
    // 长按换的自定义图标：扫描时只记路径，主线程首次用到才解码
    // 并回填 customIconImage，之后桌面/Dock/文件夹/搜索/切换卡
    // 都走同一份。后台不碰 UIKit，只回原图标缓存/占位。
    if (self.hasUserCustomIcon && self.customIconPath.length > 0 &&
        [NSThread isMainThread]) {
        @try {
            UIImage *custom = [UIImage
                imageWithContentsOfFile:self.customIconPath];
            if (custom != nil && custom.size.width > 0 &&
                custom.size.height > 0) {
                self.customIconImage = custom;
                return custom;
            }
        } @catch (NSException *exception) {
            // 文件坏了落回原图标，不挡桌面。
        }
    }
    return LCNPCachedIconForKey([self iconCacheKey]);
}

/// 磁盘缓存文件：键含包路径+明暗样式+版本/build+安装时间，
/// 应用更新/重装后自动换新文件，不串旧图标；多开各份路径不同各一份。
- (NSURL *)diskIconCacheFileURL {
    if (self.appURL.path.length == 0 || self.isPluginPseudoApp) {
        return nil;
    }
    NSURL *directory = LCNPDiskIconCacheDirectoryURL(NO);
    if (directory == nil) return nil;
    // iconCacheKey 已含路径+明暗+版本/build/安装时间。
    NSString *material = [self iconCacheKey];
    return [directory URLByAppendingPathComponent:
        [LCNPSHA256HexString(material)
            stringByAppendingPathExtension:@"png"]];
}

- (BOOL)preloadIconFromDiskCache {
    if ([self cachedIconImage] != nil) return YES;
    if (![NSThread isMainThread] || self.hasUserCustomIcon) {
        return NO;
    }
    UIImage *image = LCNPReadIconFromDiskCache(
        [self diskIconCacheFileURL]);
    if (image == nil) return NO;
    LCNPStoreIconForKey(image, [self iconCacheKey]);
    return YES;
}

- (UIImage *)iconImage {
    UIImage *cached = [self cachedIconImage];
    if (cached != nil) {
        return cached;
    }
    if (![NSThread isMainThread]) {
        // 后台不碰 UIKit 生成：已生成过的共享占位直接给，
        // 还没生成过才返回 nil（调用方有兜底），与头文件
        // 「后台只返回缓存或占位」口径一致。
        return [self placeholderIconImage];
    }
    UIImage *image = [self loadIconImage];
    if (image != nil) {
        LCNPStoreIconForKey(image, [self iconCacheKey]);
        // 回写磁盘：下次冷启动首帧直接命中，不再逐批填占位。
        LCNPWriteIconToDiskCache(image, [self diskIconCacheFileURL]);
        return image;
    }
    return [self placeholderIconImage];
}

- (UIImage *)loadIconImage {
    // 第一级：私有类方法 generateIconForBundleURL:style:hasBorder:
    @try {
        SEL selector = NSSelectorFromString(@"generateIconForBundleURL:style:hasBorder:");
        if (self.appURL != nil && [UIImage respondsToSelector:selector] &&
            LCNPClassMethodSignatureMatches([UIImage class], selector,
                                           "@@:@qB|@@:@qc")) {
            id (*function)(id, SEL, NSURL *, NSInteger, BOOL) =
                (id (*)(id, SEL, NSURL *, NSInteger, BOOL))objc_msgSend;
            id result = function((id)[UIImage class], selector, self.appURL,
                                 LCNPPreferredIconStyle(), NO);
            if ([result isKindOfClass:[UIImage class]]) {
                UIImage *image = (UIImage *)result;
                if (image.size.width > 0 && image.size.height > 0) {
                    return image;
                }
            }
        }
    } @catch (NSException *exception) {
        // 落到下一级兜底。
    }

    // 第二级：读包内 Info.plist 的图标文件。
    @try {
        UIImage *fromFiles = [self iconImageFromBundleFiles];
        if (fromFiles != nil) {
            return fromFiles;
        }
    } @catch (NSException *exception) {
        // 落到占位图。
    }
    return nil;
}

- (UIImage *)iconImageFromBundleFiles {
    if (self.appURL == nil) {
        return nil;
    }
    NSString *infoPath = [[self.appURL URLByAppendingPathComponent:@"Info.plist"] path];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
    if (![info isKindOfClass:[NSDictionary class]]) {
        return nil;
    }

    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSDictionary *icons = info[@"CFBundleIcons"];
    if ([icons isKindOfClass:[NSDictionary class]]) {
        NSDictionary *primary = icons[@"CFBundlePrimaryIcon"];
        if ([primary isKindOfClass:[NSDictionary class]]) {
            id files = primary[@"CFBundleIconFiles"];
            if ([files isKindOfClass:[NSArray class]]) {
                for (id item in (NSArray *)files) {
                    if ([item isKindOfClass:[NSString class]]) {
                        [names addObject:(NSString *)item];
                    }
                }
            }
        }
    }
    id topFiles = info[@"CFBundleIconFiles"];
    if ([topFiles isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)topFiles) {
            if ([item isKindOfClass:[NSString class]]) {
                [names addObject:(NSString *)item];
            }
        }
    }
    id singleFile = info[@"CFBundleIconFile"];
    if ([singleFile isKindOfClass:[NSString class]]) {
        [names addObject:(NSString *)singleFile];
    }

    UIImage *best = nil;
    CGFloat bestPixels = 0;
    NSFileManager *fileManager = [NSFileManager defaultManager];
    for (NSString *name in [names subarrayWithRange:NSMakeRange(0, MIN(names.count, (NSUInteger)32))]) {
        if (name.length == 0) {
            continue;
        }
        NSString *base = [name stringByDeletingPathExtension];
        NSArray<NSString *> *candidates = @[
            [NSString stringWithFormat:@"%@@3x.png", base],
            [NSString stringWithFormat:@"%@@2x.png", base],
            [NSString stringWithFormat:@"%@.png", base],
            name,
        ];
        for (NSString *candidate in candidates) {
            // 图标名来自包内 Info.plist，防 ../ 穿越读包外文件。
            if ([candidate containsString:@"/"] ||
                [candidate containsString:@".."]) {
                continue;
            }
            NSURL *fileURL = [self.appURL URLByAppendingPathComponent:candidate];
            NSString *path = fileURL.path;
            NSDictionary *attrs = [fileManager attributesOfItemAtPath:path error:NULL];
            if (attrs == nil || [attrs fileSize] > 8 * 1024 * 1024) {
                continue;
            }
            // 缩略图方式解码封顶 540px，损坏/超大图标不整图解压打爆内存。
            UIImage *image = nil;
            CGImageSourceRef source =
                CGImageSourceCreateWithURL((__bridge CFURLRef)fileURL, NULL);
            if (source != NULL) {
                NSDictionary *options = @{
                    (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                    (id)kCGImageSourceThumbnailMaxPixelSize: @540,
                    (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                };
                CGImageRef thumb = CGImageSourceCreateThumbnailAtIndex(
                    source, 0, (__bridge CFDictionaryRef)options);
                if (thumb != NULL) {
                    image = [UIImage imageWithCGImage:thumb];
                    CGImageRelease(thumb);
                }
                CFRelease(source);
            }
            if (image == nil) {
                continue;
            }
            CGFloat pixels = image.size.width * image.scale;
            if (pixels > bestPixels) {
                bestPixels = pixels;
                best = image;
            }
            break;
        }
    }
    return best;
}

- (UIImage *)placeholderIconImage {
    // 占位图所有应用共用一份，主线程生成一次后缓存，避免桌面批量建格时逐个绘制。
    static UIImage *sharedPlaceholder = nil;
    @synchronized ([LCNPAppModel class]) {
        if (sharedPlaceholder != nil) {
            return sharedPlaceholder;
        }
        if (![NSThread isMainThread]) {
            return nil;
        }
    }
    UIImage *generated = [self generatePlaceholderIconImage];
    if (generated != nil) {
        @synchronized ([LCNPAppModel class]) {
            if (sharedPlaceholder == nil) {
                sharedPlaceholder = generated;
            }
            return sharedPlaceholder;
        }
    }
    return nil;
}

- (UIImage *)generatePlaceholderIconImage {
    @try {
        CGSize size = CGSizeMake(180.0, 180.0);
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
        UIImage *symbol = nil;
        UIImageSymbolConfiguration *configuration =
            [UIImageSymbolConfiguration configurationWithPointSize:84.0
                                                            weight:UIImageSymbolWeightRegular];
        symbol = [UIImage systemImageNamed:@"app.fill" withConfiguration:configuration];
        symbol = [symbol imageWithTintColor:[UIColor whiteColor]
                              renderingMode:UIImageRenderingModeAlwaysOriginal];

        UIImage *result = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
            CGRect rect = CGRectMake(0.0, 0.0, size.width, size.height);
            [[UIColor colorWithRed:0.30 green:0.36 blue:0.72 alpha:1.0] setFill];
            UIRectFill(rect);
            if (symbol != nil) {
                CGSize symbolSize = symbol.size;
                CGRect symbolRect = CGRectMake((size.width - symbolSize.width) / 2.0,
                                               (size.height - symbolSize.height) / 2.0,
                                               symbolSize.width, symbolSize.height);
                [symbol drawInRect:symbolRect];
            } else {
                // 占位图是共享的，兜底字母不取某个应用的名字。
                NSString *letter = @"?";
                NSDictionary *attributes = @{
                    NSFontAttributeName: [UIFont boldSystemFontOfSize:84.0],
                    NSForegroundColorAttributeName: [UIColor whiteColor],
                };
                CGSize letterSize = [letter sizeWithAttributes:attributes];
                [letter drawAtPoint:CGPointMake((size.width - letterSize.width) / 2.0,
                                                (size.height - letterSize.height) / 2.0)
                     withAttributes:attributes];
            }
        }];
        return result;
    } @catch (NSException *exception) {
        return nil;
    }
}

@end

#pragma mark - 更新蓝点 / 更新记录 / 源应用信息

static NSString *LCNPUpdateDefaultsKey(NSString *suffix) {
    return [LCNPDefaultsPrefix stringByAppendingString:suffix];
}

NSString *LCNPUpdateKeyForApp(LCNPAppModel *app) {
    if (app == nil) return @"";
    // 键带文件夹+名称：同包名多份（抖多/果多共用包名）各记
    // 各的最近更新/蓝点，旧口径只按包名会互相吞记录、串蓝点。
    NSString *name = [[app.displayName ?: @""
        stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]]
        lowercaseString];
    if (app.bundleId.length > 0 || app.folderName.length > 0) {
        return [NSString stringWithFormat:@"%@|%@|%@",
            app.bundleId ?: @"", app.folderName ?: @"", name];
    }
    return name;
}

/// 旧版键（只按包名/文件夹）基线迁移：新键没记过时先认旧
/// 基线，不把存量应用当首次见到重记、漏掉真更新。
static NSString *LCNPLegacyBaselineValue(NSDictionary *table,
                                         LCNPAppModel *app,
                                         NSString *key) {
    NSString *value = LCNPStringFromObject(table[key]);
    if (value.length > 0) return value;
    if (app.bundleId.length > 0) {
        value = LCNPStringFromObject(table[app.bundleId]);
        if (value.length > 0) return value;
    }
    if (app.folderName.length > 0) {
        value = LCNPStringFromObject(table[app.folderName]);
        if (value.length > 0) return value;
    }
    return nil;
}

/// 源信息按包名+文件夹认这一份，包名键只在它记的正是这一份/
/// 没记文件夹时兜底，防同包名多份串简介（对账/记录共用）。
static NSDictionary *LCNPSourceInfoForApp(NSDictionary *infos,
                                          LCNPAppModel *app) {
    NSString *infoKey = [NSString stringWithFormat:@"%@|%@",
        app.bundleId ?: @"", app.folderName ?: @""];
    NSDictionary *info = infos[infoKey];
    if (info == nil && app.bundleId.length > 0) {
        NSDictionary *byBundle = infos[app.bundleId];
        NSString *infoFolder =
            LCNPStringFromObject(byBundle[@"folderName"]);
        if (infoFolder.length == 0 ||
            [infoFolder isEqualToString:app.folderName ?: @""]) {
            info = byBundle;
        }
    }
    return [info isKindOfClass:[NSDictionary class]] ? info : nil;
}

/// 更新记录是否属于这一份拷贝：新键精确命中，或文件夹+包名
/// 都对上（同包名别份不许连带清/吞）。
static BOOL LCNPUpdateRecordMatchesApp(NSDictionary *record,
                                       LCNPAppModel *app,
                                       NSString *key) {
    if ([LCNPStringFromObject(record[@"key"]) isEqualToString:key]) {
        return YES;
    }
    return app.folderName.length > 0 &&
        [LCNPStringFromObject(record[@"folderName"])
            isEqualToString:app.folderName] &&
        [LCNPStringFromObject(record[@"bundleId"])
            isEqualToString:app.bundleId ?: @""];
}

NSComparisonResult LCNPCompareVersions(NSString *left, NSString *right) {
    NSString *a = [left stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
    NSString *b = [right stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
    // GitHub tag 带 v 前缀（v2），与裸版本号同口径比较。
    if (a.length > 1 && ([a hasPrefix:@"v"] || [a hasPrefix:@"V"]) &&
        [a characterAtIndex:1] >= '0' && [a characterAtIndex:1] <= '9') {
        a = [a substringFromIndex:1];
    }
    if (b.length > 1 && ([b hasPrefix:@"v"] || [b hasPrefix:@"V"]) &&
        [b characterAtIndex:1] >= '0' && [b characterAtIndex:1] <= '9') {
        b = [b substringFromIndex:1];
    }
    if ([a isEqualToString:b]) return NSOrderedSame;
    if (a.length == 0) return NSOrderedAscending;
    if (b.length == 0) return NSOrderedDescending;
    // 取每段开头的数字比，段内后缀（如 1.0b2）留作最后兜底。
    NSArray<NSString *> *aParts = [a componentsSeparatedByString:@"."];
    NSArray<NSString *> *bParts = [b componentsSeparatedByString:@"."];
    NSUInteger count = MAX(aParts.count, bParts.count);
    for (NSUInteger i = 0; i < count; i++) {
        NSString *ap = i < aParts.count ? aParts[i] : @"0";
        NSString *bp = i < bParts.count ? bParts[i] : @"0";
        long long av = [ap longLongValue];
        long long bv = [bp longLongValue];
        if (av != bv) return av > bv ? NSOrderedDescending : NSOrderedAscending;
    }
    // 数字段相等时，带 - 后缀的是预发布版（1.0-beta / 2.0-rc1），
    // 判旧于无后缀正式版，不能把 beta 当更新推给正式版用户。
    // 段内后缀（1.0b2）不含 -，走原字符串兜底，不受影响。
    BOOL aPre = [a containsString:@"-"];
    BOOL bPre = [b containsString:@"-"];
    if (aPre != bPre) {
        return aPre ? NSOrderedAscending : NSOrderedDescending;
    }
    // 数字段全等后先规范化尾随 .0：1.0 与 1.0.0 是同一版，
    // 不能因长串胜出误报更新/误亮蓝点。后缀（-beta/b2）保留比。
    NSString *(^normalized)(NSString *) = ^NSString *(NSString *version) {
        NSRange dash = [version rangeOfString:@"-"];
        NSString *core = dash.location == NSNotFound
            ? version : [version substringToIndex:dash.location];
        NSString *suffix = dash.location == NSNotFound
            ? @"" : [version substringFromIndex:dash.location];
        NSMutableArray<NSString *> *parts =
            [[core componentsSeparatedByString:@"."] mutableCopy];
        while (parts.count > 1 &&
               [parts.lastObject isEqualToString:@"0"]) {
            [parts removeLastObject];
        }
        return [[parts componentsJoinedByString:@"."]
            stringByAppendingString:suffix];
    };
    return [normalized(a) compare:normalized(b)
                          options:NSNumericSearch];
}

BOOL LCNPVersionIsNewer(NSString *candidate, NSString *current) {
    return LCNPCompareVersions(candidate, current) == NSOrderedDescending;
}

static NSMutableDictionary *LCNPMutableDefaultsDictionary(NSString *suffix) {
    id stored = [[LCNPEnv pluginDefaults]
        objectForKey:LCNPUpdateDefaultsKey(suffix)];
    if ([stored isKindOfClass:[NSDictionary class]]) {
        return [NSMutableDictionary dictionaryWithDictionary:(NSDictionary *)stored];
    }
    return [NSMutableDictionary dictionary];
}

/// 最近更新去重键：规范名+目标版本。同一更新会被记两条——
/// 安装成功显式记一条（新文件夹/带来源说明），随后版本对账
/// 又按旧文件夹/旧键记一条（无来源、说明常为空），两条包名/
/// 文件夹/来源字段都可能不同，按文件夹身份去重挡不住，商店
/// 最近更新就出两行一模一样的（果多 2.0 同来源重复，真机
/// 截图）。同名同版本在最近更新里本就无法区分，按同一条合并；
/// 不同名同包名（抖多/果多）键不同，不互相吞。
static NSString *LCNPUpdateRecordDedupeKey(NSDictionary *record) {
    NSString *name = LCNPStringFromObject(record[@"name"]) ?: @"";
    NSMutableString *normalized = [NSMutableString string];
    NSString *lower = name.lowercaseString;
    NSCharacterSet *allowed = [NSCharacterSet alphanumericCharacterSet];
    for (NSUInteger i = 0; i < lower.length; i++) {
        unichar c = [lower characterAtIndex:i];
        if ([allowed characterIsMember:c]) {
            [normalized appendFormat:@"%C", c];
        }
    }
    NSString *version = [[LCNPStringFromObject(record[@"toVersion"]) ?: @""
        stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]]
        lowercaseString];
    if (version.length > 1 &&
        ([version hasPrefix:@"v"] || [version hasPrefix:@"V"]) &&
        [version characterAtIndex:1] >= '0' &&
        [version characterAtIndex:1] <= '9') {
        version = [version substringFromIndex:1];
    }
    if (normalized.length == 0 || version.length == 0) {
        // 没名/没版本无法判重，按原身份逐条保留不误吞。
        return [NSString stringWithFormat:@"%@|%@|%@|%@",
            LCNPStringFromObject(record[@"key"]) ?: @"",
            LCNPStringFromObject(record[@"bundleId"]) ?: @"",
            LCNPStringFromObject(record[@"folderName"]) ?: @"",
            version];
    }
    return [NSString stringWithFormat:@"%@|%@", normalized, version];
}

/// 合并同名同版本重复记录：保留信息最全的一条（说明/来源/
/// 文件夹优先），缺的字段从被合并条补，日期取最新，任一条
/// 未打开则合并后仍未打开（蓝点不被合并吞掉）。
static NSMutableArray *LCNPDedupedUpdateRecords(NSMutableArray *records) {
    NSMutableDictionary<NSString *, NSMutableDictionary *> *byKey =
        [NSMutableDictionary dictionary];
    NSMutableArray<NSMutableDictionary *> *result = [NSMutableArray array];
    BOOL merged = NO;
    for (NSMutableDictionary *record in records) {
        NSString *key = LCNPUpdateRecordDedupeKey(record);
        NSMutableDictionary *kept = byKey[key];
        if (kept == nil) {
            byKey[key] = record;
            [result addObject:record];
            continue;
        }
        merged = YES;
        // 信息完整度：有说明/来源/文件夹的条作主体，字段不丢。
        NSInteger keptScore =
            (LCNPStringFromObject(kept[@"description"]).length > 0) +
            (LCNPStringFromObject(kept[@"sourceName"]).length > 0) +
            (LCNPStringFromObject(kept[@"folderName"]).length > 0);
        NSInteger recordScore =
            (LCNPStringFromObject(record[@"description"]).length > 0) +
            (LCNPStringFromObject(record[@"sourceName"]).length > 0) +
            (LCNPStringFromObject(record[@"folderName"]).length > 0);
        NSMutableDictionary *primary = recordScore > keptScore ? record : kept;
        NSMutableDictionary *secondary = primary == record ? kept : record;
        for (NSString *field in @[@"key", @"bundleId", @"folderName",
                                  @"name", @"fromVersion", @"description",
                                  @"sourceName"]) {
            if (LCNPStringFromObject(primary[field]).length == 0 &&
                LCNPStringFromObject(secondary[field]).length > 0) {
                primary[field] = secondary[field];
            }
        }
        NSDate *primaryDate =
            [primary[@"date"] isKindOfClass:[NSDate class]]
                ? primary[@"date"] : nil;
        NSDate *secondaryDate =
            [secondary[@"date"] isKindOfClass:[NSDate class]]
                ? secondary[@"date"] : nil;
        if (secondaryDate != nil &&
            (primaryDate == nil ||
             [secondaryDate compare:primaryDate] == NSOrderedDescending)) {
            primary[@"date"] = secondaryDate;
        }
        primary[@"opened"] =
            @([primary[@"opened"] boolValue] &&
              [secondary[@"opened"] boolValue]);
        if (primary != kept) {
            NSUInteger index = [result indexOfObject:kept];
            if (index != NSNotFound) result[index] = primary;
            byKey[key] = primary;
        }
    }
    if (!merged) return records;
    // 合并后按日期新到旧排，主体条位置不代表更新时刻。
    [result sortUsingComparator:
        ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSDate *dateA = [a[@"date"] isKindOfClass:[NSDate class]]
            ? a[@"date"] : [NSDate distantPast];
        NSDate *dateB = [b[@"date"] isKindOfClass:[NSDate class]]
            ? b[@"date"] : [NSDate distantPast];
        return [dateB compare:dateA];
    }];
    return result;
}

static NSMutableArray *LCNPMutableUpdateRecords(void) {
    id stored = [[LCNPEnv pluginDefaults]
        objectForKey:LCNPUpdateDefaultsKey(@"updateRecords")];
    NSMutableArray *records = [NSMutableArray array];
    if ([stored isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)stored) {
            if ([item isKindOfClass:[NSDictionary class]]) {
                [records addObject:
                    [NSMutableDictionary dictionaryWithDictionary:(NSDictionary *)item]];
            }
        }
    }
    // 读时去重：存量重复记录立刻只显一条，下次保存落盘清掉。
    return LCNPDedupedUpdateRecords(records);
}

static void LCNPSaveUpdateRecords(NSArray *records) {
    // 只留最近 50 条，避免 defaults 无限长。
    NSArray *trimmed = records.count > 50
        ? [records subarrayWithRange:NSMakeRange(0, 50)] : records;
    NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
    [defaults setObject:trimmed
                 forKey:LCNPUpdateDefaultsKey(@"updateRecords")];
    [defaults synchronize];
}

NSArray<NSDictionary *> *LCNPUpdateRecords(void) {
    return LCNPMutableUpdateRecords();
}

NSDictionary<NSString *, NSDictionary *> *LCNPStoredSourceAppInfos(void) {
    id stored = [[LCNPEnv pluginDefaults]
        objectForKey:LCNPUpdateDefaultsKey(@"sourceAppInfos")];
    if ([stored isKindOfClass:[NSDictionary class]]) {
        return (NSDictionary *)stored;
    }
    return @{};
}

void LCNPStoreSourceAppInfos(NSDictionary<NSString *, NSDictionary *> *infos) {
    if (infos == nil) return;
    // 与对账/记录/标记同一把锁：源刷新（可能后台）与桌面
    // 对账并发读-改-写 updateRecords 不能互相覆盖。
    @synchronized ([LCNPEnv class]) {
    @try {
        NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
        [defaults setObject:infos
                     forKey:LCNPUpdateDefaultsKey(@"sourceAppInfos")];
        [defaults synchronize];
        // 回填更新记录说明：源版本与记录目标版本一致时才写，不张冠李戴。
        NSMutableArray *records = LCNPMutableUpdateRecords();
        BOOL changed = NO;
        for (NSMutableDictionary *record in records) {
            NSString *bundleId = LCNPStringFromObject(record[@"bundleId"]);
            NSDictionary *info = bundleId.length > 0 ? infos[bundleId] : nil;
            if (info == nil) continue;
            NSString *infoVersion = LCNPStringFromObject(info[@"version"]);
            NSString *toVersion = LCNPStringFromObject(record[@"toVersion"]);
            // 版本一致才回填：任一为空都不能确认是同一版，不写。
            if (infoVersion.length == 0 || toVersion.length == 0 ||
                LCNPCompareVersions(infoVersion, toVersion) != NSOrderedSame) {
                continue;
            }
            NSString *description = LCNPStringFromObject(info[@"description"]);
            if (description.length > 0 &&
                ![description isEqualToString:
                    LCNPStringFromObject(record[@"description"]) ?: @""]) {
                record[@"description"] = description;
                changed = YES;
            }
        }
        if (changed) LCNPSaveUpdateRecords(records);
    } @catch (NSException *exception) {
        // 存不下不影响源列表本身。
    }
    }
}


/// 失败更新蓝点抑制表：任务判失败/待重试后记包名+文件夹+
/// 版本+名称。对账只看磁盘版本号变新就记记录亮蓝点，分不清
/// 是真装成功还是宿主装了一半/装成第二份被判失败——失败
/// 任务先在这里登记，对账认到抑制就只推进基线不亮点不记
/// 记录；同版本后来真装成功由 RecordInstalledUpdate 解除。
static NSMutableArray *LCNPMutableBlueDotSuppressions(void) {
    id stored = [[LCNPEnv pluginDefaults]
        objectForKey:LCNPUpdateDefaultsKey(@"failedUpdateSuppressionsV1")];
    NSMutableArray *result = [NSMutableArray array];
    if ([stored isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)stored) {
            if ([item isKindOfClass:[NSDictionary class]]) {
                [result addObject:
                    [NSMutableDictionary dictionaryWithDictionary:(NSDictionary *)item]];
            }
        }
    }
    return result;
}

static void LCNPSaveBlueDotSuppressions(NSArray *suppressions) {
    NSArray *trimmed = suppressions.count > 50
        ? [suppressions subarrayWithRange:
              NSMakeRange(suppressions.count - 50, 50)]
        : suppressions;
    NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
    [defaults setObject:trimmed
                 forKey:LCNPUpdateDefaultsKey(@"failedUpdateSuppressionsV1")];
    [defaults synchronize];
}

static NSString *LCNPNormalizedAppName(NSString *name) {
    return [[LCNPStringFromObject(name) ?: @""
        stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]]
        lowercaseString];
}

/// 抑制是否对上这一份应用：版本必须同版；包名或名称至少
/// 一项对上；文件夹对不上时要包名+名称都对上才认（装成
/// 第二份时新拷贝文件夹与原目标不同，仍是这次失败更新的
/// 落位；同包名不同名拷贝不串抑制）。
static BOOL LCNPBlueDotSuppressionMatches(NSDictionary *suppression,
                                          NSString *bundleId,
                                          NSString *folderName,
                                          NSString *version,
                                          NSString *name) {
    NSString *suppressedVersion =
        LCNPStringFromObject(suppression[@"version"]) ?: @"";
    if (suppressedVersion.length == 0 || version.length == 0 ||
        LCNPCompareVersions(suppressedVersion, version) != NSOrderedSame) {
        return NO;
    }
    NSString *suppressedBundle =
        LCNPStringFromObject(suppression[@"bundleId"]) ?: @"";
    NSString *suppressedFolder =
        LCNPStringFromObject(suppression[@"folderName"]) ?: @"";
    NSString *suppressedName =
        LCNPNormalizedAppName(suppression[@"name"]);
    BOOL bundleMatches = suppressedBundle.length > 0 &&
        [suppressedBundle isEqualToString:bundleId ?: @""];
    BOOL nameMatches = suppressedName.length > 0 &&
        [suppressedName isEqualToString:LCNPNormalizedAppName(name)];
    if (!bundleMatches && !nameMatches) return NO;
    if (suppressedFolder.length == 0 ||
        [suppressedFolder isEqualToString:folderName ?: @""]) {
        return YES;
    }
    return bundleMatches && nameMatches;
}

void LCNPSuppressBlueDotForFailedUpdate(NSString *bundleId,
                                        NSString *folderName,
                                        NSString *version,
                                        NSString *name) {
    if (version.length == 0 ||
        (bundleId.length == 0 && name.length == 0)) return;
    @synchronized ([LCNPEnv class]) {
    @try {
        NSMutableArray *suppressions = LCNPMutableBlueDotSuppressions();
        BOOL exists = NO;
        for (NSDictionary *item in suppressions) {
            if ([LCNPStringFromObject(item[@"bundleId"]) isEqualToString:bundleId ?: @""] &&
                [LCNPStringFromObject(item[@"folderName"]) isEqualToString:folderName ?: @""] &&
                LCNPCompareVersions(LCNPStringFromObject(item[@"version"]),
                                    version) == NSOrderedSame &&
                [LCNPNormalizedAppName(item[@"name"])
                    isEqualToString:LCNPNormalizedAppName(name)]) {
                exists = YES;
                break;
            }
        }
        if (!exists) {
            [suppressions addObject:@{
                @"bundleId": bundleId ?: @"",
                @"folderName": folderName ?: @"",
                @"version": version ?: @"",
                @"name": name ?: @"",
            }];
            LCNPSaveBlueDotSuppressions(suppressions);
        }
        // 同版本未打开记录一并清掉：失败前对账抢先记的记录
        // 不能在最近更新里冒充更新成功、更不能继续亮蓝点。
        NSMutableArray *records = LCNPMutableUpdateRecords();
        BOOL removed = NO;
        for (NSInteger i = (NSInteger)records.count - 1; i >= 0; i--) {
            NSDictionary *record = records[i];
            if (![record[@"opened"] boolValue] &&
                LCNPBlueDotSuppressionMatches(
                    @{@"bundleId": bundleId ?: @"",
                      @"folderName": folderName ?: @"",
                      @"version": version ?: @"",
                      @"name": name ?: @""},
                    LCNPStringFromObject(record[@"bundleId"]),
                    LCNPStringFromObject(record[@"folderName"]),
                    LCNPStringFromObject(record[@"toVersion"]),
                    LCNPStringFromObject(record[@"name"]))) {
                [records removeObjectAtIndex:(NSUInteger)i];
                removed = YES;
            }
        }
        if (removed) LCNPSaveUpdateRecords(records);
    } @catch (NSException *exception) {
        // 记不下不影响失败状态本身，桌面下轮对账再兜。
    }
    }
}

void LCNPReconcileInstalledAppsForUpdates(NSArray<LCNPAppModel *> *apps) {
    // 桌面与 App 更新页可能同帧对账，串行化防读-改-写互相覆盖基线。
    @synchronized ([LCNPEnv class]) {
    @try {
        NSMutableDictionary *known =
            LCNPMutableDefaultsDictionary(@"knownInstalledVersionsV2");
        NSMutableDictionary *lastOpened =
            LCNPMutableDefaultsDictionary(@"lastOpenedVersionsV2");
        NSMutableArray *records = LCNPMutableUpdateRecords();
        NSMutableArray *suppressions = LCNPMutableBlueDotSuppressions();
        NSDictionary *sourceInfos = LCNPStoredSourceAppInfos();
        BOOL changed = NO;
        // V3 全清：旧基线已污染（没更新也亮、打开不清），整批作废。
        // 本次对账把全部存量应用 known=lastOpened=当前版本重记基线，
        // 更新记录清零；之后只有版本真变新才记记录并亮点。
        BOOL baselineReset = ![[LCNPEnv pluginDefaults] boolForKey:
                LCNPUpdateDefaultsKey(@"blueDotBaselineV3")];
        if (baselineReset) {
            [records removeAllObjects];
            [known removeAllObjects];
            [lastOpened removeAllObjects];
            [[LCNPEnv pluginDefaults] setBool:YES forKey:
                LCNPUpdateDefaultsKey(@"blueDotBaselineV3")];
            changed = YES;
        }
        // 键带文件夹+名称，同包名多份拷贝逐份对账、各记各的
        // 最近更新与蓝点；同一文件夹重复模型只对账一次。
        NSMutableDictionary<NSString *, LCNPAppModel *> *byKey =
            [NSMutableDictionary dictionary];
        NSMutableDictionary<NSString *, NSMutableArray<LCNPAppModel *> *>
            *groupByKey = [NSMutableDictionary dictionary];
        for (LCNPAppModel *candidate in apps ?: @[]) {
            if (candidate.isPluginPseudoApp) {
                candidate.hasUpdatedBlueDot = NO;
                continue;
            }
            NSString *candidateKey = LCNPUpdateKeyForApp(candidate);
            if (candidateKey.length == 0 ||
                candidate.versionString.length == 0) {
                candidate.hasUpdatedBlueDot = NO;
                continue;
            }
            NSMutableArray<LCNPAppModel *> *group =
                groupByKey[candidateKey];
            if (group == nil) {
                group = [NSMutableArray array];
                groupByKey[candidateKey] = group;
            }
            [group addObject:candidate];
            LCNPAppModel *existing = byKey[candidateKey];
            if (existing == nil ||
                LCNPVersionIsNewer(candidate.versionString,
                                   existing.versionString)) {
                byKey[candidateKey] = candidate;
            }
        }
        for (LCNPAppModel *app in byKey.allValues) {
            // byKey 入选时已过滤伪应用/空键/空版本，此处不重判。
            NSString *key = LCNPUpdateKeyForApp(app);
            NSString *current = app.versionString ?: @"";
            NSString *knownVersion =
                LCNPLegacyBaselineValue(known, app, key);
            NSString *openedVersion =
                LCNPLegacyBaselineValue(lastOpened, app, key);
            if (known[key] == nil && knownVersion.length > 0) {
                known[key] = knownVersion;
                changed = YES;
            }
            if (lastOpened[key] == nil && openedVersion.length > 0) {
                lastOpened[key] = openedVersion;
                changed = YES;
            }
            // 失败更新抑制：这版是任务判失败/待重试的那版，
            // 磁盘版本变新也只推进基线，不记记录不亮蓝点；
            // 同版本未打开记录清掉。真装成功走 Record 解除。
            BOOL suppressed = NO;
            for (NSDictionary *item in suppressions) {
                if (LCNPBlueDotSuppressionMatches(item, app.bundleId,
                        app.folderName, current, app.displayName)) {
                    suppressed = YES;
                    break;
                }
            }
            if (suppressed) {
                if (![known[key] isEqualToString:current] ||
                    ![lastOpened[key] isEqualToString:current]) {
                    known[key] = current;
                    lastOpened[key] = current;
                    changed = YES;
                }
                for (NSInteger i = (NSInteger)records.count - 1; i >= 0; i--) {
                    NSDictionary *record = records[i];
                    if (![record[@"opened"] boolValue] &&
                        LCNPBlueDotSuppressionMatches(
                            @{@"bundleId": app.bundleId ?: @"",
                              @"folderName": app.folderName ?: @"",
                              @"version": current,
                              @"name": app.displayName ?: @""},
                            LCNPStringFromObject(record[@"bundleId"]),
                            LCNPStringFromObject(record[@"folderName"]),
                            LCNPStringFromObject(record[@"toVersion"]),
                            LCNPStringFromObject(record[@"name"]))) {
                        [records removeObjectAtIndex:(NSUInteger)i];
                        changed = YES;
                    }
                }
                app.hasUpdatedBlueDot = NO;
                for (LCNPAppModel *sameKeyApp in groupByKey[key] ?: @[]) {
                    sameKeyApp.hasUpdatedBlueDot = NO;
                }
                continue;
            }
            if (knownVersion.length == 0) {
                // 首次见到：记基线，不让存量应用齐亮蓝点。
                known[key] = current;
                if (openedVersion.length == 0) {
                    lastOpened[key] = current;
                    openedVersion = current;
                }
                changed = YES;
            } else if (LCNPVersionIsNewer(current, knownVersion)) {
                // 版本变新：记一条最近更新（同 key 同目标版本不重复记）。
                BOOL exists = NO;
                for (NSDictionary *record in records) {
                    BOOL sameCopy =
                        LCNPUpdateRecordMatchesApp(record, app, key);
                    if (sameCopy &&
                        [LCNPStringFromObject(record[@"toVersion"])
                            isEqualToString:current]) {
                        exists = YES;
                        break;
                    }
                }
                if (!exists) {
                    NSDictionary *info =
                        LCNPSourceInfoForApp(sourceInfos, app);
                    NSString *description = @"";
                    if (info != nil &&
                        LCNPCompareVersions(
                            LCNPStringFromObject(info[@"version"]), current) ==
                            NSOrderedSame) {
                        description =
                            LCNPStringFromObject(info[@"description"]) ?: @"";
                    }
                    [records insertObject:[NSMutableDictionary
                        dictionaryWithDictionary:@{
                            @"key": key,
                            @"bundleId": app.bundleId ?: @"",
                            @"folderName": app.folderName ?: @"",
                            @"name": app.displayName ?: @"",
                            @"fromVersion": knownVersion,
                            @"toVersion": current,
                            @"date": [NSDate date],
                            @"description": description,
                            @"opened": @NO,
                        }] atIndex:0];
                }
                known[key] = current;
                changed = YES;
            } else if (LCNPCompareVersions(current, knownVersion) ==
                       NSOrderedAscending) {
                // 降级/换回旧版：更新已知版本，不亮点不记记录。
                known[key] = current;
                if (LCNPVersionIsNewer(openedVersion, current)) {
                    lastOpened[key] = current;
                    openedVersion = current;
                }
                changed = YES;
            }
            // 双门控：有未打开的真更新记录（目标=当前版本）且打开版本
            // 比当前旧才亮。没记录绝不亮，旧误记清不掉也亮不起来。
            BOOL hasUnopenedRecord = NO;
            for (NSDictionary *record in records) {
                BOOL sameCopy =
                    LCNPUpdateRecordMatchesApp(record, app, key);
                if (sameCopy &&
                    [LCNPStringFromObject(record[@"toVersion"])
                        isEqualToString:current] &&
                    ![record[@"opened"] boolValue]) {
                    hasUnopenedRecord = YES;
                    break;
                }
            }
            app.hasUpdatedBlueDot = hasUnopenedRecord &&
                openedVersion.length > 0 &&
                LCNPVersionIsNewer(current, openedVersion);
            for (LCNPAppModel *sameKeyApp in groupByKey[key] ?: @[]) {
                sameKeyApp.hasUpdatedBlueDot = app.hasUpdatedBlueDot;
            }
        }
        if (changed) {
            NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
            [defaults setObject:known
                         forKey:LCNPUpdateDefaultsKey(@"knownInstalledVersionsV2")];
            [defaults setObject:lastOpened
                         forKey:LCNPUpdateDefaultsKey(@"lastOpenedVersionsV2")];
            [defaults synchronize];
            LCNPSaveUpdateRecords(records);
        }
    } @catch (NSException *exception) {
        // 对账失败不挡桌面显示。
    }
    }
}

void LCNPRecordInstalledUpdate(LCNPAppModel *app,
                               NSString *fromVersion,
                               NSString *sourceName) {
    if (app == nil || app.isPluginPseudoApp) return;
    @synchronized ([LCNPEnv class]) {
    @try {
        NSString *key = LCNPUpdateKeyForApp(app);
        NSString *current = app.versionString ?: @"";
        if (key.length == 0 || current.length == 0) return;
        NSMutableDictionary *known =
            LCNPMutableDefaultsDictionary(@"knownInstalledVersionsV2");
        NSMutableArray *records = LCNPMutableUpdateRecords();
        NSString *from = LCNPStringFromObject(fromVersion);
        if (from.length == 0) {
            from = LCNPLegacyBaselineValue(known, app, key) ?: current;
        }
        // 同一份拷贝（包名+文件夹+名称）只留最新一条并挪到
        // 最前：同版本重装也要刷新日期进最近更新，不能因旧
        // 记录存在就跳过；同包名别份拷贝的记录不许被吞。
        for (NSInteger i = (NSInteger)records.count - 1; i >= 0; i--) {
            NSDictionary *record = records[i];
            BOOL sameCopy =
                LCNPUpdateRecordMatchesApp(record, app, key);
            if (sameCopy) {
                [records removeObjectAtIndex:(NSUInteger)i];
            }
        }
        NSDictionary *infos = LCNPStoredSourceAppInfos();
        NSDictionary *info = LCNPSourceInfoForApp(infos, app);
        NSString *description = @"";
        if (info != nil &&
            LCNPCompareVersions(LCNPStringFromObject(info[@"version"]),
                                current) == NSOrderedSame) {
            description =
                LCNPStringFromObject(info[@"description"]) ?: @"";
        }
        NSMutableDictionary *record = [NSMutableDictionary
            dictionaryWithDictionary:@{
                @"key": key,
                @"bundleId": app.bundleId ?: @"",
                @"folderName": app.folderName ?: @"",
                @"name": app.displayName ?: @"",
                @"fromVersion": from,
                @"toVersion": current,
                // 日期记成功时刻，不用 installationDate（可能是
                // 旧装日期/签名落盘时刻，最近更新排序会旧）。
                @"date": [NSDate date],
                @"description": description,
                @"opened": @NO,
            }];
        // 来源随记录存：源信息之后被刷新覆盖时最近更新仍显示来源。
        NSString *source = LCNPStringFromObject(sourceName);
        if (source.length == 0 && info != nil &&
            LCNPCompareVersions(LCNPStringFromObject(info[@"version"]),
                                current) == NSOrderedSame) {
            source = LCNPStringFromObject(info[@"sourceName"]);
        }
        if (source.length > 0) record[@"sourceName"] = source;
        [records insertObject:record atIndex:0];
        // 真装成功解除同版本失败抑制，蓝点照常亮；别版本/
        // 别拷贝的失败抑制保留，不连带放行。
        NSMutableArray *suppressions = LCNPMutableBlueDotSuppressions();
        BOOL suppressionRemoved = NO;
        for (NSInteger i = (NSInteger)suppressions.count - 1; i >= 0; i--) {
            if (LCNPBlueDotSuppressionMatches(suppressions[i],
                    app.bundleId, app.folderName, current,
                    app.displayName)) {
                [suppressions removeObjectAtIndex:(NSUInteger)i];
                suppressionRemoved = YES;
            }
        }
        if (suppressionRemoved) {
            LCNPSaveBlueDotSuppressions(suppressions);
        }
        // 基线同步到当前版本，防随后对账重复记/把记录当存量清掉。
        // 已装未打开蓝点双门控还要「打开版本比当前旧」：手动
        // 导入新装/同版本覆盖时 lastOpened 已等于当前版本，
        // 不压回去蓝点永远不亮。装完即未打开：打开版本记
        // 更新前版本，同版本/新装记 0；打开后 MarkOpened
        // 写回当前版本并标记录已打开，蓝点随之消失。
        known[key] = current;
        NSMutableDictionary *lastOpened =
            LCNPMutableDefaultsDictionary(@"lastOpenedVersionsV2");
        lastOpened[key] = LCNPVersionIsNewer(current, from)
            ? from : @"0";
        app.hasUpdatedBlueDot = YES;
        NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
        [defaults setObject:known
                     forKey:LCNPUpdateDefaultsKey(@"knownInstalledVersionsV2")];
        [defaults setObject:lastOpened
                     forKey:LCNPUpdateDefaultsKey(@"lastOpenedVersionsV2")];
        [defaults synchronize];
        LCNPSaveUpdateRecords(records);
    } @catch (NSException *exception) {
        // 记不下不影响安装本身。
    }
    }
}

void LCNPMarkAppOpenedForUpdates(LCNPAppModel *app) {
    if (app == nil || app.isPluginPseudoApp) return;
    @synchronized ([LCNPEnv class]) {
    @try {
        NSString *current = app.versionString ?: @"";
        // 只写新键（包名|文件夹|名称）这一份的基线，绝不回写
        // bundleId/folderName 旧裸键：旧键只读迁移，回写会让同
        // 包名别份拷贝对账读到这份的版本，吞掉它的更新/蓝点。
        // 记录也只清这一份拷贝的。
        NSString *ownKey = LCNPUpdateKeyForApp(app);
        if (ownKey.length == 0) return;
        NSMutableDictionary *lastOpened =
            LCNPMutableDefaultsDictionary(@"lastOpenedVersionsV2");
        NSMutableDictionary *known =
            LCNPMutableDefaultsDictionary(@"knownInstalledVersionsV2");
        if (current.length > 0) {
            lastOpened[ownKey] = current;
            known[ownKey] = current;
        }
        NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
        [defaults setObject:lastOpened
                     forKey:LCNPUpdateDefaultsKey(@"lastOpenedVersionsV2")];
        [defaults setObject:known
                     forKey:LCNPUpdateDefaultsKey(@"knownInstalledVersionsV2")];
        [defaults synchronize];
        NSMutableArray *records = LCNPMutableUpdateRecords();
        BOOL changed = NO;
        for (NSMutableDictionary *record in records) {
            NSString *recordFolder =
                LCNPStringFromObject(record[@"folderName"]) ?: @"";
            NSString *recordBundle =
                LCNPStringFromObject(record[@"bundleId"]) ?: @"";
            BOOL match = NO;
            if ([LCNPStringFromObject(record[@"key"])
                    isEqualToString:ownKey]) {
                match = YES;
            } else if (recordFolder.length > 0 &&
                       app.folderName.length > 0) {
                // 带文件夹的记录只认文件夹+包名都对上的那份。
                match = [recordFolder isEqualToString:app.folderName] &&
                    (recordBundle.length == 0 ||
                     [recordBundle isEqualToString:app.bundleId ?: @""]);
            } else if (recordBundle.length > 0 &&
                       [recordBundle isEqualToString:app.bundleId ?: @""]) {
                // 旧记录没文件夹：名称对上才清，防同包多份串清。
                NSString *recordName = [[LCNPStringFromObject(
                    record[@"name"]) ?: @""
                    stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceAndNewlineCharacterSet]]
                    lowercaseString];
                NSString *appName = [[app.displayName ?: @""
                    stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceAndNewlineCharacterSet]]
                    lowercaseString];
                match = recordName.length == 0 ||
                    [recordName isEqualToString:appName];
            }
            if (match && ![record[@"opened"] boolValue]) {
                record[@"opened"] = @YES;
                changed = YES;
            }
        }
        if (changed) LCNPSaveUpdateRecords(records);
        app.hasUpdatedBlueDot = NO;
    } @catch (NSException *exception) {
        app.hasUpdatedBlueDot = NO;
    }
    }
}

@interface LCNPEnv ()
+ (id)guestAppIdObject;
+ (BOOL)hasGuestMarkerObject:(id)object;
+ (NSUserDefaults *)hostGroupDefaults;
+ (BOOL)boolValueFromObject:(id)object;
+ (nullable LCNPAppModel *)modelForAppURL:(NSURL *)appURL
                              fromPrivate:(BOOL)fromPrivate
                                 excluded:(BOOL *)excluded;
+ (void)collectAppsFromDirectory:(NSURL *)directoryURL
                     fromPrivate:(BOOL)fromPrivate
                            into:(NSMutableDictionary<NSString *, LCNPAppModel *> *)bucket
                            seen:(NSMutableSet<NSString *> *)seenFolderNames;
/// 长按重命名/换图标存档：folderName -> {name, icon, iconVersion}。
+ (NSMutableDictionary *)appCustomizationsMap;
+ (BOOL)saveAppCustomizationsMap:(NSDictionary *)map;
+ (nullable NSURL *)customIconsDirectoryURLCreating:(BOOL)creating;
+ (nullable NSURL *)customIconFileURLForApp:(LCNPAppModel *)app
                                   creating:(BOOL)creating;
@end

#pragma mark - LCNPEnv


#pragma mark - 宿主 LCAppInfo 保存合并保护

// 应用设置冲突修复：插件与原生 LC 读写同一份 LCAppInfo.plist。
// 插件每次现读现写单个键；宿主 LCAppInfo 只在 init 时读进内存 _info，
// 之后 setter 改内存、save 整表写回，从不重读磁盘。宿主内存是插件改
// 设置之前创建的旧份时，启动应用写 lastLaunched 等任一次 save 都会把
// 插件刚改的键（MultitaskSpecified 多任务选否等全部开关）冲回旧值，
// 表现就是开关变回去、不生效。
// 保护：swizzle 宿主 -[LCAppInfo save]，保存前重读磁盘合并：
//   基线 = 该实例上次保存/初始化时的磁盘快照（关联对象存）；
//   内存相对基线变了的键 = 宿主刚改，宿主优先；
//   磁盘相对基线变了、或插件 setAppInfoValue 登记过的键 = 外部改动，
//   磁盘优先。合并结果写回内存 _info 再走原 save，宿主 getter 也同步。
// 插件全部应用设置开关都走 setAppInfoValue 登记，覆盖全部键。

static IMP LCNPAppInfoOrigSaveIMP = NULL;
static IMP LCNPAppInfoOrigInitIMP = NULL;
static BOOL LCNPAppInfoMergeInstalled = NO;
static NSMutableDictionary<NSString *, NSMutableDictionary *> *
    LCNPAppInfoExternalWrites = nil;
static const void *LCNPAppInfoBaselineKey = &LCNPAppInfoBaselineKey;

static BOOL LCNPAppInfoValuesEqual(id a, id b) {
    if (a == b) return YES;
    if (a == nil || b == nil) return NO;
    return [a isEqual:b];
}

static id LCNPAppInfoHostValue(id target, NSString *key) {
    @try {
        return [target valueForKey:key];
    } @catch (NSException *exception) {
        return nil;
    }
}

static NSMutableDictionary *LCNPAppInfoHostInfoDict(id target) {
    id info = LCNPAppInfoHostValue(target, @"info");
    if (![info isKindOfClass:[NSDictionary class]]) {
        Ivar ivar = class_getInstanceVariable([target class], "_info");
        if (ivar != NULL) {
            info = object_getIvar(target, ivar);
        }
    }
    return [info isKindOfClass:[NSMutableDictionary class]] ? info : nil;
}

static NSString *LCNPAppInfoHostPlistPath(id target) {
    id bundlePath = LCNPAppInfoHostValue(target, @"bundlePath");
    if (![bundlePath isKindOfClass:[NSString class]] ||
        [bundlePath length] == 0) {
        Ivar ivar = class_getInstanceVariable([target class], "_bundlePath");
        if (ivar != NULL) {
            bundlePath = object_getIvar(target, ivar);
        }
    }
    if (![bundlePath isKindOfClass:[NSString class]] ||
        [bundlePath length] == 0) {
        return nil;
    }
    if ([bundlePath hasSuffix:@"LCAppInfo.plist"]) {
        return bundlePath;
    }
    return [bundlePath stringByAppendingPathComponent:@"LCAppInfo.plist"];
}

static Method LCNPAppInfoDirectInstanceMethod(Class cls, SEL selector) {
    if (cls == Nil || selector == NULL) return NULL;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    Method found = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == selector) {
            found = methods[i];
            break;
        }
    }
    if (methods != NULL) free(methods);
    return found;
}

// 登记插件外部改动：同时记改前磁盘值。无基线实例（钩子
// 安装前已创建）save 合并时靠它分辨：内存==改前值是宿主
// 旧内存（磁盘优先），内存既非改前也非登记值是宿主刚改
// （宿主优先，保守不盖）。连写多次时保留最初的改前值。
static void LCNPAppInfoRecordExternalWrite(NSString *path, NSString *key,
                                           id value, id previousValue) {
    if (path.length == 0 || key.length == 0) return;
    @synchronized ([LCNPEnv class]) {
        if (LCNPAppInfoExternalWrites == nil) {
            LCNPAppInfoExternalWrites = [NSMutableDictionary dictionary];
        }
        NSMutableDictionary *writes = LCNPAppInfoExternalWrites[path];
        if (writes == nil) {
            writes = [NSMutableDictionary dictionary];
            LCNPAppInfoExternalWrites[path] = writes;
        }
        id previous = previousValue != nil
            ? [previousValue copy] : [NSNull null];
        NSDictionary *existing = writes[key];
        if ([existing isKindOfClass:[NSDictionary class]] &&
            LCNPAppInfoValuesEqual(
                existing[@"value"] == [NSNull null]
                    ? nil : existing[@"value"],
                previousValue)) {
            // 上一笔登记值正是本笔改前值：链式连写，改前值
            // 仍认最初那份，宿主旧内存才对得上。
            previous = existing[@"previous"] ?: previous;
        }
        writes[key] = @{
            @"value": value != nil ? [value copy] : [NSNull null],
            @"previous": previous,
        };
    }
}

static void LCNPAppInfoMergeBeforeSave(id target) {
    @try {
        NSMutableDictionary *memory = LCNPAppInfoHostInfoDict(target);
        NSString *path = LCNPAppInfoHostPlistPath(target);
        if (memory == nil || path.length == 0) return;
        NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:path];
        if (![disk isKindOfClass:[NSDictionary class]]) return;
        NSDictionary *baseline =
            objc_getAssociatedObject(target, LCNPAppInfoBaselineKey);
        NSDictionary *external = nil;
        @synchronized ([LCNPEnv class]) {
            external = [LCNPAppInfoExternalWrites[path] copy];
        }
        NSMutableSet<NSString *> *keys = [NSMutableSet set];
        [keys addObjectsFromArray:memory.allKeys];
        [keys addObjectsFromArray:disk.allKeys];
        if (baseline != nil) [keys addObjectsFromArray:baseline.allKeys];
        if (external != nil) [keys addObjectsFromArray:external.allKeys];
        NSMutableDictionary *merged = [memory mutableCopy];
        for (NSString *key in keys) {
            id memoryValue = memory[key];
            id diskValue = disk[key];
            if (LCNPAppInfoValuesEqual(memoryValue, diskValue)) continue;
            BOOL hostChanged = baseline != nil &&
                !LCNPAppInfoValuesEqual(memoryValue, baseline[key]);
            NSDictionary *recordedEntry = external[key];
            id recorded = [recordedEntry isKindOfClass:[NSDictionary class]]
                ? recordedEntry[@"value"] : nil;
            BOOL externalRecorded = recorded != nil &&
                ((recorded == [NSNull null] && diskValue == nil) ||
                 LCNPAppInfoValuesEqual(diskValue, recorded));
            BOOL diskChanged = baseline != nil &&
                !LCNPAppInfoValuesEqual(diskValue, baseline[key]);
            // 无基线保守：只有内存仍等于插件改前磁盘值（确证
            // 宿主旧内存）才让磁盘盖；内存已是第三个值说明
            // 宿主在插件写后又改过，宿主优先不盖回旧值。
            BOOL memoryIsStale = baseline != nil;
            if (!memoryIsStale &&
                [recordedEntry isKindOfClass:[NSDictionary class]]) {
                id previous = recordedEntry[@"previous"];
                memoryIsStale = previous != nil &&
                    ((previous == [NSNull null] && memoryValue == nil) ||
                     LCNPAppInfoValuesEqual(memoryValue, previous));
            }
            // 宿主刚改优先；否则外部（插件）改动以磁盘为准。
            if (!hostChanged &&
                (diskChanged || (externalRecorded && memoryIsStale))) {
                if (diskValue == nil) {
                    [merged removeObjectForKey:key];
                } else {
                    merged[key] = diskValue;
                }
            }
        }
        if (![merged isEqualToDictionary:memory]) {
            [memory removeAllObjects];
            [memory addEntriesFromDictionary:merged];
        }
        // 本次保存后基线与登记都以合并结果为准。
        objc_setAssociatedObject(target, LCNPAppInfoBaselineKey,
                                 [merged copy],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (external.count > 0) {
            @synchronized ([LCNPEnv class]) {
                NSMutableDictionary *writes =
                    LCNPAppInfoExternalWrites[path];
                for (NSString *key in external) {
                    if ([writes[key] isEqual:external[key]]) {
                        [writes removeObjectForKey:key];
                    }
                }
                if (writes.count == 0) {
                    [LCNPAppInfoExternalWrites removeObjectForKey:path];
                }
            }
        }
    } @catch (NSException *exception) {
        // 合并失败不挡宿主保存，退回原行为。
    }
}

static void LCNPAppInfoSaveSwizzled(id target, SEL selector) {
    LCNPAppInfoMergeBeforeSave(target);
    if (LCNPAppInfoOrigSaveIMP != NULL) {
        ((void (*)(id, SEL))LCNPAppInfoOrigSaveIMP)(target, selector);
    }
}

static id LCNPAppInfoInitSwizzled(id target, SEL selector, id bundlePath) {
    id result = LCNPAppInfoOrigInitIMP != NULL
        ? ((id (*)(id, SEL, id))LCNPAppInfoOrigInitIMP)(target, selector,
                                                        bundlePath)
        : target;
    @try {
        // 初始化时内存与磁盘一致，记基线供 save 时分辨谁刚改。
        NSString *path = LCNPAppInfoHostPlistPath(result);
        NSDictionary *disk = path.length > 0
            ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
        if ([disk isKindOfClass:[NSDictionary class]]) {
            objc_setAssociatedObject(result, LCNPAppInfoBaselineKey,
                                     [disk copy],
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    } @catch (NSException *exception) {
    }
    return result;
}

@implementation LCNPEnv

#pragma mark 进程判定

+ (BOOL)isLiveProcess {
    return LCNPCallBoolClassMethod(@"NSUserDefaults", @"isLiveProcess", NO);
}

+ (id)guestAppIdObject {
    return LCNPCallObjectClassMethod(@"NSUserDefaults", @"lcGuestAppId");
}

/// lcGuestAppId / guestAppInfo 的空值（nil、空字符串、空字典）都视为「没有客体标识」。
/// 宿主进程里这两个私有方法可能返回 @"" / @{} 而不是 nil，不能因此把宿主误判成客体。
/// 官方 LC Nightly（20261227 起）从 Tweaks/UIAddOns 加载宿主插件时，会先把
/// guestAppInfo 设为 @{@"LCTweakFolder": @"UIAddOns"} 再加载 TweakLoader；
/// 该键只是插件文件夹标记，不是客体标识，判定时剔除。字典里只要还有其他键，
/// 仍视为客体，避免经典客体被误判成宿主装桌面。
+ (BOOL)hasGuestMarkerObject:(id)object {
    if (object == nil) {
        return NO;
    }
    if ([object isKindOfClass:[NSString class]]) {
        return [(NSString *)object length] > 0;
    }
    if ([object isKindOfClass:[NSDictionary class]]) {
        for (id key in (NSDictionary *)object) {
            if (![key isEqual:@"LCTweakFolder"]) {
                return YES;
            }
        }
        return NO;
    }
    return YES;
}

+ (BOOL)isClassicGuestProcess {
    @try {
        if ([self isLiveProcess]) {
            return NO;
        }
        return [self hasGuestMarkerObject:[self guestAppIdObject]];
    } @catch (NSException *exception) {
        return NO;
    }
}

+ (BOOL)isHostProcess {
    @try {
        // 任一条件不满足都不是宿主，宁可不装也不误装。
        if (!LCNPClassExists(@"LCUtils")) {
            return NO;
        }
        Class defaultsClass = [NSUserDefaults class];

        SEL liveSelector = NSSelectorFromString(@"isLiveProcess");
        if (![defaultsClass respondsToSelector:liveSelector] || [self isLiveProcess]) {
            return NO;
        }
        SEL guestIdSelector = NSSelectorFromString(@"lcGuestAppId");
        if (![defaultsClass respondsToSelector:guestIdSelector] ||
            [self hasGuestMarkerObject:[self guestAppIdObject]]) {
            return NO;
        }
        SEL guestInfoSelector = NSSelectorFromString(@"guestAppInfo");
        if (![defaultsClass respondsToSelector:guestInfoSelector] ||
            [self hasGuestMarkerObject:
                LCNPCallObjectClassMethod(@"NSUserDefaults", @"guestAppInfo")]) {
            return NO;
        }
        SEL sideStoreSelector = NSSelectorFromString(@"isSideStore");
        if (![defaultsClass respondsToSelector:sideStoreSelector] ||
            LCNPCallBoolClassMethod(@"NSUserDefaults", @"isSideStore", YES)) {
            return NO;
        }
        SEL mainBundleSelector = NSSelectorFromString(@"lcMainBundle");
        if (![defaultsClass respondsToSelector:mainBundleSelector]) {
            return NO;
        }
        id mainBundleObject = LCNPCallObjectClassMethod(@"NSUserDefaults", @"lcMainBundle");
        NSString *mainBundlePath = nil;
        if ([mainBundleObject isKindOfClass:[NSBundle class]]) {
            mainBundlePath = [(NSBundle *)mainBundleObject bundlePath];
        } else {
            mainBundlePath = LCNPStringFromObject(mainBundleObject);
        }
        NSString *currentPath = [[NSBundle mainBundle] bundlePath];
        // 各 LC 版本/安装方式下 lcMainBundle 可能是 /var 与 /private/var
        // 或带符号链接的同一路径，归一后再比，免宿主被误判不装。
        NSString *normalizedMain = [[mainBundlePath
            stringByStandardizingPath] stringByResolvingSymlinksInPath];
        NSString *normalizedCurrent = [[currentPath
            stringByStandardizingPath] stringByResolvingSymlinksInPath];
        if (normalizedMain.length == 0 || normalizedCurrent.length == 0 ||
            ![normalizedMain isEqualToString:normalizedCurrent]) {
            return NO;
        }
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

+ (BOOL)isSanHeYiPresent {
    return LCNPClassExists(@"LCATEntry") || LCNPClassExists(@"LCOrbitCore");
}

#pragma mark scheme 与启动

+ (NSString *)currentAppURLScheme {
    @try {
        // 收集全部候选 scheme：二合一里 CFBundleURLTypes[0] 可能是 sidestore，
        // LCUtils appUrlScheme 只取第一个，拿 sidestore 拼 livecontainer-launch
        // 会被 LC 当 SideStore 入口处理（切走/报错），全部应用都开不了。
        NSMutableArray<NSString *> *candidates = [NSMutableArray array];
        NSString *scheme = LCNPStringFromObject(
            LCNPCallObjectClassMethod(@"LCUtils", @"appUrlScheme"));
        if (scheme.length > 0) {
            [candidates addObject:scheme];
        }
        scheme = LCNPStringFromObject(
            LCNPCallObjectClassMethod(@"NSUserDefaults", @"lcAppUrlScheme"));
        if (scheme.length > 0 && ![candidates containsObject:scheme]) {
            [candidates addObject:scheme];
        }
        NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
        id urlTypes = info[@"CFBundleURLTypes"];
        if ([urlTypes isKindOfClass:[NSArray class]]) {
            for (id entry in (NSArray *)urlTypes) {
                if (![entry isKindOfClass:[NSDictionary class]]) {
                    continue;
                }
                id schemes = [(NSDictionary *)entry objectForKey:@"CFBundleURLSchemes"];
                if (![schemes isKindOfClass:[NSArray class]]) {
                    continue;
                }
                for (id item in (NSArray *)schemes) {
                    if ([item isKindOfClass:[NSString class]] &&
                        [(NSString *)item length] > 0 &&
                        ![candidates containsObject:(NSString *)item]) {
                        [candidates addObject:(NSString *)item];
                    }
                }
            }
        }
        // 优先含 livecontainer 的；其次避开 sidestore/altstore 的第一个。
        for (NSString *candidate in candidates) {
            if ([candidate.lowercaseString containsString:@"livecontainer"]) {
                return candidate;
            }
        }
        for (NSString *candidate in candidates) {
            NSString *lower = candidate.lowercaseString;
            if (![lower isEqualToString:@"sidestore"] &&
                ![lower isEqualToString:@"altstore"]) {
                return candidate;
            }
        }
        return nil;
    } @catch (NSException *exception) {
        return nil;
    }
}

+ (NSURL *)launchURLForFolderName:(NSString *)folderName {
    @try {
        if (folderName.length == 0) {
            return nil;
        }
        NSString *scheme = [self currentAppURLScheme];
        if (scheme.length == 0) {
            return nil;
        }
        NSURLComponents *components = [[NSURLComponents alloc] init];
        components.scheme = scheme;
        components.host = @"livecontainer-launch";
        NSMutableArray<NSURLQueryItem *> *queryItems = [NSMutableArray array];
        [queryItems addObject:[NSURLQueryItem queryItemWithName:@"bundle-name"
                                                          value:folderName]];
        NSString *container = [[self pluginDefaults] stringForKey:
            [LCNPDefaultsPrefix stringByAppendingFormat:
                @"selectedContainer.%@", folderName]];
        if (container.length > 0) {
            [queryItems addObject:[NSURLQueryItem
                queryItemWithName:@"container-folder-name" value:container]];
        }
        components.queryItems = queryItems;
        return components.URL;
    } @catch (NSException *exception) {
        return nil;
    }
}

+ (void)launchAppWithFolderName:(NSString *)folderName
                     completion:(void (^ _Nullable)(BOOL success))completion {
    NSURL *url = [self launchURLForFolderName:folderName];
    if (url == nil) {
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO);
            });
        }
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            [[UIApplication sharedApplication] openURL:url
                                               options:@{}
                                     completionHandler:^(BOOL success) {
                if (completion != nil) {
                    completion(success);
                }
            }];
        } @catch (NSException *exception) {
            if (completion != nil) {
                completion(NO);
            }
        }
    });
}

#pragma mark 经典客体回首页

+ (BOOL)canReturnToHostHome {
    @try {
        Class cls = NSClassFromString(@"LCSharedUtils");
        if (cls == Nil) {
            return NO;
        }
        SEL selector = NSSelectorFromString(@"launchToGuestAppWithClassicMode:");
        // 与 returnToHostHome 同口径全签名校验，不只看 responds。
        return [cls respondsToSelector:selector] &&
            LCNPClassMethodSignatureMatches(cls, selector, "B@:Q|c@:Q");
    } @catch (NSException *exception) {
        return NO;
    }
}


+ (void)installAppInfoSaveMergeProtection {
    @try {
        if (LCNPAppInfoMergeInstalled) return;
        Class cls = NSClassFromString(@"LCAppInfo");
        if (cls == Nil) return;
        // 只钩 LCAppInfo 直接实现的方法：继承方法
        // method_setImplementation 会改到超类，污染别类。
        Method save = LCNPAppInfoDirectInstanceMethod(cls, @selector(save));
        if (save == NULL) return;
        // 全签名校验：只接无参 void save，新版 LC 若改带参
        // 宁可不装也不按无参调原 IMP。
        if (!LCNPTypeEncodingMatches(method_getTypeEncoding(save),
                                     "v@:")) {
            return;
        }
        LCNPAppInfoOrigSaveIMP =
            method_setImplementation(save, (IMP)LCNPAppInfoSaveSwizzled);
        Method init = LCNPAppInfoDirectInstanceMethod(
            cls, NSSelectorFromString(@"initWithBundlePath:"));
        if (init != NULL &&
            LCNPTypeEncodingMatches(method_getTypeEncoding(init),
                                    "@@:@")) {
            LCNPAppInfoOrigInitIMP = method_setImplementation(
                init, (IMP)LCNPAppInfoInitSwizzled);
        }
        LCNPAppInfoMergeInstalled = YES;
    } @catch (NSException *exception) {
    }
}

+ (NSString *)lcAppInfoPathForApp:(LCNPAppModel *)app {
    if (app == nil || app.appURL == nil) {
        return nil;
    }
    return [[app.appURL URLByAppendingPathComponent:@"LCAppInfo.plist"] path];
}

+ (NSDictionary *)appInfoDictionaryForApp:(LCNPAppModel *)app {
    @try {
        NSString *path = [self lcAppInfoPathForApp:app];
        NSDictionary *info = path.length > 0
            ? [NSDictionary dictionaryWithContentsOfFile:path] : nil;
        return [info isKindOfClass:[NSDictionary class]] ? info : @{};
    } @catch (NSException *exception) {
        return @{};
    }
}

+ (BOOL)setAppInfoValue:(id)value forKey:(NSString *)key app:(LCNPAppModel *)app {
    @try {
        NSString *path = [self lcAppInfoPathForApp:app];
        if (path.length == 0 || key.length == 0) {
            return NO;
        }
        // 防串应用：模型 folderName 必须与 appURL 末段一致，
        // 不一致说明模型对错了包，宁可不写也不写到别的应用 plist。
        if (app.folderName.length > 0 &&
            ![app.appURL.lastPathComponent isEqualToString:app.folderName]) {
            return NO;
        }
        NSMutableDictionary *info =
            [NSMutableDictionary dictionaryWithContentsOfFile:path];
        if (![info isKindOfClass:[NSMutableDictionary class]]) {
            if ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
                return NO; // 读不出不硬写，免得覆盖容器/签名等键
            }
            info = [NSMutableDictionary dictionary];
        }
        id previousValue = info[key];
        if (value == nil) {
            [info removeObjectForKey:key];
        } else {
            info[key] = value;
        }
        NSError *error = nil;
        NSData *data = [NSPropertyListSerialization
            dataWithPropertyList:info
                          format:NSPropertyListBinaryFormat_v1_0
                         options:0
                           error:&error];
        if (data.length == 0 || error != nil ||
            ![data writeToFile:path atomically:YES]) {
            return NO;
        }
        NSDictionary *verify = [NSDictionary dictionaryWithContentsOfFile:path];
        BOOL verified = value == nil ? verify[key] == nil
                                     : [verify[key] isEqual:value];
        if (verified) {
            // 登记外部改动，宿主 save 合并时磁盘值优先，不被旧内存冲掉。
            [self installAppInfoSaveMergeProtection];
            LCNPAppInfoRecordExternalWrite(path, key, value,
                                           previousValue);
        }
        return verified;
    } @catch (NSException *exception) {
        return NO;
    }
}

+ (NSArray<NSDictionary *> *)containersForApp:(LCNPAppModel *)app {
    @try {
        id raw = [self appInfoDictionaryForApp:app][@"LCContainers"];
        NSMutableArray<NSDictionary *> *result = [NSMutableArray array];
        if ([raw isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)raw) {
                if (![item isKindOfClass:[NSDictionary class]]) {
                    continue;
                }
                NSString *folder = LCNPStringFromObject(item[@"folderName"]);
                if (folder.length == 0) {
                    continue;
                }
                NSString *name = LCNPStringFromObject(item[@"name"]);
                [result addObject:@{@"folderName": folder,
                                    @"name": name.length > 0 ? name : folder}];
            }
        }
        if (result.count == 0 && app.dataUUID.length > 0) {
            [result addObject:@{@"folderName": app.dataUUID,
                                @"name": app.dataUUID}];
        }
        return result;
    } @catch (NSException *exception) {
        return @[];
    }
}

+ (NSString *)selectedContainerFolderNameForApp:(LCNPAppModel *)app {
    @try {
        if (app.folderName.length == 0) {
            return @"";
        }
        NSString *stored = [[self pluginDefaults] stringForKey:
            [LCNPDefaultsPrefix stringByAppendingFormat:
                @"selectedContainer.%@", app.folderName]];
        NSArray<NSDictionary *> *containers = [self containersForApp:app];
        for (NSDictionary *container in containers) {
            if ([container[@"folderName"] isEqualToString:stored]) {
                return stored;
            }
        }
        return app.dataUUID ?: @"";
    } @catch (NSException *exception) {
        return app.dataUUID ?: @"";
    }
}

+ (void)setSelectedContainerFolderName:(NSString *)folderName
                                forApp:(LCNPAppModel *)app {
    @try {
        if (app.folderName.length == 0) {
            return;
        }
        NSUserDefaults *defaults = [self pluginDefaults];
        NSString *key = [LCNPDefaultsPrefix stringByAppendingFormat:
            @"selectedContainer.%@", app.folderName];
        if (folderName.length > 0) {
            [defaults setObject:folderName forKey:key];
        } else {
            [defaults removeObjectForKey:key];
        }
        [defaults synchronize];
    } @catch (NSException *exception) {
    }
}

#pragma mark 长按重命名 / 换图标（插件内覆盖层，不改应用包）

+ (NSMutableDictionary *)appCustomizationsMap {
    @try {
        id stored = [[self pluginDefaults] objectForKey:
            [LCNPDefaultsPrefix stringByAppendingString:@"appCustomizations"]];
        if (![stored isKindOfClass:[NSDictionary class]]) {
            return [NSMutableDictionary dictionary];
        }
        NSMutableDictionary *result = [NSMutableDictionary dictionary];
        for (id key in (NSDictionary *)stored) {
            id value = stored[key];
            if ([key isKindOfClass:[NSString class]] &&
                [value isKindOfClass:[NSDictionary class]]) {
                result[key] = [NSMutableDictionary
                    dictionaryWithDictionary:(NSDictionary *)value];
            }
        }
        return result;
    } @catch (NSException *exception) {
        return [NSMutableDictionary dictionary];
    }
}

+ (BOOL)saveAppCustomizationsMap:(NSDictionary *)map {
    @try {
        NSUserDefaults *defaults = [self pluginDefaults];
        [defaults setObject:map ?: @{} forKey:
            [LCNPDefaultsPrefix stringByAppendingString:@"appCustomizations"]];
        [defaults synchronize];
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

+ (NSURL *)customIconsDirectoryURLCreating:(BOOL)creating {
    @try {
        // 优先应用组容器：宿主与经典客体（切换卡/竖列）看到同一份；
        // 取不到退回 Documents，与自定义背景同一口径。
        NSURL *base = LCNPAppGroupOrDocumentsBaseURL();
        if (base == nil) return nil;
        NSURL *directory = [[base URLByAppendingPathComponent:@"LC-iOSNative"
                                                   isDirectory:YES]
            URLByAppendingPathComponent:@"CustomIcons" isDirectory:YES];
        if (creating) {
            [[NSFileManager defaultManager] createDirectoryAtURL:directory
                                     withIntermediateDirectories:YES
                                                      attributes:nil
                                                           error:NULL];
        }
        return directory;
    } @catch (NSException *exception) {
        return nil;
    }
}

+ (NSURL *)customIconFileURLForApp:(LCNPAppModel *)app
                          creating:(BOOL)creating {
    if (app.folderName.length == 0) return nil;
    NSURL *directory = [self customIconsDirectoryURLCreating:creating];
    if (directory == nil) return nil;
    // 文件名用 folderName 的 SHA256：逐份拷贝各一份文件，
    // 文件夹名里的特殊字符/长度都不进路径。
    return [directory URLByAppendingPathComponent:
        [LCNPSHA256HexString(app.folderName)
            stringByAppendingPathExtension:@"png"]];
}

+ (void)applyAppCustomizationsToApps:(NSArray<LCNPAppModel *> *)apps {
    @try {
        NSDictionary *map = [self appCustomizationsMap];
        NSURL *directory = nil;
        BOOL directoryResolved = NO;
        for (LCNPAppModel *app in apps) {
            if (app.isPluginPseudoApp || app.folderName.length == 0) {
                continue;
            }
            NSDictionary *entry = map[app.folderName];
            if (![entry isKindOfClass:[NSDictionary class]]) {
                // 存档已无此应用（恢复默认/删记录）：清掉旧扫描
                // 模型上残留的自定义名与图标四字段，不让它落地
                // 后复活（扫描中途恢复默认也以最新存档为准）。
                app.customDisplayName = nil;
                app.customIconPath = nil;
                app.hasUserCustomIcon = NO;
                app.customIconVersion = 0;
                app.customIconImage = nil;
                continue;
            }
            NSString *name = [LCNPStringFromObject(entry[@"name"])
                stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            // 无条件按当前存档赋值（含清掉）：扫描开始后刚改的
            // 新名/刚恢复的默认名，落地时都以最新存档为准。
            app.customDisplayName =
                (name.length > 0 &&
                 ![name isEqualToString:app.displayName]) ? name : nil;
            BOOL iconApplied = NO;
            if ([entry[@"icon"] boolValue]) {
                if (!directoryResolved) {
                    directoryResolved = YES;
                    directory = [self customIconsDirectoryURLCreating:NO];
                }
                NSURL *fileURL = directory == nil ? nil
                    : [self customIconFileURLForApp:app creating:NO];
                NSDictionary *attrs = fileURL == nil ? nil
                    : [[NSFileManager defaultManager]
                        attributesOfItemAtPath:fileURL.path error:NULL];
                // 只记路径与版本不解码：扫描在后台，图标回主线程懒加载。
                if (attrs != nil && [attrs fileSize] > 0 &&
                    [attrs fileSize] < 4 * 1024 * 1024) {
                    app.customIconPath = fileURL.path;
                    app.hasUserCustomIcon = YES;
                    NSTimeInterval version =
                        [entry[@"iconVersion"] doubleValue];
                    if (version <= 0) {
                        version = [[attrs fileModificationDate]
                            timeIntervalSince1970];
                    }
                    app.customIconVersion = version;
                    iconApplied = YES;
                }
            }
            if (!iconApplied) {
                // 无 icon 标记/文件没了/文件坏：旧模型图标四
                // 字段无条件清掉，恢复默认后不复活。
                app.customIconPath = nil;
                app.hasUserCustomIcon = NO;
                app.customIconVersion = 0;
                app.customIconImage = nil;
            }
        }
    } @catch (NSException *exception) {
        // 存档读不到就按原名原图标显示，不挡扫描。
    }
}

+ (BOOL)setCustomDisplayName:(NSString *)name
                      forApp:(LCNPAppModel *)app {
    if (app == nil || app.isPluginPseudoApp ||
        app.folderName.length == 0) {
        return NO;
    }
    @try {
        NSString *trimmed = [name stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSMutableDictionary *map = [self appCustomizationsMap];
        NSMutableDictionary *entry = map[app.folderName];
        if (entry == nil) {
            entry = [NSMutableDictionary dictionary];
            map[app.folderName] = entry;
        }
        // 空名/改回原名都算恢复默认，不留冗余存档。
        if (trimmed.length == 0 ||
            [trimmed isEqualToString:app.displayName]) {
            [entry removeObjectForKey:@"name"];
            trimmed = nil;
        } else {
            entry[@"name"] = trimmed;
        }
        if (entry.count == 0) [map removeObjectForKey:app.folderName];
        if (![self saveAppCustomizationsMap:map]) return NO;
        app.customDisplayName = trimmed;
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

+ (BOOL)setCustomIconImage:(UIImage *)image
                    forApp:(LCNPAppModel *)app {
    if (app == nil || app.isPluginPseudoApp ||
        app.folderName.length == 0) {
        return NO;
    }
    @try {
        NSMutableDictionary *map = [self appCustomizationsMap];
        NSMutableDictionary *entry = map[app.folderName];
        if (entry == nil) {
            entry = [NSMutableDictionary dictionary];
            map[app.folderName] = entry;
        }
        if (image == nil) {
            // 恢复默认：先存档成功再删文件。存档失败时文件与
            // 标记都还在，状态一致可重试，不留「标着有图标、
            // 文件已没」的半成品。模型当场清掉，桌面重建时回
            // 原图标（缓存有就直接上，没有分片加载）。
            NSURL *fileURL = [self customIconFileURLForApp:app
                                                  creating:NO];
            [entry removeObjectForKey:@"icon"];
            [entry removeObjectForKey:@"iconVersion"];
            if (entry.count == 0) {
                [map removeObjectForKey:app.folderName];
            }
            if (![self saveAppCustomizationsMap:map]) return NO;
            if (fileURL != nil) {
                [[NSFileManager defaultManager] removeItemAtURL:fileURL
                                                          error:NULL];
            }
            app.customIconImage = nil;
            app.customIconPath = nil;
            app.hasUserCustomIcon = NO;
            app.customIconVersion = 0;
            return YES;
        }
        NSData *data = UIImagePNGRepresentation(image);
        NSURL *fileURL = [self customIconFileURLForApp:app creating:YES];
        if (data.length == 0 || fileURL == nil) return NO;
        // 先备份旧文件再覆盖：存档失败时回滚旧图/删新图，
        // 不留「新图配旧 iconVersion、缓存键不失效」。
        NSData *previousData = [NSData dataWithContentsOfURL:fileURL];
        if (![data writeToURL:fileURL atomically:YES]) return NO;
        NSTimeInterval version = [[NSDate date] timeIntervalSince1970];
        entry[@"icon"] = @YES;
        entry[@"iconVersion"] = @(version);
        if (![self saveAppCustomizationsMap:map]) {
            if (previousData.length > 0) {
                [previousData writeToURL:fileURL atomically:YES];
            } else {
                [[NSFileManager defaultManager] removeItemAtURL:fileURL
                                                          error:NULL];
            }
            return NO;
        }
        app.customIconImage = image;
        app.customIconPath = fileURL.path;
        app.hasUserCustomIcon = YES;
        app.customIconVersion = version;
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

+ (BOOL)hideApp:(LCNPAppModel *)app {
    if (app == nil || app.isPluginPseudoApp) return NO;
    // 照 LC：隐藏即锁定。只写选中应用自己的 LCAppInfo.plist，
    // 其他应用 plist 不动；两键都写成才算成功，失败回滚原值。
    NSDictionary *before = [self appInfoDictionaryForApp:app];
    BOOL hidden = [self setAppInfoValue:@YES forKey:@"isHidden" app:app];
    BOOL locked = hidden &&
        [self setAppInfoValue:@YES forKey:@"isLocked" app:app];
    if (!locked) {
        if (hidden) {
            [self setAppInfoValue:before[@"isHidden"]
                           forKey:@"isHidden" app:app];
        }
        return NO;
    }
    app.isHidden = YES;
    return YES;
}

+ (BOOL)unhideApp:(LCNPAppModel *)app {
    if (app == nil || app.isPluginPseudoApp) return NO;
    // 照 LC 解锁口径：只清选中应用自己的 isHidden/isLocked，
    // 其他隐藏应用仍隐藏、仍锁定；两键都写成才算成功，失败回滚。
    NSDictionary *before = [self appInfoDictionaryForApp:app];
    BOOL unhidden = [self setAppInfoValue:@NO forKey:@"isHidden" app:app];
    BOOL unlocked = unhidden &&
        [self setAppInfoValue:@NO forKey:@"isLocked" app:app];
    if (!unlocked) {
        if (unhidden) {
            [self setAppInfoValue:before[@"isHidden"]
                           forKey:@"isHidden" app:app];
        }
        return NO;
    }
    app.isHidden = NO;
    return YES;
}

+ (void)authenticateHiddenAppsWithCompletion:(void (^)(BOOL success))completion {
    void (^finish)(BOOL) = ^(BOOL success) {
        if (completion == nil) return;
        dispatch_async(dispatch_get_main_queue(), ^{ completion(success); });
    };
    @try {
        LAContext *context = [[LAContext alloc] init];
        NSError *error = nil;
        if ([context canEvaluatePolicy:LAPolicyDeviceOwnerAuthentication
                                 error:&error]) {
            // reply 捕获 context 保活到回调，免方法返回后释放致回调不来。
            [context evaluatePolicy:LAPolicyDeviceOwnerAuthentication
                    localizedReason:@"验证后显示已隐藏的应用"
                              reply:^(BOOL success, NSError *authError) {
                (void)context;
                finish(success);
            }];
        } else if (error.code == LAErrorPasscodeNotSet) {
            // 照 LC：没设密码视为验证通过。
            finish(YES);
        } else {
            finish(NO);
        }
    } @catch (NSException *exception) {
        finish(NO);
    }
}

+ (NSUserDefaults *)pluginDefaults {
    @try {
        NSUserDefaults *defaults = [self hostGroupDefaults];
        if (defaults != nil) {
            return defaults;
        }
    } @catch (NSException *exception) {
        // 落到 standard。
    }
    return [NSUserDefaults standardUserDefaults];
}

+ (void)markMultitaskSettingUserSetForKey:(NSString *)key {
    @try {
        NSString *marker = [@"LCNP.multitask.userSet."
            stringByAppendingString:key ?: @""];
        [[self pluginDefaults] setBool:YES forKey:marker];
        [[self pluginDefaults] synchronize];
        [[NSUserDefaults standardUserDefaults] setBool:YES
                                                forKey:marker];
        [[NSUserDefaults standardUserDefaults] synchronize];
    } @catch (NSException *exception) {}
}

+ (BOOL)multitaskSettingUserSetForKey:(NSString *)key {
    @try {
        NSString *marker = [@"LCNP.multitask.userSet."
            stringByAppendingString:key ?: @""];
        return [[self pluginDefaults] boolForKey:marker] ||
            [[NSUserDefaults standardUserDefaults] boolForKey:marker];
    } @catch (NSException *exception) {
        return NO;
    }
}

+ (void)ensureMultitaskLaunchDefaultsWithVirtualWindow:(BOOL)virtualWindow {
    // 桌面启动(YES)每次廉价复查四键：进程存活期间原生设置
    // 改了多任务键，下次启动也要写回；只有真变了才 synchronize，
    // 没变只读不刷盘，不挡启动动画。宿主入口(NO)每进程成功
    // 一次即可，失败不置位、下次重试。静态标志全程加锁。
    static BOOL ensuredPlain = NO;
    @synchronized ([LCNPEnv class]) {
    if (!virtualWindow && ensuredPlain) return;
    @try {
        NSMutableArray<NSUserDefaults *> *domains = [NSMutableArray array];
        void (^addDomain)(id) = ^(id candidate) {
            if ([candidate isKindOfClass:[NSUserDefaults class]] &&
                ![domains containsObject:candidate]) {
                [domains addObject:candidate];
            }
        };
        addDomain([NSUserDefaults standardUserDefaults]);
        addDomain([self pluginDefaults]);
        addDomain([self hostGroupDefaults]);
        // 官方 LC 的 lcUserDefaults（=standard）/ lcSharedDefaults
        // （=应用组 suite）分类方法，旧版/二合一没有就跳过。
        addDomain(LCNPCallObjectClassMethod(@"NSUserDefaults",
                                            @"lcUserDefaults"));
        addDomain(LCNPCallObjectClassMethod(@"NSUserDefaults",
                                            @"lcSharedDefaults"));
        addDomain(LCNPCallObjectClassMethod(@"LCUtils",
                                            @"appGroupUserDefault"));
        NSString *groupId = LCNPStringFromObject(
            LCNPCallObjectClassMethod(@"LCSharedUtils", @"appGroupID"));
        if (groupId.length > 0) {
            addDomain([[NSUserDefaults alloc] initWithSuiteName:groupId]);
        }
        BOOL anyDomainHandled = NO;
        for (NSUserDefaults *defaults in domains) {
            @try {
                BOOL changed = NO;
                // 用户在高级设置改过的键不写回（关闭多任务必须生效）。
                if (![self multitaskSettingUserSetForKey:
                        @"LCLaunchInMultitaskMode"] &&
                    ![defaults boolForKey:@"LCLaunchInMultitaskMode"]) {
                    [defaults setBool:YES
                               forKey:@"LCLaunchInMultitaskMode"];
                    changed = YES;
                }
                if (![self multitaskSettingUserSetForKey:
                        @"LCLaunchMultitaskMaximized"] &&
                    ![defaults boolForKey:@"LCLaunchMultitaskMaximized"]) {
                    [defaults setBool:YES
                               forKey:@"LCLaunchMultitaskMaximized"];
                    changed = YES;
                }
                if (virtualWindow &&
                    ![self multitaskSettingUserSetForKey:@"LCMultitaskMode"] &&
                    [defaults integerForKey:@"LCMultitaskMode"] != 0) {
                    [defaults setInteger:0 forKey:@"LCMultitaskMode"];
                    changed = YES;
                }
                // 原生灰坞由悬浮竖列替代：折叠坞也藏掉（官方
                // LCHideCollapsedDock，应用组域读；多域写兼容旧版）。
                if (![defaults boolForKey:@"LCHideCollapsedDock"]) {
                    [defaults setBool:YES forKey:@"LCHideCollapsedDock"];
                    changed = YES;
                }
                if (changed) [defaults synchronize];
                anyDomainHandled = YES;
            } @catch (NSException *exception) {
            }
        }
        if (!virtualWindow && anyDomainHandled) ensuredPlain = YES;
    } @catch (NSException *exception) {
    }
    }
}

+ (NSUserDefaults *)hostGroupDefaults {
    @try {
        id defaults = LCNPCallObjectClassMethod(@"LCUtils", @"appGroupUserDefault");
        if ([defaults isKindOfClass:[NSUserDefaults class]]) {
            return (NSUserDefaults *)defaults;
        }
        NSString *groupId = LCNPStringFromObject(
            LCNPCallObjectClassMethod(@"LCSharedUtils", @"appGroupID"));
        if (groupId.length > 0) {
            NSUserDefaults *suiteDefaults =
                [[NSUserDefaults alloc] initWithSuiteName:groupId];
            if (suiteDefaults != nil) {
                return suiteDefaults;
            }
        }
        return [NSUserDefaults standardUserDefaults];
    } @catch (NSException *exception) {
        return [NSUserDefaults standardUserDefaults];
    }
}

+ (BOOL)returnToHostHome {
    @try {
        // 签名校验前置：验不过绝不先写 defaults 改宿主状态。
        if (![self canReturnToHostHome]) {
            return NO;
        }
        Class cls = NSClassFromString(@"LCSharedUtils");
        SEL selector = NSSelectorFromString(@"launchToGuestAppWithClassicMode:");
        NSUserDefaults *defaults = [self hostGroupDefaults];
        [defaults setObject:@"ui" forKey:@"selected"];
        [defaults removeObjectForKey:@"selectedContainer"];
        [defaults removeObjectForKey:@"launchAppUrlScheme"];
        [defaults synchronize];

        BOOL (*function)(id, SEL, NSUInteger) =
            (BOOL (*)(id, SEL, NSUInteger))objc_msgSend;
        return function((id)cls, selector, (NSUInteger)0);
    } @catch (NSException *exception) {
        return NO;
    }
}

#pragma mark 应用扫描

+ (NSURL *)privateApplicationsURL {
    @try {
        // 二合一 scheme 可能不是 livecontainer，私有目录恒扫。
        NSArray<NSURL *> *documents =
            [[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory
                                                   inDomains:NSUserDomainMask];
        NSURL *documentsURL = documents.firstObject;
        if (documentsURL == nil) {
            return nil;
        }
        return [documentsURL URLByAppendingPathComponent:@"Applications" isDirectory:YES];
    } @catch (NSException *exception) {
        return nil;
    }
}

+ (NSURL *)sharedApplicationsURL {
    @try {
        NSURL *groupURL = nil;
        id groupPath = LCNPCallObjectClassMethod(@"LCSharedUtils", @"appGroupPath");
        if ([groupPath isKindOfClass:[NSURL class]]) {
            groupURL = (NSURL *)groupPath;
        } else {
            NSString *path = LCNPStringFromObject(groupPath);
            if (path.length > 0) {
                groupURL = [NSURL fileURLWithPath:path isDirectory:YES];
            }
        }
        if (groupURL == nil) {
            NSString *path = LCNPStringFromObject(
                LCNPCallObjectClassMethod(@"NSUserDefaults", @"lcAppGroupPath"));
            if (path.length > 0) {
                groupURL = [NSURL fileURLWithPath:path isDirectory:YES];
            }
        }
        if (groupURL == nil) {
            groupURL = [[NSFileManager defaultManager]
                containerURLForSecurityApplicationGroupIdentifier:
                    @"group.com.SideStore.SideStore"];
        }
        if (groupURL == nil) {
            return nil;
        }
        NSURL *liveContainerURL =
            [groupURL URLByAppendingPathComponent:@"LiveContainer" isDirectory:YES];
        return [liveContainerURL URLByAppendingPathComponent:@"Applications" isDirectory:YES];
    } @catch (NSException *exception) {
        return nil;
    }
}

+ (BOOL)boolValueFromObject:(id)object {
    if ([object isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)object boolValue];
    }
    return NO;
}

+ (LCNPAppModel *)modelForAppURL:(NSURL *)appURL
                     fromPrivate:(BOOL)fromPrivate
                        excluded:(BOOL *)excluded {
    if (excluded != NULL) {
        *excluded = NO;
    }
    @try {
        NSString *folderName = [appURL lastPathComponent];
        if (folderName.length == 0) {
            return nil;
        }
        NSString *infoPath = [[appURL URLByAppendingPathComponent:@"Info.plist"] path];
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
        if (![info isKindOfClass:[NSDictionary class]]) {
            info = @{};
        }
        if ([self boolValueFromObject:info[@"LC32BitTranslationLayer"]]) {
            if (excluded != NULL) {
                *excluded = YES;
            }
            return nil;
        }
        NSString *lcInfoPath = [[appURL URLByAppendingPathComponent:@"LCAppInfo.plist"] path];
        NSDictionary *lcInfo = [NSDictionary dictionaryWithContentsOfFile:lcInfoPath];
        if (![lcInfo isKindOfClass:[NSDictionary class]]) {
            lcInfo = @{};
        }

        NSString *displayName = LCNPStringFromObject(info[@"CFBundleDisplayName"]);
        if (displayName.length == 0) {
            displayName = LCNPStringFromObject(info[@"CFBundleName"]);
        }
        if (displayName.length == 0) {
            displayName = LCNPStringFromObject(info[@"CFBundleExecutable"]);
        }
        if (displayName.length == 0) {
            displayName = [folderName stringByDeletingPathExtension];
        }

        LCNPAppModel *model = [[LCNPAppModel alloc] init];
        model.folderName = folderName;
        model.displayName = displayName;
        model.bundleId = LCNPStringFromObject(info[@"CFBundleIdentifier"]) ?: @"";
        // 宿主键名拼写就是 LCOrignalBundleIdentifier（少个 i），
        // 正确拼写一并兜底读。
        model.originalBundleId =
            LCNPStringFromObject(lcInfo[@"LCOrignalBundleIdentifier"]) ?:
            (LCNPStringFromObject(lcInfo[@"LCOriginalBundleIdentifier"]) ?: @"");
        model.versionString =
            LCNPStringFromObject(info[@"CFBundleShortVersionString"]) ?: @"";
        model.buildVersion =
            LCNPStringFromObject(info[@"CFBundleVersion"]) ?: @"";
        model.appURL = appURL;
        model.dataUUID = LCNPStringFromObject(lcInfo[@"LCDataUUID"]) ?: @"";
        id lastLaunched = lcInfo[@"lastLaunched"];
        model.lastLaunched = [lastLaunched isKindOfClass:[NSDate class]]
            ? (NSDate *)lastLaunched : nil;
        id installationDate = lcInfo[@"installationDate"];
        model.installationDate =
            [installationDate isKindOfClass:[NSDate class]]
            ? (NSDate *)installationDate : nil;
        model.isHidden = [self boolValueFromObject:lcInfo[@"isHidden"]];
        model.isFromPrivateDirectory = fromPrivate;
        return model;
    } @catch (NSException *exception) {
        return nil;
    }
}

+ (void)collectAppsFromDirectory:(NSURL *)directoryURL
                     fromPrivate:(BOOL)fromPrivate
                            into:(NSMutableDictionary<NSString *, LCNPAppModel *> *)bucket
                            seen:(NSMutableSet<NSString *> *)seenFolderNames {
    if (directoryURL == nil) {
        return;
    }
    @try {
        NSFileManager *fileManager = [NSFileManager defaultManager];
        NSArray<NSURL *> *entries =
            [fileManager contentsOfDirectoryAtURL:directoryURL
                       includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                          options:NSDirectoryEnumerationSkipsHiddenFiles
                                            error:NULL];
        for (NSURL *entry in entries) {
            @try {
                if ([[entry pathExtension] caseInsensitiveCompare:@"app"] != NSOrderedSame) {
                    continue;
                }
                NSNumber *isDirectory = nil;
                [entry getResourceValue:&isDirectory
                                 forKey:NSURLIsDirectoryKey
                                  error:NULL];
                if (isDirectory != nil && !isDirectory.boolValue) {
                    continue;
                }
                NSString *folderName = [entry lastPathComponent];
                if (folderName.length == 0 ||
                    [seenFolderNames containsObject:folderName]) {
                    // 同名私有优先：私有先扫，共享同名直接跳过。
                    continue;
                }
                BOOL excluded = NO;
                LCNPAppModel *model = [self modelForAppURL:entry
                                               fromPrivate:fromPrivate
                                                  excluded:&excluded];
                if (model != nil) {
                    bucket[folderName] = model;
                    [seenFolderNames addObject:folderName];
                } else if (excluded) {
                    // 隐藏/32 位也登记占位，阻止同名共享版冒出来显示。
                    [seenFolderNames addObject:folderName];
                }
            } @catch (NSException *exception) {
                continue;
            }
        }
    } @catch (NSException *exception) {
        // 目录不存在等情况直接跳过。
    }
}

+ (NSArray<LCNPAppModel *> *)scanAppsWithPrivateApplicationsURL:(NSURL *)privateURL
                                     sharedApplicationsURL:(NSURL *)sharedURL {
    // 本方法只做文件/plist 扫描建模，可在后台队列跑；目录解析（私有 API）由调用方在主线程先取好。
    NSMutableDictionary<NSString *, LCNPAppModel *> *bucket = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *seenFolderNames = [NSMutableSet set];
    [self collectAppsFromDirectory:privateURL
                       fromPrivate:YES
                              into:bucket
                              seen:seenFolderNames];
    [self collectAppsFromDirectory:sharedURL
                       fromPrivate:NO
                              into:bucket
                              seen:seenFolderNames];

    NSMutableArray<LCNPAppModel *> *apps = [NSMutableArray arrayWithArray:bucket.allValues];
    // 长按重命名/换图标存档套到模型（原名 displayName 不动，
    // 更新对账/源匹配不受改名影响；图标只记路径不解码）。
    [self applyAppCustomizationsToApps:apps];
    // 桌面顺序固定：绝不按 lastLaunched 最近打开重排（点开一个就
    // 置顶乱跳）。没存过自定义顺序时用稳定的名称序（同名按文件夹名
    // 定序，字典遍历顺序不影响结果）；存过自定义顺序的由桌面按
    // 存档重排，新应用追加末尾。lastLaunched 只留作模型信息。
    [apps sortUsingComparator:^NSComparisonResult(LCNPAppModel *left, LCNPAppModel *right) {
        NSComparisonResult byName =
            [(left.displayName ?: @"") localizedStandardCompare:
                right.displayName ?: @""];
        if (byName != NSOrderedSame) {
            return byName;
        }
        return [(left.folderName ?: @"") compare:right.folderName ?: @""];
    }];

    // 不在后台预热图标：图标生成涉及 UIKit 与私有方法，回主线程
    // 首帧前同步预载可见区（先命中磁盘缓存）、其余分片加载。
    return [apps copy];
}

+ (NSArray<LCNPAppModel *> *)scanApps {
    return [self scanAppsWithPrivateApplicationsURL:[self privateApplicationsURL]
                                sharedApplicationsURL:[self sharedApplicationsURL]];
}

#pragma mark 场景与窗口

+ (UIWindowScene *)foregroundWindowScene {
    @try {
        UIWindowScene *inactiveScene = nil;
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) {
                continue;
            }
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            if (windowScene.activationState == UISceneActivationStateForegroundActive) {
                return windowScene;
            }
            if (windowScene.activationState == UISceneActivationStateForegroundInactive &&
                inactiveScene == nil) {
                inactiveScene = windowScene;
            }
        }
        return inactiveScene;
    } @catch (NSException *exception) {
        return nil;
    }
}

+ (NSArray<UIWindow *> *)allWindows {
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    @try {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) {
                continue;
            }
            [windows addObjectsFromArray:((UIWindowScene *)scene).windows];
        }
    } @catch (NSException *exception) {
        // 返回已收集部分。
    }
    return windows;
}

+ (UIWindow *)currentKeyWindow {
    @try {
        for (UIWindow *window in [self allWindows]) {
            if (window.isKeyWindow) {
                return window;
            }
        }
        return nil;
    } @catch (NSException *exception) {
        return nil;
    }
}

#pragma mark 客体/桌面方向

+ (UIInterfaceOrientationMask)defaultOrientationMask {
    return UIDevice.currentDevice.userInterfaceIdiom ==
            UIUserInterfaceIdiomPad
        ? UIInterfaceOrientationMaskAll
        : UIInterfaceOrientationMaskAllButUpsideDown;
}

+ (UIInterfaceOrientationMask)desktopOrientationMask {
    return UIDevice.currentDevice.userInterfaceIdiom ==
            UIUserInterfaceIdiomPad
        ? UIInterfaceOrientationMaskAll
        : UIInterfaceOrientationMaskPortrait;
}

+ (UIInterfaceOrientationMask)currentSupportedInterfaceOrientations {
    // 经典/LiveProcess 客体进程里的悬浮球根控制器绝不能限制
    // 客体自身方向；宿主进程才跟随桌面/多任务客体状态。
    if ([self isLiveProcess] || [self isClassicGuestProcess]) {
        return [self defaultOrientationMask];
    }
    return LCNPDesiredOrientationMask != 0
        ? LCNPDesiredOrientationMask
        : [self defaultOrientationMask];
}

+ (UIInterfaceOrientationMask)orientationMaskFromDeclarations:(id)value {
    if (![value isKindOfClass:[NSArray class]]) return 0;
    UIInterfaceOrientationMask mask = 0;
    for (id entry in (NSArray *)value) {
        if (![entry isKindOfClass:[NSString class]]) continue;
        NSString *name = (NSString *)entry;
        if ([name isEqualToString:@"UIInterfaceOrientationPortrait"]) {
            mask |= UIInterfaceOrientationMaskPortrait;
        } else if ([name isEqualToString:
                       @"UIInterfaceOrientationPortraitUpsideDown"]) {
            mask |= UIInterfaceOrientationMaskPortraitUpsideDown;
        } else if ([name isEqualToString:
                       @"UIInterfaceOrientationLandscapeLeft"]) {
            mask |= UIInterfaceOrientationMaskLandscapeLeft;
        } else if ([name isEqualToString:
                       @"UIInterfaceOrientationLandscapeRight"]) {
            mask |= UIInterfaceOrientationMaskLandscapeRight;
        }
    }
    return mask;
}

+ (UIInterfaceOrientationMask)interfaceOrientationMaskForApp:
    (LCNPAppModel *)app {
    @try {
        if (app == nil || app.isPluginPseudoApp || app.appURL == nil) {
            return 0;
        }
        // LC 原生旋转锁定只在 iPhone 提供：用户明确锁横/竖时
        // 优先于客体声明；禁用或 iPad 不认这份旧值。
        if (UIDevice.currentDevice.userInterfaceIdiom ==
                UIUserInterfaceIdiomPhone) {
            NSInteger lock = [[self appInfoDictionaryForApp:app]
                [@"LCOrientationLock"] integerValue];
            if (lock == 1) return UIInterfaceOrientationMaskLandscape;
            if (lock == 2) return UIInterfaceOrientationMaskPortrait;
        }
        NSString *infoPath = [[app.appURL
            URLByAppendingPathComponent:@"Info.plist"] path];
        NSDictionary *info =
            [NSDictionary dictionaryWithContentsOfFile:infoPath];
        if (![info isKindOfClass:[NSDictionary class]]) return 0;
        // 按客体自己的设备族选声明：iPhone 应用在 iPad 上仍认
        // ~iphone，iPad 应用认 ~ipad；没写设备族才按当前设备。
        BOOL prefersPad = UIDevice.currentDevice.userInterfaceIdiom ==
            UIUserInterfaceIdiomPad;
        id families = info[@"UIDeviceFamily"];
        if ([families isKindOfClass:[NSArray class]]) {
            BOOL hasPhone = NO;
            BOOL hasPad = NO;
            for (id family in (NSArray *)families) {
                if (![family isKindOfClass:[NSNumber class]]) continue;
                if ([family integerValue] == 1) hasPhone = YES;
                if ([family integerValue] == 2) hasPad = YES;
            }
            if (hasPad && !hasPhone) prefersPad = YES;
            if (hasPhone && !hasPad) prefersPad = NO;
        }
        NSString *specificKey = prefersPad
            ? @"UISupportedInterfaceOrientations~ipad"
            : @"UISupportedInterfaceOrientations~iphone";
        UIInterfaceOrientationMask mask =
            [self orientationMaskFromDeclarations:info[specificKey]];
        if (mask == 0) {
            mask = [self orientationMaskFromDeclarations:
                info[@"UISupportedInterfaceOrientations"]];
        }
        return mask;
    } @catch (NSException *exception) {
        return 0;
    }
}

+ (void)refreshPluginRootOrientationSupport {
    @try {
        for (UIWindow *window in [self allWindows]) {
            if (objc_getAssociatedObject(window,
                    LCNPAppearanceWindowTagKey) == nil) {
                continue;
            }
            UIViewController *controller = window.rootViewController;
            while (controller != nil) {
                [controller
                    setNeedsUpdateOfSupportedInterfaceOrientations];
                controller = controller.presentedViewController;
            }
        }
    } @catch (NSException *exception) {
    }
}

+ (void)applyDesiredOrientationMask:(UIInterfaceOrientationMask)mask
                     requestGeometry:(BOOL)requestGeometry {
    if (mask == 0 || [self isLiveProcess] ||
        [self isClassicGuestProcess]) {
        return;
    }
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self applyDesiredOrientationMask:mask
                              requestGeometry:requestGeometry];
        });
        return;
    }
    @try {
        BOOL maskChanged = LCNPDesiredOrientationMask != mask;
        UIInterfaceOrientationMask previousMask =
            LCNPDesiredOrientationMask;
        LCNPDesiredOrientationMask = mask;
        if (maskChanged) {
            LCNPDesiredOrientationGeneration += 1;
            [self refreshPluginRootOrientationSupport];
            UIWindowScene *logScene = [self foregroundWindowScene];
            [LCNPLog breadcrumb:[NSString stringWithFormat:
                @"方向掩码 %lu→%lu 当前方向 %ld 设备方向 %ld",
                (unsigned long)previousMask,
                (unsigned long)mask,
                (long)logScene.interfaceOrientation,
                (long)UIDevice.currentDevice.orientation]];
        }
        if (!requestGeometry) return;
        UIWindowScene *scene = [self foregroundWindowScene];
        if (scene == nil) return;
        UIInterfaceOrientation current = scene.interfaceOrientation;
        if (current != UIInterfaceOrientationUnknown &&
            (mask & (1 << current)) != 0) {
            return; // 已在声明方向内，多方向应用随设备转，不强拉。
        }
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        if (!maskChanged &&
            LCNPLastOrientationRequestMask == mask &&
            now - LCNPLastOrientationRequestAt < 1.0) {
            return; // 轮询兜底不连发几何请求，失败后下一轮再试。
        }
        LCNPLastOrientationRequestMask = mask;
        LCNPLastOrientationRequestAt = now;
        NSUInteger generation = LCNPDesiredOrientationGeneration;
        UIWindowSceneGeometryPreferencesIOS *preferences =
            [[UIWindowSceneGeometryPreferencesIOS alloc]
                initWithInterfaceOrientations:mask];
        [scene requestGeometryUpdateWithPreferences:preferences
                                       errorHandler:^(NSError *error) {
            // 宿主根控制器/系统一时拒绝时只延后重试一次；
            // 期间已切到别的客体/桌面则代次不符，绝不拉错方向。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(0.45 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (generation != LCNPDesiredOrientationGeneration ||
                    LCNPDesiredOrientationMask != mask) {
                    return;
                }
                LCNPLastOrientationRequestAt = 0;
                [self applyDesiredOrientationMask:mask
                                  requestGeometry:YES];
            });
        }];
    } @catch (NSException *exception) {
    }
}

+ (void)requestInterfaceOrientationsForApp:(LCNPAppModel *)app {
    [self requestInterfaceOrientationsForApp:app maximized:NO];
}

+ (void)requestInterfaceOrientationsForApp:(LCNPAppModel *)app
                                maximized:(BOOL)maximized {
    UIInterfaceOrientationMask mask =
        [self interfaceOrientationMaskForApp:app];
    if (mask == 0) {
        // 声明读不到不硬猜：放开旧客体限制，避免串到下一个应用。
        [self releaseInterfaceOrientationRestriction];
        return;
    }
    if (maximized &&
        UIDevice.currentDevice.userInterfaceIdiom ==
            UIUserInterfaceIdiomPhone &&
        (mask & UIInterfaceOrientationMaskLandscape) == 0) {
        // 竖屏声明应用的视频全屏靠播放器转横屏：最大化窗口
        // 补横屏让宿主场景随设备转，转回竖屏自动恢复；
        // 用户明确竖屏锁定则不补，尊重锁定。
        NSInteger lock = [[self appInfoDictionaryForApp:app]
            [@"LCOrientationLock"] integerValue];
        if (lock != 2) {
            mask |= UIInterfaceOrientationMaskLandscape;
            [LCNPLog breadcrumb:[NSString stringWithFormat:
                @"最大化客体方向补横屏 %@ 掩码 %lu",
                app.displayName ?: app.folderName ?: @"?",
                (unsigned long)mask]];
        }
    }
    [self applyDesiredOrientationMask:mask requestGeometry:YES];
}

+ (void)requestDesktopInterfaceOrientations {
    [self applyDesiredOrientationMask:[self desktopOrientationMask]
                      requestGeometry:YES];
}

+ (void)releaseInterfaceOrientationRestriction {
    [self applyDesiredOrientationMask:[self defaultOrientationMask]
                      requestGeometry:NO];
}

@end

@implementation LCNPSceneRootViewController

- (BOOL)shouldAutorotate {
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return [LCNPEnv currentSupportedInterfaceOrientations];
}

- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation {
    UIInterfaceOrientationMask mask =
        [LCNPEnv currentSupportedInterfaceOrientations];
    UIWindowScene *scene = self.view.window.windowScene ?:
        [LCNPEnv foregroundWindowScene];
    UIInterfaceOrientation current = scene.interfaceOrientation;
    if (current != UIInterfaceOrientationUnknown &&
        (mask & (1 << current)) != 0) {
        return current;
    }
    if ((mask & UIInterfaceOrientationMaskPortrait) != 0) {
        return UIInterfaceOrientationPortrait;
    }
    if ((mask & UIInterfaceOrientationMaskLandscapeRight) != 0) {
        return UIInterfaceOrientationLandscapeRight;
    }
    if ((mask & UIInterfaceOrientationMaskLandscapeLeft) != 0) {
        return UIInterfaceOrientationLandscapeLeft;
    }
    return UIInterfaceOrientationPortraitUpsideDown;
}

- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:
           (id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size
          withTransitionCoordinator:coordinator];
    void (^onSizeChange)(CGSize) = self.onSizeChange;
    if (onSizeChange == nil) return;
    [coordinator animateAlongsideTransition:nil
        completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
        onSizeChange(size);
    }];
}

@end

#pragma mark - GitHub 加速（代理列表/测速/候选）

// 独立实现：远程镜像列表 + 内置兜底 + 测速排序 + 下载失败/
// 过慢逐个轮换、最后直连。只拼 github.com /
// raw.githubusercontent.com 地址，其他链接一律不套代理。
static NSString *const LCNPGHProxyRemoteListURL =
    @"https://git.hiwiki.org/data/mirror-speeds.json";
static NSString *const LCNPGHProxyProbeOriginalURL =
    @"https://github.com/boshao1996/LC-iOSNative/releases/download/"
    @"v1.3/LC-iOSNative_v1.3.dylib";

static NSArray<NSUserDefaults *> *LCNPGHProxyDefaults(void) {
    return @[[LCNPEnv pluginDefaults],
             [NSUserDefaults standardUserDefaults]];
}
static id LCNPGHProxyStored(NSString *suffix) {
    NSString *key = [@"LCNP.githubProxy." stringByAppendingString:suffix];
    for (NSUserDefaults *defaults in LCNPGHProxyDefaults()) {
        id value = [defaults objectForKey:key];
        if (value != nil) return value;
    }
    return nil;
}
static void LCNPGHProxyStore(NSString *suffix, id value) {
    NSString *key = [@"LCNP.githubProxy." stringByAppendingString:suffix];
    @try {
        for (NSUserDefaults *defaults in LCNPGHProxyDefaults()) {
            if (value == nil) [defaults removeObjectForKey:key];
            else [defaults setObject:value forKey:key];
            [defaults synchronize];
        }
    } @catch (NSException *exception) {}
}

BOOL LCNPGitHubProxyEnabled(void) {
    id value = LCNPGHProxyStored(@"enabled");
    return [value isKindOfClass:[NSNumber class]]
        ? [value boolValue] : YES;
}
void LCNPGitHubProxySetEnabled(BOOL enabled) {
    LCNPGHProxyStore(@"enabled", @(enabled));
    if (enabled) LCNPGitHubProxyRefreshList(NO, nil);
}
BOOL LCNPGitHubProxyAutoRotate(void) {
    id value = LCNPGHProxyStored(@"autoRotate");
    return [value isKindOfClass:[NSNumber class]]
        ? [value boolValue] : YES;
}
void LCNPGitHubProxySetAutoRotate(BOOL autoRotate) {
    LCNPGHProxyStore(@"autoRotate", @(autoRotate));
}
void LCNPGitHubProxySelectBase(NSString *base) {
    if (base.length == 0) return;
    LCNPGHProxyStore(@"selectedBase", base);
    LCNPGHProxyStore(@"autoRotate", @NO);
}

/// 内置全量兜底（远程列表拉不到时也显几十条，不只几条）：
/// 2026-12-26 远程 ok 快照 33 条 + ghfast/mirror.ghproxy 两条，
/// 带公布速度/延迟与拼接规则；远程拉到后以远程为准合并去重。
static NSArray<NSDictionary *> *LCNPGHProxyBuiltinList(void) {
    NSMutableArray *list = [NSMutableArray array];
    for (NSDictionary *row in @[
        @{@"host": @"fastgit.cc", @"prefix": @"https://github.com", @"speed": @25.2, @"latency": @264},
        @{@"host": @"api.gitproxy.dev", @"prefix": @"github.com", @"speed": @22.69, @"latency": @444},
        @{@"host": @"down.mxw.xx.kg", @"prefix": @"github.com", @"speed": @21.97, @"latency": @89},
        @{@"host": @"getgit.love8yun.eu.org", @"prefix": @"github.com", @"speed": @21.91, @"latency": @95},
        @{@"host": @"xsadwsd.kdns.fr", @"prefix": @"https://github.com", @"speed": @21.52, @"latency": @96},
        @{@"host": @"777.z321.cc.cd", @"prefix": @"https://github.com", @"speed": @19.54, @"latency": @88},
        @{@"host": @"ghproxy.felicity.land", @"prefix": @"https://github.com", @"speed": @19.22, @"latency": @469},
        @{@"host": @"gh-proxy.com", @"prefix": @"https://github.com", @"speed": @17.92, @"latency": @212},
        @{@"host": @"tvv.tw", @"prefix": @"github.com", @"speed": @16.38, @"latency": @160},
        @{@"host": @"g.z321.cc.cd", @"prefix": @"https://github.com", @"speed": @12.56, @"latency": @195},
        @{@"host": @"gg.z321.cc.cd", @"prefix": @"https://github.com", @"speed": @11.54, @"latency": @117},
        @{@"host": @"cdn.gh-proxy.com", @"prefix": @"https://github.com", @"speed": @11.02, @"latency": @488},
        @{@"host": @"gh.07150721.xyz", @"prefix": @"https://github.com", @"speed": @10.86, @"latency": @374},
        @{@"host": @"gh.acmsz.top", @"prefix": @"https://github.com", @"speed": @10.85, @"latency": @219},
        @{@"host": @"gh.monlor.com", @"prefix": @"https://github.com", @"speed": @10.76, @"latency": @102},
        @{@"host": @"gh.idayer.com", @"prefix": @"https://github.com", @"speed": @10.49, @"latency": @216},
        @{@"host": @"cdn.akaere.online", @"prefix": @"https://github.com", @"speed": @10.39, @"latency": @177},
        @{@"host": @"gh.ddlc.top", @"prefix": @"https://github.com", @"speed": @10.1, @"latency": @184},
        @{@"host": @"github.tbap.top", @"prefix": @"https://github.com", @"speed": @6.8, @"latency": @455},
        @{@"host": @"gh.sixyin.com", @"prefix": @"https://github.com", @"speed": @3.59, @"latency": @743},
        @{@"host": @"git.yylx.win", @"prefix": @"https://github.com", @"speed": @3.4, @"latency": @318},
        @{@"host": @"ghfile.geekertao.top", @"prefix": @"https://github.com", @"speed": @2.44, @"latency": @393},
        @{@"host": @"gh.dpik.top", @"prefix": @"https://github.com", @"speed": @1.97, @"latency": @435},
        @{@"host": @"free.cn.eu.org", @"prefix": @"https://github.com", @"speed": @1.97, @"latency": @537},
        @{@"host": @"github.ednovas.xyz", @"prefix": @"https://github.com", @"speed": @1.11, @"latency": @1306},
        @{@"host": @"g.blfrp.cn", @"prefix": @"https://github.com", @"speed": @1.01, @"latency": @984},
        @{@"host": @"git.669966.xyz", @"prefix": @"https://github.com", @"speed": @0.66, @"latency": @1067},
        @{@"host": @"gitproxy.127731.xyz", @"prefix": @"https://github.com", @"speed": @0.51, @"latency": @1044},
        @{@"host": @"ghproxy.net", @"prefix": @"https://github.com", @"speed": @0.3, @"latency": @1569},
        @{@"host": @"gh.nxnow.top", @"prefix": @"github.com", @"speed": @0.09, @"latency": @545},
        @{@"host": @"ghproxy.monkeyray.net", @"prefix": @"https://github.com", @"speed": @0.08, @"latency": @5844},
        @{@"host": @"github.cnxiaobai.com", @"prefix": @"github.com", @"speed": @0.07, @"latency": @546},
        @{@"host": @"github.chenc.dev", @"prefix": @"https://github.com", @"speed": @0.05, @"latency": @2710},
        @{@"host": @"ghfast.top", @"prefix": @"github.com", @"speed": @0, @"latency": @0},
        @{@"host": @"mirror.ghproxy.com", @"prefix": @"https://github.com", @"speed": @0, @"latency": @0},
    ]) {
        NSString *host = row[@"host"];
        [list addObject:@{
            @"base": [NSString stringWithFormat:@"https://%@/", host],
            @"label": host,
            @"pathPrefix": row[@"prefix"],
            @"publishedSpeed": row[@"speed"],
            @"publishedLatency": row[@"latency"],
        }];
    }
    return list;
}

static NSArray<NSDictionary *> *LCNPGHProxyRawList(void) {
    // 远程缓存与内置全量合并去重（缓存优先）：远程拉不到/只拉到
    // 几条时列表仍是几十条，不再只剩内置 8 条。
    NSMutableArray *list = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    id cached = LCNPGHProxyStored(@"listCache");
    if ([cached isKindOfClass:[NSArray class]]) {
        for (id entry in (NSArray *)cached) {
            if ([entry isKindOfClass:[NSDictionary class]] &&
                [entry[@"base"] isKindOfClass:[NSString class]] &&
                ![seen containsObject:entry[@"base"]]) {
                [seen addObject:entry[@"base"]];
                [list addObject:entry];
            }
        }
    }
    for (NSDictionary *entry in LCNPGHProxyBuiltinList()) {
        if (![seen containsObject:entry[@"base"]]) {
            [seen addObject:entry[@"base"]];
            [list addObject:entry];
        }
    }
    return list;
}

NSArray<NSDictionary *> *LCNPGitHubProxyList(void) {
    NSDictionary *measured = nil;
    id stored = LCNPGHProxyStored(@"speedResults");
    if ([stored isKindOfClass:[NSDictionary class]]) measured = stored;
    NSMutableArray<NSDictionary *> *list = [NSMutableArray array];
    for (NSDictionary *entry in LCNPGHProxyRawList()) {
        NSMutableDictionary *item = [entry mutableCopy];
        NSDictionary *result = measured[entry[@"base"]];
        BOOL has = [result isKindOfClass:[NSDictionary class]];
        item[@"hasMeasured"] = @(has);
        item[@"measuredOK"] = @(has && [result[@"ok"] boolValue]);
        item[@"measuredSpeed"] =
            has ? @([result[@"speed"] doubleValue]) : @0;
        item[@"measuredLatency"] =
            has ? @([result[@"latency"] doubleValue]) : @0;
        [list addObject:item];
    }
    [list sortUsingComparator:^NSComparisonResult(
        NSDictionary *a, NSDictionary *b) {
        // 实测可达在前（速度快者在前），未测居中（公布速度），
        // 实测不可达沉底。
        NSInteger rankA = [a[@"measuredOK"] boolValue] ? 0
            : ([a[@"hasMeasured"] boolValue] ? 2 : 1);
        NSInteger rankB = [b[@"measuredOK"] boolValue] ? 0
            : ([b[@"hasMeasured"] boolValue] ? 2 : 1);
        if (rankA != rankB) return rankA < rankB
            ? NSOrderedAscending : NSOrderedDescending;
        double speedA = rankA == 0
            ? [a[@"measuredSpeed"] doubleValue]
            : [a[@"publishedSpeed"] doubleValue];
        double speedB = rankB == 0
            ? [b[@"measuredSpeed"] doubleValue]
            : [b[@"publishedSpeed"] doubleValue];
        if (speedA != speedB) return speedA > speedB
            ? NSOrderedAscending : NSOrderedDescending;
        double latA = rankA == 0
            ? [a[@"measuredLatency"] doubleValue]
            : [a[@"publishedLatency"] doubleValue];
        double latB = rankB == 0
            ? [b[@"measuredLatency"] doubleValue]
            : [b[@"publishedLatency"] doubleValue];
        if (latA <= 0) latA = 1e9;
        if (latB <= 0) latB = 1e9;
        return latA < latB ? NSOrderedAscending : NSOrderedDescending;
    }];
    return list;
}

NSString *LCNPGitHubProxyCurrentBase(void) {
    NSArray<NSDictionary *> *list = LCNPGitHubProxyList();
    if (list.count == 0) return nil;
    if (!LCNPGitHubProxyAutoRotate()) {
        NSString *selected = LCNPGHProxyStored(@"selectedBase");
        if ([selected isKindOfClass:[NSString class]]) {
            for (NSDictionary *entry in list) {
                if ([entry[@"base"] isEqualToString:selected]) {
                    return selected;
                }
            }
        }
    }
    return list.firstObject[@"base"];
}

static BOOL LCNPGHProxyRefreshing = NO;
static NSMutableArray *LCNPGHProxyRefreshWaiters = nil;
static NSTimeInterval LCNPGHProxyLastAttemptAt = 0;

void LCNPGitHubProxyRefreshList(BOOL force,
    void (^completion)(BOOL updated)) {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    BOOL hasCache = [LCNPGHProxyStored(@"listCache")
        isKindOfClass:[NSArray class]] &&
        [(NSArray *)LCNPGHProxyStored(@"listCache") count] > 0;
    NSTimeInterval fetchedAt =
        [LCNPGHProxyStored(@"listFetchedAt") doubleValue];
    // 只有真拉到过列表才吃 4 小时节流；从没拉到（只剩内置兜底）
    // 必重试，旧版失败先记的时间戳不再锁死列表。
    if (!force && hasCache && fetchedAt > 0 &&
        now - fetchedAt < 4 * 3600) {
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO);
            });
        }
        return;
    }
    @synchronized ([LCNPEnv class]) {
        if (LCNPGHProxyRefreshing) {
            // 并发调用合并：等同一次拉取结果，不重复发请求。
            if (completion != nil) {
                if (LCNPGHProxyRefreshWaiters == nil) {
                    LCNPGHProxyRefreshWaiters = [NSMutableArray array];
                }
                [LCNPGHProxyRefreshWaiters addObject:[completion copy]];
            }
            return;
        }
        // 无缓存时非强制调用 20 秒内不重复撞墙（进页/测速走 force）。
        if (!force && !hasCache &&
            now - LCNPGHProxyLastAttemptAt < 20.0) {
            if (completion != nil) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(NO);
                });
            }
            return;
        }
        LCNPGHProxyRefreshing = YES;
        LCNPGHProxyLastAttemptAt = now;
        LCNPGHProxyRefreshWaiters = [NSMutableArray array];
        if (completion != nil) {
            [LCNPGHProxyRefreshWaiters addObject:[completion copy]];
        }
    }
    NSURL *url = [NSURL URLWithString:LCNPGHProxyRemoteListURL];
    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = 8.0;
    [request setValue:@"LC-iOSNative/1" forHTTPHeaderField:@"User-Agent"];
    NSURLSessionConfiguration *config =
        [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.timeoutIntervalForRequest = 8.0;
    NSURLSession *session =
        [NSURLSession sessionWithConfiguration:config];
    [[session dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response,
                            NSError *error) {
        BOOL updated = NO;
        @try {
            NSInteger status =
                [(NSHTTPURLResponse *)response statusCode];
            id json = data.length > 0
                ? [NSJSONSerialization JSONObjectWithData:data
                                                  options:0 error:NULL]
                : nil;
            NSArray *mirrors = [json isKindOfClass:[NSDictionary class]]
                ? json[@"mirrors"] : nil;
            if (error == nil && status == 200 &&
                [mirrors isKindOfClass:[NSArray class]]) {
                NSMutableArray *list = [NSMutableArray array];
                NSMutableSet *seen = [NSMutableSet set];
                for (id entry in mirrors) {
                    if (![entry isKindOfClass:[NSDictionary class]]) {
                        continue;
                    }
                    if (![entry[@"status"] isEqualToString:@"ok"]) {
                        continue;
                    }
                    NSString *base = entry[@"base"];
                    if (![base isKindOfClass:[NSString class]] ||
                        ![base hasPrefix:@"https://"] ||
                        [seen containsObject:base]) {
                        continue;
                    }
                    [seen addObject:base];
                    NSString *label = entry[@"label"];
                    if (![label isKindOfClass:[NSString class]] ||
                        label.length == 0) {
                        label = [NSURL URLWithString:base].host ?: base;
                    }
                    NSString *prefix = entry[@"pathPrefix"];
                    if (![prefix isKindOfClass:[NSString class]] ||
                        prefix.length == 0) {
                        prefix = @"https://github.com";
                    }
                    [list addObject:@{
                        @"base": base,
                        @"label": label,
                        @"pathPrefix": prefix,
                        @"publishedSpeed":
                            @([entry[@"speed"] doubleValue]),
                        @"publishedLatency":
                            @([entry[@"latency"] doubleValue]),
                    }];
                }
                if (list.count > 0) {
                    LCNPGHProxyStore(@"listCache", list);
                    // 成功才记时间；失败不记，下次可立即重试。
                    LCNPGHProxyStore(@"listFetchedAt",
                        @([NSDate date].timeIntervalSince1970));
                    updated = YES;
                }
            }
        } @catch (NSException *exception) {}
        [session finishTasksAndInvalidate];
        NSArray *waiters = nil;
        @synchronized ([LCNPEnv class]) {
            waiters = [LCNPGHProxyRefreshWaiters copy];
            LCNPGHProxyRefreshWaiters = nil;
            LCNPGHProxyRefreshing = NO;
        }
        if (waiters.count > 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                for (void (^waiter)(BOOL) in waiters) waiter(updated);
            });
        }
    }] resume];
}

/// 按代理拼接规则拼 URL：pathPrefix 带 scheme 用 base+完整原址，
/// 不带 scheme 用 base+host+路径（raw 同规则保留原 host）。
static NSString *LCNPGHProxyURLString(NSDictionary *entry,
                                       NSString *canonical) {
    NSString *base = entry[@"base"];
    NSString *prefix = entry[@"pathPrefix"] ?: @"https://github.com";
    if ([prefix containsString:@"://"]) {
        return [base stringByAppendingString:canonical];
    }
    NSString *rest = canonical;
    NSRange scheme = [rest rangeOfString:@"://"];
    if (scheme.location != NSNotFound) {
        rest = [rest substringFromIndex:
            scheme.location + scheme.length];
    }
    return [base stringByAppendingString:rest];
}

/// 剥掉已知代理前缀还原原址（原地址本身已是代理链接时）。
static NSString *LCNPGHProxyCanonical(NSString *original) {
    NSString *canonical = original ?: @"";
    NSMutableArray<NSString *> *bases = [NSMutableArray array];
    for (NSDictionary *entry in LCNPGHProxyRawList()) {
        [bases addObject:entry[@"base"]];
    }
    for (NSDictionary *entry in LCNPGHProxyBuiltinList()) {
        if (![bases containsObject:entry[@"base"]]) {
            [bases addObject:entry[@"base"]];
        }
    }
    for (NSString *base in bases) {
        if ([canonical hasPrefix:base]) {
            canonical = [canonical substringFromIndex:base.length];
            break;
        }
    }
    if (canonical.length > 0 &&
        ![canonical containsString:@"://"]) {
        canonical = [@"https://" stringByAppendingString:canonical];
    }
    return canonical;
}

NSArray<NSString *> *LCNPGitHubProxyCandidateURLs(NSString *original) {
    if (!LCNPGitHubProxyEnabled() || original.length == 0) return @[];
    NSString *canonical = LCNPGHProxyCanonical(original);
    NSURL *url = [NSURL URLWithString:canonical];
    NSString *host = url.host.lowercaseString ?: @"";
    if (![host isEqualToString:@"github.com"] &&
        ![host isEqualToString:@"raw.githubusercontent.com"]) {
        return @[];
    }
    NSArray<NSDictionary *> *list = LCNPGitHubProxyList();
    NSMutableArray<NSDictionary *> *ordered =
        [NSMutableArray arrayWithArray:list];
    if (!LCNPGitHubProxyAutoRotate()) {
        NSString *selected = LCNPGHProxyStored(@"selectedBase");
        for (NSDictionary *entry in list) {
            if ([entry[@"base"] isEqualToString:selected]) {
                [ordered removeObject:entry];
                [ordered insertObject:entry atIndex:0];
                break;
            }
        }
    }
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    for (NSDictionary *entry in ordered) {
        if (candidates.count >= 12) break;
        // 实测不可达的不进计划（手动选中的即使不可达也保留首位）。
        BOOL manualFirst = !LCNPGitHubProxyAutoRotate() &&
            candidates.count == 0;
        if ([entry[@"hasMeasured"] boolValue] &&
            ![entry[@"measuredOK"] boolValue] && !manualFirst) {
            continue;
        }
        NSString *candidate = LCNPGHProxyURLString(entry, canonical);
        if (![candidates containsObject:candidate]) {
            [candidates addObject:candidate];
        }
    }
    if (candidates.count == 0) return @[];
    // 直连原址最后兜底。
    if (![candidates containsObject:canonical]) {
        [candidates addObject:canonical];
    }
    return candidates;
}

#pragma mark GitHub 加速测速

@interface LCNPGHProxyProbe : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, copy) void (^finish)(BOOL ok, double speedKBs,
                                           double latencyMs);
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSURLSessionDataTask *task;
@property (nonatomic, assign) NSTimeInterval startedAt;
@property (nonatomic, assign) NSTimeInterval firstByteAt;
@property (nonatomic, assign) long long received;
@property (nonatomic, assign) BOOL done;
- (void)startWithURL:(NSURL *)url;
@end

@implementation LCNPGHProxyProbe
- (void)startWithURL:(NSURL *)url {
    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = 8.0;
    [request setValue:@"bytes=0-262143" forHTTPHeaderField:@"Range"];
    [request setValue:@"LC-iOSNative/1" forHTTPHeaderField:@"User-Agent"];
    NSURLSessionConfiguration *config =
        [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.timeoutIntervalForRequest = 8.0;
    config.HTTPMaximumConnectionsPerHost = 1;
    self.session = [NSURLSession sessionWithConfiguration:config
                                                 delegate:self
                                            delegateQueue:nil];
    self.startedAt = [NSDate date].timeIntervalSince1970;
    self.task = [self.session dataTaskWithRequest:request];
    [self.task resume];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(8.0 * NSEC_PER_SEC)),
        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [weakSelf completeWithOK:weakSelf.received >= 32768];
    });
}
- (void)completeWithOK:(BOOL)ok {
    @synchronized (self) {
        if (self.done) return;
        self.done = YES;
    }
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    double elapsed = MAX(0.05, now - self.startedAt);
    double speed = ok ? (double)self.received / 1024.0 / elapsed : 0;
    double latency = self.firstByteAt > 0
        ? (self.firstByteAt - self.startedAt) * 1000.0 : 0;
    [self.task cancel];
    [self.session invalidateAndCancel];
    void (^finish)(BOOL, double, double) = self.finish;
    self.finish = nil;
    if (finish != nil) finish(ok, speed, latency);
}
- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))handler {
    NSInteger status = [(NSHTTPURLResponse *)response statusCode];
    if (status != 200 && status != 206) {
        handler(NSURLSessionResponseCancel);
        [self completeWithOK:NO];
        return;
    }
    handler(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
    if (self.firstByteAt == 0) {
        self.firstByteAt = [NSDate date].timeIntervalSince1970;
    }
    self.received += (long long)data.length;
    if (self.received >= 262144) [self completeWithOK:YES];
}
- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    if (self.done) return;
    [self completeWithOK:error == nil && self.received >= 32768];
}
@end

static BOOL LCNPGHProxyTesting = NO;
BOOL LCNPGitHubProxySpeedTesting(void) { return LCNPGHProxyTesting; }

/// 测速调度器：4 路并发逐个探针，逐个回调开始/结果。
/// 旧版用弱引用块链推进，刷新回调一返回块链就释放，
/// 测完第一个便停住、按钮永远停在测速中；改对象自保活到测完。
@interface LCNPGHProxySpeedTester : NSObject
@property (nonatomic, strong) NSArray<NSDictionary *> *list;
@property (nonatomic, strong) NSMutableDictionary *results;
@property (nonatomic, copy) void (^item)(NSInteger, NSInteger,
    NSString *, BOOL, BOOL, double, double);
@property (nonatomic, copy) void (^completion)(void);
@property (nonatomic, assign) NSInteger nextIndex;
@property (nonatomic, assign) NSInteger active;
@property (nonatomic, assign) NSInteger done;
- (void)start;
@end

static LCNPGHProxySpeedTester *LCNPGHProxyActiveTester = nil;

@implementation LCNPGHProxySpeedTester
- (void)start {
    for (NSInteger i = 0; i < 4; i++) [self launchNext];
}
- (void)launchNext {
    NSDictionary *entry = nil;
    NSInteger doneSnapshot = 0;
    @synchronized (self) {
        if (self.nextIndex >= (NSInteger)self.list.count) return;
        entry = self.list[self.nextIndex];
        self.nextIndex += 1;
        self.active += 1;
        doneSnapshot = self.done;
    }
    NSInteger total = (NSInteger)self.list.count;
    if (self.item != nil) {
        void (^item)(NSInteger, NSInteger, NSString *, BOOL,
                     BOOL, double, double) = self.item;
        NSString *base = entry[@"base"];
        dispatch_async(dispatch_get_main_queue(), ^{
            item(doneSnapshot, total, base, YES, NO, 0, 0);
        });
    }
    NSString *probeURL = LCNPGHProxyURLString(
        entry, LCNPGHProxyProbeOriginalURL);
    LCNPGHProxyProbe *probe = [[LCNPGHProxyProbe alloc] init];
    __block LCNPGHProxyProbe *held = probe;
    __weak typeof(self) weakSelf = self;
    probe.finish = ^(BOOL ok, double speed, double latency) {
        held = nil;
        [weakSelf finishEntry:entry ok:ok speed:speed
                      latency:latency];
    };
    [probe startWithURL:[NSURL URLWithString:probeURL]];
}
- (void)finishEntry:(NSDictionary *)entry ok:(BOOL)ok
              speed:(double)speed latency:(double)latency {
    NSInteger doneSnapshot = 0;
    BOOL allDone = NO;
    @synchronized (self) {
        self.results[entry[@"base"]] = @{
            @"ok": @(ok),
            @"speed": @(speed),
            @"latency": @(latency),
            @"at": @([NSDate date].timeIntervalSince1970),
        };
        LCNPGHProxyStore(@"speedResults", self.results);
        self.active -= 1;
        self.done += 1;
        doneSnapshot = self.done;
        allDone = self.done >= (NSInteger)self.list.count;
    }
    NSInteger total = (NSInteger)self.list.count;
    if (self.item != nil) {
        void (^item)(NSInteger, NSInteger, NSString *, BOOL,
                     BOOL, double, double) = self.item;
        NSString *base = entry[@"base"];
        dispatch_async(dispatch_get_main_queue(), ^{
            item(doneSnapshot, total, base, NO, ok, speed, latency);
        });
    }
    if (allDone) {
        void (^completion)(void) = self.completion;
        LCNPGHProxyTesting = NO;
        LCNPGHProxyActiveTester = nil;
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(); });
        }
        return;
    }
    [self launchNext];
}
@end

void LCNPGitHubProxySpeedTest(
    void (^item)(NSInteger done, NSInteger total, NSString *base,
                 BOOL testing, BOOL ok, double speedKBs,
                 double latencyMs),
    void (^completion)(void)) {
    if (LCNPGHProxyTesting) {
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(); });
        }
        return;
    }
    LCNPGHProxyTesting = YES;
    // 立即用现有全量列表开测（内置几十条），远程列表后台并行拉，
    // 不等拉取（拉不到/超时也不耽误进页自动测速）。
    LCNPGitHubProxyRefreshList(YES, nil);
    {
        NSArray<NSDictionary *> *list = LCNPGitHubProxyList();
        if (list.count == 0) {
            LCNPGHProxyTesting = NO;
            if (completion != nil) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion();
                });
            }
            return;
        }
        LCNPGHProxySpeedTester *tester =
            [[LCNPGHProxySpeedTester alloc] init];
        tester.list = list.count > 60
            ? [list subarrayWithRange:NSMakeRange(0, 60)] : list;
        tester.results = [NSMutableDictionary dictionary];
        id stored = LCNPGHProxyStored(@"speedResults");
        if ([stored isKindOfClass:[NSDictionary class]]) {
            [tester.results addEntriesFromDictionary:stored];
        }
        tester.item = item;
        tester.completion = completion;
        LCNPGHProxyActiveTester = tester;
        [tester start];
    }
}
