// LCNPDesktop.m
// LC原生插件（LC-iOSNative）v1.3
// 桌面：分页图标、Dock、搜索、进应用放大动画、回原生界面逃生口。

#import "LCNPDesktop.h"
#import "LCNPGuest.h"
#import "LCNPSettings.h"
#import "LCNPFloatingBall.h"
#import <QuartzCore/QuartzCore.h>
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/message.h>

// 全局玻璃/圆角风格助手已统一到 LCNPCommon（LCNPStyle* /
// LCNPLaunchAnimationStyle），本文件不再留本地副本，避免三处
// 口径漂移。声明在此兜底：Common 头文件若已声明同名函数，
// 重复 extern 声明无碍；实现必须由 Common 提供（链接期核对）。
extern id LCNPStyleStored(NSString *suffix);
extern BOOL LCNPStyleGlassEnabled(void);
extern CGFloat LCNPStyleTransparency(void);
extern CGFloat LCNPStyleCorner(CGFloat radius);
extern CGFloat LCNPStyleFontScale(void);
extern UIColor *LCNPStyleNavBarColor(void);
extern CGFloat LCNPStyleAnimationSpeedFactor(void);
extern NSInteger LCNPLaunchAnimationStyle(void);
extern UIVisualEffectView *LCNPStyleGlass(UIVisualEffectView *view);

/// 常驻玻璃视图重套样式（Dock/搜索胶囊/搜索层/逃生胶囊进程内
/// 只建一次，改全局玻璃/通透度/圆角后靠这里即时跟随）。
/// 重套前先摘旧的 tag 9104 通透度遮罩、把底色/描边复位到
/// 创建时的基准值，再调 LCNPStyleGlass——无论 Common 版
/// StyleGlass 是否自带幂等，这里都不会遮罩叠加、alpha 叠乘。
/// baseBackgroundAlpha < 0 表示底色 clear（搜索层 backdrop）。
static void LCNPReapplyGlassStyle(UIVisualEffectView *view,
                                  CGFloat baseCornerRadius,
                                  CGFloat baseBackgroundAlpha,
                                  BOOL hasBorder) {
    if (view == nil) return;
    @try {
        for (UIView *subview in [view.contentView.subviews copy]) {
            if (subview.tag == 9104) [subview removeFromSuperview];
        }
        view.backgroundColor = baseBackgroundAlpha < 0.0
            ? [UIColor clearColor]
            : [UIColor colorWithWhite:1.0 alpha:baseBackgroundAlpha];
        if (hasBorder) {
            view.layer.borderWidth = 0.75;
            view.layer.borderColor =
                [UIColor colorWithWhite:1.0 alpha:0.75].CGColor;
        } else {
            view.layer.borderWidth = 0.0;
            view.layer.borderColor = nil;
        }
        CGFloat radius = LCNPStyleCorner(baseCornerRadius);
        view.layer.cornerRadius = radius;
        view.layer.cornerCurve = kCACornerCurveContinuous;
        // 玻璃视图内部高光/亮边圆角由 glassCornerRadius 驱动
        // （Common 私有属性），KVC 同步，取不到也不影响外框圆角。
        @try {
            [view setValue:@(radius) forKey:@"glassCornerRadius"];
        } @catch (NSException *exception) {
        }
        [view setNeedsLayout];
        LCNPStyleGlass(view);
    } @catch (NSException *exception) {
    }
}

/// 商店单行转交桥（实现在 LCNPSourceBox.m）：桌面点按暂停/续传
/// 带文件夹精确定位，同包名多份不串任务。
@interface LCNPSourcesViewController (LCNPDesktopInstallTap)
- (void)performUpdateActionForBundleID:(NSString *)bundleID
                               version:(nullable NSString *)version
                             updateKey:(nullable NSString *)updateKey
                            folderName:(nullable NSString *)folderName
                            completion:(nullable void (^)(
                                NSDictionary *_Nullable state,
                                NSString *_Nullable errorMessage))completion;
/// 长按菜单「取消更新」：按桌面快照 jobID 精确取消该任务。
- (void)cancelUpdateJobID:(nullable NSString *)jobID;
- (void)toggleUpdateJobID:(nullable NSString *)jobID;
@end

/// 进应用窗口克隆标记：属性被覆盖/动画被打断时也能按标记扫净残留。
static const NSInteger LCNPLaunchCloneTag = 9102;

/// 默认弹窗标题居中：系统标题标签不跟随富文本段落的居中
/// （有正文时靠左），在弹窗视图树里找到标题标签强制居中，
/// 正文左对齐不变。找不到就什么都不做，照常弹出。
static void LCNPCenterAlertTitleLabel(UIView *view, NSString *title) {
    if (view == nil || title.length == 0) return;
    if ([view isKindOfClass:[UILabel class]] &&
        [((UILabel *)view).text isEqualToString:title]) {
        ((UILabel *)view).textAlignment = NSTextAlignmentCenter;
    }
    for (UIView *subview in view.subviews) {
        LCNPCenterAlertTitleLabel(subview, title);
    }
}

/// 弹窗别太透：系统毛玻璃底上叠一层半实底色，字看得清，
/// 仍保留一点透感。找不到毛玻璃层就什么都不做。
static void LCNPStabilizeAlertBackground(UIView *view) {
    if (view == nil) return;
    if ([view isKindOfClass:[UIVisualEffectView class]]) {
        UIView *content = ((UIVisualEffectView *)view).contentView;
        if ([content viewWithTag:9103] == nil) {
            UIView *overlay = [[UIView alloc] initWithFrame:content.bounds];
            overlay.tag = 9103;
            overlay.backgroundColor = [[UIColor systemBackgroundColor]
                colorWithAlphaComponent:MAX(0.55, MIN(0.9, LCNPStyleGlassEnabled() ? 0.55 + (50 - LCNPStyleTransparency()) / 100.0 : 0.88))];
            overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                UIViewAutoresizingFlexibleHeight;
            overlay.userInteractionEnabled = NO;
            [content insertSubview:overlay atIndex:0];
        }
        return;
    }
    for (UIView *subview in view.subviews) {
        LCNPStabilizeAlertBackground(subview);
    }
}

/// 启动克隆圆角连续过渡：UIView 弹簧块不保证插值 layer.cornerRadius，
/// 单独挂同周期/同阻尼的 CASpringAnimation 与 frame 展开同步；
/// 从 presentationLayer 当前值起步，中途反向缩回也不跳变。
static void LCNPAnimateLaunchCornerRadius(UIView *view, CGFloat toRadius,
                                          NSTimeInterval duration,
                                          CGFloat dampingRatio) {
    if (view == nil || duration <= 0.0) return;
    CALayer *presentation = view.layer.presentationLayer;
    CGFloat fromRadius = presentation != nil ? presentation.cornerRadius
                                             : view.layer.cornerRadius;
    CASpringAnimation *animation =
        [CASpringAnimation animationWithKeyPath:@"cornerRadius"];
    animation.fromValue = @(fromRadius);
    animation.toValue = @(toRadius);
    animation.mass = 1.0;
    CGFloat omega = 2.0 * M_PI / duration;
    animation.stiffness = omega * omega;
    animation.damping = 2.0 * dampingRatio * omega;
    animation.initialVelocity = 0.0;
    animation.duration = animation.settlingDuration;
    view.layer.cornerRadius = toRadius;
    [view.layer addAnimation:animation forKey:@"lcnpLaunchCornerRadius"];
}

/// 极简图标（iOS 原生桌面）几何：一排四个占满屏宽，图标与 Dock
/// 同大小约 72（390pt 宽机型图标 72、左右边距约 18、图标间距
/// 约 22；375pt 机型图标 69、边距约 17、间距约 21.5）。更宽机型
/// 图标封顶 72，多出的宽度摊进边距与间距，始终四列贴满整行。
/// 只改桌面极简格，Dock 图标固定 60 不动。
static CGFloat LCNPNativeIconSideForScreenWidth(CGFloat width) {
    if (width >= 390.0) return 72.0;
    if (width >= 375.0) return 69.0;
    if (width >= 340.0) return 64.0;
    return 58.0;
}
static CGFloat LCNPNativeEdgeMarginForScreenWidth(CGFloat width) {
    return LCNPClamp(width * 0.046, 14.0, 22.0);
}

/// 默认桌面渐变（未选主题、未设相册图时）。
static NSArray *LCNPDefaultWallpaperGradientColors(void) {
    return @[
        (id)[UIColor colorWithRed:0.08 green:0.10 blue:0.34 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:0.24 green:0.16 blue:0.52 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:0.04 green:0.42 blue:0.54 alpha:1.0].CGColor,
    ];
}

#pragma mark - 最近打开记录

static NSArray<NSString *> *LCNPRecentFolderNames(void) {
    id stored = [[NSUserDefaults standardUserDefaults]
        objectForKey:[LCNPDefaultsPrefix stringByAppendingString:@"recentApps"]];
    if (![stored isKindOfClass:[NSArray class]]) {
        return @[];
    }
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (id item in (NSArray *)stored) {
        if ([item isKindOfClass:[NSString class]]) {
            [names addObject:(NSString *)item];
        }
    }
    return names;
}

static void LCNPRecordRecentFolderName(NSString *folderName) {
    if (folderName.length == 0) {
        return;
    }
    NSMutableArray<NSString *> *names =
        [NSMutableArray arrayWithArray:LCNPRecentFolderNames()];
    [names removeObject:folderName];
    [names insertObject:folderName atIndex:0];
    while (names.count > 12) {
        [names removeLastObject];
    }
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:names
                 forKey:[LCNPDefaultsPrefix stringByAppendingString:@"recentApps"]];
    [defaults synchronize];
}

#pragma mark - 自定义排序（编辑桌面拖动换位持久化）

static NSString *LCNPCustomOrderKey(void) {
    return [LCNPDefaultsPrefix stringByAppendingString:@"customOrder"];
}

static NSArray<NSString *> *LCNPCustomOrderFolderNames(void) {
    @try {
        id stored = [[LCNPEnv pluginDefaults] objectForKey:LCNPCustomOrderKey()];
        if (![stored isKindOfClass:[NSArray class]]) {
            return @[];
        }
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        for (id item in (NSArray *)stored) {
            if ([item isKindOfClass:[NSString class]] &&
                ![(NSString *)item isEqualToString:@""] &&
                // 旧版「已隐藏」伪应用已删，残留排序记录跳过。
                ![(NSString *)item isEqualToString:@"__LCNPHiddenApps__.app"] &&
                ![names containsObject:(NSString *)item]) {
                [names addObject:(NSString *)item];
            }
        }
        return names;
    } @catch (NSException *exception) {
        return @[];
    }
}

static void LCNPSaveCustomOrder(NSArray<LCNPAppModel *> *apps) {
    @try {
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        for (LCNPAppModel *app in apps) {
            // 安装中占位格不是真应用，绝不冻进自定义顺序存档。
            if (app.folderName.length > 0 &&
                ![app.folderName hasPrefix:@"__LCNPInstalling__"] &&
                ![names containsObject:app.folderName]) {
                [names addObject:app.folderName];
            }
        }
        NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
        [defaults setObject:names forKey:LCNPCustomOrderKey()];
        [defaults synchronize];
    } @catch (NSException *exception) {
        // 排序保存失败不崩，下次仍按扫描顺序。
    }
}

static void LCNPSaveCustomOrderNames(NSArray<NSString *> *names) {
    @try {
        NSMutableArray<NSString *> *unique = [NSMutableArray array];
        for (NSString *name in names) {
            if ([name isKindOfClass:[NSString class]] && name.length > 0 &&
                ![unique containsObject:name]) {
                [unique addObject:name];
            }
        }
        NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
        [defaults setObject:unique forKey:LCNPCustomOrderKey()];
        [defaults synchronize];
    } @catch (NSException *exception) {
    }
}

/// 按自定义排序重排：存过的按存的顺序（已隐藏/已卸载的跳过但保留记录），
/// 没存过的新应用按扫描顺序追加末尾。没存过任何排序时原样返回。
/// aliases：存档排序名 -> 当前显示代表名（文件夹存档代表被
/// 隐藏时由临时代表占原槽位，排序记录本身不改写）。
static NSArray<LCNPAppModel *> *LCNPAppsInCustomOrder(
    NSArray<LCNPAppModel *> *apps,
    NSDictionary<NSString *, NSString *> *aliases) {
    NSArray<NSString *> *order = LCNPCustomOrderFolderNames();
    if (order.count == 0 || apps.count == 0) {
        return apps ?: @[];
    }
    NSMutableDictionary<NSString *, LCNPAppModel *> *byFolder =
        [NSMutableDictionary dictionary];
    for (LCNPAppModel *app in apps) {
        if (app.folderName.length > 0 && byFolder[app.folderName] == nil) {
            byFolder[app.folderName] = app;
        }
    }
    NSMutableArray<LCNPAppModel *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *used = [NSMutableSet set];
    for (NSString *folderName in order) {
        LCNPAppModel *app = byFolder[folderName]
            ?: byFolder[aliases[folderName] ?: @""];
        if (app != nil &&
            ![used containsObject:app.folderName ?: @""]) {
            [result addObject:app];
            if (app.folderName.length > 0) {
                [used addObject:app.folderName];
            }
        }
    }
    for (LCNPAppModel *app in apps) {
        if (app.folderName.length == 0 ||
            ![used containsObject:app.folderName]) {
            [result addObject:app];
            if (app.folderName.length > 0) {
                [used addObject:app.folderName];
            }
        }
    }
    return result;
}

#pragma mark - 卡片智能取色（照三合一列表行口径）

/// 卡片染色：玻璃卡底之上叠应用图标主色半透明渐变层
/// （上 0.28 → 下 0.16），保留玻璃高光/亮边；极简图标桌面
/// 无卡片，永不染色。取色失败退当前主题代表色，再退系统蓝。
static NSCache<NSString *, UIColor *> *LCNPCardTintCache(void) {
    static NSCache<NSString *, UIColor *> *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSCache new];
        cache.countLimit = 200;
    });
    return cache;
}

/// 图标主色提取（照三合一 LCATExtractDominantColorForImage 口径）：
/// 缩到 16×16 采样，偏好鲜艳中亮色，饱和/亮度夹取防发灰发黑。
/// 纯像素运算，可在后台队列跑；失败返回 nil。
static UIColor *LCNPExtractDominantColor(UIImage *image) {
    if (image == nil || image.CGImage == NULL) return nil;
    enum { kSampleDim = 16 };
    const size_t dim = kSampleDim;
    uint8_t pixels[kSampleDim * kSampleDim * 4];
    memset(pixels, 0, sizeof(pixels));
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(
        pixels, dim, dim, 8, dim * 4, colorSpace,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(colorSpace);
    if (context == NULL) return nil;
    CGContextSetInterpolationQuality(context, kCGInterpolationLow);
    CGContextDrawImage(context, CGRectMake(0, 0, dim, dim), image.CGImage);
    CGContextRelease(context);

    double bestScore = -1.0;
    double bestR = 0, bestG = 0, bestB = 0;
    double sumR = 0, sumG = 0, sumB = 0, sumW = 0;
    for (size_t i = 0; i < dim * dim; i++) {
        if (pixels[i * 4 + 3] < 160) continue;
        double r = pixels[i * 4 + 0] / 255.0;
        double g = pixels[i * 4 + 1] / 255.0;
        double b = pixels[i * 4 + 2] / 255.0;
        double maxC = MAX(r, MAX(g, b));
        double minC = MIN(r, MIN(g, b));
        double sat = maxC > 0.001 ? (maxC - minC) / maxC : 0.0;
        double lum = 0.299 * r + 0.587 * g + 0.114 * b;
        double lumWeight = MAX(0.08, 1.0 - fabs(lum - 0.55) * 1.45);
        double weight = (sat * sat * 2.4 + 0.12) * lumWeight;
        sumR += r * weight;
        sumG += g * weight;
        sumB += b * weight;
        sumW += weight;
        if (sat > 0.22 && lum > 0.16 && lum < 0.88 && weight > bestScore) {
            bestScore = weight;
            bestR = r; bestG = g; bestB = b;
        }
    }
    if (sumW <= 0.001) return nil;
    UIColor *color = nil;
    if (bestScore > 0.25) {
        color = [UIColor colorWithRed:bestR * 0.65 + (sumR / sumW) * 0.35
                                green:bestG * 0.65 + (sumG / sumW) * 0.35
                                 blue:bestB * 0.65 + (sumB / sumW) * 0.35
                                alpha:1.0];
    } else {
        color = [UIColor colorWithRed:sumR / sumW green:sumG / sumW
                                 blue:sumB / sumW alpha:1.0];
    }
    CGFloat hue = 0, saturation = 0, brightness = 0, alpha = 1;
    if ([color getHue:&hue saturation:&saturation
           brightness:&brightness alpha:&alpha]) {
        color = [UIColor colorWithHue:hue
                           saturation:LCNPClamp(saturation * 1.15, 0.28, 0.86)
                           brightness:LCNPClamp(brightness, 0.45, 0.92)
                                alpha:1.0];
    }
    return color;
}

/// 取色兜底：当前主题代表色，没有主题用系统蓝。
static UIColor *LCNPCardTintFallbackColor(void) {
    return [LCNPSettings selectedWallpaperThemeAccentColor]
        ?: [UIColor systemBlueColor];
}

#pragma mark - 可用更新角标（与商店同一候选口径）

/// 桌面两种更新提示严格区分，不共用一个点：
/// - 可用更新（还没装）：图标右上角红色数字角标，口径与商店
///   「可用更新」完全一致——只认源管理发布的 isUpdateCandidate
///   候选、锁定（需解锁）不算、不二次比版本过滤（同版本新
///   build、beta 后缀候选商店出行桌面就亮角标）。普通应用
///   角标为 1，文件夹汇总成员数，App Store 伪应用显示总数
///   （与商店 availableUpdateCount 同数）。
/// - 已装未打开：标题左侧蓝色小圆点（hasUpdatedBlueDot，
///   原生 iOS 口径），Dock 无标题时放图标下方居中。
/// 两者可同时出现（刚更新完又出新版）；下载/安装中角标让位
/// 进度环，装完/取消后按最新候选恢复。
/// 注册表由桌面控制器 computeAvailableUpdateBadges 在主线程
/// 刷新（applyApps / LCNPSourceVersionsUpdated 时），图标格
/// configure 只查表，不读 defaults、不现算候选。
static NSDictionary<NSString *, NSNumber *> *
    LCNPAvailableUpdateCountsByFolderName = nil;
static NSInteger LCNPAvailableUpdateTotalCount = 0;

static NSInteger LCNPAvailableUpdateCountForApp(LCNPAppModel *app) {
    if (app == nil) return 0;
    if (app.isPluginAppStore) {
        return MAX(0, LCNPAvailableUpdateTotalCount);
    }
    if (app.isPluginPseudoApp || app.folderName.length == 0) return 0;
    return MAX(0, [LCNPAvailableUpdateCountsByFolderName[app.folderName]
                      integerValue]);
}


#pragma mark - 图标白色光泽（原生液态玻璃边缘光）

/// iOS 原生图标的白色光泽：不是旧式整面斜光，而是贴边一圈
/// 高光描边（左上最亮、右下次亮、两侧渐弱）+ 顶部一层薄
/// 光泽 + 内侧一道 faint 折射边。只叠在图标图之上，不吃手势；
/// 文件夹只保留边缘光、关掉顶部光泽，免得迷你图标糊成白雾。
@interface LCNPIconGlossView : UIView
@property (nonatomic, assign) BOOL sheenEnabled;
@property (nonatomic, assign) CGFloat glossCornerRadius;
@property (nonatomic, strong) CAGradientLayer *sheenLayer;
@property (nonatomic, strong) CAGradientLayer *rimLayer;
@property (nonatomic, strong) CAShapeLayer *rimMaskLayer;
@property (nonatomic, strong) CAShapeLayer *innerRimLayer;
@end

@implementation LCNPIconGlossView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self == nil) return nil;
    self.backgroundColor = [UIColor clearColor];
    self.userInteractionEnabled = NO;
    self.clipsToBounds = YES;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.masksToBounds = YES;
    _sheenEnabled = YES;
    _glossCornerRadius = 13.2;

    // 顶部薄光泽：左上起光，向下快速衰减，底部留一丝反光。
    self.sheenLayer = [CAGradientLayer layer];
    self.sheenLayer.colors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:0.30].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.12].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.09].CGColor,
    ];
    self.sheenLayer.locations = @[@0.0, @0.20, @0.48, @0.84, @1.0];
    self.sheenLayer.startPoint = CGPointMake(0.12, 0.0);
    self.sheenLayer.endPoint = CGPointMake(0.88, 1.0);
    [self.layer addSublayer:self.sheenLayer];

    // 边缘白光：渐变只透过贴边描边露出，左上最亮。
    self.rimLayer = [CAGradientLayer layer];
    self.rimLayer.colors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:0.95].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.58].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.22].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.42].CGColor,
    ];
    self.rimLayer.locations = @[@0.0, @0.28, @0.62, @1.0];
    self.rimLayer.startPoint = CGPointMake(0.0, 0.0);
    self.rimLayer.endPoint = CGPointMake(1.0, 1.0);
    self.rimMaskLayer = [CAShapeLayer layer];
    self.rimMaskLayer.fillColor = [UIColor clearColor].CGColor;
    self.rimMaskLayer.strokeColor = [UIColor whiteColor].CGColor;
    self.rimMaskLayer.lineWidth = 1.2;
    self.rimLayer.mask = self.rimMaskLayer;
    [self.layer addSublayer:self.rimLayer];

    // 内侧折射边：给边缘光一点厚度，不抢图标本身。
    self.innerRimLayer = [CAShapeLayer layer];
    self.innerRimLayer.fillColor = [UIColor clearColor].CGColor;
    self.innerRimLayer.strokeColor =
        [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    self.innerRimLayer.lineWidth = 0.6;
    [self.layer addSublayer:self.innerRimLayer];
    return self;
}

- (void)setSheenEnabled:(BOOL)sheenEnabled {
    _sheenEnabled = sheenEnabled;
    self.sheenLayer.hidden = !sheenEnabled;
}

- (void)setGlossCornerRadius:(CGFloat)glossCornerRadius {
    _glossCornerRadius = glossCornerRadius;
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.bounds;
    self.layer.cornerRadius = self.glossCornerRadius;
    self.sheenLayer.frame = bounds;
    self.rimLayer.frame = bounds;
    self.rimMaskLayer.frame = bounds;
    self.innerRimLayer.frame = bounds;
    if (CGRectGetWidth(bounds) <= 0.0 || CGRectGetHeight(bounds) <= 0.0) {
        return;
    }
    self.rimMaskLayer.path = [UIBezierPath
        bezierPathWithRoundedRect:CGRectInset(bounds, 0.6, 0.6)
                     cornerRadius:MAX(0.0, self.glossCornerRadius - 0.6)]
        .CGPath;
    self.innerRimLayer.path = [UIBezierPath
        bezierPathWithRoundedRect:CGRectInset(bounds, 1.7, 1.7)
                     cornerRadius:MAX(0.0, self.glossCornerRadius - 1.7)]
        .CGPath;
}

@end

#pragma mark - 图标格

@class LCNPAppIconView;
typedef void (^LCNPAppIconViewHandler)(LCNPAppIconView *iconView);
typedef void (^LCNPAppIconGestureHandler)(LCNPAppIconView *iconView,
                                          UIGestureRecognizer *recognizer);

@interface LCNPAppIconView : UIView
@property (nonatomic, strong) LCNPAppModel *app;
@property (nonatomic, assign) BOOL showsLabel;
/// 两套布局（极简图标桌面无卡片，iOS 桌面网格为玻璃卡片）。
@property (nonatomic, assign) LCNPDesktopLayoutMode layoutMode;
/// 极简图标边长（桌面按屏宽 58/64/69/72；Dock/文件夹成员固定 60 不动）。
@property (nonatomic, assign) CGFloat nativeIconSide;
/// 是否桌面极简格（只有它用原生大图标几何；Dock/文件夹成员保持原样）。
@property (nonatomic, assign) BOOL isNativeDesktopIcon;
@property (nonatomic, assign, readonly) BOOL cardStyle;
/// 显式文件夹显示名：非 nil 才按文件夹渲染（桌面/Dock 代表格）；
/// nil 一律按普通应用渲染。成员模型与代表共用同一对象，绝不能靠
/// app.folderMemberNames 判断，否则面板里代表成员会变成空白“文件夹”。
@property (nonatomic, copy) NSString *folderDisplayName;
/// 文件夹成员模型（文件夹图标迷你网格用；普通应用为空）。
@property (nonatomic, copy) NSArray<LCNPAppModel *> *folderMembers;
/// 编辑桌面模式（抖动 + 减号徽标 + 可拖动；桌面与 Dock 一致）。
@property (nonatomic, assign, getter=isEditing) BOOL editing;
@property (nonatomic, copy) LCNPAppIconViewHandler onTap;
/// 长按全程回调（非编辑出玻璃菜单，编辑中拖动）。
@property (nonatomic, copy) LCNPAppIconGestureHandler onLongPressGesture;
/// 编辑模式拖动（pan）全程回调。
@property (nonatomic, copy) LCNPAppIconGestureHandler onDragGesture;
/// 编辑模式点左上角减号徽标。
@property (nonatomic, copy) LCNPAppIconViewHandler onMinusTap;
/// 下载/安装中状态（kind/progress，nil=正常）：原生式压暗图标
/// + 中央进度环/百分比，安装估算进度；装完置 nil 恢复。
@property (nonatomic, copy) NSDictionary *installState;
- (void)configureWithApp:(LCNPAppModel *)app showsLabel:(BOOL)showsLabel;
/// 缓存里已有真图标就换上（占位图阶段用）。返回是否已是真图标。
- (BOOL)refreshIconFromCache;
- (CGRect)iconImageFrameInBounds;
/// 当前显示的图标图（长按菜单突出克隆用）。
- (UIImage *)currentIconImage;
@end

@interface LCNPAppIconView () <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIImageView *iconImageView;
@property (nonatomic, strong) UIVisualEffectView *folderPreviewView;
@property (nonatomic, strong) LCNPIconGlossView *glassHighlightView;
@property (nonatomic, strong) UIVisualEffectView *cardView;
/// 卡片智能取色染色层（玻璃卡底内、玻璃高光之下）。
@property (nonatomic, strong) CAGradientLayer *cardTintLayer;
/// 当前染色对应的应用键，异步取色回来核对防串色。
@property (nonatomic, copy) NSString *cardTintKey;
@property (nonatomic, strong) UIImage *cardTintSampleImage;
@property (nonatomic, assign) NSUInteger cardTintGeneration;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *versionLabel;
@property (nonatomic, strong) UIButton *minusButton;
@property (nonatomic, strong) UIView *blueDotView;
/// 可用更新红色数字角标（图标右上角；与标题左蓝点区分）。
@property (nonatomic, strong) UILabel *updateBadgeLabel;
@property (nonatomic, strong) UIView *installOverlayView;
@property (nonatomic, strong) CAShapeLayer *installRingTrackLayer;
@property (nonatomic, strong) CAShapeLayer *installRingLayer;
@property (nonatomic, strong) UILabel *installProgressLabel;
@property (nonatomic, strong) UIImageView *installSymbolView;
@property (nonatomic, strong) UIPanGestureRecognizer *dragPan;
@property (nonatomic, strong) UILongPressGestureRecognizer *editLongPress;
@property (nonatomic, assign) BOOL longPressFired;
/// 正被拖动克隆替代：原图标全程隐藏、无减号、不抖，
/// touchesMoved/setEditing 不得把它恢复显形（否则原位重复一个）。
@property (nonatomic, assign) BOOL hiddenForDrag;
@property (nonatomic, assign) BOOL didSetup;
- (void)startJiggle;
- (void)stopJiggle;
@end

@implementation LCNPAppIconView

- (void)setupIfNeeded {
    if (self.didSetup) {
        return;
    }
    self.didSetup = YES;
    self.backgroundColor = [UIColor clearColor];

    // 三合一桌面网格玻璃卡片底（cardOpacity 0.50 口径），原生桌面隐藏。
    self.cardView = LCNPStyleGlass(LCNPCreateLiquidGlassView(LCNPStyleCorner(26.0)));
    self.cardView.userInteractionEnabled = NO;
    self.cardView.hidden = YES;
    [self addSubview:self.cardView];
    // 智能取色染色层插在玻璃高光之下、玻璃材质之上，
    // 不挡图标/文字/手势；极简模式卡片隐藏，染色永不露出。
    self.cardTintLayer = [CAGradientLayer layer];
    self.cardTintLayer.startPoint = CGPointMake(0.0, 0.0);
    self.cardTintLayer.endPoint = CGPointMake(0.0, 1.0);
    self.cardTintLayer.cornerRadius = 26.0;
    self.cardTintLayer.cornerCurve = kCACornerCurveContinuous;
    self.cardTintLayer.masksToBounds = YES;
    self.cardTintLayer.hidden = YES;
    [self.cardView.contentView.layer insertSublayer:self.cardTintLayer
                                           atIndex:0];

    self.iconImageView = [[UIImageView alloc] initWithFrame:CGRectZero];
    self.iconImageView.contentMode = UIViewContentModeScaleAspectFill;
    self.iconImageView.clipsToBounds = YES;
    self.iconImageView.layer.cornerRadius = 13.2;
    self.iconImageView.layer.cornerCurve = kCACornerCurveContinuous;
    self.iconImageView.backgroundColor = [UIColor colorWithRed:0.30 green:0.36 blue:0.72 alpha:1.0];
    self.iconImageView.userInteractionEnabled = NO;
    [self addSubview:self.iconImageView];

    // 文件夹图标：iOS 原生液态玻璃风——毛玻璃半透明圆角底 + 小图标网格。
    self.folderPreviewView = LCNPStyleGlass(LCNPCreateFolderLiquidGlassView(LCNPStyleCorner(13.2)));
    self.folderPreviewView.userInteractionEnabled = NO;
    self.folderPreviewView.hidden = YES;
    [self addSubview:self.folderPreviewView];
    for (NSInteger index = 0; index < 9; index++) {
        UIImageView *mini = [[UIImageView alloc] initWithFrame:CGRectZero];
        mini.tag = 3000 + index;
        mini.contentMode = UIViewContentModeScaleAspectFill;
        mini.clipsToBounds = YES;
        mini.layer.cornerRadius = 4.0;
        mini.layer.cornerCurve = kCACornerCurveContinuous;
        // 文件夹迷你图标同样带一圈白色边缘光，同原生小图标。
        mini.layer.borderWidth = 0.5;
        mini.layer.borderColor =
            [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
        mini.backgroundColor =
            [UIColor colorWithRed:0.30 green:0.36 blue:0.72 alpha:1.0];
        mini.userInteractionEnabled = NO;
        [self.folderPreviewView.contentView addSubview:mini];
    }

    // 应用图标白色光泽：边缘高光描边 + 顶部薄光泽，
    // 同 iOS 原生图标的液态玻璃边缘感，不遮挡原图标识别。
    self.glassHighlightView =
        [[LCNPIconGlossView alloc] initWithFrame:CGRectZero];
    self.glassHighlightView.glossCornerRadius = 13.2;
    [self addSubview:self.glassHighlightView];

    // 下载/安装中原生效果层：压暗图标 + 中央进度环/百分比
    // （安装中转圈）。只盖图标区，不挡名称/蓝点/减号，不吃手势。
    self.installOverlayView = [[UIView alloc] initWithFrame:CGRectZero];
    self.installOverlayView.backgroundColor =
        [UIColor colorWithWhite:0.0 alpha:0.45];
    self.installOverlayView.clipsToBounds = YES;
    self.installOverlayView.userInteractionEnabled = NO;
    self.installOverlayView.hidden = YES;
    [self addSubview:self.installOverlayView];
    self.installRingTrackLayer = [CAShapeLayer layer];
    self.installRingTrackLayer.fillColor = [UIColor clearColor].CGColor;
    self.installRingTrackLayer.strokeColor =
        [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    self.installRingTrackLayer.lineWidth = 3.5;
    self.installRingTrackLayer.lineCap = kCALineCapRound;
    [self.installOverlayView.layer addSublayer:self.installRingTrackLayer];
    self.installRingLayer = [CAShapeLayer layer];
    self.installRingLayer.fillColor = [UIColor clearColor].CGColor;
    self.installRingLayer.strokeColor = [UIColor whiteColor].CGColor;
    self.installRingLayer.lineWidth = 3.5;
    self.installRingLayer.lineCap = kCALineCapRound;
    self.installRingLayer.strokeStart = 0.0;
    self.installRingLayer.strokeEnd = 0.0;
    [self.installOverlayView.layer addSublayer:self.installRingLayer];
    self.installProgressLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.installProgressLabel.font =
        [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    self.installProgressLabel.textColor = [UIColor whiteColor];
    self.installProgressLabel.textAlignment = NSTextAlignmentCenter;
    self.installProgressLabel.userInteractionEnabled = NO;
    [self.installOverlayView addSubview:self.installProgressLabel];
    self.installSymbolView = [[UIImageView alloc] initWithFrame:CGRectZero];
    self.installSymbolView.tintColor = [UIColor whiteColor];
    self.installSymbolView.contentMode = UIViewContentModeScaleAspectFit;
    self.installSymbolView.userInteractionEnabled = NO;
    [self.installOverlayView addSubview:self.installSymbolView];

    self.nameLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.nameLabel.font = [UIFont systemFontOfSize:12.0 * LCNPStyleFontScale()];
    self.nameLabel.textColor = [UIColor whiteColor];
    self.nameLabel.textAlignment = NSTextAlignmentCenter;
    self.nameLabel.numberOfLines = 2;
    self.nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.nameLabel.userInteractionEnabled = NO;
    [self addSubview:self.nameLabel];

    self.versionLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.versionLabel.font = [UIFont systemFontOfSize:13.5 * LCNPStyleFontScale()];
    self.versionLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.65];
    self.versionLabel.numberOfLines = 1;
    self.versionLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.versionLabel.userInteractionEnabled = NO;
    self.versionLabel.hidden = YES;
    [self addSubview:self.versionLabel];

    // 编辑模式左上角减号徽标（iOS 原生：浅色圆底 + 深色减号 + 轻阴影）。
    self.minusButton = [UIButton buttonWithType:UIButtonTypeCustom];
    self.minusButton.backgroundColor = [UIColor colorWithWhite:0.96 alpha:1.0];
    self.minusButton.layer.cornerRadius = 11.0;
    UIImageSymbolConfiguration *configuration =
        [UIImageSymbolConfiguration configurationWithPointSize:11.0
                                                        weight:UIImageSymbolWeightBold];
    [self.minusButton setImage:[UIImage systemImageNamed:@"minus"
                                       withConfiguration:configuration]
                      forState:UIControlStateNormal];

    self.minusButton.tintColor = [UIColor colorWithWhite:0.15 alpha:1.0];
    self.minusButton.hidden = YES;
    [self.minusButton addTarget:self
                         action:@selector(handleMinusTap)
               forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:self.minusButton];
    self.blueDotView = [[UIView alloc] initWithFrame:CGRectZero];
    self.blueDotView.backgroundColor = [UIColor systemBlueColor];
    self.blueDotView.layer.cornerRadius = 3.5;
    self.blueDotView.hidden = YES;
    self.blueDotView.userInteractionEnabled = NO;
    self.blueDotView.isAccessibilityElement = NO;
    [self addSubview:self.blueDotView];
    // 可用更新角标：iOS 原生红色胶囊 + 白色数字，压图标右上角。
    self.updateBadgeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.updateBadgeLabel.font =
        [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    self.updateBadgeLabel.textColor = [UIColor whiteColor];
    self.updateBadgeLabel.textAlignment = NSTextAlignmentCenter;
    self.updateBadgeLabel.backgroundColor = [UIColor systemRedColor];
    self.updateBadgeLabel.layer.cornerRadius = 9.0;
    self.updateBadgeLabel.layer.borderWidth = 0.5;
    self.updateBadgeLabel.layer.borderColor =
        [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    self.updateBadgeLabel.clipsToBounds = YES;
    self.updateBadgeLabel.hidden = YES;
    self.updateBadgeLabel.userInteractionEnabled = NO;
    self.updateBadgeLabel.isAccessibilityElement = NO;
    [self addSubview:self.updateBadgeLabel];

    UILongPressGestureRecognizer *longPress =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                      action:@selector(handleLongPress:)];
    longPress.minimumPressDuration = 0.45;
    // 非编辑时只允许小幅移动：左右滑翻页时手势及时失败，把滚动还给分页；
    // 进编辑后放宽到可拖动（见 setEditing）。
    longPress.allowableMovement = 12.0;
    longPress.cancelsTouchesInView = YES;
    self.userInteractionEnabled = YES;
    // 长按图标直接进 iOS 抖动拖动（不用 LC 菜单）；左右滑超 8pt 先失败给分页。
    longPress.enabled = YES;
    longPress.delegate = self;
    self.editLongPress = longPress;
    [self addGestureRecognizer:longPress];

    // 编辑模式拖动换位；非编辑时禁用，不挡桌面翻页滚动。
    self.dragPan = [[UIPanGestureRecognizer alloc] initWithTarget:self
                                                           action:@selector(handleDragPan:)];
    self.dragPan.enabled = NO;
    self.dragPan.delegate = self;
    self.dragPan.cancelsTouchesInView = YES;
    [self addGestureRecognizer:self.dragPan];
}

/// 编辑拖动 pan 与长按并行：互斥时先动手的 pan 会把长按打失败，
/// Dock 里商店/设置长按拖动就像没反应；两者回调都走同一拖动状态机，
/// begin 有克隆守卫、end 克隆为空直接返回，重复回调无害。
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:
        (UIGestureRecognizer *)otherGestureRecognizer {
    return (gestureRecognizer == self.dragPan &&
            otherGestureRecognizer == self.editLongPress) ||
           (gestureRecognizer == self.editLongPress &&
            otherGestureRecognizer == self.dragPan);
}

- (void)handleMinusTap {
    if (self.onMinusTap != nil) {
        self.onMinusTap(self);
    }
}

- (void)handleDragPan:(UIPanGestureRecognizer *)recognizer {
    if (self.onDragGesture != nil) {
        self.onDragGesture(self, recognizer);
    }
}

- (UIImage *)currentIconImage {
    [self setupIfNeeded];
    return self.iconImageView.image;
}

- (void)setShowsLabel:(BOOL)showsLabel {
    _showsLabel = showsLabel;
    if (self.didSetup) {
        self.nameLabel.hidden = !showsLabel;
        // 桌面↔Dock 互拖只改 showsLabel：蓝点位置（标题左 /
        // 图标下）与角标随之切换，不能等下次 configure。
        [self updateUpdateIndicators];
        [self setNeedsLayout];
    }
}

- (void)setFolderMembers:(NSArray<LCNPAppModel *> *)folderMembers {
    _folderMembers = [folderMembers copy];
    if (self.didSetup && self.app != nil) {
        [self updateUpdateIndicators];
        [self setNeedsLayout];
    }
}

/// 已装未打开蓝点：普通应用认自己，文件夹任一成员未打开就亮
/// （Dock 文件夹同口径，不再因无标题被挡掉）。
- (BOOL)resolvedHasUpdatedBlueDot {
    if (self.app == nil || self.app.isPluginPseudoApp) return NO;
    if (self.app.hasUpdatedBlueDot) return YES;
    if (self.folderDisplayName != nil) {
        for (LCNPAppModel *member in self.folderMembers ?: @[]) {
            if (member.hasUpdatedBlueDot) return YES;
        }
    }
    return NO;
}

/// 可用更新角标数：文件夹汇总成员，App Store 显示总数，
/// 其余认自己那份候选（同包名多份按文件夹精确计数）。
- (NSInteger)resolvedAvailableUpdateCount {
    if (self.app == nil) return 0;
    if (self.folderDisplayName != nil && self.folderMembers.count > 0) {
        NSInteger total = 0;
        for (LCNPAppModel *member in self.folderMembers) {
            // 成员里的伪应用不计：App Store 成员的总数角标
            // 不能整包算进文件夹，与成员逐份计数重复。
            if (member.isPluginPseudoApp ||
                member.folderName.length == 0) {
                continue;
            }
            total += MAX(0,
                [LCNPAvailableUpdateCountsByFolderName[member.folderName]
                    integerValue]);
        }
        return total;
    }
    return LCNPAvailableUpdateCountForApp(self.app);
}

/// 统一刷新蓝点/角标显隐：下载安装中角标让位进度环（商店行
/// 同口径只显进度），蓝点不受影响；无标题（Dock）蓝点照亮，
/// 位置在 layoutSubviews 放图标下方。
- (void)updateUpdateIndicators {
    if (!self.didSetup) return;
    BOOL showDot = [self resolvedHasUpdatedBlueDot];
    self.blueDotView.hidden = !showDot;
    NSInteger badgeCount = [self resolvedAvailableUpdateCount];
    BOOL showBadge = badgeCount > 0 && self.installState == nil;
    self.updateBadgeLabel.hidden = !showBadge;
    if (showBadge) {
        self.updateBadgeLabel.text =
            badgeCount > 99 ? @"99+" : [NSString stringWithFormat:@"%ld",
                                          (long)badgeCount];
    }
    if (self.app != nil) {
        NSString *name = self.folderDisplayName ?: self.app.effectiveDisplayName;
        NSMutableString *label =
            [NSMutableString stringWithString:name ?: @""];
        if (badgeCount > 0) [label appendString:@"，有可用更新"];
        if (showDot) [label appendString:@"，已更新未打开"];
        self.accessibilityLabel = label;
        self.accessibilityTraits = UIAccessibilityTraitButton;
    }
    [self setNeedsLayout];
}

- (BOOL)cardStyle {
    return self.layoutMode != LCNPDesktopLayoutModeNative;
}
- (void)setLayoutMode:(LCNPDesktopLayoutMode)layoutMode {
    _layoutMode = layoutMode;
    if (self.didSetup) {
        self.cardView.hidden = !self.cardStyle;
        self.versionLabel.hidden = !self.cardStyle;
        [self updateCardTint];
        [self setNeedsLayout];
    }
}

- (void)setNativeIconSide:(CGFloat)nativeIconSide {
    _nativeIconSide = nativeIconSide;
    if (self.didSetup) {
        [self setNeedsLayout];
    }
}

- (void)setEditing:(BOOL)editing {
    [self setupIfNeeded];
    _editing = editing;
    // Dock 与桌面一致：抖动、减号删除、拖动换位/进出 Dock。
    self.minusButton.hidden = !editing || self.hiddenForDrag ||
        self.app.isPluginPseudoApp || self.installState != nil;
    self.dragPan.enabled = editing && !self.hiddenForDrag &&
        self.installState == nil;
    self.editLongPress.enabled = YES;
    self.editLongPress.allowableMovement = editing ? 1000.0 : 12.0;
    if (editing && !self.hiddenForDrag) {
        // 每次进编辑/重建都重启抖动：旧动画可能在重建/离屏时被系统摘掉，
        // 只查 animationForKey 会误判还在抖，表现为 Dock 伪应用不动。
        // 商店/设置不可删无减号，但抖动与拖动跟普通应用一致。
        [self stopJiggle];
        [self startJiggle];
    } else {
        [self stopJiggle];
    }
    [self setNeedsLayout];
}

/// iOS 原生抖动：约 ±1.4° 旋转、0.16 秒往返，每格相位随机错开。
- (void)startJiggle {
    if ([self.layer animationForKey:@"LCNPJiggle"] != nil) {
        return;
    }
    CAKeyframeAnimation *jiggle =
        [CAKeyframeAnimation animationWithKeyPath:@"transform.rotation.z"];
    CGFloat angle = 0.025;
    jiggle.values = @[@(-angle), @(angle), @(-angle)];
    jiggle.keyTimes = @[@0.0, @0.5, @1.0];
    jiggle.duration = 0.32;
    jiggle.repeatCount = HUGE_VALF;
    jiggle.removedOnCompletion = NO;
    // 相位错开用负偏移：动画挂上时已在周期中段，减号出来的同一帧
    // 就在抖。不能用未来 beginTime 推迟开始，那样减号先出、图标
    // 还要静止等一截才抖（表现为过几秒才抖动）。
    jiggle.beginTime = CACurrentMediaTime() -
        (CGFloat)arc4random_uniform(1000) / 1000.0 * jiggle.duration;
    jiggle.timingFunction =
        [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [self.layer addAnimation:jiggle forKey:@"LCNPJiggle"];
}

- (void)stopJiggle {
    [self.layer removeAnimationForKey:@"LCNPJiggle"];
}


/// 染色采样图与缓存键：文件夹取第一个成员，伪应用用自绘图标，
/// 普通应用只用已缓存真图标（占位图不取色，先主题色兜底，
/// 真图标回填时 refreshIconFromCache 再更新）。
- (UIImage *)cardTintSampleImageWithKey:(NSString **)outKey {
    LCNPAppModel *sampleApp = self.app;
    if (self.folderDisplayName != nil && self.folderMembers.count > 0) {
        sampleApp = self.folderMembers.firstObject;
    }
    if (outKey != NULL) {
        // 键含版本/build/安装时间：应用更新换图标后旧色失效，
        // 不与桌面新图标串色（与磁盘图标缓存口径一致）。
        *outKey = [NSString stringWithFormat:@"%@|%@|%.0f|%@|%@|%.0f",
            sampleApp.folderName ?: @"", sampleApp.bundleId ?: @"",
            sampleApp.customIconVersion,
            sampleApp.versionString ?: @"",
            sampleApp.buildVersion ?: @"",
            sampleApp.installationDate.timeIntervalSince1970];
    }
    if (sampleApp.isPluginPseudoApp) {
        return sampleApp.customIconImage ?: [sampleApp cachedIconImage];
    }
    return [sampleApp cachedIconImage];
}

- (void)applyCardTintColor:(UIColor *)color {
    self.cardTintLayer.colors = @[
        (id)[color colorWithAlphaComponent:0.28].CGColor,
        (id)[color colorWithAlphaComponent:0.16].CGColor,
    ];
    self.cardTintLayer.hidden = NO;
}

/// 按当前布局/开关/应用刷新卡片染色。极简模式或开关关：
/// 染色层隐藏并作废在途取色，恢复改前玻璃卡底。
- (void)updateCardTint {
    if (!self.cardStyle || ![LCNPSettings cardSmartTintEnabled]) {
        self.cardTintGeneration += 1;
        self.cardTintLayer.hidden = YES;
        self.cardTintKey = nil;
        self.cardTintSampleImage = nil;
        return;
    }
    NSString *key = nil;
    UIImage *sample = [self cardTintSampleImageWithKey:&key];
    // 同应用同样本重复刷新（图标分批回填/蓝点刷新）不重跑取色，
    // 也不作废在途结果，防染色闪烁或永远等不到。
    if (!self.cardTintLayer.hidden &&
        [self.cardTintKey isEqualToString:key] &&
        self.cardTintSampleImage == sample) {
        return;
    }
    self.cardTintGeneration += 1;
    self.cardTintKey = key;
    self.cardTintSampleImage = sample;
    UIColor *cached = key.length > 0
        ? [LCNPCardTintCache() objectForKey:key] : nil;
    if (cached != nil) {
        [self applyCardTintColor:cached];
        return;
    }
    // 先主题色兜底不闪白，后台取到主色再换。
    [self applyCardTintColor:LCNPCardTintFallbackColor()];
    if (sample == nil || key.length == 0) return;
    NSUInteger generation = self.cardTintGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        UIColor *color = LCNPExtractDominantColor(sample);
        if (color == nil) return;
        [LCNPCardTintCache() setObject:color forKey:key];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            // 核对代次与应用键：格子已换应用/换布局/关开关时不串色。
            if (strongSelf == nil ||
                strongSelf.cardTintGeneration != generation ||
                ![strongSelf.cardTintKey isEqualToString:key] ||
                !strongSelf.cardStyle ||
                ![LCNPSettings cardSmartTintEnabled]) {
                return;
            }
            [strongSelf applyCardTintColor:color];
        });
    });
}


/// 下载/安装中状态上格：压暗 + 进度环/百分比（与商店同
/// 口径全程连续：下载 0–90%、待安装 90%、安装 90–99%），
/// 圈内暂停/播放图标，
/// 排队显示「等待」。置 nil 立刻恢复正常图标（去压暗），
/// 装完/失败/取消都走这里清掉。
- (void)setInstallState:(NSDictionary *)installState {
    _installState = [installState copy];
    [self setupIfNeeded];
    [self updateInstallOverlay];
    [self updateUpdateIndicators];
    if (self.installState != nil) {
        self.minusButton.hidden = YES;
        self.dragPan.enabled = NO;
    } else if (self.editing) {
        // 拖动源全程无减号：安装态刷新不得把它恢复出来。
        self.minusButton.hidden = self.hiddenForDrag ||
            self.app.isPluginPseudoApp;
        self.dragPan.enabled = !self.hiddenForDrag;
    }
    [self setNeedsLayout];
}

- (void)updateInstallOverlay {
    NSDictionary *state = self.installState;
    if (state == nil) {
        self.installOverlayView.hidden = YES;
        [self.installRingLayer removeAnimationForKey:@"LCNPInstallSpin"];
        return;
    }
    NSString *kind = state[@"kind"] ?: @"";
    double progress = MIN(1.0, MAX(0.0, [state[@"progress"] doubleValue]));
    // 已暂停派发 kind 仍是 installing，只认 kind 会继续显
    // 暂停图标+百分比，点按暂停了也看不出来（像没反应）。
    BOOL pausedDispatch =
        [state[@"dispatchState"] isEqualToString:@"pausedDispatch"];
    BOOL paused = [kind isEqualToString:@"paused"] || pausedDispatch;
    self.installOverlayView.hidden = NO;
    self.installOverlayView.backgroundColor = [UIColor
        colorWithWhite:0.0 alpha:paused ? 0.55 : 0.45];
    // 与商店同口径：全程一次连续进度环+百分比（下载
    // 0–90%、待安装 90%、安装估算 90–99%），不回头重走；
    // 圈内暂停图标、已暂停播放图标，点按暂停/续传不变。
    self.installRingTrackLayer.hidden = NO;
    self.installRingLayer.hidden = NO;
    self.installProgressLabel.hidden = NO;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.installRingLayer.strokeEnd = progress;
    [CATransaction commit];
    self.installProgressLabel.text =
        pausedDispatch ? @"暂停"
        : [kind isEqualToString:@"queued"]
            ? @"等待"
            : [NSString stringWithFormat:@"%ld%%",
                  (long)llround(progress * 100.0)];
    self.installProgressLabel.font = [UIFont
        systemFontOfSize:(pausedDispatch ||
                          [kind isEqualToString:@"queued"]) ? 11.0 : 12.0
                  weight:UIFontWeightSemibold];
    UIImageSymbolConfiguration *configuration =
        [UIImageSymbolConfiguration configurationWithPointSize:13.0
                                                        weight:UIFontWeightSemibold];
    self.installSymbolView.image = [UIImage
        systemImageNamed:paused ? @"play.fill" : @"pause.fill"
       withConfiguration:configuration];
}

- (void)configureWithApp:(LCNPAppModel *)app showsLabel:(BOOL)showsLabel {
    [self setupIfNeeded];
    self.app = app;
    self.showsLabel = showsLabel;
    // 只查缓存：可见区由 scheduleIconLoading 首帧前同步预载刷上，
    // 其余页没加载完先占位，分片加载后 refreshIconFromCache 换上，
    // 避免批量建格时逐个同步生成图标卡住桌面刷新。
    BOOL isFolder = self.folderDisplayName != nil;
    // 伪应用一律用自绘图标，桌面/Dock/文件夹迷你格同一份，
    // 不走缓存/占位，免得 Dock 还显示旧图标不同步。
    self.iconImageView.image = app.customIconImage != nil
        ? app.customIconImage
        : ([app cachedIconImage] ?: [app placeholderIconImage]);
    self.iconImageView.hidden = isFolder;
    self.folderPreviewView.hidden = !isFolder;
    // 文件夹保留白色边缘光，只关顶部光泽，免得迷你图标
    // 糊成白雾；普通图标边缘光 + 光泽全开。
    self.glassHighlightView.hidden = NO;
    self.glassHighlightView.sheenEnabled = !isFolder;
    if (isFolder) {
        for (NSInteger index = 0; index < 9; index++) {
            UIImageView *mini = (UIImageView *)
                [self.folderPreviewView.contentView viewWithTag:3000 + index];
            LCNPAppModel *member = index < (NSInteger)self.folderMembers.count
                ? self.folderMembers[index] : nil;
            mini.hidden = member == nil;
            mini.image = member == nil ? nil
                : (member.isPluginPseudoApp
                       ? (member.customIconImage ?: [member cachedIconImage])
                       : [member cachedIconImage]);
        }
    }
    self.minusButton.hidden = !self.editing || self.hiddenForDrag ||
        app.isPluginPseudoApp || self.installState != nil;
    self.nameLabel.text = isFolder ? self.folderDisplayName : app.effectiveDisplayName;
    self.nameLabel.hidden = !showsLabel;
    self.versionLabel.text = isFolder
        ? [NSString stringWithFormat:@"%ld 个应用",
              (long)MAX((NSInteger)self.folderMembers.count,
                        (NSInteger)app.folderMemberNames.count)]
        : (app.versionString.length > 0 ? app.versionString : app.bundleId);
    self.versionLabel.hidden = !self.cardStyle || !showsLabel;
    self.cardView.hidden = !self.cardStyle;
    // 蓝点/角标统一刷新：Dock 无标题也亮蓝点（图标下方），
    // 不再用 showsLabel 把 Dock 更新提示整段挡掉。
    [self updateUpdateIndicators];
    [self updateCardTint];
    [self updateInstallOverlay];
    [self setNeedsLayout];
}

- (BOOL)refreshIconFromCache {
    [self setupIfNeeded];
    if (self.folderDisplayName != nil) {
        BOOL allCached = self.folderMembers.count > 0;
        for (NSInteger index = 0; index < 9; index++) {
            UIImageView *mini = (UIImageView *)
                [self.folderPreviewView.contentView viewWithTag:3000 + index];
            LCNPAppModel *member = index < (NSInteger)self.folderMembers.count
                ? self.folderMembers[index] : nil;
            if (member == nil) continue;
            UIImage *cached = member.isPluginPseudoApp
                ? (member.customIconImage ?: [member cachedIconImage])
                : [member cachedIconImage];
            if (cached == nil) {
                allCached = NO;
            } else if (mini.image != cached) {
                mini.image = cached;
            }
        }
        // 文件夹染色取第一个成员，真图标到了同步更新。
        [self updateCardTint];
        return allCached;
    }
    UIImage *cached = self.app.customIconImage
        ?: [self.app cachedIconImage];
    if (cached == nil) {
        return NO;
    }
    if (self.iconImageView.image != cached) {
        self.iconImageView.image = cached;
        // 真图标回填：占位阶段的主题兜底色换成图标主色。
        [self updateCardTint];
    }
    return YES;
}

- (CGRect)iconImageFrameInBounds {
    [self setupIfNeeded];
    if (self.cardStyle) {
        CGFloat height = CGRectGetHeight(self.bounds);
        // iOS 桌面网格：图标随卡高缩放（手机卡高 92 时
        // 仍 58，iPad 舒适 64 / 标准 61 / 紧凑 52），
        // 左距 14，垂直居中。
        CGFloat side = LCNPClamp(height - 34.0, 48.0, 64.0);
        return CGRectMake(14.0, (height - side) / 2.0, side, side);
    }
    CGFloat side = self.nativeIconSide > 0.0
        ? LCNPClamp(self.nativeIconSide, 44.0, 76.0) : 72.0;
    side = MIN(side, MAX(40.0, CGRectGetWidth(self.bounds) - 8.0));
    CGFloat x = (CGRectGetWidth(self.bounds) - side) / 2.0;
    // 带标题时图标+标题整组在格内垂直居中（行高随密度/屏高均摊，
    // 固定贴顶会在行距大时下方留空、与原生行距感不一致）。
    CGFloat y = !self.showsLabel
        ? (CGRectGetHeight(self.bounds) - side) / 2.0
        : (self.isNativeDesktopIcon
               ? MAX(2.0, (CGRectGetHeight(self.bounds) - side - 19.0) / 2.0)
               : 4.0);
    return CGRectMake(x, y, side, side);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self setupIfNeeded];
    self.iconImageView.frame = [self iconImageFrameInBounds];
    self.folderPreviewView.frame = self.iconImageView.frame;
    self.glassHighlightView.frame = self.iconImageView.frame;
    CGFloat iconCornerRadius = self.isNativeDesktopIcon
        ? CGRectGetWidth(self.iconImageView.frame) * 0.225 : 13.2;
    self.iconImageView.layer.cornerRadius = iconCornerRadius;
    self.folderPreviewView.layer.cornerRadius = iconCornerRadius;
    self.glassHighlightView.glossCornerRadius = iconCornerRadius;
    // 安装中遮罩严格盖图标区（文件夹盖预览区），圆角与图标一致；
    // 进度环居中，环径随图标大小夹取，Dock 小图标也不溢出。
    self.installOverlayView.frame = self.iconImageView.frame;
    self.installOverlayView.layer.cornerRadius = iconCornerRadius;
    {
        CGRect overlayBounds = self.installOverlayView.bounds;
        CGFloat side = MIN(CGRectGetWidth(overlayBounds),
                           CGRectGetHeight(overlayBounds));
        CGFloat radius = LCNPClamp(side * 0.24, 12.0, 18.0);
        // 圈心上移给圈下百分比留位（与商店圈+圈下百分比同口径），
        // 小图标（Dock）百分比仍落在图标内不溢出。
        CGPoint center = CGPointMake(CGRectGetMidX(overlayBounds),
                                     CGRectGetMidY(overlayBounds) - 8.0);
        UIBezierPath *ringPath = [UIBezierPath
            bezierPathWithArcCenter:center radius:radius
                         startAngle:-M_PI_2
                           endAngle:M_PI_2 * 3.0
                          clockwise:YES];
        self.installRingTrackLayer.frame = overlayBounds;
        self.installRingTrackLayer.path = ringPath.CGPath;
        self.installRingLayer.frame = overlayBounds;
        self.installRingLayer.path = ringPath.CGPath;
        CGFloat labelWidth = MAX(28.0, side - 8.0);
        self.installProgressLabel.frame = CGRectMake(
            center.x - labelWidth / 2.0, center.y + radius + 1.0,
            labelWidth, 16.0);
        self.installSymbolView.frame = CGRectMake(
            center.x - 8.0, center.y - 8.0, 16.0, 16.0);
    }
    {
        CGRect previewBounds = self.folderPreviewView.bounds;
        CGFloat padding = 7.0;
        CGFloat spacing = 4.0;
        CGFloat miniSide = (CGRectGetWidth(previewBounds) -
                            padding * 2.0 - spacing * 2.0) / 3.0;
        for (NSInteger index = 0; index < 9; index++) {
            UIImageView *mini = (UIImageView *)
                [self.folderPreviewView.contentView viewWithTag:3000 + index];
            NSInteger row = index / 3;
            NSInteger column = index % 3;
            mini.frame = CGRectMake(
                padding + column * (miniSide + spacing),
                padding + row * (miniSide + spacing), miniSide, miniSide);
            mini.layer.cornerRadius = miniSide * 0.24;
        }
    }
    self.cardView.frame = self.bounds;
    self.cardTintLayer.frame = self.cardView.bounds;
    if (self.cardStyle) {
        // 网格卡片文字：名称 17 半粗、版本 13.5，图标右侧左对齐。
        CGFloat textX = CGRectGetMaxX(self.iconImageView.frame) + 12.0;
        CGFloat textW = MAX(40.0, CGRectGetWidth(self.bounds) - textX - 10.0);
        CGFloat midY = CGRectGetHeight(self.bounds) / 2.0;
        self.nameLabel.font = [UIFont systemFontOfSize:17.0 * LCNPStyleFontScale()
                                                weight:UIFontWeightSemibold];
        self.nameLabel.textAlignment = NSTextAlignmentLeft;
        self.nameLabel.numberOfLines = 1;
        self.nameLabel.frame = CGRectMake(textX, midY - 24.0, textW, 24.0);
        self.versionLabel.textAlignment = NSTextAlignmentLeft;
        self.versionLabel.frame = CGRectMake(textX, midY + 2.0, textW, 20.0);
    } else {
        self.nameLabel.font = [UIFont systemFontOfSize:12.0 * LCNPStyleFontScale()];
        self.nameLabel.textAlignment = NSTextAlignmentCenter;
        // 手机竖屏紧凑格又窄又矮，塞不下两行标题：改单行
        // 省略号截断，文字不压下一行图标；其余格（舒适/
        // 标准/文件夹）格宽格高都够，保持两行不变。
        BOOL singleLineLabel =
            CGRectGetWidth(self.bounds) < 82.0 &&
            CGRectGetHeight(self.bounds) <
                CGRectGetWidth(self.iconImageView.frame) + 36.0;
        self.nameLabel.numberOfLines = singleLineLabel ? 1 : 2;
        CGFloat labelY = CGRectGetMaxY(self.iconImageView.frame) + 3.0;
        // 标题框只给两行高：框太高时单行字在框内垂直居中、
        // textRect 起点随框高漂移，蓝点按它算就偏下对不齐
        // 名称首行。框高定死两行，点心与首行文字恒对齐。
        CGFloat labelHeight = MIN(
            MAX(0.0, CGRectGetHeight(self.bounds) - labelY),
            ceil(self.nameLabel.font.lineHeight *
                 (singleLineLabel ? 1.0 : 2.0)));
        self.nameLabel.frame = CGRectMake(2.0, labelY,
                                          CGRectGetWidth(self.bounds) - 4.0, labelHeight);
    }
    CGRect iconFrame = self.iconImageView.frame;
    [self bringSubviewToFront:self.minusButton];
    self.minusButton.frame = CGRectMake(CGRectGetMinX(iconFrame) - 8.0,
                                        CGRectGetMinY(iconFrame) - 8.0,
                                        22.0, 22.0);
    // 可用更新角标压图标右上角（中心对齐图标角，略向外探，
    // 同 iOS 原生角标）；下载中已隐藏，不与进度环叠。
    if (!self.updateBadgeLabel.hidden) {
        CGFloat badgeHeight = 18.0;
        CGSize badgeTextSize = [self.updateBadgeLabel.text
            sizeWithAttributes:@{NSFontAttributeName:
                                     self.updateBadgeLabel.font}];
        CGFloat badgeWidth = MAX(18.0, ceil(badgeTextSize.width) + 10.0);
        CGFloat badgeCenterX = CGRectGetMaxX(iconFrame) - 1.0;
        CGFloat badgeCenterY = CGRectGetMinY(iconFrame) + 1.0;
        if (!self.showsLabel) {
            // Dock 玻璃圆角会裁掉探出右上边缘的角标（最右槽位
            // 最明显）：Dock 内把角标向内、向下收进玻璃范围，
            // 完整露出；桌面角标位置不变。
            badgeCenterX = MIN(badgeCenterX,
                               CGRectGetWidth(self.bounds) -
                                   badgeWidth / 2.0 - 10.0);
            badgeCenterY = MAX(badgeCenterY, badgeHeight / 2.0 + 6.0);
        }
        self.updateBadgeLabel.frame = CGRectMake(
            badgeCenterX - badgeWidth / 2.0,
            badgeCenterY - badgeHeight / 2.0, badgeWidth, badgeHeight);
        self.updateBadgeLabel.layer.cornerRadius = badgeHeight / 2.0;
        [self bringSubviewToFront:self.updateBadgeLabel];
    }
    if (!self.blueDotView.hidden) {
        CGFloat dotSide = 7.0;
        CGFloat dotGap = 3.0;
        if (!self.showsLabel) {
            // Dock 无标题：蓝点放图标下方居中（Dock 高 84、
            // 图标 60，图标下有约 12pt，点不溢出 Dock）。
            CGFloat dotY = MIN(CGRectGetHeight(self.bounds) - dotSide - 1.0,
                               CGRectGetMaxY(iconFrame) + 2.0);
            self.blueDotView.frame = CGRectMake(
                CGRectGetMidX(iconFrame) - dotSide / 2.0, dotY,
                dotSide, dotSide);
        } else {
            // 有标题：蓝点紧贴标题首字左侧，点心与首行文字
            // 同高居中。不能按 textRect.origin.y 算：它给的
            // 是贴顶矩形，UILabel 实际把文字块在框内垂直
            // 居中绘制（单行字在两行高框里下沉半行），按
            // textRect 算点就浮在标题上方（真机反馈）。改按
            // 文字实高算居中后的首行基线，点心对齐字形
            // 视觉中心（基线 - capHeight/2），两套布局一致。
            CGRect nameFrame = self.nameLabel.frame;
            // 实际绘制尺寸（截断后）：长名单行截断时
            // sizeThatFits/textRect 给的是未截断宽与两行估算高，
            // 与 UILabel 真正画出的一行截断字对不上，蓝点就
            // 偏左偏高（LaunchShield 真机反馈）。改用带截断的
            // boundingRect 按标题框宽高算实际绘制宽高，短名/
            // 长名截断/两行名同一口径。
            CGSize (^drawnTextSize)(CGFloat, CGFloat) =
                ^CGSize(CGFloat width, CGFloat height) {
                NSString *text = self.nameLabel.text ?: @"";
                if (text.length == 0) return CGSizeZero;
                NSMutableParagraphStyle *style =
                    [[NSMutableParagraphStyle alloc] init];
                style.alignment = self.nameLabel.textAlignment;
                style.lineBreakMode = NSLineBreakByTruncatingTail;
                CGRect drawn = [text
                    boundingRectWithSize:CGSizeMake(MAX(1.0, width),
                                                    MAX(1.0, height))
                    options:NSStringDrawingUsesLineFragmentOrigin |
                            NSStringDrawingTruncatesLastVisibleLine
                    attributes:@{NSFontAttributeName: self.nameLabel.font,
                                 NSParagraphStyleAttributeName: style}
                    context:nil];
                return drawn.size;
            };
            CGFloat (^dotCenterYForFrame)(CGRect) =
                ^CGFloat(CGRect frame) {
                UIFont *font = self.nameLabel.font;
                CGSize fitted = drawnTextSize(CGRectGetWidth(frame),
                                              CGRectGetHeight(frame));
                // 文字实高不取整：ceil 会把居中后的首行基线
                // 估偏约半点，点心看着就与字形中心错开。
                CGFloat blockHeight = fitted.height > 0.0
                    ? MIN(fitted.height, CGRectGetHeight(frame))
                    : MIN(font.lineHeight, CGRectGetHeight(frame));
                CGFloat textTop = CGRectGetMinY(frame) +
                    MAX(0.0, (CGRectGetHeight(frame) - blockHeight) / 2.0);
                CGFloat centerY = textTop + font.ascender -
                    font.capHeight / 2.0;
                // 点心吸附到半点像素格，圆点边缘不发虚、
                // 与首行字形视觉中心严格同高。
                return round(centerY * 2.0) / 2.0;
            };
            CGFloat dotCenterY = dotCenterYForFrame(nameFrame);
            if (self.cardStyle) {
                // 左对齐卡片：蓝点占标题原左端，标题右移
                // 点宽+间距，点右缘紧贴字形左缘（左对齐
                // 字形左端即标题框左端，不再减 textRect
                // 内边距，截断时该值与实际绘制对不上）。
                self.blueDotView.frame = CGRectMake(
                    CGRectGetMinX(nameFrame),
                    dotCenterY - dotSide / 2.0, dotSide, dotSide);
                nameFrame.origin.x += dotSide + dotGap;
                nameFrame.size.width = MAX(30.0,
                    nameFrame.size.width - dotSide - dotGap);
                self.nameLabel.frame = nameFrame;
                // 标题右移收窄后按新框重算首行中心。
                dotCenterY = dotCenterYForFrame(nameFrame);
                self.blueDotView.frame = CGRectMake(
                    CGRectGetMinX(self.blueDotView.frame),
                    dotCenterY - dotSide / 2.0, dotSide, dotSide);
            } else {
                // 居中标题（极简图标桌面）：
                // 点+标题居中成组，组宽按截断后实际绘制宽
                // 定（长名截断不再按未截断宽算，整组不偏左）；
                // 标题框收窄到绘制宽+1 防二次截断少一字，
                // 字形左端落在点+间距之后只留 dotGap。
                CGFloat sideInset = 8.0;
                CGFloat maxTextWidth = MAX(20.0,
                    CGRectGetWidth(self.bounds) - dotSide - dotGap -
                        sideInset);
                CGSize fitted = drawnTextSize(maxTextWidth,
                                              CGRectGetHeight(nameFrame));
                CGFloat glyphWidth = MIN(ceil(fitted.width),
                                         maxTextWidth);
                CGFloat textWidth = MIN(glyphWidth + 1.0,
                                        maxTextWidth);
                CGFloat groupWidth = dotSide + dotGap + glyphWidth;
                CGFloat groupX =
                    (CGRectGetWidth(self.bounds) - groupWidth) / 2.0;
                nameFrame.size.width = textWidth;
                nameFrame.origin.x = groupX + dotSide + dotGap -
                    MAX(0.0, (textWidth - glyphWidth) / 2.0);
                self.nameLabel.frame = nameFrame;
                // 框宽收窄后行数可能变（长名折两行），按新框
                // 重算首行字形中心，点不浮在标题上方。
                dotCenterY = dotCenterYForFrame(nameFrame);
                CGFloat dotX = groupX;
                if (fitted.height >
                        self.nameLabel.font.lineHeight * 1.5) {
                    // 两行名：首行可能比最宽行窄，点贴首行
                    // 左端而非最宽行左端。用 TextKit 取首行
                    // 实际绘制宽（与 UILabel 同排版引擎），
                    // 首行居中偏移多少点就右移多少。
                    NSMutableParagraphStyle *style =
                        [[NSMutableParagraphStyle alloc] init];
                    style.alignment = NSTextAlignmentCenter;
                    style.lineBreakMode =
                        NSLineBreakByTruncatingTail;
                    NSTextStorage *storage = [[NSTextStorage alloc]
                        initWithString:self.nameLabel.text ?: @""
                        attributes:@{
                            NSFontAttributeName: self.nameLabel.font,
                            NSParagraphStyleAttributeName: style}];
                    NSLayoutManager *layoutManager =
                        [[NSLayoutManager alloc] init];
                    NSTextContainer *container =
                        [[NSTextContainer alloc]
                            initWithSize:CGSizeMake(
                                textWidth,
                                CGRectGetHeight(nameFrame))];
                    container.lineFragmentPadding = 0.0;
                    container.maximumNumberOfLines =
                        self.nameLabel.numberOfLines;
                    [layoutManager addTextContainer:container];
                    [storage addLayoutManager:layoutManager];
                    [layoutManager ensureLayoutForTextContainer:
                        container];
                    if (layoutManager.numberOfGlyphs > 0) {
                        CGRect firstLine = [layoutManager
                            lineFragmentUsedRectForGlyphAtIndex:0
                            effectiveRange:NULL];
                        CGFloat firstLineWidth =
                            MIN(ceil(CGRectGetWidth(firstLine)),
                                glyphWidth);
                        if (firstLineWidth > 0.0 &&
                            firstLineWidth < glyphWidth) {
                            dotX = groupX +
                                (glyphWidth - firstLineWidth) / 2.0;
                        }
                    }
                }
                self.blueDotView.frame = CGRectMake(
                    dotX, dotCenterY - dotSide / 2.0,
                    dotSide, dotSide);
            }
        }
        [self bringSubviewToFront:self.blueDotView];
    }
}

- (void)setPressedVisual:(BOOL)pressed {
    // 拖动源原图标已隐藏让克隆跟手：手指移动/松手回调不得
    // 把 alpha 恢复成 1，否则原位又冒出一个带减号的重复图标。
    self.alpha = self.hiddenForDrag ? 0.0 : (pressed ? 0.7 : 1.0);
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    self.longPressFired = NO;
    if (!self.editing) {
        [self setPressedVisual:YES];
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesMoved:touches withEvent:event];
    UITouch *touch = touches.anyObject;
    if (touch != nil && !CGRectContainsPoint(self.bounds, [touch locationInView:self])) {
        [self setPressedVisual:NO];
    }
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesEnded:touches withEvent:event];
    BOOL wasLongPress = self.longPressFired;
    self.longPressFired = NO;
    [self setPressedVisual:NO];
    if (wasLongPress) {
        return;
    }
    if (self.editing) {
        // 编辑模式点图标不打开应用（拖动换位 / 点减号隐藏 / 点空白退出）。
        return;
    }
    UITouch *touch = touches.anyObject;
    if (touch != nil && CGRectContainsPoint(self.bounds, [touch locationInView:self])) {
        if (self.onTap != nil) {
            self.onTap(self);
        }
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesCancelled:touches withEvent:event];
    self.longPressFired = NO;
    [self setPressedVisual:NO];
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state == UIGestureRecognizerStateBegan) {
        self.longPressFired = YES;
        [self setPressedVisual:NO];
        // 长按已成立就放宽移动上限：非编辑时 12pt 是防翻页误触的，
        // 成立后再拖动要能一路拖远（收菜单进编辑拖动），不能被
        // 移动上限把手势打失败。松手/取消后恢复（见下）。
        recognizer.allowableMovement = 1000.0;
    } else if (recognizer.state == UIGestureRecognizerStateEnded ||
               recognizer.state == UIGestureRecognizerStateCancelled ||
               recognizer.state == UIGestureRecognizerStateFailed) {
        recognizer.allowableMovement = self.editing ? 1000.0 : 12.0;
    }
    // 全程转发：Began 弹菜单，Changed 拖远了进编辑拖动，Ended 收尾。
    if (self.onLongPressGesture != nil) {
        self.onLongPressGesture(self, recognizer);
    }
}

@end

#pragma mark - 桌面分页滚动视图

/// 编辑模式手势分工：按住图标拖动归图标拖动，空白处左右滑归分页。
/// 非编辑模式一律分页优先。只拦 pan 的开始，不改 UIScrollView 内部 delegate。
@interface LCNPDesktopScrollView : UIScrollView
@property (nonatomic, copy) BOOL (^shouldBlockPanAtContentPoint)(CGPoint point);
@end

@implementation LCNPDesktopScrollView
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer == self.panGestureRecognizer &&
        self.shouldBlockPanAtContentPoint != nil) {
        // locationInView: 对 scrollView 返回含 contentOffset 的内容坐标。
        CGPoint point = [gestureRecognizer locationInView:self];
        if (self.shouldBlockPanAtContentPoint(point)) {
            return NO;
        }
    }
    return [super gestureRecognizerShouldBegin:gestureRecognizer];
}
@end

#pragma mark - 桌面视图控制器

@interface LCNPDesktopViewController : UIViewController
    <UIScrollViewDelegate, UITableViewDataSource, UITableViewDelegate,
     UITextFieldDelegate, UIGestureRecognizerDelegate,
     PHPickerViewControllerDelegate>
@property (nonatomic, strong) NSArray<LCNPAppModel *> *apps;
/// 内部重排入口：输入是现有 allApps（不含未显示隐藏应用），
/// 保留上一份 hiddenApps。扫描刷新必须走 fromScan:YES，
/// 以扫描名单为准整体替换隐藏名单（外部删/取消隐藏不留幽灵）。
- (void)applyApps:(NSArray<LCNPAppModel *> *)apps;
- (void)applyApps:(NSArray<LCNPAppModel *> *)apps fromScan:(BOOL)fromScan;
- (void)rebuildDock;
- (CGRect)iconFrameForApp:(LCNPAppModel *)app;
- (CGRect)dockFrameInWindow;
- (void)resetLaunchVisualsAnimated:(BOOL)animated;
- (void)clearLaunchVisualsImmediately;
- (void)prepareForForegroundReturn;
- (void)selectTab:(NSInteger)tab;
- (void)launchApp:(LCNPAppModel *)app fromRect:(CGRect)iconFrame;
/// directly=YES：切换卡/竖列点进，直接进不播打开动画
/// （保活恢复不做快照展开，冷启动不做克隆展开）。
- (void)launchApp:(LCNPAppModel *)app
         fromRect:(CGRect)iconFrame
         directly:(BOOL)directly;
/// 客体已可见但展开动画未完：等动画走完再淡出克隆交接，
/// 返回 YES 表示已接管交接，调用方不要立刻藏桌面硬切。
- (BOOL)deferLaunchRevealWithCompletion:(void (^)(void))completion;
- (void)refreshBlueDots;
- (void)maybePresentVersionNoticeIfNeeded;
@end

@interface LCNPDesktopViewController ()
@property (nonatomic, strong) UIView *wallpaperView;
@property (nonatomic, strong) CAGradientLayer *wallpaperGradient;
@property (nonatomic, strong) NSMutableArray<CAGradientLayer *> *blobLayers;
@property (nonatomic, strong) UIView *contentView;
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIPageControl *pageControl;
@property (nonatomic, strong) UIView *searchPillView;
/// 搜索胶囊下方应用数量（小房子图标+数量，双击解锁隐藏应用）。
@property (nonatomic, strong) UIView *appCountView;
@property (nonatomic, strong) UILabel *appCountLabel;
@property (nonatomic, strong) UIImageView *appCountIconView;
@property (nonatomic, strong) UIVisualEffectView *dockView;
@property (nonatomic, strong) UILabel *hintLabel;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) NSMutableArray<LCNPAppIconView *> *pageIconViews;
@property (nonatomic, strong) NSMutableArray<LCNPAppIconView *> *dockIconViews;
@property (nonatomic, strong) UIView *searchOverlayView;
@property (nonatomic, strong) UITextField *searchTextField;
@property (nonatomic, strong) UIButton *searchCancelButton;
@property (nonatomic, strong) UITableView *searchTableView;
@property (nonatomic, strong) NSArray<LCNPAppModel *> *searchResults;
/// 搜索缩略图缓存：NSCache 封顶，键含版本/build/安装时间，
/// 应用更新换图标后旧图自然失效（见 thumbnailForApp）。
@property (nonatomic, strong) NSCache<NSString *, UIImage *> *thumbnailCache;
@property (nonatomic, strong) UIView *launchCloneView;
@property (nonatomic, assign) BOOL launching;
@property (nonatomic, assign) BOOL versionNoticePresented;
@property (nonatomic, assign) NSUInteger launchToken;
@property (nonatomic, assign) NSTimeInterval launchAnimationStartTime;
@property (nonatomic, assign) BOOL launchRevealDeferred;
@property (nonatomic, assign) NSInteger currentPage;
@property (nonatomic, assign) BOOL didRestorePage;
@property (nonatomic, assign) CGSize lastLayoutSize;
@property (nonatomic, assign) BOOL needsRebuild;
@property (nonatomic, assign) NSUInteger iconLoadToken;
@property (nonatomic, strong) UIImageView *wallpaperImageView;
/// 深色模式壁纸压暗层（照 iOS 深色壁纸压暗，浅色全透）。
@property (nonatomic, strong) UIView *wallpaperDimView;
@property (nonatomic, strong) UINavigationController *settingsNavigationController;
@property (nonatomic, assign) NSInteger selectedTab;
@property (nonatomic, strong) LCNPSourcesViewController *sourcesViewController;
@property (nonatomic, strong) LCNPModulesViewController *modulesViewController;
@property (nonatomic, strong) LCNPFloatingBallSettingsViewController *floatingBallSettingsViewController;
@property (nonatomic, strong) LCNPSettingsViewController *settingsViewController;
@property (nonatomic, strong) LCNPAppUpdatesViewController *appUpdatesViewController;
@property (nonatomic, strong) UIView *longPressMenuOverlayView;
@property (nonatomic, assign) CGPoint longPressMenuStartPoint;
/// 长按手指还没松开：菜单行/暗层一律不接受这次触摸，
/// 拖动经过第一行「编辑主屏幕」也不能误判成点中它；
/// 进编辑只由拖动阈值代码触发。松手后才可点菜单。
@property (nonatomic, assign) BOOL longPressTouchActive;
/// 菜单转拖动进编辑时暂缓重建网格：重建换掉图标视图会
/// 把挂在旧视图上的长按手势取消，拖动就跟不上手。
@property (nonatomic, assign) BOOL deferEditRebuild;
/// 长按换图标：相册选图期间记住目标应用与代次，迟到回调不串应用。
@property (nonatomic, strong) LCNPAppModel *pendingCustomIconApp;
@property (nonatomic, assign) NSUInteger customIconPickGeneration;
/// 长按重命名弹窗输入框与提交动作：键盘「完成」与点「好」
/// 走同一提交，不按完成键改了名却没反应。
@property (nonatomic, weak) UITextField *pendingRenameTextField;
@property (nonatomic, copy) void (^pendingRenameCommit)(void);
#pragma mark 长按菜单 / 编辑桌面状态
@property (nonatomic, assign, getter=isEditingDesktop) BOOL editingDesktop;
@property (nonatomic, strong) UIView *dragCloneView;
@property (nonatomic, weak) LCNPAppIconView *dragSourceIconView;
@property (nonatomic, strong) LCNPAppModel *draggingApp;
@property (nonatomic, assign) CGPoint dragTouchOffset;
@property (nonatomic, assign) CGPoint dragStartPoint;
@property (nonatomic, assign) CGFloat dragMovedDistance;
@property (nonatomic, strong) NSArray<LCNPAppModel *> *dragOriginalGridApps;
@property (nonatomic, strong) NSArray<LCNPAppModel *> *dragOriginalDockApps;
@property (nonatomic, strong) NSArray<LCNPAppModel *> *dragPreviewGridApps;
@property (nonatomic, strong) NSArray<LCNPAppModel *> *dragPreviewDockApps;
@property (nonatomic, assign) NSTimeInterval lastEdgeFlipTime;
@property (nonatomic, strong) NSMutableArray<NSString *> *dockOrderNames;
/// 上次 applyApps 时的 Dock 开关状态：设置页切换后靠它判断
/// 要不要重算桌面名单（关 Dock 时四菜单回桌面、开时回 Dock），
/// 只重建网格用的是旧名单，四菜单会一直被藏着。
@property (nonatomic, strong) NSNumber *appliedDockEnabled;
/// applyModuleSettings 分流状态：上次已应用的「非通透度」设置
/// 签名与通透度值。只有通透度在变（滑杆拖动）时走轻量路径
/// + 合并重建，其余变化照旧整桌面重建。
@property (nonatomic, copy) NSString *appliedModuleSettingsSignature;
@property (nonatomic, assign) CGFloat appliedGlassTransparency;
@property (nonatomic, assign) BOOL hasAppliedModuleSettings;
@property (nonatomic, assign) NSUInteger moduleSettingsRebuildToken;
@property (nonatomic, strong) UIView *folderOverlayView;
@property (nonatomic, weak) UIView *folderOverlayContentView;
@property (nonatomic, weak) UIView *folderOverlayBackdropView;
@property (nonatomic, weak) LCNPAppIconView *folderOverlayIconView;
@property (nonatomic, weak) UITapGestureRecognizer *folderBlankTapGesture;
@property (nonatomic, weak) UITextField *folderTitleField;
@property (nonatomic, weak) UIPageControl *folderPageControl;
@property (nonatomic, assign) NSUInteger searchRestoreToken;
@property (nonatomic, strong) UIImage *cachedWallpaperImage;
@property (nonatomic, assign) NSUInteger cachedWallpaperDataLength;
@property (nonatomic, assign) NSUInteger cachedWallpaperDataHash;
/// 网格几何（rebuild 时记录，拖动换位/落点计算用）。
@property (nonatomic, assign) NSInteger gridColumns;
@property (nonatomic, assign) NSInteger gridRows;
@property (nonatomic, assign) CGFloat gridCellWidth;
@property (nonatomic, assign) CGFloat gridCellHeight;
/// 网格原点/格子实际尺寸（gridCell* 存步距，含间距；原生桌面原点 0、格=步距）。
@property (nonatomic, assign) CGFloat gridOriginX;
@property (nonatomic, assign) CGFloat gridOriginY;
@property (nonatomic, assign) CGFloat gridItemWidth;
@property (nonatomic, assign) CGFloat gridItemHeight;
/// 极简桌面实际图标边长（横屏按格高收小，拖动预览/候选中心同口径）。
@property (nonatomic, assign) CGFloat gridNativeIconSide;
@property (nonatomic, strong) NSArray<LCNPAppModel *> *allApps;
/// LC 隐藏应用：未解锁时桌面/Dock/搜索/文件夹/更新页都不露，
/// 严格隐藏（LCStrictHiding）时连占位/入口都不露；双击数量验证后显示在桌面。
@property (nonatomic, strong) NSArray<LCNPAppModel *> *hiddenApps;
/// 本次进程内双击验证后临时显示的隐藏应用（按 folderName 逐个记）。
/// 只藏/只解选中的那个：藏一个不连带其他已显示的隐藏应用一起消失，
/// 解锁一个后其余隐藏应用重新藏回，不再用全局开关一藏全藏、一露全露。
@property (nonatomic, strong) NSMutableSet<NSString *> *revealedHiddenNames;
@property (nonatomic, weak) LCNPAppIconView *folderCandidateView;
/// 拖到目标上出现的原生选中框（武装后加强），独立层不打断抖动。
@property (nonatomic, strong) UIView *folderCandidateHighlightView;
@property (nonatomic, assign) CGPoint folderCandidateCenter;
/// 候选判定半径（x/y 分开，按格步距算；原始槽位与让位后
/// 可见位置双锚点，见 folderCandidateAtPoint）。
@property (nonatomic, assign) CGPoint folderCandidateRadii;
@property (nonatomic, assign) BOOL folderArmed;
@property (nonatomic, assign) NSTimeInterval folderCandidateSince;
/// 进候选区时的拖动点：区内大幅移动（换位途中）重置停留，
/// 微抖不重置，避免慢慢拖动换位时误武装成文件夹。
@property (nonatomic, assign) CGPoint folderCandidateEntryPoint;
@property (nonatomic, assign) NSInteger folderCandidateToken;
/// 停留起算时间见 folderCandidateSince：进候选区起算，区内
/// 微抖不重置、大幅移动重置（换位途中不误武装）；拖出判定
/// 区取消候选。
@property (nonatomic, assign) CGPoint lastDragPoint;
@property (nonatomic, assign) BOOL sourcesPrefetchStarted;
/// 桌面安装中状态缓存：folderName -> 状态（已装那份），
/// 未对上已装的任务合成占位应用追加桌面尾部。
@property (nonatomic, strong) NSDictionary<NSString *, NSDictionary *>
    *installStatesByFolderName;
@property (nonatomic, strong) NSArray<LCNPAppModel *>
    *installingPlaceholderApps;
@property (nonatomic, strong) NSSet<NSString *>
    *installingSuppressedFolderNames;
@property (nonatomic, copy) NSString *installStateSignature;
@property (nonatomic, strong) NSTimer *installProgressTimer;
- (CGPoint)dragIconCenter;
- (void)clearFolderCandidate;
@property (nonatomic, strong) UITapGestureRecognizer *editBlankTapGesture;
- (void)selectTab:(NSInteger)tab;
- (void)reloadCustomWallpaper;
- (void)applyWallpaperOpacity;
- (void)updateWallpaperDimAnimated:(BOOL)animated;
- (void)refreshBlueDots;
- (void)computeBlueDots;
- (void)computeAvailableUpdateBadges;
- (void)openFolderForIconView:(LCNPAppIconView *)iconView;
- (void)applyModuleSettings;
/// 常驻玻璃视图（Dock/搜索胶囊/搜索层/搜索框）重套当前
/// 全局玻璃/通透度/圆角，设置变更即时跟随不重建整桌面。
- (void)reapplyResidentGlassStyle;
/// 文件夹打开面板内全部图标格（递归收集，成员格在深层）。
- (NSArray<LCNPAppIconView *> *)folderOverlayIconViews;
/// 代表变更/解散时把自定义排序里的旧代表名换成新代表名，
/// 文件夹不跳到桌面尾部（与 dockOrder 同步口径一致）。
- (void)replaceCustomOrderName:(NSString *)oldName
                      withName:(NSString *)newName;
/// 文件夹存档键解析：显示代表可能是临时代表（存档代表被
/// 隐藏时），文件夹名/解散/移出成员按存档键操作不落空。
- (NSString *)folderKeyForApp:(LCNPAppModel *)app;
/// 直接进/关动画冷启动防重入：launching 标记的超时清除
/// （客体可见回桌面时 clearLaunchVisuals 也会清）。
- (void)scheduleLaunchGuardTimeoutForToken:(NSUInteger)token;
/// 长按图标全程处理（菜单 / 拖进编辑）。
- (void)handleIconLongPress:(LCNPAppIconView *)iconView
                 recognizer:(UIGestureRecognizer *)recognizer;
/// 编辑模式拖动全程处理。
- (void)handleIconDrag:(LCNPAppIconView *)iconView
            recognizer:(UIGestureRecognizer *)recognizer;
- (void)handleMinusTapForIconView:(LCNPAppIconView *)iconView;
- (void)enterEditMode;
- (void)exitEditMode;
- (void)ensureDefaultMultitaskLaunchForApp:(LCNPAppModel *)app;
- (void)closeRunningApp:(LCNPAppModel *)app;
- (void)openDataFolderForApp:(LCNPAppModel *)app
                   container:(NSString *)containerFolder;
/// 长按重命名/换图标/恢复默认三项（桌面与文件夹成员菜单共用）。
- (void)addCustomizationActionsTo:(NSMutableArray<NSDictionary *> *)actions
                              app:(LCNPAppModel *)app
                      closeFolder:(BOOL)closeFolder;
- (void)renameApp:(LCNPAppModel *)app;
- (void)renameApp:(LCNPAppModel *)app attempt:(NSInteger)attempt;
- (void)changeIconForApp:(LCNPAppModel *)app;
- (void)refreshAfterCustomizationForApp:(LCNPAppModel *)app;
- (void)confirmDeleteApp:(LCNPAppModel *)app;
- (void)confirmDeleteFolder:(LCNPAppModel *)app;
- (void)showLongPressDeleteSheetForIconView:(LCNPAppIconView *)iconView;
- (BOOL)safeIsGuestRunningForApp:(LCNPAppModel *)app;
- (void)dismissLongPressMenuAnimated:(BOOL)animated;
- (void)dismissLongPressMenuAnimated:(BOOL)animated hideClone:(BOOL)hideClone;
- (void)showGlassMenuForIconView:(LCNPAppIconView *)iconView
                         actions:(NSArray<NSDictionary *> *)actions;
- (NSDictionary *)glassMenuActionWithTitle:(NSString *)title
                                    symbol:(NSString *)symbol
                               destructive:(BOOL)destructive
                                   handler:(void (^)(void))handler;
- (LCNPAppModel *)pluginAppStoreAppModel;
- (void)handleAppCountDoubleTap;
- (void)updateAppCountLabel;
- (void)unhideHiddenApp:(LCNPAppModel *)app;
- (NSArray<LCNPAppModel *> *)dockDisplayApps;
- (void)saveDockOrder;
- (void)closeFolderOverlayAnimated:(BOOL)animated;
- (NSString *)folderDisplayNameForApp:(LCNPAppModel *)app;
- (void)renameFolderForApp:(LCNPAppModel *)app;
- (void)ensureDockOrder;
- (NSArray<LCNPAppModel *> *)folderRepresentativesFromAllApps:
    (NSArray<LCNPAppModel *> *)all;
- (NSDictionary<NSString *, NSString *> *)folderNamesMap;
- (void)saveFolderNamesMap:(NSDictionary *)map;
- (void)setFolderDisplayName:(NSString *)name forKey:(NSString *)key;
- (void)moveFolderNameFromKey:(NSString *)fromKey toKey:(NSString *)toKey;
- (void)removeFolderNameForKey:(NSString *)key;
- (void)refreshFolderDisplayNameForApp:(LCNPAppModel *)app;
- (void)commitFolderTitleField:(UITextField *)field;
- (NSArray<LCNPAppModel *> *)displayAppsFromAllApps:
    (NSArray<LCNPAppModel *> *)all;
- (NSArray<LCNPAppModel *> *)folderMembersForApp:(LCNPAppModel *)app;
- (void)updateSearchPillAndPageDotsAnimated:(BOOL)animated;
- (void)updateDesktopScrollEnabled;
- (void)dissolveFolderForApp:(LCNPAppModel *)folder;
- (void)removeFolderMember:(LCNPAppModel *)member
                fromFolder:(LCNPAppModel *)folder;
- (void)deleteApp:(LCNPAppModel *)app;
- (void)deleteApp:(LCNPAppModel *)app keepData:(BOOL)keepData;
- (void)verifyGuestClosedThenDeleteApp:(LCNPAppModel *)app
                              attempts:(NSInteger)attempts
                              keepData:(BOOL)keepData;
- (void)performDeleteApp:(LCNPAppModel *)app keepData:(BOOL)keepData;
- (void)cleanupAfterDeletingApp:(LCNPAppModel *)app;
- (BOOL)isSafeAppURLForDeletion:(NSURL *)appURL;
- (BOOL)isSafeContainerFolderName:(id)folderName;
- (NSURL *)safeDataURLForContainerFolderName:(NSString *)folderName
                                        root:(NSURL *)root;
- (NSArray<LCNPAppIconView *> *)allDragIconViews;
- (NSInteger)indexOfApp:(LCNPAppModel *)app
                inArray:(NSArray<LCNPAppModel *> *)array;
- (CGRect)dockSlotFrameInDockForIndex:(NSInteger)index;
- (void)layoutDragPreviewAnimated;
- (void)layoutDragPreviewAnimatedWithGrid:(NSArray<LCNPAppModel *> *)grid
                                     dock:(NSArray<LCNPAppModel *> *)dock;
- (BOOL)dragPreviewChangedToGrid:(NSArray<LCNPAppModel *> *)grid
                            dock:(NSArray<LCNPAppModel *> *)dock;
- (NSInteger)dragTargetIndexAtPoint:(CGPoint)point;
- (CGRect)cellFrameInScrollForIndex:(NSInteger)index;
- (void)updateDragAtPoint:(CGPoint)point;
- (void)endDragAtPoint:(CGPoint)point cancelled:(BOOL)cancelled;
- (void)cancelDrag;
- (void)beginDragForIconView:(LCNPAppIconView *)iconView
                     atPoint:(CGPoint)point;
- (void)presentAppSettingsForApp:(LCNPAppModel *)app;
- (void)scheduleIconLoading;
- (NSString *)iconLoadKeyForApp:(LCNPAppModel *)app;
- (void)loadNextIconBatchWithToken:(NSUInteger)token
                             queue:(NSMutableArray<LCNPAppModel *> *)queue
                        viewsByKey:(NSDictionary<NSString *,
                                        NSArray<LCNPAppIconView *> *> *)viewsByKey;
- (void)refreshIconViewsForLoadedKeys:(NSSet<NSString *> *)loadedKeys
                           viewsByKey:(NSDictionary<NSString *,
                                        NSArray<LCNPAppIconView *> *> *)viewsByKey;
- (void)showMessage:(NSString *)message attempt:(NSInteger)attempt;
- (void)showMessage:(NSString *)message;
- (void)reverseLaunchAnimationToRect:(CGRect)iconFrame;
- (void)refreshDesktopInstallStates;
- (void)updateDesktopInstallStates;
- (NSDictionary *)installStateForApp:(LCNPAppModel *)app;
- (NSDictionary *)installStateForIconView:(LCNPAppIconView *)iconView;
- (void)applyInstallStateToIconView:(LCNPAppIconView *)iconView;
- (void)handleInstallStateTap:(NSDictionary *)state;

- (void)cancelInstallState:(NSDictionary *)state;
- (void)showInstallStateMenuForIconView:(LCNPAppIconView *)iconView;
@end

@implementation LCNPDesktopViewController

#pragma mark 文件夹命名

/// 文件夹自定义名：key=代表应用 folderName，value=用户命名。
/// 代表变更（移出/删除代表、合并）时随之迁移，解散/删空时清理。
- (NSDictionary<NSString *, NSString *> *)folderNamesMap {
    @try {
        id stored = [[LCNPEnv pluginDefaults] objectForKey:
            [LCNPDefaultsPrefix stringByAppendingString:@"folderNames"]];
        if (![stored isKindOfClass:[NSDictionary class]]) return @{};
        NSMutableDictionary *result = [NSMutableDictionary dictionary];
        for (id key in (NSDictionary *)stored) {
            id value = stored[key];
            if ([key isKindOfClass:[NSString class]] &&
                [value isKindOfClass:[NSString class]]) {
                NSString *name = [value stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (name.length > 0) result[key] = name;
            }
        }
        return result;
    } @catch (NSException *exception) { return @{}; }
}
- (void)saveFolderNamesMap:(NSDictionary *)map {
    @try {
        NSUserDefaults *d = [LCNPEnv pluginDefaults];
        [d setObject:map ?: @{} forKey:
            [LCNPDefaultsPrefix stringByAppendingString:@"folderNames"]];
        [d synchronize];
    } @catch (NSException *exception) {}
}
- (NSString *)folderDisplayNameForApp:(LCNPAppModel *)app {
    // 临时代表（存档代表被隐藏）按存档键查名，不丢自定义名。
    NSString *name = [self folderNamesMap][[self folderKeyForApp:app]];
    return name.length > 0 ? name : @"文件夹";
}
- (void)setFolderDisplayName:(NSString *)name
                      forKey:(NSString *)key {
    if (key.length == 0) return;
    NSMutableDictionary *map = [NSMutableDictionary
        dictionaryWithDictionary:[self folderNamesMap]];
    NSString *trimmed = [name stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length > 0) map[key] = trimmed;
    else [map removeObjectForKey:key];
    [self saveFolderNamesMap:map];
}
- (void)moveFolderNameFromKey:(NSString *)fromKey
                        toKey:(NSString *)toKey {
    if (fromKey.length == 0 || toKey.length == 0 ||
        [fromKey isEqualToString:toKey]) return;
    NSMutableDictionary *map = [NSMutableDictionary
        dictionaryWithDictionary:[self folderNamesMap]];
    NSString *name = map[fromKey];
    [map removeObjectForKey:fromKey];
    if (name.length > 0 && map[toKey] == nil) map[toKey] = name;
    [self saveFolderNamesMap:map];
}
- (void)removeFolderNameForKey:(NSString *)key {
    if (key.length == 0) return;
    [self setFolderDisplayName:nil forKey:key];
}
/// 同步桌面/Dock 上该文件夹格与打开中的面板标题（不重建整桌面）。
- (void)refreshFolderDisplayNameForApp:(LCNPAppModel *)app {
    NSString *name = [self folderDisplayNameForApp:app];
    for (LCNPAppIconView *view in self.pageIconViews) {
        if ([view.app.folderName isEqualToString:app.folderName] &&
            view.folderDisplayName != nil) {
            view.folderDisplayName = name;
            [view configureWithApp:view.app showsLabel:YES];
            [self applyInstallStateToIconView:view];
        }
    }
    for (LCNPAppIconView *view in self.dockIconViews) {
        if ([view.app.folderName isEqualToString:app.folderName] &&
            view.folderDisplayName != nil) {
            view.folderDisplayName = name;
            [view configureWithApp:view.app showsLabel:NO];
            [self applyInstallStateToIconView:view];
        }
    }
    if (self.folderTitleField != nil &&
        !self.folderTitleField.isFirstResponder) {
        self.folderTitleField.text = name;
    }
}
- (void)commitFolderTitleField:(UITextField *)field {
    LCNPAppModel *folder = self.folderOverlayIconView.app;
    if (folder == nil || field != self.folderTitleField) return;
    [self setFolderDisplayName:field.text
                        forKey:[self folderKeyForApp:folder]];
    field.text = [self folderDisplayNameForApp:folder];
    [self refreshFolderDisplayNameForApp:folder];
}
- (void)renameFolderForApp:(LCNPAppModel *)app {
    if (app == nil || self.presentedViewController != nil) return;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"重命名文件夹"
                         message:nil
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = [weakSelf folderDisplayNameForApp:app];
        field.placeholder = @"文件夹名称";
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        field.returnKeyType = UIReturnKeyDone;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [weakSelf setFolderDisplayName:alert.textFields.firstObject.text
                                forKey:[weakSelf folderKeyForApp:app]];
        [weakSelf refreshFolderDisplayNameForApp:app];
    }]];
    [self presentViewController:alert animated:YES completion:^{
        [alert.textFields.firstObject selectAll:nil];
    }];
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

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

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.apps = self.apps ?: @[];
    self.pageIconViews = [NSMutableArray array];
    self.dockIconViews = [NSMutableArray array];
    self.blobLayers = [NSMutableArray array];
    self.searchResults = @[];
    self.thumbnailCache = [[NSCache alloc] init];
    self.thumbnailCache.countLimit = 200;
    self.lastLayoutSize = CGSizeZero;
    self.needsRebuild = YES;

    [self setupWallpaper];
    [self setupContent];
    [self setupSearchOverlay];
    self.selectedTab = 0;
    // 应用设置里单独开「隐藏App」时，只把那个应用从临时显示名单摘掉。
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(handleAppRehideRequested:)
            name:@"LCNPAppRehideRequested" object:nil];
    // 下载/安装进度通知（引擎侧已节流）：只刷新对应格子的
    // 压暗/进度环，占位增减才重建，不整桌面重排。
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(refreshDesktopInstallStates)
            name:@"LCNPSourceBoxChanged" object:nil];

    UILongPressGestureRecognizer *blankLongPress =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                      action:@selector(handleBlankLongPress:)];
    blankLongPress.minimumPressDuration = 0.45;
    blankLongPress.allowableMovement = 24.0;
    blankLongPress.cancelsTouchesInView = YES;
    blankLongPress.delegate = self;
    [self.view addGestureRecognizer:blankLongPress];
    // 空白触摸实际落在分页滚动区上：同一处理再挂一份到滚动区，
    // 图标/控件触摸仍由 delegate 挡掉，不抢图标长按与翻页。
    UILongPressGestureRecognizer *scrollBlankLongPress =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self
            action:@selector(handleBlankLongPress:)];
    scrollBlankLongPress.minimumPressDuration = 0.45;
    scrollBlankLongPress.allowableMovement = 24.0;
    scrollBlankLongPress.cancelsTouchesInView = YES;
    scrollBlankLongPress.delegate = self;
    [self.scrollView addGestureRecognizer:scrollBlankLongPress];

    // 编辑模式点空白退出（delegate 只在编辑中且点到空白时才接收）。
    UITapGestureRecognizer *editBlankTap =
        [[UITapGestureRecognizer alloc] initWithTarget:self
                                                action:@selector(handleEditBlankTap)];
    editBlankTap.delegate = self;
    editBlankTap.cancelsTouchesInView = NO;
    editBlankTap.delaysTouchesBegan = NO;
    editBlankTap.delaysTouchesEnded = NO;
    self.editBlankTapGesture = editBlankTap;
    [self.view addGestureRecognizer:editBlankTap];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self maybePresentVersionNoticeIfNeeded];
    [self maybeAutoCheckPluginUpdate];
}

/// 默认打开在桌面：桌面上屏时自动检测插件更新，
/// 只在「检测更新」开关开启时才查（默认开），每进程一次；
/// 有新版且未跳过才弹窗，桌面正弹更新内容时等它关掉再弹。
- (void)maybeAutoCheckPluginUpdate {
    if (self.selectedTab != 0 || self.view.window == nil ||
        self.view.window.hidden) {
        return;
    }
    if (![LCNPSettingsViewController lcnp_autoCheckUpdateEnabled]) return;
    // 只创建设置控制器承接检测，不把设置页上屏。
    (void)[self pageViewControllerForTab:3];
    [self.settingsViewController
        lcnp_autoCheckPluginUpdateFromViewController:self];
}

- (void)maybePresentVersionNoticeIfNeeded {
    if (self.versionNoticePresented || self.presentedViewController != nil ||
        self.selectedTab != 0 || self.view.window == nil ||
        self.view.window.hidden) {
        return;
    }
    NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
    NSString *key = [LCNPDefaultsPrefix
        stringByAppendingString:@"versionNoticeSeenVersion"];
    if ([[defaults stringForKey:key] isEqualToString:LCNPVersion]) return;
    self.versionNoticePresented = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil || strongSelf.presentedViewController != nil ||
            strongSelf.selectedTab != 0 || strongSelf.launching ||
            strongSelf.view.window == nil ||
            strongSelf.view.window.hidden) {
            strongSelf.versionNoticePresented = NO;
            return;
        }
        // 只写本版相对上一版的新改，不重复上一版更新内容。
        NSString *updateText =
            @"更新内容：\n"
            @"• 设置焕新一套统管，原生诸项同源同数。\n"
            @"• 外观统一打理，深浅背景液态玻璃随心。\n"
            @"• 多任务管理添新，切换卡双式任选。\n"
            @"• 进应用过渡添淡入淡出，功能开关一行排布清爽。\n"
            @"• Dock 收起四菜单归桌面末席，竖列齿轮暂隐更清爽。\n"
            @"• 源页封面横幅登场，软件源更名曰源。\n";
        NSString *floatingText =
            @"按钮说明：\n"
            @"• 单击：展开竖列，点首页回桌面。\n"
            @"• 双击：应用切换卡。\n"
            @"• 长按：关闭全部应用。\n"
            @"• 竖列红叉/长按图标：关闭该应用。\n"
            @"• 拖动：四边吸附。";
        NSString *message = [updateText stringByAppendingString:floatingText];
        NSString *title = [NSString stringWithFormat:
            @"LC-iOSNative v%@", LCNPVersion];
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:title
                             message:message
                      preferredStyle:UIAlertControllerStyleAlert];
        // 标题蓝色、更新内容小标题红色+正文自适应深色、按钮说明（标题+正文）红色。
        // UIAlertController 无公开富文本接口，走 KVC 并兜底，
        // 失败时保留上面的纯文本标题/正文照常弹出。
        @try {
            // 排版：标题居中加粗；小标题放大一号；正文左对齐、
            // 悬挂缩进对齐圆点后的文字，行距/段距拉开呼吸感。
            NSMutableParagraphStyle *titleStyle =
                [[NSMutableParagraphStyle alloc] init];
            titleStyle.alignment = NSTextAlignmentCenter;
            titleStyle.lineSpacing = 2.0;
            NSMutableParagraphStyle *headingStyle =
                [[NSMutableParagraphStyle alloc] init];
            headingStyle.alignment = NSTextAlignmentLeft;
            headingStyle.paragraphSpacing = 6.0;
            headingStyle.paragraphSpacingBefore = 2.0;
            NSMutableParagraphStyle *bodyStyle =
                [[NSMutableParagraphStyle alloc] init];
            bodyStyle.alignment = NSTextAlignmentLeft;
            // 条目间靠段距留适当间距，不靠空行回车；
            // 条目内换行行距收紧，段距拉开以区分条目。
            bodyStyle.lineSpacing = 1.0;
            bodyStyle.paragraphSpacing = 3.0;
            bodyStyle.firstLineHeadIndent = 0.0;
            bodyStyle.headIndent = 13.0;
            UIFont *titleFont = [UIFont systemFontOfSize:18.0
                                                  weight:UIFontWeightSemibold];
            UIFont *headingFont = [UIFont systemFontOfSize:15.0
                                                    weight:UIFontWeightSemibold];
            UIFont *bodyFont = [UIFont systemFontOfSize:13.5
                                                 weight:UIFontWeightRegular];
            NSAttributedString *attributedTitle =
                [[NSAttributedString alloc] initWithString:title attributes:@{
                    NSFontAttributeName: titleFont,
                    NSForegroundColorAttributeName:
                        [UIColor systemBlueColor],
                    NSParagraphStyleAttributeName: titleStyle,
                    NSKernAttributeName: @0.2,
                }];
            NSMutableAttributedString *attributedMessage =
                [[NSMutableAttributedString alloc] init];
            [attributedMessage appendAttributedString:
                [[NSAttributedString alloc] initWithString:updateText
                    attributes:@{
                        NSFontAttributeName: bodyFont,
                        NSForegroundColorAttributeName:
                            [UIColor labelColor],
                        NSParagraphStyleAttributeName: bodyStyle,
                    }]];
            [attributedMessage appendAttributedString:
                [[NSAttributedString alloc] initWithString:floatingText
                    attributes:@{
                        NSFontAttributeName: bodyFont,
                        NSForegroundColorAttributeName:
                            [UIColor systemRedColor],
                        NSParagraphStyleAttributeName: bodyStyle,
                    }]];
            // 两段小标题加粗红色；更新内容正文自适应深色，按钮说明正文红色。
            NSDictionary *headingAttributes = @{
                NSFontAttributeName: headingFont,
                NSForegroundColorAttributeName: [UIColor systemRedColor],
                NSParagraphStyleAttributeName: headingStyle,
                NSKernAttributeName: @0.3,
            };
            [attributedMessage addAttributes:headingAttributes
                range:NSMakeRange(0, @"更新内容：".length)];
            [attributedMessage addAttributes:headingAttributes
                range:NSMakeRange(updateText.length,
                                  @"按钮说明：".length)];
            [alert setValue:attributedTitle forKey:@"attributedTitle"];
            [alert setValue:attributedMessage forKey:@"attributedMessage"];
        } @catch (NSException *exception) {
        }
        [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
            style:UIAlertActionStyleDefault
          handler:^(UIAlertAction *action) {
            [defaults setObject:LCNPVersion forKey:key];
            [defaults synchronize];
            strongSelf.versionNoticePresented = NO;
        }]];
        // 系统标题标签不跟随富文本段落的居中（有正文时靠左），
        // 呈现前后找到标题标签强制居中，正文左对齐不变。
        void (^centerAlertTitle)(void) = ^{
            @try {
                [alert.view layoutIfNeeded];
                LCNPCenterAlertTitleLabel(alert.view, title);
                LCNPStabilizeAlertBackground(alert.view);
            } @catch (NSException *exception) {
            }
        };
        centerAlertTitle();
        [strongSelf presentViewController:alert animated:YES
            completion:centerAlertTitle];
        dispatch_async(dispatch_get_main_queue(), centerAlertTitle);
    });
}

- (void)handleEditBlankTap {
    if (self.editingDesktop) {
        [self exitEditMode];
    }
}

- (void)setupWallpaper {
    self.wallpaperView = [[UIView alloc] initWithFrame:self.view.bounds];
    self.wallpaperView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.wallpaperView.clipsToBounds = YES;
    self.wallpaperView.userInteractionEnabled = NO;
    [self.view addSubview:self.wallpaperView];

    self.wallpaperGradient = [CAGradientLayer layer];
    self.wallpaperGradient.colors = LCNPDefaultWallpaperGradientColors();
    self.wallpaperGradient.locations = @[@0.0, @0.55, @1.0];
    self.wallpaperGradient.startPoint = CGPointMake(0.0, 0.0);
    self.wallpaperGradient.endPoint = CGPointMake(1.0, 1.0);
    [self.wallpaperView.layer addSublayer:self.wallpaperGradient];

    NSArray<UIColor *> *blobColors = @[
        [UIColor colorWithRed:0.45 green:0.35 blue:1.0 alpha:0.42],
        [UIColor colorWithRed:0.10 green:0.75 blue:0.85 alpha:0.36],
        [UIColor colorWithRed:0.95 green:0.40 blue:0.65 alpha:0.26],
    ];
    for (UIColor *color in blobColors) {
        CAGradientLayer *blob = [CAGradientLayer layer];
        blob.type = kCAGradientLayerRadial;
        blob.colors = @[(id)color.CGColor,
                        (id)[color colorWithAlphaComponent:0.0].CGColor];
        blob.locations = @[@0.0, @1.0];
        blob.startPoint = CGPointMake(0.5, 0.5);
        blob.endPoint = CGPointMake(1.0, 1.0);
        [self.wallpaperView.layer addSublayer:blob];
        [self.blobLayers addObject:blob];
    }
    self.wallpaperImageView = [[UIImageView alloc] initWithFrame:self.view.bounds];
    // 自定义图/动态 GIF/主题图统一等比填充裁切：铺满屏幕、居中裁掉
    // 超出部分，不拉伸、不留边；旋转与 iPad 改尺寸后 frame 跟 bounds
    // 走，contentMode 自动重新适配。
    self.wallpaperImageView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.wallpaperImageView.contentMode = UIViewContentModeScaleAspectFill;
    self.wallpaperImageView.layer.contentsGravity =
        kCAGravityResizeAspectFill;
    self.wallpaperImageView.clipsToBounds = YES;
    self.wallpaperImageView.userInteractionEnabled = NO;
    [self.wallpaperView addSubview:self.wallpaperImageView];
    // 深色压暗层盖在壁纸之上、桌面内容之下（contentView 后加）。
    self.wallpaperDimView = [[UIView alloc] initWithFrame:self.view.bounds];
    self.wallpaperDimView.backgroundColor = [UIColor blackColor];
    self.wallpaperDimView.alpha = 0.0;
    self.wallpaperDimView.userInteractionEnabled = NO;
    [self.view addSubview:self.wallpaperDimView];
    [self reloadCustomWallpaper];
    [self applyWallpaperOpacity];
    [self updateWallpaperDimAnimated:NO];
}

/// 桌面背景不透明度（20%–100%，默认 100%）：整个背景层统一生效，
/// 自定义图、主题、默认渐变都一样；图标与 Dock 不受影响。
- (void)applyWallpaperOpacity {
    if (self.wallpaperView == nil) return;
    self.wallpaperView.alpha = [LCNPSettings wallpaperOpacity];
}

/// 深色实际生效时壁纸压暗（主题/相册图/默认渐变统一口径），
/// 浅色恢复全透；图标文字仍白色，压暗后更清楚。
- (void)updateWallpaperDimAnimated:(BOOL)animated {
    if (self.wallpaperDimView == nil) return;
    CGFloat target = LCNPAppearanceIsDark(self.traitCollection)
        ? 0.32 : 0.0;
    if (animated && fabs(self.wallpaperDimView.alpha - target) > 0.01) {
        [UIView animateWithDuration:0.25 animations:^{
            self.wallpaperDimView.alpha = target;
        }];
    } else {
        self.wallpaperDimView.alpha = target;
    }
}

- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size
          withTransitionCoordinator:coordinator];
    __weak typeof(self) weakSelf = self;
    [coordinator animateAlongsideTransition:nil
        completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
        // 旋转/改窗口尺寸完成后按新宽高比重新适配背景：自定义图走
        // 缓存等比填充裁切，主题图按新尺寸重绘，不拉伸、不留边。
        [weakSelf reloadCustomWallpaper];
        [weakSelf applyWallpaperOpacity];
        [weakSelf.view setNeedsLayout];
    }];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    // 跟随系统时系统日夜间切换、或设置里强制切换，都会走到这里：
    // 壁纸压暗跟上；玻璃材质与系统动态色由 UIKit 自动适配。
    if (previous == nil ||
        previous.userInterfaceStyle !=
            self.traitCollection.userInterfaceStyle) {
        [self updateWallpaperDimAnimated:YES];
    }
}

/// 无相册图时铺已选风景主题图；未选主题回默认渐变+光斑。
- (void)applyWallpaperThemeOrDefault {
    NSArray<UIColor *> *themeColors =
        [LCNPSettings selectedWallpaperThemeColors];
    CGSize themeSize = self.wallpaperView.bounds.size;
    if (themeSize.width < 8 || themeSize.height < 8) {
        themeSize = [UIScreen mainScreen].bounds.size;
    }
    UIImage *themeImage =
        [LCNPSettings selectedWallpaperThemeImageWithSize:themeSize];
    if (themeColors.count > 0 && themeImage != nil) {
        NSMutableArray *cgColors = [NSMutableArray array];
        for (UIColor *color in themeColors) {
            [cgColors addObject:(id)color.CGColor];
        }
        self.wallpaperGradient.colors = cgColors;
        for (CAGradientLayer *blob in self.blobLayers) {
            blob.hidden = YES;
        }
        self.wallpaperImageView.image = themeImage;
        self.wallpaperImageView.frame = self.wallpaperView.bounds;
        self.wallpaperImageView.hidden = NO;
        [self.wallpaperView bringSubviewToFront:self.wallpaperImageView];
    } else {
        self.wallpaperGradient.colors =
            LCNPDefaultWallpaperGradientColors();
        for (CAGradientLayer *blob in self.blobLayers) {
            blob.hidden = NO;
        }
        [self.wallpaperImageView stopAnimating];
        self.wallpaperImageView.image = nil;
        self.wallpaperImageView.hidden = YES;
    }
}

- (void)reloadCustomWallpaper {
    @try {
        NSData *data = [LCNPSettings customWallpaperData];
        if (data.length == 0 || data.length > 16 * 1024 * 1024) {
            self.cachedWallpaperImage = nil;
            self.cachedWallpaperDataLength = 0;
            self.cachedWallpaperDataHash = 0;
            [self.wallpaperImageView stopAnimating];
            self.wallpaperImageView.image = nil;
            self.wallpaperImageView.hidden = YES;
            [self applyWallpaperThemeOrDefault];
            return;
        }
        NSUInteger hash = data.hash;
        if (self.cachedWallpaperImage != nil &&
            self.cachedWallpaperDataLength == data.length &&
            self.cachedWallpaperDataHash == hash) {
            self.wallpaperImageView.image = self.cachedWallpaperImage;
            self.wallpaperImageView.hidden = NO;
            self.wallpaperImageView.frame = self.wallpaperView.bounds;
            [self.wallpaperView bringSubviewToFront:self.wallpaperImageView];
            if (self.cachedWallpaperImage.images.count > 1) {
                [self.wallpaperImageView startAnimating];
            }
            return;
        }
        CGSize screenSize = [UIScreen mainScreen].bounds.size;
        CGFloat screenScale = [UIScreen mainScreen].scale;
        CGFloat targetLongest = MAX(screenSize.width, screenSize.height) * screenScale;
        targetLongest = MAX(1024.0, MIN(targetLongest, 2048.0));
        // 动态 GIF 解成动画图（帧数/长边在解码处封顶），静态图缩图。
        UIImage *image = [LCNPSettings wallpaperImageFromData:data
                                                  maxLongEdge:targetLongest];
        if (image == nil || image.size.width <= 0 || image.size.height <= 0) {
            [self.wallpaperImageView stopAnimating];
            self.wallpaperImageView.image = nil;
            self.wallpaperImageView.hidden = YES;
            [self applyWallpaperThemeOrDefault];
            return;
        }
        self.cachedWallpaperImage = image;
        self.cachedWallpaperDataLength = data.length;
        self.cachedWallpaperDataHash = hash;
        self.wallpaperImageView.image = image;
        self.wallpaperImageView.hidden = NO;
        self.wallpaperImageView.frame = self.wallpaperView.bounds;
        [self.wallpaperView bringSubviewToFront:self.wallpaperImageView];
        if (image.images.count > 1) {
            [self.wallpaperImageView startAnimating];
        } else {
            [self.wallpaperImageView stopAnimating];
        }
    } @catch (NSException *exception) {
        [self.wallpaperImageView stopAnimating];
        self.wallpaperImageView.hidden = YES;
    }
}

- (void)setupContent {
    self.contentView = [[UIView alloc] initWithFrame:self.view.bounds];
    self.contentView.backgroundColor = [UIColor clearColor];
    [self.view addSubview:self.contentView];

    self.hintLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.hintLabel.text = @"检测到三合一，建议先关它再测本插件";
    self.hintLabel.font = [UIFont systemFontOfSize:12.0];
    self.hintLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.88];
    self.hintLabel.textAlignment = NSTextAlignmentCenter;
    self.hintLabel.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    self.hintLabel.shadowOffset = CGSizeMake(0.0, 1.0);
    self.hintLabel.hidden = ![LCNPEnv isSanHeYiPresent];
    [self.contentView addSubview:self.hintLabel];

    self.scrollView = [[LCNPDesktopScrollView alloc] initWithFrame:CGRectZero];
    self.scrollView.pagingEnabled = YES;
    self.scrollView.showsHorizontalScrollIndicator = NO;
    self.scrollView.showsVerticalScrollIndicator = NO;
    self.scrollView.backgroundColor = [UIColor clearColor];
    self.scrollView.delegate = self;
    self.scrollView.alwaysBounceHorizontal = YES;
    self.scrollView.alwaysBounceVertical = NO;
    self.scrollView.directionalLockEnabled = NO;
    self.scrollView.contentInsetAdjustmentBehavior =
        UIScrollViewContentInsetAdjustmentNever;
    self.scrollView.contentInset = UIEdgeInsetsZero;
    self.scrollView.scrollIndicatorInsets = UIEdgeInsetsZero;
    self.scrollView.delaysContentTouches = NO;
    self.scrollView.canCancelContentTouches = YES;
    self.scrollView.panGestureRecognizer.cancelsTouchesInView = YES;
    __weak typeof(self) weakSelfForScroll = self;
    ((LCNPDesktopScrollView *)self.scrollView).shouldBlockPanAtContentPoint =
        ^BOOL(CGPoint point) {
        __strong typeof(weakSelfForScroll) strongSelf = weakSelfForScroll;
        if (strongSelf == nil) {
            return NO;
        }
        // 长按菜单开着时分页 pan 绝不能启动：pan 一识别就会取消
        // 图标的长按手势（canCancelContentTouches），长按后拖动
        // 还没到拖动阈值就被打断，表现为长按软件拖不动、只翻页。
        // 菜单收起后此判断自动放行，翻页恢复。
        if (strongSelf.longPressMenuOverlayView != nil) {
            return YES;
        }
        if (!strongSelf.editingDesktop ||
            strongSelf.dragCloneView != nil) {
            return NO;
        }
        for (LCNPAppIconView *iconView in strongSelf.pageIconViews) {
            if (CGRectContainsPoint(iconView.frame, point)) {
                return YES;
            }
        }
        return NO;
    };
    [self.contentView addSubview:self.scrollView];

    self.emptyLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.emptyLabel.text = @"没有找到应用，先在 LC 里导入应用";
    self.emptyLabel.font = [UIFont systemFontOfSize:16.0];
    self.emptyLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.92];
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    self.emptyLabel.shadowOffset = CGSizeMake(0.0, 1.0);
    self.emptyLabel.hidden = YES;
    [self.contentView addSubview:self.emptyLabel];

    self.pageControl = [[UIPageControl alloc] initWithFrame:CGRectZero];
    self.pageControl.currentPageIndicatorTintColor = [UIColor whiteColor];
    self.pageControl.pageIndicatorTintColor =
        [UIColor colorWithWhite:1.0 alpha:0.38];
    self.pageControl.hidesForSinglePage = YES;
    self.pageControl.userInteractionEnabled = NO;
    // 圆点与搜索同槽，平时藏起，翻页时搜索变圆点。
    self.pageControl.alpha = 0.0;
    [self.pageControl addTarget:self
                         action:@selector(handlePageControlChanged:)
               forControlEvents:UIControlEventValueChanged];
    [self.contentView addSubview:self.pageControl];

    self.searchPillView = [self makeSearchPillView];
    [self.contentView addSubview:self.searchPillView];

    // 应用数量在搜索胶囊下方：小房子图标 + 数量，双击解锁隐藏应用。
    self.appCountView = [[UIView alloc] initWithFrame:CGRectZero];
    self.appCountView.backgroundColor = [UIColor clearColor];
    self.appCountView.isAccessibilityElement = YES;
    self.appCountView.accessibilityTraits = UIAccessibilityTraitButton;
    self.appCountIconView = [[UIImageView alloc] initWithFrame:CGRectZero];
    UIImageSymbolConfiguration *configuration =
        [UIImageSymbolConfiguration configurationWithPointSize:13.0
                                                        weight:UIImageSymbolWeightMedium];
    self.appCountIconView.image =
        [UIImage systemImageNamed:@"house.fill"
                withConfiguration:configuration];

    self.appCountIconView.tintColor =
        [UIColor colorWithWhite:1.0 alpha:0.92];
    self.appCountIconView.contentMode = UIViewContentModeScaleAspectFit;
    self.appCountIconView.layer.shadowColor = [UIColor blackColor].CGColor;
    self.appCountIconView.layer.shadowOpacity = 0.35;
    self.appCountIconView.layer.shadowOffset = CGSizeMake(0, 1);
    self.appCountIconView.layer.shadowRadius = 2.0;
    [self.appCountView addSubview:self.appCountIconView];
    self.appCountLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.appCountLabel.font =
        [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
    self.appCountLabel.textColor =
        [UIColor colorWithWhite:1.0 alpha:0.92];
    self.appCountLabel.shadowColor =
        [UIColor colorWithWhite:0.0 alpha:0.45];
    self.appCountLabel.shadowOffset = CGSizeMake(0.0, 1.0);
    [self.appCountView addSubview:self.appCountLabel];
    UITapGestureRecognizer *countDoubleTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleAppCountDoubleTap)];
    countDoubleTap.numberOfTapsRequired = 2;
    [self.appCountView addGestureRecognizer:countDoubleTap];
    [self.contentView addSubview:self.appCountView];
    [self updateAppCountLabel];

    self.dockView = LCNPStyleGlass(LCNPCreateLiquidGlassView(LCNPStyleCorner(32.0)));
    [self.contentView addSubview:self.dockView];
}

- (UIView *)makeSearchPillView {
    UIVisualEffectView *pill = LCNPStyleGlass(LCNPCreateLiquidGlassView(LCNPStyleCorner(15.0)));
    pill.isAccessibilityElement = YES;
    pill.accessibilityLabel = @"搜索";
    pill.accessibilityTraits = UIAccessibilityTraitButton;

    UIImageView *iconView = [[UIImageView alloc] initWithFrame:CGRectZero];
    UIImageSymbolConfiguration *configuration =
        [UIImageSymbolConfiguration configurationWithPointSize:12.0
                                                        weight:UIImageSymbolWeightSemibold];
    iconView.image = [UIImage systemImageNamed:@"magnifyingglass"
                             withConfiguration:configuration];

    iconView.tintColor = [UIColor colorWithWhite:1.0 alpha:0.92];
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.tag = 1001;
    [pill.contentView addSubview:iconView];

    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.text = @"搜索";
    label.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    label.textColor = [UIColor colorWithWhite:1.0 alpha:0.92];
    label.tag = 1002;
    [pill.contentView addSubview:label];

    UITapGestureRecognizer *tap =
        [[UITapGestureRecognizer alloc] initWithTarget:self
                                                action:@selector(handleSearchPillTap)];
    [pill addGestureRecognizer:tap];
    return pill;
}

- (void)layoutSearchPillSubviews {
    UIView *pill = self.searchPillView;
    UIView *container = pill;
    if ([pill isKindOfClass:[UIVisualEffectView class]]) {
        container = ((UIVisualEffectView *)pill).contentView;
    }
    UIView *iconView = [container viewWithTag:1001];
    UIView *label = [container viewWithTag:1002];
    CGFloat height = CGRectGetHeight(pill.bounds);
    iconView.frame = CGRectMake(14.0, (height - 14.0) / 2.0, 14.0, 14.0);
    label.frame = CGRectMake(32.0, 0.0, CGRectGetWidth(pill.bounds) - 36.0, height);
}

- (LCNPSourcesViewController *)ensureSourcesViewController {
    if (self.sourcesViewController == nil) {
        self.sourcesViewController =
            [[LCNPSourcesViewController alloc] init];
        __weak typeof(self) weakSelf = self;
        self.sourcesViewController.onBackToDesktop = ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            [strongSelf selectTab:0];
            // 根页返回直接回桌面并清栈，不落到设置页。
            [strongSelf.settingsNavigationController
                popToRootViewControllerAnimated:NO];
        };
    }
    return self.sourcesViewController;
}

- (void)openSourcesPage {
    LCNPSourcesViewController *sources = [self ensureSourcesViewController];
    if (self.settingsNavigationController.topViewController != sources) {
        [self.settingsNavigationController pushViewController:sources
                                                     animated:YES];
    }
    [sources lcnp_refreshPage];
}

- (void)openModulesPage {
    if (self.modulesViewController == nil) {
        self.modulesViewController =
            [[LCNPModulesViewController alloc] init];
        __weak typeof(self) weakSelf = self;
        self.modulesViewController.onBackToDesktop = ^{
            [weakSelf selectTab:0];
        };
    }
    if (self.settingsNavigationController.topViewController !=
        self.modulesViewController) {
        [self.settingsNavigationController
            pushViewController:self.modulesViewController animated:YES];
    }
    [self.modulesViewController lcnp_refreshPage];
}

- (UIViewController *)pageViewControllerForTab:(NSInteger)tab {
    if (tab == 4) {
        if (self.appUpdatesViewController == nil) {
            LCNPAppUpdatesViewController *updates =
                [[LCNPAppUpdatesViewController alloc] init];
            self.appUpdatesViewController = updates;
            __weak typeof(self) weakSelf = self;
            updates.onBackToDesktop = ^{ [weakSelf selectTab:0]; };
            updates.onOpenApp = ^(LCNPAppModel *app) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil) return;
                [strongSelf selectTab:0];
                [strongSelf launchApp:app
                             fromRect:[strongSelf iconFrameForApp:app]];
            };
            updates.onRefreshSources =
                ^(void (^completion)(BOOL, NSString *)) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil) {
                    if (completion != nil) completion(NO, @"桌面未就绪");
                    return;
                }
                LCNPSourcesViewController *sources =
                    [strongSelf ensureSourcesViewController];
                (void)sources.view;
                [sources refreshAllSourcesWithCompletion:
                        ^(BOOL success, NSString *errorMessage) {
                    if (completion != nil) completion(success, errorMessage);
                }];
            };
            updates.onQuerySourceUpdateState =
                ^NSDictionary *(NSString *bundleID, NSString *version) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil) return nil;
                LCNPSourcesViewController *sources =
                    [strongSelf ensureSourcesViewController];
                (void)sources.view;
                return [sources updateDownloadStateForBundleID:bundleID
                                                       version:version];
            };
        }
        self.appUpdatesViewController.installedApps = self.allApps ?: @[];
        return self.appUpdatesViewController;
    }
    if (tab != 3) return nil;
    if (self.settingsNavigationController == nil) {
        LCNPSettingsViewController *settings =
            [[LCNPSettingsViewController alloc] init];
        self.settingsViewController = settings;
        __weak typeof(self) weakSelf = self;
        settings.onBackToDesktop = ^{ [weakSelf selectTab:0]; };
        settings.onOpenFloatingBall = ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            if (strongSelf.floatingBallSettingsViewController == nil) {
                strongSelf.floatingBallSettingsViewController =
                    [[LCNPFloatingBallSettingsViewController alloc] init];
            }
            if (strongSelf.settingsNavigationController.topViewController !=
                strongSelf.floatingBallSettingsViewController) {
                [strongSelf.settingsNavigationController
                    pushViewController:strongSelf.floatingBallSettingsViewController
                              animated:YES];
            }
            [strongSelf.floatingBallSettingsViewController lcnp_refreshPage];
        };
        UINavigationController *navigation = [[UINavigationController alloc]
            initWithRootViewController:settings];
        navigation.navigationBar.prefersLargeTitles = YES;
        self.settingsNavigationController = navigation;
    }
    return self.settingsNavigationController;
}

- (void)selectTab:(NSInteger)tab {
    @try {
        if (tab < 0 || tab > 4) return;
        if (tab == 1 || tab == 2) {
            // 源/模块桌面伪应用入口；设置入口隐藏保留。
            [self selectTab:3];
            if (tab == 1) [self openSourcesPage];
            else [self openModulesPage];
            return;
        }
        NSInteger previousTab = self.selectedTab;
        // 回桌面/切页必清进应用白雾克隆：launching 可能已被复位，
        // 只看 launching 会漏掉动画打断后残留的全屏玻璃。
        [self clearLaunchVisualsImmediately];
        if (tab != 0) {
            [self closeFolderOverlayAnimated:NO];
            [self dismissLongPressMenuAnimated:NO];
            [self exitEditMode];
            if (tab == 3) {
                [self pageViewControllerForTab:3];
                [self.settingsNavigationController
                    popToRootViewControllerAnimated:NO];
            }
        }
        BOOL desktopContentWasVisible = !self.contentView.hidden;
        self.selectedTab = tab;
        [self updateDesktopScrollEnabled];
        BOOL isDesktopPage = tab == 0;
        // 自定义背景只属于桌面应用列表；设置/源/模块/App 更新页
        // 盖在桌面上时整层隐藏，避免导航栏、回弹等透明区域透出壁纸。
        self.wallpaperView.hidden = !isDesktopPage;
        self.wallpaperDimView.hidden = !isDesktopPage;
        self.contentView.hidden = !isDesktopPage;
        if (!isDesktopPage) [self hideSearchOverlay];
        UIViewController *settingsPage = [self pageViewControllerForTab:3];
        UIViewController *updatesPage = [self pageViewControllerForTab:4];
        UIViewController *page = tab == 4 ? updatesPage : settingsPage;
        UIViewController *other = tab == 4 ? settingsPage : updatesPage;
        if (other.parentViewController == self) other.view.hidden = YES;
        if (!isDesktopPage) {
            if (page.parentViewController != self) {
                [self addChildViewController:page];
                [self.view addSubview:page.view];
                [page didMoveToParentViewController:self];
            }
            page.view.hidden = NO;
            page.view.backgroundColor =
                [UIColor systemGroupedBackgroundColor];
            page.view.alpha = 0.0;
            page.view.frame = self.view.bounds;
            if (tab == 4) {
                self.appUpdatesViewController.installedApps =
                    self.allApps ?: @[];
                [self.appUpdatesViewController lcnp_refreshPage];
            } else {
                [self.settingsViewController lcnp_refreshPage];
            }
            [self.view bringSubviewToFront:page.view];
            [self.view setNeedsLayout];
            [UIView animateWithDuration:0.22 animations:^{
                page.view.alpha = 1.0;
            }];
        } else {
            if (settingsPage.parentViewController == self) {
                settingsPage.view.hidden = YES;
            }
            if (updatesPage.parentViewController == self) {
                updatesPage.view.hidden = YES;
            }
            BOOL alreadyDesktop = previousTab == 0 &&
                desktopContentWasVisible &&
                self.pageIconViews.count > 0 &&
                !self.needsRebuild &&
                fabs(self.lastLayoutSize.width -
                     CGRectGetWidth(self.view.bounds)) <= 1.0 &&
                fabs(self.lastLayoutSize.height -
                     CGRectGetHeight(self.view.bounds)) <= 1.0 &&
                self.appliedDockEnabled != nil &&
                self.appliedDockEnabled.boolValue ==
                    [LCNPSettings dockEnabled];
            if (!alreadyDesktop) {
                [self reloadCustomWallpaper];
                // 从设置/商店回桌面当下按当前布局重建（设置里
                // 选布局时桌面被盖住，不能只靠那次重建）。
                // 客体底下本来就在桌面页且几何未变时跳过：
                // 首页返回动画前/后各重建一遍是掉帧主因之一，
                // 应用名单变化由 refreshApps 签名判定后补建。
                self.needsRebuild = NO;
                [self rebuildGridAndDock];
                [self.view setNeedsLayout];
                [self.view layoutIfNeeded];
            }
            [self updateDesktopScrollEnabled];
        }
        // 回桌面也算桌面打开：开关刚在设置里打开时，
        // 回桌面即触发自动检测（每进程只查一次，内部有标记）。
        if (tab == 0) [self maybeAutoCheckPluginUpdate];
    } @catch (NSException *exception) {
    }
}

- (void)reapplyResidentGlassStyle {
    // 常驻视图创建时套的玻璃/圆角不会自己跟随设置：Dock
    // （带边缘高光描边）、搜索胶囊、搜索层 backdrop（clear 底）、
    // 搜索框圆角逐个重套。图标格/文件夹预览随重建更新，
    // 不在这里处理。基准值与各视图创建处一致，不改规格。
    @try {
        LCNPReapplyGlassStyle(self.dockView, 32.0, 0.025, YES);
        if ([self.searchPillView isKindOfClass:
                [UIVisualEffectView class]]) {
            LCNPReapplyGlassStyle(
                (UIVisualEffectView *)self.searchPillView,
                15.0, 0.025, YES);
        }
        if ([self.searchOverlayView isKindOfClass:
                [UIVisualEffectView class]]) {
            LCNPReapplyGlassStyle(
                (UIVisualEffectView *)self.searchOverlayView,
                0.0, -1.0, NO);
        }
        if (self.searchTextField != nil) {
            CGFloat radius = LCNPStyleCorner(12.0);
            LCNPApplyLiquidGlassEdge(self.searchTextField, radius);
            // ApplyLiquidGlassEdge 命中已有高光层时只更新 frame，
            // 高光圆角在这里补齐，免得新旧圆角叠着露边。
            for (CALayer *layer in self.searchTextField.layer.sublayers) {
                if ([layer.name isEqualToString:
                        @"LCNPLiquidGlassHighlight"]) {
                    layer.cornerRadius = radius;
                    layer.frame = self.searchTextField.bounds;
                }
            }
        }
    } @catch (NSException *exception) {
    }
}

- (void)applyModuleSettings {
    // 分流：签名覆盖除通透度外的全部外观/布局开关。只有
    // 通透度在变（滑杆连续 ValueChanged 逐帧调用）时走轻量
    // 路径——常驻玻璃即时重套给预览，图标格整重建合并到
    // 停手约 0.12 秒后只跑一次，不逐帧重建/重载壁纸/刷蓝点。
    // 其余任何变化（布局/Dock/搜索/圆角/玻璃开关/壁纸等）
    // 照旧整桌面重建，行为与改前一致。调用侧（Settings 滑杆）
    // 无需改接口，松手再调一次也只是再合并一次重建。
    NSString *signature = nil;
    CGFloat transparency = LCNPStyleTransparency();
    @try {
        signature = [NSString stringWithFormat:
            @"%d|%@|%@|%@|%@|%d|%d|%ld|%ld|%d|%.3f",
            LCNPStyleGlassEnabled() ? 1 : 0,
            LCNPStyleStored(@"appearance.cornerStyle") ?: @"-",
            LCNPStyleStored(@"appearance.displaySize") ?: @"-",
            LCNPStyleStored(@"appearance.navBarColor") ?: @"-",
            LCNPStyleStored(@"appearance.animationSpeed") ?: @"-",
            [LCNPSettings dockEnabled] ? 1 : 0,
            [LCNPSettings searchEnabled] ? 1 : 0,
            (long)[LCNPSettings desktopLayoutMode],
            (long)[LCNPSettings desktopLayoutDensity],
            [LCNPSettings cardSmartTintEnabled] ? 1 : 0,
            [LCNPSettings wallpaperOpacity]];
    } @catch (NSException *exception) {
        signature = nil;
    }
    BOOL onlyTransparencyChanged =
        self.hasAppliedModuleSettings && signature != nil &&
        [signature isEqualToString:
            self.appliedModuleSettingsSignature] &&
        fabs(transparency - self.appliedGlassTransparency) > 0.001;
    self.appliedModuleSettingsSignature = signature;
    self.appliedGlassTransparency = transparency;
    self.hasAppliedModuleSettings = YES;

    // 轻量即时项两种路径都跑：常驻玻璃、导航栏颜色/动画
    // 速度、壁纸不透明度/压暗、Dock/搜索显隐。
    @try { [self reapplyResidentGlassStyle]; } @catch (NSException *e) {}
    @try {
        CGFloat factor = LCNPStyleAnimationSpeedFactor();
        for (UIWindow *window in
             [UIApplication sharedApplication].windows) {
            window.layer.speed = factor;
        }
        self.settingsNavigationController.navigationBar.tintColor =
            LCNPStyleNavBarColor();
    } @catch (NSException *e) {}
    @try { [self applyWallpaperOpacity]; } @catch (NSException *e) {}
    @try { [self updateWallpaperDimAnimated:YES]; } @catch (NSException *e) {}
    @try {
        self.dockView.hidden = ![LCNPSettings dockEnabled];
        self.searchPillView.hidden = ![LCNPSettings searchEnabled];
        if (![LCNPSettings searchEnabled]) {
            [self hideSearchOverlay];
        }
    } @catch (NSException *e) {}

    if (onlyTransparencyChanged) {
        // 合并重建：每帧只续期，停手后跑一次。token 作废
        // 旧排期；期间若有其他设置变化走整重建也会作废它。
        self.moduleSettingsRebuildToken += 1;
        NSUInteger token = self.moduleSettingsRebuildToken;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.12 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil ||
                strongSelf.moduleSettingsRebuildToken != token) {
                return;
            }
            @try {
                strongSelf.needsRebuild = NO;
                [strongSelf rebuildGridAndDock];
                [strongSelf updateSearchPillAndPageDotsAnimated:NO];
                [strongSelf.view setNeedsLayout];
                [strongSelf.view layoutIfNeeded];
            } @catch (NSException *exception) {
                strongSelf.needsRebuild = YES;
                [strongSelf.view setNeedsLayout];
            }
        });
        return;
    }
    self.moduleSettingsRebuildToken += 1;

    // 每步隔离：壁纸/蓝点异常不能挡住布局重建（此前整段一个 @try，
    // 前面抛错后面重建就不跑，表现为选布局桌面无效）。
    @try { [self reloadCustomWallpaper]; } @catch (NSException *e) {}
    @try { [self refreshBlueDots]; } @catch (NSException *e) {}
    // 布局切换/开关变化都要按新每页数量重建网格与分页圆点，立即上屏。
    // Dock 开关刚变时先重算桌面名单：关掉时 Dock 里四菜单
    // （源/模块/设置/App Store）回到桌面不隐藏，打开时
    // 再回 Dock；只重建网格沿用旧名单会把四菜单一直藏着。
    @try {
        self.needsRebuild = NO;
        BOOL dockEnabledNow = [LCNPSettings dockEnabled];
        if (self.allApps.count > 0 &&
            (self.appliedDockEnabled == nil ||
             self.appliedDockEnabled.boolValue != dockEnabledNow)) {
            [self applyApps:self.allApps];
        } else {
            [self rebuildGridAndDock];
        }
        [self updateSearchPillAndPageDotsAnimated:NO];
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
    } @catch (NSException *e) {
        self.needsRebuild = YES;
        [self.view setNeedsLayout];
    }
}

/// 切回 LC（前台恢复）时桌面复位：清掉进应用动画/长按菜单/拖动
/// 残留的变换与透明度，关掉残留菜单，强制按当前布局重建网格
/// 与 Dock 并立即上屏。切走期间窗口尺寸/安全区可能已变，
/// 不重建会出现图标错位重叠；图标走强缓存，重建不闪占位。
- (void)prepareForForegroundReturn {
    if (!self.isViewLoaded) return;
    @try {
        [self clearLaunchVisualsImmediately];
        [self dismissLongPressMenuAnimated:NO];
        [self closeFolderOverlayAnimated:NO];
        NSArray<UIView *> *views = @[
            self.view ?: [NSNull null],
            self.wallpaperView ?: [NSNull null],
            self.contentView ?: [NSNull null],
            self.scrollView ?: [NSNull null],
            self.dockView ?: [NSNull null],
            self.searchPillView ?: [NSNull null],
            self.pageControl ?: [NSNull null],
            self.appCountView ?: [NSNull null],
        ];
        for (id item in views) {
            if (![item isKindOfClass:[UIView class]]) continue;
            UIView *view = (UIView *)item;
            [view.layer removeAllAnimations];
            view.transform = CGAffineTransformIdentity;
        }
        self.contentView.alpha = 1.0;
        self.wallpaperView.alpha = [LCNPSettings wallpaperOpacity];
        self.scrollView.alpha = 1.0;
        self.dockView.alpha = 1.0;
        for (LCNPAppIconView *iconView in self.pageIconViews) {
            [iconView.layer removeAllAnimations];
            iconView.transform = CGAffineTransformIdentity;
            iconView.alpha = 1.0;
        }
        for (LCNPAppIconView *iconView in self.dockIconViews) {
            [iconView.layer removeAllAnimations];
            iconView.transform = CGAffineTransformIdentity;
            iconView.alpha = 1.0;
        }
        // 强制重建：先让布局按当前窗口尺寸重算，再重建网格/Dock。
        self.needsRebuild = NO;
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
        [self rebuildGridAndDock];
        [self.view layoutIfNeeded];
        // 上面摘掉了全部图标动画：若仍在编辑态，下一帧全量补挂抖动，
        // 否则编辑标志残留、长按空白又被挡，表现为所有软件不跳动。
        if (self.editingDesktop) {
            __weak typeof(self) weakSelf = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil || !strongSelf.editingDesktop) return;
                for (LCNPAppIconView *iconView in strongSelf.pageIconViews) {
                    iconView.editing = YES;
                }
                for (LCNPAppIconView *iconView in strongSelf.dockIconViews) {
                    iconView.editing = YES;
                }
            });
        }
    } @catch (NSException *exception) {
        self.needsRebuild = YES;
        [self.view setNeedsLayout];
    }
}

#pragma mark 布局

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect bounds = self.view.bounds;
    if (CGRectIsEmpty(bounds)) {
        return;
    }
    self.wallpaperView.frame = bounds;
    self.wallpaperDimView.frame = bounds;
    self.wallpaperGradient.frame = bounds;
    self.wallpaperImageView.frame = bounds;
    [self layoutBlobsInBounds:bounds];
    self.contentView.frame = bounds;
    self.searchOverlayView.frame = bounds;
    [self layoutSearchOverlay];

    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGFloat width = CGRectGetWidth(bounds);
    CGFloat height = CGRectGetHeight(bounds);

    CGFloat hintHeight = self.hintLabel.hidden ? 0.0 : 22.0;
    self.hintLabel.frame = CGRectMake(16.0, safe.top + 2.0, width - 32.0, hintHeight);

    // 无底部导航栏：设置页全高（导航栈自己处理安全区），
    // 桌面底部只剩搜索/圆点 + Dock。
    CGRect pageFrame = bounds;
    for (UIViewController *page in @[self.settingsNavigationController ?: [NSNull null], self.appUpdatesViewController ?: [NSNull null]]) {
        if ([page isKindOfClass:[UIViewController class]] &&
            page.parentViewController == self) {
            page.view.frame = pageFrame;
        }
    }

    // Dock 贴底部安全区上方；Dock 关掉时不占高度，搜索落到底部。
    BOOL dockEnabled = [LCNPSettings dockEnabled];
    self.dockView.hidden = !dockEnabled;
    CGFloat dockHeight = dockEnabled ? 84.0 : 0.0;
    CGFloat dockWidth = MIN(width - 24.0, 360.0);
    CGFloat dockY = height - safe.bottom - 8.0 - dockHeight;
    CGRect oldDockFrame = self.dockView.frame;
    self.dockView.frame = CGRectMake((width - dockWidth) / 2.0, dockY,
                                     dockWidth, dockHeight);
    if (!CGRectEqualToRect(oldDockFrame, self.dockView.frame)) {
        self.needsRebuild = YES;
    }

    BOOL searchEnabled = [LCNPSettings searchEnabled];
    CGFloat pillWidth = 76.0;
    CGFloat pillHeight = 30.0;
    // 数量行在胶囊下方、Dock 上方：小房子+数量居中成组，整行可双击。
    // 字号 14、图标 16，行高 22；上下各留 8pt 间距，避免误触胶囊或 Dock。
    CGFloat countHeight = 22.0;
    CGFloat countTopGap = 8.0;
    CGFloat countBottomGap = 8.0;
    CGFloat countY = dockY - countBottomGap - countHeight;
    CGFloat pillY = countY - countTopGap - pillHeight;
    self.searchPillView.frame = CGRectMake((width - pillWidth) / 2.0, pillY,
                                           pillWidth, pillHeight);
    [self layoutSearchPillSubviews];
    CGFloat countWidth = 140.0;
    self.appCountView.frame = CGRectMake((width - countWidth) / 2.0, countY,
                                         countWidth, countHeight);
    [self.appCountLabel sizeToFit];
    CGFloat countLabelWidth = CGRectGetWidth(self.appCountLabel.frame);
    CGFloat countIconSize = 16.0;
    CGFloat countGroupWidth = countIconSize + 5.0 + countLabelWidth;
    CGFloat countGroupX = (countWidth - countGroupWidth) / 2.0;
    self.appCountIconView.frame = CGRectMake(
        countGroupX, (countHeight - countIconSize) / 2.0,
        countIconSize, countIconSize);
    self.appCountLabel.frame = CGRectMake(
        countGroupX + countIconSize + 5.0, 0.0,
        countLabelWidth, countHeight);
    [self.contentView bringSubviewToFront:self.appCountView];
    CGFloat pageControlHeight = 18.0;
    CGFloat pageControlY = pillY + (pillHeight - pageControlHeight) / 2.0;
    CGFloat pageControlWidth = MIN(width - 32.0,
        MAX(64.0, self.pageControl.numberOfPages * 18.0 + 28.0));
    self.pageControl.frame = CGRectMake((width - pageControlWidth) / 2.0,
                                        pageControlY,
                                        pageControlWidth, pageControlHeight);
    [self.contentView bringSubviewToFront:self.pageControl];
    [self.contentView bringSubviewToFront:self.searchPillView];
    // Dock 永远在桌面网格之上接触摸，商店/设置长按拖动不被网格层挡。
    [self.contentView bringSubviewToFront:self.dockView];
    if (!searchEnabled) {
        self.searchPillView.hidden = YES;
        self.searchPillView.userInteractionEnabled = NO;
        self.pageControl.alpha =
            self.pageControl.numberOfPages > 1 ? 1.0 : 0.0;
        self.pageControl.userInteractionEnabled =
            self.pageControl.numberOfPages > 1;
    } else if (self.pageControl.alpha < 0.5) {
        self.searchPillView.hidden = NO;
        self.searchPillView.userInteractionEnabled = YES;
        self.pageControl.userInteractionEnabled = NO;
    } else {
        // 圆点态：搜索胶囊绝不接点按（同槽，点圆点不能误开搜索）。
        self.searchPillView.userInteractionEnabled = NO;
        self.pageControl.userInteractionEnabled = YES;
    }
    // 编辑态顶部不再放按钮：网格不下移，图标原地抖动，
    // 首行减号靠格内顶部留白完整露出。
    CGFloat scrollTop = safe.top + hintHeight + 10.0;
    CGFloat scrollHeight = MAX(120.0, pillY - 8.0 - scrollTop);
    CGRect oldScrollFrame = self.scrollView.frame;
    self.scrollView.frame = CGRectMake(0.0, scrollTop, width, scrollHeight);
    if (!CGRectEqualToRect(oldScrollFrame, self.scrollView.frame)) {
        self.needsRebuild = YES;
    }
    [self updateDesktopScrollEnabled];
    if (self.folderOverlayView != nil) {
        self.folderOverlayView.frame = bounds;
        // 旋转/改尺寸后展开锚点回到中心，免内容组错位。
        UIView *folderContent = self.folderOverlayContentView;
        if (folderContent != nil &&
            CGAffineTransformIsIdentity(folderContent.transform)) {
            folderContent.layer.anchorPoint = CGPointMake(0.5, 0.5);
            folderContent.frame = bounds;
        }
    }
    self.emptyLabel.frame = CGRectMake(32.0, scrollTop + scrollHeight / 2.0 - 30.0,
                                       width - 64.0, 60.0);

    if (self.longPressMenuOverlayView != nil) {
        self.longPressMenuOverlayView.frame = bounds;
    }
    BOOL sizeChanged = fabs(self.lastLayoutSize.width - width) > 1.0 ||
                       fabs(self.lastLayoutSize.height - height) > 1.0;
    self.lastLayoutSize = bounds.size;
    if ((sizeChanged || self.needsRebuild) &&
        self.dragCloneView == nil) {
        // 拖动中绝不重建：重建会换掉全部图标视图，拖动源/
        // 文件夹候选的弱引用随之失效，叠住判定当场断掉。
        // needsRebuild 保留，松手落位时 applyApps/重建会补上。
        self.needsRebuild = NO;
        [self rebuildGridAndDock];
    }
}

- (void)layoutBlobsInBounds:(CGRect)bounds {
    CGFloat width = CGRectGetWidth(bounds);
    CGFloat height = CGRectGetHeight(bounds);
    NSArray<NSValue *> *frames = @[
        [NSValue valueWithCGRect:CGRectMake(-width * 0.35, -height * 0.12,
                                            width * 1.05, width * 1.05)],
        [NSValue valueWithCGRect:CGRectMake(width * 0.35, height * 0.42,
                                            width * 1.10, width * 1.10)],
        [NSValue valueWithCGRect:CGRectMake(-width * 0.45, height * 0.68,
                                            width * 0.95, width * 0.95)],
    ];
    for (NSUInteger index = 0; index < self.blobLayers.count && index < frames.count; index++) {
        self.blobLayers[index].frame = [frames[index] CGRectValue];
    }
}

#pragma mark 网格与 Dock

/// 插件「设置」伪应用：同普通应用格可拖动/进 Dock/进文件夹/搜索，
/// 点开进插件设置；不可删除（减号不显示、长按无删除、删除入口全拦）。
- (LCNPAppModel *)pluginSettingsAppModel {
    static LCNPAppModel *model = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        model = [[LCNPAppModel alloc] init];
        model.folderName = @"__LCNPSettings__.app";
        model.displayName = @"设置";
        model.bundleId = @"com.lcnp.settings";
        model.versionString = LCNPVersion;
        model.isPluginSettings = YES;
        model.folderMemberNames = @[];
        // iOS 原生设置图标：浅灰底 + 金属齿轮（齿圈 + 三辐 + 中心毂，
        // 辐间镂空透底色，自绘不用系统图标文件）。
        CGSize size = CGSizeMake(180.0, 180.0);
        UIGraphicsImageRendererFormat *format =
            [UIGraphicsImageRendererFormat defaultFormat];
        format.scale = 1.0;
        format.opaque = YES;
        UIGraphicsImageRenderer *renderer =
            [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
        model.customIconImage = [renderer imageWithActions:
            ^(UIGraphicsImageRendererContext *context) {
            CGContextRef ctx = context.CGContext;
            CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
            CGPoint center = CGPointMake(size.width / 2.0, size.height / 2.0);
            // 浅灰底（上浅下深）。
            NSArray *bgColors = @[
                (id)[UIColor colorWithWhite:0.965 alpha:1.0].CGColor,
                (id)[UIColor colorWithWhite:0.815 alpha:1.0].CGColor];
            CGGradientRef bgGradient = CGGradientCreateWithColors(
                space, (__bridge CFArrayRef)bgColors, NULL);
            CGContextDrawLinearGradient(ctx, bgGradient,
                CGPointMake(0.0, 0.0), CGPointMake(0.0, size.height), 0);
            CGGradientRelease(bgGradient);
            // 深灰金属渐变（原生齿轮偏深：左上受光、右下压暗、中段反光）。
            NSArray *metalColors = @[
                (id)[UIColor colorWithWhite:0.66 alpha:1.0].CGColor,
                (id)[UIColor colorWithWhite:0.40 alpha:1.0].CGColor,
                (id)[UIColor colorWithWhite:0.55 alpha:1.0].CGColor,
                (id)[UIColor colorWithWhite:0.27 alpha:1.0].CGColor];
            CGFloat metalStops[] = {0.0, 0.42, 0.70, 1.0};
            CGGradientRef metalGradient = CGGradientCreateWithColors(
                space, (__bridge CFArrayRef)metalColors, metalStops);
            // 齿圈路径：12 齿梯形齿 + 内圆镂空（even-odd）。
            CGMutablePathRef gearPath = CGPathCreateMutable();
            const NSInteger teeth = 12;
            const CGFloat rootRadius = 62.0;
            const CGFloat tipRadius = 74.0;
            for (NSInteger i = 0; i < teeth; i++) {
                CGFloat mid = (CGFloat)i / (CGFloat)teeth * 2.0 * M_PI
                    - M_PI_2;
                CGFloat rootHalf = 0.175; // 齿根半角（弧度，齿身宽方）
                CGFloat tipHalf = 0.125;  // 齿顶半角（齿顶宽平）
                CGFloat step = 2.0 * M_PI / (CGFloat)teeth;
                CGPoint p1 = CGPointMake(
                    center.x + rootRadius * cos(mid - rootHalf),
                    center.y + rootRadius * sin(mid - rootHalf));
                CGPoint p2 = CGPointMake(
                    center.x + tipRadius * cos(mid - tipHalf),
                    center.y + tipRadius * sin(mid - tipHalf));
                CGPoint p3 = CGPointMake(
                    center.x + tipRadius * cos(mid + tipHalf),
                    center.y + tipRadius * sin(mid + tipHalf));
                CGPoint p4 = CGPointMake(
                    center.x + rootRadius * cos(mid + rootHalf),
                    center.y + rootRadius * sin(mid + rootHalf));
                if (i == 0) {
                    CGPathMoveToPoint(gearPath, NULL, p1.x, p1.y);
                } else {
                    CGPathAddArc(gearPath, NULL, center.x, center.y,
                        rootRadius, mid - step + rootHalf, mid - rootHalf,
                        NO);
                }
                CGPathAddLineToPoint(gearPath, NULL, p2.x, p2.y);
                CGPathAddArc(gearPath, NULL, center.x, center.y,
                    tipRadius, mid - tipHalf, mid + tipHalf, NO);
                CGPathAddLineToPoint(gearPath, NULL, p4.x, p4.y);
                (void)p3;
            }
            CGPathCloseSubpath(gearPath);
            const CGFloat innerRadius = 46.0;
            CGPathAddEllipseInRect(gearPath, NULL,
                CGRectMake(center.x - innerRadius, center.y - innerRadius,
                    innerRadius * 2.0, innerRadius * 2.0));
            // 齿轮投影（先以深灰填一遍带阴影，再盖渐变）。
            CGContextSaveGState(ctx);
            CGContextSetShadowWithColor(ctx, CGSizeMake(0.0, 3.0), 5.0,
                [UIColor colorWithWhite:0.0 alpha:0.28].CGColor);
            CGContextAddPath(ctx, gearPath);
            CGContextSetFillColorWithColor(ctx,
                [UIColor colorWithWhite:0.35 alpha:1.0].CGColor);
            CGContextEOFillPath(ctx);
            CGContextRestoreGState(ctx);
            CGContextSaveGState(ctx);
            CGContextAddPath(ctx, gearPath);
            CGContextEOClip(ctx);
            CGContextDrawLinearGradient(ctx, metalGradient,
                CGPointMake(center.x - tipRadius, center.y - tipRadius),
                CGPointMake(center.x + tipRadius, center.y + tipRadius), 0);
            CGContextRestoreGState(ctx);
            // 齿圈描边（深灰细线压出金属边）。
            CGContextAddPath(ctx, gearPath);
            CGContextSetStrokeColorWithColor(ctx,
                [UIColor colorWithWhite:0.16 alpha:0.65].CGColor);
            CGContextSetLineWidth(ctx, 1.8);
            CGContextStrokePath(ctx);
            CGPathRelease(gearPath);
            // 内圈上沿高光（金属倒角）。
            CGContextSetStrokeColorWithColor(ctx,
                [UIColor colorWithWhite:1.0 alpha:0.55].CGColor);
            CGContextSetLineWidth(ctx, 2.2);
            CGContextBeginPath(ctx);
            CGContextAddArc(ctx, center.x, center.y, innerRadius - 1.2,
                M_PI * 1.08, M_PI * 1.92, NO);
            CGContextStrokePath(ctx);
            // 三辐：上、左下、右下，圆头粗线，银灰底 + 高光芯。
            const CGFloat spokeAngles[] = {
                -M_PI_2, -M_PI_2 + 2.0 * M_PI / 3.0,
                -M_PI_2 + 4.0 * M_PI / 3.0};
            CGContextSetLineCap(ctx, kCGLineCapRound);
            for (NSInteger i = 0; i < 3; i++) {
                CGPoint end = CGPointMake(
                    center.x + (innerRadius + 4.0) * cos(spokeAngles[i]),
                    center.y + (innerRadius + 4.0) * sin(spokeAngles[i]));
                CGContextSetStrokeColorWithColor(ctx,
                    [UIColor colorWithWhite:0.42 alpha:1.0].CGColor);
                CGContextSetLineWidth(ctx, 24.0);
                CGContextBeginPath(ctx);
                CGContextMoveToPoint(ctx, center.x, center.y);
                CGContextAddLineToPoint(ctx, end.x, end.y);
                CGContextStrokePath(ctx);
                CGContextSetStrokeColorWithColor(ctx,
                    [UIColor colorWithWhite:1.0 alpha:0.30].CGColor);
                CGContextSetLineWidth(ctx, 7.0);
                CGContextBeginPath(ctx);
                CGContextMoveToPoint(ctx, center.x, center.y);
                CGContextAddLineToPoint(ctx, end.x, end.y);
                CGContextStrokePath(ctx);
            }
            // 中心毂：金属圆 + 描边 + 高光点。
            const CGFloat hubRadius = 17.5;
            CGRect hubRect = CGRectMake(center.x - hubRadius,
                center.y - hubRadius, hubRadius * 2.0, hubRadius * 2.0);
            CGContextSaveGState(ctx);
            CGContextAddEllipseInRect(ctx, hubRect);
            CGContextClip(ctx);
            CGContextDrawLinearGradient(ctx, metalGradient,
                CGPointMake(center.x - hubRadius, center.y - hubRadius),
                CGPointMake(center.x + hubRadius, center.y + hubRadius), 0);
            CGContextRestoreGState(ctx);
            CGContextAddEllipseInRect(ctx, hubRect);
            CGContextSetStrokeColorWithColor(ctx,
                [UIColor colorWithWhite:0.16 alpha:0.65].CGColor);
            CGContextSetLineWidth(ctx, 1.8);
            CGContextStrokePath(ctx);
            // 中心小孔透底色 + 上沿高光。
            const CGFloat holeRadius = 6.5;
            CGContextAddEllipseInRect(ctx, CGRectMake(
                center.x - holeRadius, center.y - holeRadius,
                holeRadius * 2.0, holeRadius * 2.0));
            CGContextSetFillColorWithColor(ctx,
                [UIColor colorWithWhite:0.88 alpha:1.0].CGColor);
            CGContextFillPath(ctx);
            CGContextSetStrokeColorWithColor(ctx,
                [UIColor colorWithWhite:0.20 alpha:0.55].CGColor);
            CGContextSetLineWidth(ctx, 1.4);
            CGContextAddEllipseInRect(ctx, CGRectMake(
                center.x - holeRadius, center.y - holeRadius,
                holeRadius * 2.0, holeRadius * 2.0));
            CGContextStrokePath(ctx);
            CGGradientRelease(metalGradient);
            CGColorSpaceRelease(space);
        }];
    });
    return model;
}

/// 插件「App Store」伪应用：原生商店图标样式——蓝渐变底，三根圆头棒
/// （左右斜棒 + 横棒）半透明交叠拼 A。点开进「App 更新」页；
/// 可拖/Dock/文件夹/搜索，不可删除。
- (LCNPAppModel *)pluginAppStoreAppModel {
    static LCNPAppModel *model = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        model = [[LCNPAppModel alloc] init];
        model.folderName = @"__LCNPAppStore__.app";
        model.displayName = @"App Store";
        model.bundleId = @"com.lcnp.appstore";
        model.versionString = LCNPVersion;
        model.isPluginAppStore = YES;
        model.folderMemberNames = @[];
        CGSize size = CGSizeMake(180.0, 180.0);
        UIGraphicsImageRendererFormat *format =
            [UIGraphicsImageRendererFormat defaultFormat];
        format.scale = 1.0;
        format.opaque = YES;
        UIGraphicsImageRenderer *renderer =
            [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
        model.customIconImage = [renderer imageWithActions:
            ^(UIGraphicsImageRendererContext *context) {
            CGContextRef ctx = context.CGContext;
            CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
            NSArray *colors = @[
                (id)[UIColor colorWithRed:0.13 green:0.62 blue:1.0
                                     alpha:1.0].CGColor,
                (id)[UIColor colorWithRed:0.02 green:0.35 blue:0.96
                                     alpha:1.0].CGColor];
            CGGradientRef gradient = CGGradientCreateWithColors(
                space, (__bridge CFArrayRef)colors, NULL);
            CGContextDrawLinearGradient(ctx, gradient,
                CGPointMake(0.0, 0.0),
                CGPointMake(size.width, size.height), 0);
            CGGradientRelease(gradient);
            CGColorSpaceRelease(space);
            // 三根圆头棒拼 A：左右斜棒在顶部交叠，横棒在下部横穿，
            // 每根半透明白，交叠处叠亮，跟原生商店图标一致。
            CGContextSetStrokeColorWithColor(ctx,
                [UIColor colorWithWhite:1.0 alpha:0.82].CGColor);
            CGContextSetLineWidth(ctx, 17.0);
            CGContextSetLineCap(ctx, kCGLineCapRound);
            // 左斜棒：左下到顶部偏右。
            CGContextBeginPath(ctx);
            CGContextMoveToPoint(ctx, 46.0, 130.0);
            CGContextAddLineToPoint(ctx, 96.0, 50.0);
            CGContextStrokePath(ctx);
            // 右斜棒：右下到顶部偏左。
            CGContextBeginPath(ctx);
            CGContextMoveToPoint(ctx, 134.0, 130.0);
            CGContextAddLineToPoint(ctx, 84.0, 50.0);
            CGContextStrokePath(ctx);
            // 横棒：两端略伸出斜棒。
            CGContextBeginPath(ctx);
            CGContextMoveToPoint(ctx, 54.0, 116.0);
            CGContextAddLineToPoint(ctx, 126.0, 116.0);
            CGContextStrokePath(ctx);
        }];
    });
    return model;
}

/// 插件「源」/「模块」伪应用图标：严格照设置页图上样式——
/// 源青色底白色书架（books.vertical.fill），模块紫色底白色拼图
/// （puzzlepiece.extension.fill），与设置行同符号同色。
- (UIImage *)pluginSymbolIconWithName:(NSString *)symbolName
                                color:(UIColor *)color {
    CGSize size = CGSizeMake(180.0, 180.0);
    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1.0;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *context) {
        [color setFill];
        UIRectFill(CGRectMake(0.0, 0.0, size.width, size.height));
        UIImageSymbolConfiguration *configuration =
            [UIImageSymbolConfiguration
                configurationWithPointSize:96.0
                                    weight:UIImageSymbolWeightSemibold];
        UIImage *symbol = [UIImage systemImageNamed:symbolName
                                  withConfiguration:configuration];
        symbol = [symbol imageWithTintColor:[UIColor whiteColor]
                              renderingMode:UIImageRenderingModeAlwaysOriginal];
        CGSize symbolSize = symbol.size;
        CGFloat maxSide = 118.0;
        CGFloat scale = MIN(maxSide / MAX(symbolSize.width, 1.0),
                            maxSide / MAX(symbolSize.height, 1.0));
        CGSize drawSize = CGSizeMake(symbolSize.width * scale,
                                     symbolSize.height * scale);
        [symbol drawInRect:CGRectMake((size.width - drawSize.width) / 2.0,
                                      (size.height - drawSize.height) / 2.0,
                                      drawSize.width, drawSize.height)];
    }];
}

/// 插件「源」伪应用：点开进源管理页；可拖/Dock/文件夹/搜索，
/// 不可删除。
- (LCNPAppModel *)pluginSourcesAppModel {
    static LCNPAppModel *model = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        model = [[LCNPAppModel alloc] init];
        model.folderName = @"__LCNPSources__.app";
        model.displayName = @"源";
        model.bundleId = @"com.lcnp.sources";
        model.versionString = LCNPVersion;
        model.isPluginSources = YES;
        model.folderMemberNames = @[];
        model.customIconImage = [self pluginSymbolIconWithName:
            @"books.vertical.fill" color:[UIColor systemTealColor]];
    });
    return model;
}

/// 插件「模块」伪应用：点开进模块管理页；可拖/Dock/文件夹/搜索，
/// 不可删除。
- (LCNPAppModel *)pluginModulesAppModel {
    static LCNPAppModel *model = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        model = [[LCNPAppModel alloc] init];
        model.folderName = @"__LCNPModules__.app";
        model.displayName = @"模块";
        model.bundleId = @"com.lcnp.modules";
        model.versionString = LCNPVersion;
        model.isPluginModules = YES;
        model.folderMemberNames = @[];
        model.customIconImage = [self pluginSymbolIconWithName:
            @"puzzlepiece.extension.fill" color:[UIColor systemPurpleColor]];
    });
    return model;
}

#pragma mark 隐藏应用（双击底部应用数量验证后显示在桌面）

- (void)updateAppCountLabel {
    NSInteger count = 0;
    for (LCNPAppModel *app in self.allApps ?: @[]) {
        if (!app.isPluginPseudoApp) count++;
    }
    self.appCountLabel.text =
        [NSString stringWithFormat:@"%ld 个应用", (long)count];
    self.appCountView.accessibilityLabel = self.appCountLabel.text;
    if (self.isViewLoaded && !CGRectIsEmpty(self.view.bounds)) {
        [self.view setNeedsLayout];
    }
}

- (NSString *)hiddenAppKey:(LCNPAppModel *)app {
    return app.folderName.length > 0 ? app.folderName
                                     : (app.bundleId ?: @"");
}

- (BOOL)isHiddenAppRevealed:(LCNPAppModel *)app {
    NSString *key = [self hiddenAppKey:app];
    return key.length > 0 && [self.revealedHiddenNames containsObject:key];
}

- (void)handleAppCountDoubleTap {
    BOOL allRevealed = self.hiddenApps.count > 0;
    for (LCNPAppModel *app in self.hiddenApps ?: @[]) {
        if (![self isHiddenAppRevealed:app]) allRevealed = NO;
    }
    if (self.hiddenApps.count == 0 || allRevealed || self.launching) {
        return;
    }
    [self exitEditMode];
    [self hideSearchOverlay];
    __weak typeof(self) weakSelf = self;
    [LCNPEnv authenticateHiddenAppsWithCompletion:^(BOOL success) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!success || strongSelf == nil) return;
        // 验证成功：临时显示隐藏应用供挑选要解锁的那个；
        // 长按「解锁隐藏应用」只解选中的，其余重新藏回。
        if (strongSelf.revealedHiddenNames == nil) {
            strongSelf.revealedHiddenNames = [NSMutableSet set];
        }
        for (LCNPAppModel *app in strongSelf.hiddenApps ?: @[]) {
            NSString *key = [strongSelf hiddenAppKey:app];
            if (key.length > 0) {
                [strongSelf.revealedHiddenNames addObject:key];
            }
        }
        // allApps 原不含隐藏应用，合并后重排。
        NSMutableArray<LCNPAppModel *> *all = [NSMutableArray
            arrayWithArray:strongSelf.allApps ?: @[]];
        for (LCNPAppModel *app in strongSelf.hiddenApps ?: @[]) {
            if (![all containsObject:app]) [all addObject:app];
        }
        [strongSelf applyApps:all];
    }];
}

- (void)handleAppRehideRequested:(NSNotification *)notification {
    // 只摘通知里那一个应用，其他已临时显示的隐藏应用不受影响。
    NSString *folderName = notification.userInfo[@"folderName"];
    if (folderName.length == 0 ||
        ![self.revealedHiddenNames containsObject:folderName]) {
        return;
    }
    [self.revealedHiddenNames removeObject:folderName];
    [self applyApps:self.allApps ?: @[]];
}

- (void)hideAppFromDesktop:(LCNPAppModel *)app {
    if (app == nil || app.isPluginPseudoApp) return;
    if (![LCNPEnv hideApp:app]) {
        [self showMessage:@"隐藏应用失败，请回 LC 原生界面重试"];
        return;
    }
    // 照 LC 原版「隐藏应用」：隐藏即锁定。只藏选中的这个：
    // 把它从临时显示名单摘掉即可，其他已显示的隐藏应用不受影响；
    // 双击应用数量验证后才再显示，再长按「解锁隐藏应用」取消隐藏。
    [self.revealedHiddenNames removeObject:[self hiddenAppKey:app]];
    [self exitEditMode];
    if (self.folderOverlayView != nil) {
        [self closeFolderOverlayAnimated:NO];
    }
    [self applyApps:self.allApps ?: @[]];
    [[LCNPDesktopManager sharedManager] refreshApps];
}

- (void)unhideHiddenApp:(LCNPAppModel *)app {
    if (app == nil) return;
    if (![LCNPEnv unhideApp:app]) {
        [self showMessage:@"取消隐藏失败，请回 LC 原生界面重试"];
        return;
    }
    NSMutableArray<LCNPAppModel *> *hidden =
        [NSMutableArray arrayWithArray:self.hiddenApps ?: @[]];
    [hidden removeObject:app];
    self.hiddenApps = hidden;
    // 只解锁选中的这个：它已是普通应用留在桌面；
    // 其余仍隐藏的应用重新藏回，不跟着一起露。
    [self.revealedHiddenNames removeAllObjects];
    [self applyApps:self.allApps ?: @[]];
    [[LCNPDesktopManager sharedManager] refreshApps];
}


#pragma mark 下载/安装中桌面效果

/// 桌面选 job 与商店同一规则（照 SourceBox
/// installStateForEntry 的 rank 口径，不在桌面另定一套）：
/// 安装中（待发送/等待确认/已派发）最优先，其次下载中与
/// 准备中同级，再排队，暂停靠后；同级多任务比目标版本，
/// 高版本胜，版本相同保留快照里先出现的那条（快照顺序与
/// 商店遍历 jobsSnapshot 一致）。旧口径下载中恒压准备中、
/// 同级先到先得，桌面进度会与商店行显示的任务不是同一条。
- (NSInteger)installStateRank:(NSDictionary *)state {
    NSString *kind = state[@"kind"] ?: @"";
    if ([kind isEqualToString:@"installing"]) return 0;
    if ([kind isEqualToString:@"downloading"] ||
        [kind isEqualToString:@"preparing"]) return 1;
    if ([kind isEqualToString:@"queued"]) return 2;
    if ([kind isEqualToString:@"paused"]) return 3;
    return 4;
}

- (BOOL)installState:(NSDictionary *)candidate
    shouldReplaceState:(NSDictionary *)existing {
    if (candidate == nil) return NO;
    if (existing == nil) return YES;
    NSInteger candidateRank = [self installStateRank:candidate];
    NSInteger existingRank = [self installStateRank:existing];
    if (candidateRank != existingRank) {
        return candidateRank < existingRank;
    }
    return LCNPCompareVersions(candidate[@"version"],
                               existing[@"version"]) ==
        NSOrderedDescending;
}

/// 把任务快照对到已装应用：带 targetFolderName 只认那份拷贝
/// （同包名多份不串格，文件夹对不上不拿别份顶替）；没带文件夹
/// 按包名认，唯一才认，多份再按名称在候选里唯一消歧。
/// 对不上的任务（新装未上桌面）合成占位应用。只遍历已装名单
/// 与个位数任务做查表，不扫目录、不等引擎队列。
- (void)updateDesktopInstallStates {
    NSArray<NSDictionary *> *states =
        [LCNPSourcesViewController desktopInstallStatesSnapshot] ?: @[];
    NSMutableArray<LCNPAppModel *> *realApps = [NSMutableArray array];
    for (LCNPAppModel *app in self.allApps ?: @[]) {
        if (!app.isPluginPseudoApp) [realApps addObject:app];
    }
    for (LCNPAppModel *app in self.hiddenApps ?: @[]) {
        if (![realApps containsObject:app]) [realApps addObject:app];
    }
    NSMutableDictionary<NSString *, LCNPAppModel *> *byFolder =
        [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *,
        NSMutableArray<LCNPAppModel *> *> *byBundle =
        [NSMutableDictionary dictionary];
    for (LCNPAppModel *app in realApps) {
        if (app.folderName.length > 0) byFolder[app.folderName] = app;
        // 改名包拷贝同时按原包名索引：任务 target 带原包名
        // （商店入队口径），只按现包名索引会认不到这份、
        // 进度落到占位格与原格并排。候选收集已去重，
        // 同一份不会因双键被算成多份。
        for (NSString *bundleKey in @[app.bundleId ?: @"",
                                      app.originalBundleId ?: @""]) {
            if (bundleKey.length == 0) continue;
            NSMutableArray<LCNPAppModel *> *copies =
                byBundle[bundleKey];
            if (copies == nil) {
                copies = [NSMutableArray array];
                byBundle[bundleKey] = copies;
            }
            if (![copies containsObject:app]) [copies addObject:app];
        }
    }
    NSMutableDictionary<NSString *, NSDictionary *> *matched =
        [NSMutableDictionary dictionary];
    NSMutableArray<LCNPAppModel *> *placeholders = [NSMutableArray array];
    NSMutableArray<NSString *> *signatureParts = [NSMutableArray array];
    for (NSDictionary *state in states) {
        LCNPAppModel *target = nil;
        NSString *folderName = state[@"folderName"] ?: @"";
        if (folderName.length > 0) {
            LCNPAppModel *folderCopy = byFolder[folderName];
            if (folderCopy != nil) {
                // 文件夹会被复用：包名对不上且名称也对不上时
                // 不是这份任务的应用，不认领防进度压到别格；
                // 签名改包名时名称对上仍认（原文件夹那份）。
                BOOL bundleMatches =
                    (folderCopy.bundleId.length > 0 &&
                     ([folderCopy.bundleId isEqualToString:
                          state[@"bundleId"] ?: @""] ||
                      [folderCopy.bundleId isEqualToString:
                          state[@"realBundleId"] ?: @""] ||
                      [folderCopy.bundleId isEqualToString:
                          state[@"sourceBundleId"] ?: @""])) ||
                    (folderCopy.originalBundleId.length > 0 &&
                     ([folderCopy.originalBundleId isEqualToString:
                          state[@"bundleId"] ?: @""] ||
                      [folderCopy.originalBundleId isEqualToString:
                          state[@"realBundleId"] ?: @""] ||
                      [folderCopy.originalBundleId isEqualToString:
                          state[@"sourceBundleId"] ?: @""]));
                NSString *stateName = [state[@"appName"] ?: @""
                    stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                BOOL nameMatches = stateName.length > 0 &&
                    [folderCopy.displayName
                        caseInsensitiveCompare:stateName] ==
                        NSOrderedSame;
                BOOL noIdentity = [state[@"bundleId"] length] == 0 &&
                    [state[@"realBundleId"] length] == 0 &&
                    [state[@"sourceBundleId"] length] == 0 &&
                    stateName.length == 0;
                if (bundleMatches || nameMatches || noIdentity) {
                    target = folderCopy;
                }
            }
        } else {
            NSMutableArray<LCNPAppModel *> *candidates =
                [NSMutableArray array];
            for (NSString *bundleID in @[state[@"bundleId"] ?: @"",
                                         state[@"realBundleId"] ?: @"",
                                         state[@"sourceBundleId"] ?: @""]) {
                for (LCNPAppModel *copy in byBundle[bundleID] ?: @[]) {
                    if (![candidates containsObject:copy]) {
                        [candidates addObject:copy];
                    }
                }
            }
            if (candidates.count == 1) {
                target = candidates.firstObject;
            } else if (candidates.count > 1) {
                NSString *name = [state[@"appName"] ?: @""
                    stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                NSMutableArray<LCNPAppModel *> *named =
                    [NSMutableArray array];
                for (LCNPAppModel *copy in candidates) {
                    if (name.length > 0 &&
                        [copy.displayName caseInsensitiveCompare:name] ==
                            NSOrderedSame) {
                        [named addObject:copy];
                    }
                }
                if (named.count == 1) target = named.firstObject;
            }
        }
        if (target != nil && target.folderName.length > 0) {
            NSDictionary *existing = matched[target.folderName];
            if ([self installState:state shouldReplaceState:existing]) {
                matched[target.folderName] = state;
            }
            [signatureParts addObject:
                [@"m:" stringByAppendingString:target.folderName]];
            continue;
        }
        if ([state[@"isUpdate"] boolValue]) {
            // 更新任务原格暂时扫不到（替换中旧文件夹已删/新
            // 文件夹未扫到）也不出占位格：占位与原格并排就是
            // 桌面两份。等扫描跟上原格/新格自然出现。
            [signatureParts addObject:[NSString stringWithFormat:
                @"u:%@|%@", folderName, state[@"bundleId"] ?: @""]];
            continue;
        }
        // 新装未上桌面：占位格（源图标压暗+进度环），装完任务
        // 消失、已装扫描把真应用带上桌面，占位随之撤掉。
        LCNPAppModel *placeholder = [[LCNPAppModel alloc] init];
        NSString *jobID = state[@"jobID"] ?: @"";
        placeholder.folderName = [NSString stringWithFormat:
            @"__LCNPInstalling__%@.app",
            jobID.length > 0 ? jobID : (state[@"appName"] ?: @"app")];
        placeholder.displayName = [state[@"appName"] length] > 0
            ? state[@"appName"] : @"应用";
        placeholder.bundleId = [state[@"bundleId"] length] > 0
            ? state[@"bundleId"]
            : ([state[@"realBundleId"] length] > 0
                   ? state[@"realBundleId"]
                   : (state[@"sourceBundleId"] ?: @""));
        placeholder.versionString = state[@"version"] ?: @"";
        placeholder.folderMemberNames = @[];
        if ([state[@"iconImage"] isKindOfClass:[UIImage class]]) {
            placeholder.customIconImage = state[@"iconImage"];
        }
        [placeholders addObject:placeholder];
        matched[placeholder.folderName] = state;
        [signatureParts addObject:[NSString stringWithFormat:@"p:%@|%@",
            placeholder.folderName,
            placeholder.customIconImage != nil ? @"icon" : @"noicon"]];
    }
    // 安装中临时副本不提前上桌面：宿主替换先把新包落到新
    // 文件夹、旧格还在压暗时，扫描会扫出正常图标的新格，
    // 与原格并排成两份。只藏派发基线外新出现的临时文件夹：
    // 基线是派发前同名/同包已装集合，基线内的都是正常应用
    // （抖多/果多/红果共用包名，旧口径同包名全藏把正常
    // 应用藏没了）。无基线（旧任务）不藏，宁可短暂两份。
    // 装完/失败任务消失，抑制集清空、签名变化触发重建恢复。
    NSMutableSet<NSString *> *suppressed = [NSMutableSet set];
    for (NSDictionary *state in states) {
        if (![state[@"kind"] isEqualToString:@"installing"]) continue;
        if (![state[@"isUpdate"] boolValue]) continue;
        NSArray *baseline = [state[@"baselineFolders"]
            isKindOfClass:[NSArray class]] ? state[@"baselineFolders"] : @[];
        if (baseline.count == 0) continue;
        NSSet<NSString *> *baselineSet = [NSSet setWithArray:baseline];
        for (LCNPAppModel *app in realApps) {
            if (app.folderName.length == 0 ||
                matched[app.folderName] != nil ||
                [baselineSet containsObject:app.folderName] ||
                [app.folderName isEqualToString:
                    state[@"folderName"] ?: @""]) {
                continue;
            }
            BOOL sameBundle =
                (app.bundleId.length > 0 &&
                 ([app.bundleId isEqualToString:state[@"bundleId"] ?: @""] ||
                  [app.bundleId isEqualToString:state[@"realBundleId"] ?: @""] ||
                  [app.bundleId isEqualToString:state[@"sourceBundleId"] ?: @""])) ||
                (app.originalBundleId.length > 0 &&
                 ([app.originalBundleId isEqualToString:state[@"bundleId"] ?: @""] ||
                  [app.originalBundleId isEqualToString:state[@"realBundleId"] ?: @""] ||
                  [app.originalBundleId isEqualToString:state[@"sourceBundleId"] ?: @""]));
            BOOL sameNameVersion =
                [app.displayName caseInsensitiveCompare:
                    state[@"appName"] ?: @""] == NSOrderedSame &&
                [app.versionString isEqualToString:
                    state[@"version"] ?: @""];
            if (sameBundle || sameNameVersion) {
                [suppressed addObject:app.folderName];
            }
        }
    }
    for (NSString *name in suppressed) {
        [signatureParts addObject:[@"s:" stringByAppendingString:name]];
    }
    self.installingSuppressedFolderNames = [suppressed copy];
    [signatureParts sortUsingSelector:@selector(compare:)];
    self.installStatesByFolderName = [matched copy];
    self.installingPlaceholderApps = [placeholders copy];
    self.installStateSignature =
        [signatureParts componentsJoinedByString:@","];
}

- (NSDictionary *)installStateForApp:(LCNPAppModel *)app {
    if (app == nil || app.folderName.length == 0) return nil;
    return self.installStatesByFolderName[app.folderName];
}

/// 格子状态：普通应用认自己；文件夹认成员里按商店同一
/// 选 job 规则胜出的那条（成员在下载，文件夹图标同样压暗
/// 带环，打开面板成员格各自显示）。
- (NSDictionary *)installStateForIconView:(LCNPAppIconView *)iconView {
    NSDictionary *own = [self installStateForApp:iconView.app];
    if (iconView.folderDisplayName == nil) return own;
    NSDictionary *best = own;
    for (LCNPAppModel *member in iconView.folderMembers ?: @[]) {
        NSDictionary *state = [self installStateForApp:member];
        if ([self installState:state shouldReplaceState:best]) {
            best = state;
        }
    }
    return best;
}

- (void)applyInstallStateToIconView:(LCNPAppIconView *)iconView {
    iconView.installState = [self installStateForIconView:iconView];
}

/// 进度通知刷新：占位/匹配集合没变只原地更新各格进度环，
/// 变了（新任务、装完、占位图标到了）才走 applyApps 重建。
- (void)refreshDesktopInstallStates {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self refreshDesktopInstallStates];
        });
        return;
    }
    if (!self.isViewLoaded) return;
    NSString *oldSignature = self.installStateSignature;
    [self updateDesktopInstallStates];
    // 安装估算百分比要走字：有安装中任务且桌面可见时 1 秒
    // 本地刷新（只读快照查表），装完/离页停表。
    BOOL hasInstalling = NO;
    for (NSDictionary *state in
         self.installStatesByFolderName.allValues ?: @[]) {
        if ([state[@"kind"] isEqualToString:@"installing"]) {
            hasInstalling = YES;
            break;
        }
    }
    if (hasInstalling && self.view.window != nil) {
        if (self.installProgressTimer == nil) {
            __weak typeof(self) weakSelf = self;
            self.installProgressTimer = [NSTimer
                scheduledTimerWithTimeInterval:1.0 repeats:YES
                                         block:^(NSTimer *timer) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil ||
                    strongSelf.view.window == nil) {
                    [timer invalidate];
                    strongSelf.installProgressTimer = nil;
                    return;
                }
                [strongSelf refreshDesktopInstallStates];
            }];
        }
    } else if (self.installProgressTimer != nil) {
        [self.installProgressTimer invalidate];
        self.installProgressTimer = nil;
    }
    if (![oldSignature isEqualToString:self.installStateSignature]) {
        [self applyApps:self.allApps ?: @[]];
        return;
    }
    NSMutableArray<LCNPAppIconView *> *views =
        [NSMutableArray arrayWithArray:self.pageIconViews ?: @[]];
    [views addObjectsFromArray:self.dockIconViews ?: @[]];
    if (self.folderOverlayView != nil) {
        NSMutableArray<UIView *> *stack = [NSMutableArray
            arrayWithArray:self.folderOverlayView.subviews];
        while (stack.count > 0) {
            UIView *subview = stack.lastObject;
            [stack removeLastObject];
            if ([subview isKindOfClass:[LCNPAppIconView class]]) {
                [views addObject:(LCNPAppIconView *)subview];
            }
            [stack addObjectsFromArray:subview.subviews];
        }
    }
    for (LCNPAppIconView *view in views) {
        [self applyInstallStateToIconView:view];
    }
}

- (void)applyApps:(NSArray<LCNPAppModel *> *)apps {
    [self applyApps:apps fromScan:NO];
}

- (void)applyApps:(NSArray<LCNPAppModel *> *)apps fromScan:(BOOL)fromScan {
    // 隐藏应用照 LC 原生：未解锁时桌面/Dock/搜索/文件夹/更新页都不露，
    // 严格隐藏（LCStrictHiding）时连占位/入口都不露（本桌面无占位入口，
    // 未解锁一律不露）；双击数量验证后并入桌面显示。
    // 扫描/内部重排必须分开：扫描输入是已装全名单（含隐藏），
    // 以它为准整体替换 hiddenApps——外部删除/取消隐藏最后一个
    // 隐藏应用后不留幽灵、不重复上桌面；内部重排输入是
    // allApps（不含未显示隐藏应用），保留上一份 hiddenApps。
    // 空扫描不算权威（扫描失败也回空数组）：保留旧隐藏名单、
    // 不修剪文件夹，免得一次失败冲掉布局。
    BOOL scanAuthoritative = fromScan && apps.count > 0;
    // 内部重排的输入可能只含部分隐藏应用（已临时显示的），
    // 修剪文件夹时把上一份隐藏名单也算已安装，防瞬态误剪
    // 未显示隐藏成员；扫描权威时只认扫描名单，外部删除
    // 当轮就修剪。
    NSMutableSet<NSString *> *previousHiddenNames = [NSMutableSet set];
    if (!scanAuthoritative) {
        for (LCNPAppModel *candidate in self.hiddenApps ?: @[]) {
            if (candidate.folderName.length > 0) {
                [previousHiddenNames addObject:candidate.folderName];
            }
        }
    }
    NSMutableArray<LCNPAppModel *> *visibleApps = [NSMutableArray array];
    NSMutableArray<LCNPAppModel *> *hiddenApps = [NSMutableArray array];
    NSMutableSet<NSString *> *visibleNames = [NSMutableSet set];
    NSMutableSet<NSString *> *hiddenInputNames = [NSMutableSet set];
    BOOL inputHasHidden = NO;
    for (LCNPAppModel *candidate in apps ?: @[]) {
        if (candidate.isPluginPseudoApp) continue;
        NSString *name = candidate.folderName ?: @"";
        if (candidate.isHidden) {
            inputHasHidden = YES;
            if (name.length > 0 &&
                [hiddenInputNames containsObject:name]) continue;
            if (name.length > 0) [hiddenInputNames addObject:name];
            [hiddenApps addObject:candidate];
            if ([self isHiddenAppRevealed:candidate] &&
                (name.length == 0 ||
                 ![visibleNames containsObject:name])) {
                if (name.length > 0) [visibleNames addObject:name];
                [visibleApps addObject:candidate];
            }
        } else {
            // 按 folderName 判重（不按对象身份）：扫描新模型与
            // 旧隐藏模型同名时只留一份，防重复图标。
            if (name.length > 0 &&
                [visibleNames containsObject:name]) continue;
            if (name.length > 0) [visibleNames addObject:name];
            [visibleApps addObject:candidate];
        }
    }
    if (!scanAuthoritative && !inputHasHidden &&
        self.hiddenApps.count > 0) {
        // 内部重排：保留上一份隐藏应用；但同名应用已以可见
        // 模型并入时（外部取消隐藏后旧模型 isHidden 仍为 YES）
        // 不再保留/再加一份，避免幽灵与重复。
        for (LCNPAppModel *candidate in self.hiddenApps) {
            NSString *name = candidate.folderName ?: @"";
            if (!candidate.isHidden ||
                (name.length > 0 &&
                 [visibleNames containsObject:name]) ||
                (name.length > 0 &&
                 [hiddenInputNames containsObject:name])) {
                continue;
            }
            if (name.length > 0) [hiddenInputNames addObject:name];
            [hiddenApps addObject:candidate];
            if ([self isHiddenAppRevealed:candidate]) {
                if (name.length > 0) [visibleNames addObject:name];
                [visibleApps addObject:candidate];
            }
        }
    }
    self.hiddenApps = hiddenApps;
    // 临时显示名单只留仍隐藏的应用（已解锁/已删的清掉）。
    if (self.revealedHiddenNames.count > 0) {
        NSMutableSet<NSString *> *stillHidden = [NSMutableSet set];
        for (LCNPAppModel *candidate in hiddenApps) {
            NSString *key = [self hiddenAppKey:candidate];
            if (key.length > 0) [stillHidden addObject:key];
        }
        [self.revealedHiddenNames intersectSet:stillHidden];
    }
    // 隐藏只做显示层过滤，不再落盘删 dockOrder/folderMap：
    // 未显示隐藏应用不在 allApps 里，Dock 格/文件夹成员/
    // 搜索/更新页都解析不到它（不泄漏）；解锁或临时显示后
    // 原 Dock 槽位与文件夹归属原样恢复。文件夹存档代表被
    // 隐藏时由第一个可见成员临时代表（见
    // folderRepresentativesFromAllApps），排序槽位靠下面的
    // 别名映射占住，存档记录不改写。
    //
    // 文件夹映射修剪：成员只留仍已安装的（可见+隐藏+伪应用），
    // 代表不在成员内换第一个成员为代表，成员剩 ≤1 解散；
    // 同步 folderNames/dockOrder/customOrder。外部删代表后
    // 成员不再被藏没。只在名单权威时修剪（扫描，或已有
    // allApps 的内部重排），防拿显示子集误剪。
    if (scanAuthoritative || self.allApps.count > 0) {
        NSMutableSet<NSString *> *installedNames =
            [NSMutableSet setWithSet:visibleNames];
        [installedNames unionSet:hiddenInputNames];
        [installedNames unionSet:previousHiddenNames];
        [installedNames addObjectsFromArray:@[
            @"__LCNPSettings__.app", @"__LCNPAppStore__.app",
            @"__LCNPSources__.app", @"__LCNPModules__.app"]];
        NSMutableDictionary *map = [NSMutableDictionary
            dictionaryWithDictionary:[self folderMap]];
        BOOL mapChanged = NO;
        NSMutableArray<NSString *> *dockNames = nil;
        BOOL dockChanged = NO;
        for (NSString *key in [map allKeys]) {
            NSMutableArray<NSString *> *members = [NSMutableArray array];
            for (NSString *name in map[key] ?: @[]) {
                if ([installedNames containsObject:name] &&
                    ![members containsObject:name]) {
                    [members addObject:name];
                }
            }
            BOOL unchanged = [members isEqualToArray:map[key] ?: @[]] &&
                [members containsObject:key] && members.count > 1;
            if (unchanged) continue;
            mapChanged = YES;
            [map removeObjectForKey:key];
            NSString *replacement = nil;
            if (members.count > 1) {
                NSString *newKey = [members containsObject:key]
                    ? key : members.firstObject;
                // 新代表名下已有另一文件夹（损坏重叠映射）时
                // 合并成员，不覆盖丢成员。
                NSMutableArray<NSString *> *merged = [NSMutableArray
                    arrayWithArray:map[newKey] ?: @[]];
                for (NSString *name in members) {
                    if (![merged containsObject:name]) {
                        [merged addObject:name];
                    }
                }
                map[newKey] = merged;
                replacement = newKey;
                if (![newKey isEqualToString:key]) {
                    [self moveFolderNameFromKey:key toKey:newKey];
                }
            } else {
                // 解散：剩一个成员时它接替文件夹的 Dock/排序
                // 槽位；一个不剩则槽位清掉。
                replacement = members.firstObject;
                [self removeFolderNameForKey:key];
            }
            if (![replacement isEqualToString:key]) {
                [self replaceCustomOrderName:key
                                    withName:replacement];
                if (dockNames == nil) {
                    id storedDock = self.dockOrderNames
                        ?: [[LCNPEnv pluginDefaults]
                               objectForKey:[self dockOrderKey]];
                    dockNames = [NSMutableArray array];
                    if ([storedDock isKindOfClass:[NSArray class]]) {
                        for (id item in (NSArray *)storedDock) {
                            if ([item isKindOfClass:[NSString class]]) {
                                [dockNames addObject:item];
                            }
                        }
                    }
                }
                NSUInteger dockIndex = [dockNames indexOfObject:key];
                if (dockIndex != NSNotFound) {
                    if (replacement.length > 0 &&
                        ![dockNames containsObject:replacement]) {
                        [dockNames replaceObjectAtIndex:dockIndex
                                              withObject:replacement];
                    } else {
                        [dockNames removeObjectAtIndex:dockIndex];
                    }
                    dockChanged = YES;
                }
            }
        }
        if (mapChanged) [self saveFolderMap:map];
        if (dockChanged) {
            self.dockOrderNames = dockNames;
            [self saveDockOrder];
        }
    }
    // 临时代表别名：存档代表不在可见名单（被隐藏）时，
    // 第一个可见成员占文件夹原排序槽位（只剩一个也接替）。
    NSMutableDictionary<NSString *, NSString *> *displayRepAliases =
        [NSMutableDictionary dictionary];
    for (NSString *key in [self folderMap]) {
        if ([visibleNames containsObject:key]) continue;
        NSMutableArray<NSString *> *present = [NSMutableArray array];
        for (NSString *name in [self folderMap][key] ?: @[]) {
            if ([visibleNames containsObject:name]) {
                [present addObject:name];
            }
        }
        if (present.count >= 1) {
            // 只剩一个可见成员时它也接替原槽位，不跳尾部。
            displayRepAliases[key] = present.firstObject;
        }
    }
    NSMutableArray<LCNPAppModel *> *withPseudo =
        [NSMutableArray arrayWithArray:visibleApps];
    [withPseudo addObject:[self pluginSettingsAppModel]];
    [withPseudo addObject:[self pluginAppStoreAppModel]];
    [withPseudo addObject:[self pluginSourcesAppModel]];
    [withPseudo addObject:[self pluginModulesAppModel]];
    NSArray<LCNPAppModel *> *ordered =
        LCNPAppsInCustomOrder(withPseudo, displayRepAliases);
    NSMutableArray<LCNPAppModel *> *pseudoApps = [NSMutableArray arrayWithArray:@[
        [self pluginSettingsAppModel], [self pluginAppStoreAppModel],
        [self pluginSourcesAppModel], [self pluginModulesAppModel]]];
    NSMutableArray<LCNPAppModel *> *unplaced = [NSMutableArray array];
    for (LCNPAppModel *pseudo in pseudoApps) {
        BOOL placed =
            [LCNPCustomOrderFolderNames() containsObject:pseudo.folderName];
        if (!placed && [LCNPSettings dockEnabled]) {
            // Dock 开着时在 Dock 里算已落位；Dock 关掉时不算，
            // 四菜单按未落位排到桌面最后，不被藏起来。用户在
            // 桌面拖过（有自定义顺序）或收进文件夹的仍按上面
            // 两条算已落位，位置保留不被拉回最后。
            id storedDock = [[LCNPEnv pluginDefaults]
                objectForKey:[self dockOrderKey]];
            if ([storedDock isKindOfClass:[NSArray class]] &&
                [storedDock containsObject:pseudo.folderName]) {
                placed = YES;
            }
        }
        if (!placed) {
            for (NSArray *members in [[self folderMap] allValues]) {
                if ([members containsObject:pseudo.folderName]) {
                    placed = YES;
                    break;
                }
            }
        }
        if (!placed) [unplaced addObject:pseudo];
    }
    if (unplaced.count > 0) {
        // 未落位四菜单（Dock 关闭默认回桌面）排桌面最后：
        // 现有应用之后，按原 Dock 顺序（存档顺序优先，
        // 无存档按默认 源/模块/设置/商店）。
        id storedDock = [[LCNPEnv pluginDefaults]
            objectForKey:[self dockOrderKey]];
        NSArray<NSString *> *dockNames =
            [storedDock isKindOfClass:[NSArray class]] &&
                    [(NSArray *)storedDock count] > 0
                ? storedDock
                : @[@"__LCNPSources__.app", @"__LCNPModules__.app",
                    @"__LCNPSettings__.app", @"__LCNPAppStore__.app"];
        [unplaced sortUsingComparator:
            ^NSComparisonResult(LCNPAppModel *a, LCNPAppModel *b) {
                NSUInteger ia = [dockNames indexOfObject:a.folderName];
                NSUInteger ib = [dockNames indexOfObject:b.folderName];
                if (ia == ib) return NSOrderedSame;
                return ia < ib ? NSOrderedAscending : NSOrderedDescending;
            }];
        NSMutableArray *tail = [NSMutableArray arrayWithArray:ordered];
        for (LCNPAppModel *pseudo in unplaced) [tail removeObject:pseudo];
        [tail addObjectsFromArray:unplaced];
        ordered = tail;
    }
    self.allApps = ordered;
    [self updateAppCountLabel];
    if (self.appUpdatesViewController != nil) {
        self.appUpdatesViewController.installedApps = ordered;
    }
    [self ensureDockOrder];
    // 下载/安装中状态对到已装应用；新装未上桌面的占位格
    // 追加桌面尾部（不进 allApps/Dock/搜索/数量统计）。
    [self updateDesktopInstallStates];
    NSMutableArray<LCNPAppModel *> *displayApps =
        [NSMutableArray arrayWithArray:
            [self displayAppsFromAllApps:ordered]];
    if (self.installingSuppressedFolderNames.count > 0) {
        NSMutableArray<LCNPAppModel *> *kept = [NSMutableArray array];
        for (LCNPAppModel *app in displayApps) {
            if (![self.installingSuppressedFolderNames
                    containsObject:app.folderName ?: @""]) {
                [kept addObject:app];
            }
        }
        displayApps = kept;
    }
    [displayApps addObjectsFromArray:
        self.installingPlaceholderApps ?: @[]];
    self.apps = [displayApps copy];
    self.appliedDockEnabled = @([LCNPSettings dockEnabled]);
    // 已有自定义顺序时，把尾部新应用的落位一并冻进存档：之后新装
    // 应用只追加末尾，不按最近打开/名称插队顶乱已有桌面顺序。
    // 没存过自定义顺序时不种子化，扫描的稳定名称序本身固定。
    NSArray<NSString *> *savedOrder = LCNPCustomOrderFolderNames();
    if (savedOrder.count > 0) {
        NSMutableArray<NSString *> *merged =
            [NSMutableArray arrayWithArray:savedOrder];
        for (LCNPAppModel *app in self.apps) {
            // 未落位四菜单不冻进自定义顺序：否则下次算已落位，
            // 新装应用追加后四菜单就不再在桌面最后。用户手动
            // 拖动落位时走拖动存档，不受此排除影响。
            if ([unplaced containsObject:app]) continue;
            // 临时代表不冻进排序存档：原槽位记在存档代表名下，
            // 冻入临时名会在代表回来后留下双记录。
            if ([displayRepAliases.allValues
                    containsObject:app.folderName ?: @""]) continue;
            if (app.folderName.length > 0 &&
                ![app.folderName hasPrefix:@"__LCNPInstalling__"] &&
                ![merged containsObject:app.folderName]) {
                [merged addObject:app.folderName];
            }
        }
        if (merged.count != savedOrder.count) {
            LCNPSaveCustomOrderNames(merged);
        }
    }
    [self computeBlueDots];
    // 扫描落地同步商店页：更新刚装完时最近更新/可用更新当场刷新，
    // 不等下次切页或下拉才出现。
    if (self.appUpdatesViewController != nil && self.selectedTab == 4) {
        self.appUpdatesViewController.installedApps = ordered;
        [self.appUpdatesViewController lcnp_refreshPage];
    }
    [self startSourcesPrefetchIfNeeded];
    if (self.dragCloneView != nil) {
        self.needsRebuild = YES;
        return;
    }
    BOOL hintHidden = ![LCNPEnv isSanHeYiPresent];
    if (self.hintLabel.hidden != hintHidden) {
        self.hintLabel.hidden = hintHidden;
        self.needsRebuild = YES;
    }
    if (self.isViewLoaded) [self.view setNeedsLayout];
    if (self.isViewLoaded && !CGRectIsEmpty(self.view.bounds)) {
        [self rebuildGridAndDock];
        if (!self.searchOverlayView.hidden) [self refreshSearchResults];
    } else {
        self.needsRebuild = YES;
    }
}

#pragma mark Dock 顺序（独立持久化，与桌面互斥）

- (NSString *)dockOrderKey {
    return [LCNPDefaultsPrefix stringByAppendingString:@"dockOrder"];
}

- (NSArray<LCNPAppModel *> *)folderRepresentativesFromAllApps:
    (NSArray<LCNPAppModel *> *)all {
    // 显示层口径：文件夹只藏「当前名单里确实在、且有显示
    // 代表」的那组非代表成员。存档代表不在名单（被隐藏未
    // 显示，或已被外部删除、修剪还没跑）时，第一个在场成员
    // 临时代表，文件夹照常显示、成员不被藏没；在场成员
    // ≤1 时不按文件夹渲染，成员单独露面。未显示隐藏成员
    // 不在名单里，预览/面板自然不泄漏，存档映射不动。
    NSDictionary *map = [self folderMap];
    NSMutableSet<NSString *> *presentNames = [NSMutableSet set];
    for (LCNPAppModel *app in all) {
        if (app.folderName.length > 0) {
            [presentNames addObject:app.folderName];
        }
    }
    NSMutableSet<NSString *> *hidden = [NSMutableSet set];
    NSMutableDictionary<NSString *, NSArray<NSString *> *>
        *displayMembersByRep = [NSMutableDictionary dictionary];
    for (NSString *key in map) {
        NSMutableArray<NSString *> *present = [NSMutableArray array];
        for (NSString *name in map[key] ?: @[]) {
            if ([presentNames containsObject:name] &&
                ![present containsObject:name]) {
                [present addObject:name];
            }
        }
        if (present.count <= 1) continue;
        NSString *rep = [present containsObject:key]
            ? key : present.firstObject;
        displayMembersByRep[rep] = present;
        for (NSString *name in present) {
            if (![name isEqualToString:rep]) [hidden addObject:name];
        }
    }
    NSMutableArray *result = [NSMutableArray array];
    for (LCNPAppModel *app in all) {
        if ([hidden containsObject:app.folderName ?: @""]) continue;
        app.folderMemberNames =
            displayMembersByRep[app.folderName ?: @""] ?: @[];
        [result addObject:app];
    }
    return result;
}

- (NSString *)folderKeyForApp:(LCNPAppModel *)app {
    NSString *name = app.folderName ?: @"";
    if (name.length == 0) return name;
    NSDictionary *map = [self folderMap];
    if (map[name] != nil) return name;
    for (NSString *key in map) {
        if ([map[key] containsObject:name]) return key;
    }
    return name;
}

- (void)replaceCustomOrderName:(NSString *)oldName
                      withName:(NSString *)newName {
    if (oldName.length == 0 ||
        [oldName isEqualToString:newName]) return;
    NSMutableArray<NSString *> *order = [NSMutableArray
        arrayWithArray:LCNPCustomOrderFolderNames()];
    NSUInteger index = [order indexOfObject:oldName];
    if (index == NSNotFound) return;
    if (newName.length > 0 && ![order containsObject:newName]) {
        [order replaceObjectAtIndex:index withObject:newName];
    } else {
        [order removeObjectAtIndex:index];
    }
    LCNPSaveCustomOrderNames(order);
}

- (NSString *)dockOrderInitializedKey {
    return [LCNPDefaultsPrefix stringByAppendingString:@"dockOrderInitialized"];
}

- (void)ensureDockOrder {
    NSArray<LCNPAppModel *> *representatives =
        [self folderRepresentativesFromAllApps:self.allApps ?: @[]];
    NSMutableDictionary<NSString *, LCNPAppModel *> *byFolder =
        [NSMutableDictionary dictionary];
    for (LCNPAppModel *app in representatives) {
        if (app.folderName.length > 0) byFolder[app.folderName] = app;
    }
    NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
    id stored = [defaults objectForKey:[self dockOrderKey]];
    BOOL initialized = [defaults boolForKey:[self dockOrderInitializedKey]];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    // 存档名只要仍对应已安装应用就保留槽位：未显示隐藏应用
    // 与「存档代表被隐藏的文件夹键」当前解析不到显示格，
    // 但槽位不能丢（解锁/临时显示后原样回 Dock）；显示时
    // 由 dockDisplayApps 过滤/映射。已卸载的名字照旧丢弃。
    NSMutableSet<NSString *> *installedNames = [NSMutableSet set];
    for (LCNPAppModel *app in self.allApps ?: @[]) {
        if (app.folderName.length > 0) {
            [installedNames addObject:app.folderName];
        }
    }
    for (LCNPAppModel *app in self.hiddenApps ?: @[]) {
        if (app.folderName.length > 0) {
            [installedNames addObject:app.folderName];
        }
    }
    NSDictionary *folders = [self folderMap];
    if ([stored isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)stored) {
            if (![item isKindOfClass:[NSString class]] ||
                [names containsObject:item] || names.count >= 4) {
                continue;
            }
            BOOL folderSlot = folders[item] != nil;
            if (folderSlot) {
                folderSlot = NO;
                for (NSString *member in folders[item]) {
                    if ([installedNames containsObject:member]) {
                        folderSlot = YES;
                        break;
                    }
                }
            }
            if (byFolder[item] != nil ||
                [installedNames containsObject:item] || folderSlot) {
                [names addObject:item];
            }
        }
    }
    if (representatives.count == 0) {
        // 应用还没扫到时绝不把空 Dock 持久化/标记已初始化，
        // 否则之后应用到了 Dock 仍是空玻璃（真机已现）。
        self.dockOrderNames = names;
        return;
    }
    if (names.count == 0 && !initialized) {
        // 首次初始化（含旧版误存的空数组）：Dock 默认四个伪应用，
        // 顺序 源 / 模块 / 设置 / 商店。已初始化用户的存值
        // 走上面的 stored 读取，不覆盖、不回填。
        for (NSString *name in @[@"__LCNPSources__.app",
                                  @"__LCNPModules__.app",
                                  @"__LCNPSettings__.app",
                                  @"__LCNPAppStore__.app"]) {
            if (byFolder[name] != nil && ![names containsObject:name]) {
                [names addObject:name];
            }
        }
        // 伪应用缺席时兜底补满（正常不会缺）：最近打开优先。
        for (NSString *name in LCNPRecentFolderNames()) {
            if (names.count >= 4) break;
            if (byFolder[name] != nil && ![names containsObject:name]) {
                [names addObject:name];
            }
        }
        for (LCNPAppModel *app in representatives) {
            if (names.count >= 4) break;
            if (app.folderName.length > 0 && !app.isPluginPseudoApp &&
                ![names containsObject:app.folderName]) {
                [names addObject:app.folderName];
            }
        }
        self.dockOrderNames = names;
        [self saveDockOrder];
        return;
    }
    // 已初始化后用户拖空 Dock 是主动选择，尊重空 Dock 不回填。
    self.dockOrderNames = names;
}

- (void)saveDockOrder {
    // 防冻空 Dock：应用还没扫到（代表为空）时，空名单绝不
    // 落盘、绝不标记已初始化——否则 ensureDockOrder 会把
    // 它当「用户主动拖空」尊重，默认四菜单永不回填（扫描
    // 前长按进/出编辑、删应用清理都会走到这里）。名单
    // 非空时可以写名单本身（文件夹修剪同步等权威变更），
    // 但 initialized 只在代表非空时才标记。
    if (self.dockOrderNames == nil) return;
    NSArray<LCNPAppModel *> *representatives =
        [self folderRepresentativesFromAllApps:self.allApps ?: @[]];
    if (representatives.count == 0 &&
        self.dockOrderNames.count == 0) {
        return;
    }
    @try {
        NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
        [defaults setObject:self.dockOrderNames
                     forKey:[self dockOrderKey]];
        if (representatives.count > 0) {
            [defaults setBool:YES
                       forKey:[self dockOrderInitializedKey]];
        }
        [defaults synchronize];
    } @catch (NSException *exception) {
    }
}

- (NSArray<LCNPAppModel *> *)dockDisplayApps {
    if (self.dockOrderNames == nil || self.dockOrderNames.count == 0) {
        [self ensureDockOrder];
    }
    NSMutableDictionary<NSString *, LCNPAppModel *> *byFolder =
        [NSMutableDictionary dictionary];
    for (LCNPAppModel *app in
         [self folderRepresentativesFromAllApps:self.allApps ?: @[]]) {
        if (app.folderName.length > 0) byFolder[app.folderName] = app;
    }
    // 存档名 -> 显示代表别名：存档代表被隐藏的文件夹、以及
    // 拖动时以临时代表名落盘的 Dock 记录，都映射回当前
    // 显示代表；未显示隐藏应用本身解析不到，不露面。
    NSMutableDictionary<NSString *, NSString *> *alias =
        [NSMutableDictionary dictionary];
    // 文件夹只剩一个可见成员（显示层已解散）时，Dock 里的
    // 存档键映射到这个幸存成员，槽位不丢、成员不消失。
    for (NSString *key in [self folderMap]) {
        NSMutableArray<NSString *> *present = [NSMutableArray array];
        for (NSString *member in [self folderMap][key] ?: @[]) {
            if (byFolder[member] != nil) [present addObject:member];
        }
        if (present.count == 1) alias[key] = present.firstObject;
    }
    for (LCNPAppModel *app in byFolder.allValues) {
        if (app.folderMemberNames.count <= 1) continue;
        NSString *key = [self folderKeyForApp:app];
        if (key.length > 0) alias[key] = app.folderName;
        for (NSString *member in app.folderMemberNames) {
            alias[member] = app.folderName;
        }
    }
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *name in self.dockOrderNames ?: @[]) {
        LCNPAppModel *app = byFolder[name]
            ?: byFolder[alias[name] ?: @""];
        if (app != nil && ![result containsObject:app] &&
            result.count < 4) {
            [result addObject:app];
        }
    }
    return result;
}

- (NSArray<LCNPAppModel *> *)folderMembersForApp:(LCNPAppModel *)app {
    if (app.folderMemberNames.count <= 1) return @[];
    NSMutableDictionary<NSString *, LCNPAppModel *> *byFolder =
        [NSMutableDictionary dictionary];
    for (LCNPAppModel *candidate in self.allApps ?: @[]) {
        if (candidate.folderName.length > 0) {
            byFolder[candidate.folderName] = candidate;
        }
    }
    NSMutableArray *members = [NSMutableArray array];
    for (NSString *name in app.folderMemberNames) {
        LCNPAppModel *member = byFolder[name];
        if (member != nil && ![members containsObject:member]) {
            [members addObject:member];
        }
    }
    // 解析后成员 ≤1 或代表本身不在成员内：不按文件夹处理，
    // 面板不开、成员按普通应用露面（与代表层口径一致）。
    if (members.count <= 1 ||
        ![app.folderMemberNames containsObject:app.folderName ?: @""]) {
        return @[];
    }
    return members;
}

- (NSDictionary<NSString *, NSArray<NSString *> *> *)folderMap {
    @try {
        id stored = [[LCNPEnv pluginDefaults] objectForKey:
            [LCNPDefaultsPrefix stringByAppendingString:@"folders"]];
        if (![stored isKindOfClass:[NSDictionary class]]) return @{};
        NSMutableDictionary *result = [NSMutableDictionary dictionary];
        for (id key in (NSDictionary *)stored) {
            id value = stored[key];
            if ([key isKindOfClass:[NSString class]] &&
                [value isKindOfClass:[NSArray class]]) {
                NSMutableArray *names = [NSMutableArray array];
                for (id item in (NSArray *)value) {
                    if ([item isKindOfClass:[NSString class]] &&
                        ![item isEqualToString:@"__LCNPHiddenApps__.app"] &&
                        ![names containsObject:item]) [names addObject:item];
                }
                if (names.count > 1) result[key] = names;
            }
        }
        return result;
    } @catch (NSException *exception) { return @{}; }
}
- (void)saveFolderMap:(NSDictionary *)map {
    @try {
        NSUserDefaults *d = [LCNPEnv pluginDefaults];
        [d setObject:map ?: @{} forKey:
            [LCNPDefaultsPrefix stringByAppendingString:@"folders"]];
        [d synchronize];
    } @catch (NSException *exception) {}
}
- (NSArray<LCNPAppModel *> *)displayAppsFromAllApps:(NSArray<LCNPAppModel *> *)all {
    // Dock 开着时 Dock 里的不重复上桌面（桌面/Dock 互斥）；
    // Dock 关掉时不排除，Dock 里四菜单（及用户放进去的）
    // 全部回到桌面显示，不隐藏。Dock 顺序存档不动，重新
    // 打开 Dock 时照原样回 Dock。
    NSMutableSet<NSString *> *dockNames = [NSMutableSet set];
    if ([LCNPSettings dockEnabled]) {
        [dockNames addObjectsFromArray:self.dockOrderNames ?: @[]];
        // Dock 里记的是存档代表名、桌面显示的是临时代表时，
        // 临时代表也不能在桌面重复露面：把文件夹成员名一并
        // 视为已在 Dock（成员本身已被代表层藏起，只影响代表）。
        NSDictionary *map = [self folderMap];
        for (NSString *name in [dockNames copy]) {
            if (map[name] != nil) {
                [dockNames addObjectsFromArray:map[name]];
            }
        }
    }
    NSMutableArray *result = [NSMutableArray array];
    for (LCNPAppModel *app in
         [self folderRepresentativesFromAllApps:all]) {
        if (![dockNames containsObject:app.folderName ?: @""]) {
            [result addObject:app];
        }
    }
    return result;
}
- (void)computeBlueDots {
    LCNPReconcileInstalledAppsForUpdates(self.allApps ?: self.apps ?: @[]);
    [self computeAvailableUpdateBadges];
}

/// 可用更新角标计算：与商店 computeUpdateRows 同一候选口径
/// （照 LCNPSettings 的组行规则，不在桌面重比版本）——只认
/// 已发布源信息里 isUpdateCandidate 的候选，updateKey 键与
/// 包名兼容键是同一份只算一次，锁定（需解锁）不算可用更新；
/// 候选认份先按文件夹精确对上那份拷贝，对不上时同包名只有
/// 一份才认那份，多份再按已装版本唯一命中认，绝不回落同
/// 包名第一份串角标。总数按候选条数计（商店每候选一行、
/// availableUpdateCount 同数），App Store 角标用总数；
/// 逐份计数按认到的拷贝文件夹记，文件夹角标汇总成员。
/// 只读已发布源信息查表，不拉源、不扫目录。
- (void)computeAvailableUpdateBadges {
    @try {
        NSDictionary *infos = LCNPStoredSourceAppInfos();
        NSMutableDictionary<NSString *,
            NSMutableArray<LCNPAppModel *> *> *copiesByBundle =
            [NSMutableDictionary dictionary];
        NSMutableSet<NSString *> *seenFolders = [NSMutableSet set];
        for (LCNPAppModel *app in self.allApps ?: self.apps ?: @[]) {
            if (app.isPluginPseudoApp || app.bundleId.length == 0) {
                continue;
            }
            NSString *folderKey = [NSString stringWithFormat:@"%@|%@",
                app.bundleId, app.folderName ?: @""];
            if ([seenFolders containsObject:folderKey]) continue;
            [seenFolders addObject:folderKey];
            if (copiesByBundle[app.bundleId] == nil) {
                copiesByBundle[app.bundleId] = [NSMutableArray array];
            }
            [copiesByBundle[app.bundleId] addObject:app];
        }
        NSMutableDictionary<NSString *, NSNumber *> *counts =
            [NSMutableDictionary dictionary];
        NSMutableSet<NSString *> *seenCandidates = [NSMutableSet set];
        NSInteger total = 0;
        for (NSString *infoKey in infos) {
            NSDictionary *info = infos[infoKey];
            if (![info isKindOfClass:[NSDictionary class]] ||
                ![info[@"isUpdateCandidate"] boolValue]) {
                continue;
            }
            NSString *updateKey =
                LCNPStringFromObject(info[@"updateKey"]) ?: @"";
            if (updateKey.length > 0 &&
                ![infoKey isEqualToString:updateKey]) {
                continue;
            }
            NSString *bundleId =
                LCNPStringFromObject(info[@"bundleId"]) ?: @"";
            if (bundleId.length == 0 && updateKey.length > 0) {
                NSRange sep = [updateKey rangeOfString:@"|"];
                bundleId = sep.location != NSNotFound
                    ? [updateKey substringToIndex:sep.location]
                    : updateKey;
            }
            NSString *candidateFolder =
                LCNPStringFromObject(info[@"folderName"]) ?: @"";
            NSString *dedupeKey = updateKey.length > 0 ? updateKey
                : [NSString stringWithFormat:@"%@|%@",
                      bundleId.length > 0 ? bundleId : infoKey,
                      candidateFolder];
            if ([seenCandidates containsObject:dedupeKey]) continue;
            [seenCandidates addObject:dedupeKey];
            // 锁定候选商店显示「需解锁」且不计入可用更新数，
            // 桌面角标同口径不亮，免得点了也下不了。
            if ([info[@"locked"] boolValue]) continue;
            if (bundleId.length == 0) continue;
            total += 1;
            NSArray<LCNPAppModel *> *copies =
                copiesByBundle[bundleId] ?: @[];
            LCNPAppModel *app = nil;
            if (candidateFolder.length > 0) {
                for (LCNPAppModel *copy in copies) {
                    if ([copy.folderName
                            isEqualToString:candidateFolder]) {
                        app = copy;
                        break;
                    }
                }
            }
            if (app == nil && copies.count == 1) {
                app = copies.firstObject;
            }
            if (app == nil) {
                NSString *installedVersion =
                    LCNPStringFromObject(info[@"installedVersion"]) ?: @"";
                if (installedVersion.length > 0) {
                    LCNPAppModel *match = nil;
                    NSInteger matches = 0;
                    for (LCNPAppModel *copy in copies) {
                        if (LCNPCompareVersions(copy.versionString,
                                                installedVersion) ==
                            NSOrderedSame) {
                            match = copy;
                            matches += 1;
                        }
                    }
                    if (matches == 1) app = match;
                }
            }
            if (app != nil && app.folderName.length > 0) {
                counts[app.folderName] =
                    @([counts[app.folderName] integerValue] + 1);
            }
        }
        LCNPAvailableUpdateCountsByFolderName = [counts copy];
        LCNPAvailableUpdateTotalCount = total;
    } @catch (NSException *exception) {
        // 角标算失败宁可不亮，不挡桌面、不用旧数误报。
        LCNPAvailableUpdateCountsByFolderName = nil;
        LCNPAvailableUpdateTotalCount = 0;
    }
}
- (void)refreshBlueDots {
    [self computeBlueDots];
    for (LCNPAppIconView *v in self.pageIconViews) {
        if (v.folderDisplayName != nil) {
            v.folderMembers = [self folderMembersForApp:v.app];
        }
        [v configureWithApp:v.app showsLabel:YES];
        [self applyInstallStateToIconView:v];
    }
    for (LCNPAppIconView *v in self.dockIconViews) {
        if (v.folderDisplayName != nil) {
            v.folderMembers = [self folderMembersForApp:v.app];
        }
        [v configureWithApp:v.app showsLabel:NO];
        [self applyInstallStateToIconView:v];
    }
    // 打开中的文件夹面板成员格同步蓝点/角标（源刷新或刚
    // 打开应用清蓝点时面板还开着，不等关了重开才对）。
    if (self.folderOverlayView != nil) {
        NSMutableArray<UIView *> *stack = [NSMutableArray
            arrayWithArray:self.folderOverlayView.subviews];
        while (stack.count > 0) {
            UIView *subview = stack.lastObject;
            [stack removeLastObject];
            if ([subview isKindOfClass:[LCNPAppIconView class]]) {
                LCNPAppIconView *memberView =
                    (LCNPAppIconView *)subview;
                [memberView configureWithApp:memberView.app
                                  showsLabel:YES];
                [self applyInstallStateToIconView:memberView];
            }
            [stack addObjectsFromArray:subview.subviews];
        }
    }
    if (self.appUpdatesViewController != nil && self.selectedTab == 4) {
        self.appUpdatesViewController.installedApps = self.allApps ?: @[];
        [self.appUpdatesViewController lcnp_refreshPage];
    }
}
- (void)startSourcesPrefetchIfNeeded {
    if (self.sourcesPrefetchStarted) return;
    self.sourcesPrefetchStarted = YES;
    // 预取也走 ensure，接好回桌面回调，否则左上角返回会 pop 到设置页。
    (void)[self ensureSourcesViewController].view;
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(refreshBlueDots)
            name:@"LCNPSourceVersionsUpdated" object:nil];
}
- (void)closeFolderOverlayAnimated:(BOOL)animated {
    UIView *overlay = self.folderOverlayView;
    if (overlay == nil) return;
    if (self.folderTitleField.isFirstResponder) {
        [self commitFolderTitleField:self.folderTitleField];
        [self.folderTitleField resignFirstResponder];
    }
    UIView *content = self.folderOverlayContentView;
    UIView *backdrop = self.folderOverlayBackdropView;
    self.folderOverlayView = nil;
    self.folderOverlayContentView = nil;
    self.folderOverlayBackdropView = nil;
    self.folderOverlayIconView = nil;
    self.folderBlankTapGesture = nil;
    self.folderTitleField = nil;
    [self updateDesktopScrollEnabled];
    if (animated && !UIAccessibilityIsReduceMotionEnabled()) {
        // 丝滑收菜单时不挡拖动触摸，克隆在其上跟手。
        overlay.userInteractionEnabled = NO;
        // 照原生收回：标题与面板一起缩向文件夹图标原位，
        // 背景模糊单独淡出，不整屏缩放。
        [UIView animateWithDuration:0.26 delay:0
                            options:UIViewAnimationOptionCurveEaseIn |
                                    UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            backdrop.alpha = 0.0;
            content.alpha = 0.0;
            content.transform = CGAffineTransformMakeScale(0.78, 0.78);
        } completion:^(BOOL finished) {
            [overlay removeFromSuperview];
        }];
    } else {
        [overlay removeFromSuperview];
    }
}

- (void)dissolveFolderForApp:(LCNPAppModel *)folder {
    // 按存档键解散（显示代表可能是临时代表）；Dock/排序里
    // 的文件夹槽位由显示代表接替，解散后不跳尾部/不丢格。
    NSString *key = [self folderKeyForApp:folder];
    NSMutableDictionary *map = [NSMutableDictionary
        dictionaryWithDictionary:[self folderMap]];
    [map removeObjectForKey:key];
    [self saveFolderMap:map];
    [self removeFolderNameForKey:key];
    [self replaceCustomOrderName:key withName:folder.folderName];
    NSMutableArray<NSString *> *dockNames = [NSMutableArray
        arrayWithArray:self.dockOrderNames ?: @[]];
    NSUInteger dockIndex = [dockNames indexOfObject:key];
    if (dockIndex != NSNotFound &&
        folder.folderName.length > 0 &&
        ![dockNames containsObject:folder.folderName]) {
        [dockNames replaceObjectAtIndex:dockIndex
                              withObject:folder.folderName];
        self.dockOrderNames = dockNames;
        [self saveDockOrder];
    }
    [self closeFolderOverlayAnimated:YES];
    [self applyApps:self.allApps ?: self.apps];
}

- (void)removeFolderMember:(LCNPAppModel *)member
                fromFolder:(LCNPAppModel *)folder {
    NSString *key = [self folderKeyForApp:folder];
    NSMutableDictionary *map = [NSMutableDictionary
        dictionaryWithDictionary:[self folderMap]];
    NSMutableArray *members = [NSMutableArray
        arrayWithArray:map[key] ?: @[]];
    [members removeObject:member.folderName];
    if (members.count > 1) {
        NSString *newKey = [members containsObject:key]
            ? key : members.firstObject;
        [map removeObjectForKey:key];
        map[newKey] = members;
        [self moveFolderNameFromKey:key toKey:newKey];
        if (![newKey isEqualToString:key]) {
            // 代表变更同步 customOrder（与 dockOrder 一致），
            // 文件夹占原槽位不跳尾部；移出的原代表按新应用
            // 追加（applyApps 冻结逻辑处理）。
            [self replaceCustomOrderName:key withName:newKey];
            NSMutableArray *dockNames = [NSMutableArray
                arrayWithArray:self.dockOrderNames ?: @[]];
            NSInteger dockIndex =
                (NSInteger)[dockNames indexOfObject:key];
            if (dockIndex != NSNotFound) {
                if (![dockNames containsObject:newKey]) {
                    [dockNames replaceObjectAtIndex:(NSUInteger)dockIndex
                                          withObject:newKey];
                } else {
                    [dockNames removeObjectAtIndex:(NSUInteger)dockIndex];
                }
                self.dockOrderNames = dockNames;
                [self saveDockOrder];
            }
        }
    } else {
        [map removeObjectForKey:key];
        [self removeFolderNameForKey:key];
        // 解散剩一个成员：它接替文件夹排序/Dock 槽位。
        NSString *survivor = members.firstObject;
        [self replaceCustomOrderName:key withName:survivor];
        NSMutableArray *dockNames = [NSMutableArray
            arrayWithArray:self.dockOrderNames ?: @[]];
        NSUInteger dockIndex = [dockNames indexOfObject:key];
        if (dockIndex != NSNotFound) {
            if (survivor.length > 0 &&
                ![dockNames containsObject:survivor]) {
                [dockNames replaceObjectAtIndex:dockIndex
                                      withObject:survivor];
            } else {
                [dockNames removeObjectAtIndex:dockIndex];
            }
            self.dockOrderNames = dockNames;
            [self saveDockOrder];
        }
    }
    [self saveFolderMap:map];
    [self closeFolderOverlayAnimated:YES];
    [self applyApps:self.allApps ?: self.apps];
}

- (void)handleFolderMemberLongPress:(LCNPAppIconView *)iconView
                         recognizer:(UIGestureRecognizer *)recognizer
                             folder:(LCNPAppModel *)folder {
    if (recognizer.state != UIGestureRecognizerStateBegan ||
        iconView.app == nil || self.presentedViewController != nil) {
        return;
    }
    if (iconView.installState != nil) {
        [self showInstallStateMenuForIconView:iconView];
        return;
    }
    LCNPAppModel *member = iconView.app;
    __weak typeof(self) weakSelf = self;
    NSMutableArray<NSDictionary *> *actions = [NSMutableArray array];
    [actions addObject:[self glassMenuActionWithTitle:
        member.isPluginSettings ? @"打开设置"
            : (member.isPluginAppStore ? @"打开 App 更新"
            : (member.isPluginSources ? @"打开源"
            : (member.isPluginModules ? @"打开模块" : @"打开")))
        symbol:@"arrow.up.forward.app" destructive:NO handler:^{
        [weakSelf closeFolderOverlayAnimated:NO];
        [weakSelf launchApp:member fromRect:CGRectZero];
    }]];
    [actions addObject:[self glassMenuActionWithTitle:@"移出文件夹"
        symbol:@"folder.badge.minus" destructive:NO handler:^{
        [weakSelf removeFolderMember:member fromFolder:folder];
    }]];
    if (!member.isPluginPseudoApp) {
        [self addCustomizationActionsTo:actions app:member closeFolder:YES];
        [actions addObject:[self glassMenuActionWithTitle:
            member.isHidden ? @"解锁隐藏应用" : @"隐藏应用"
            symbol:member.isHidden ? @"eye.fill" : @"eye.slash"
            destructive:NO handler:^{
            [weakSelf closeFolderOverlayAnimated:NO];
            if (member.isHidden) {
                [weakSelf unhideHiddenApp:member];
            } else {
                [weakSelf hideAppFromDesktop:member];
            }
        }]];
        [actions addObject:[self glassMenuActionWithTitle:@"删除应用"
            symbol:@"trash" destructive:YES handler:^{
            [weakSelf closeFolderOverlayAnimated:NO];
            [weakSelf confirmDeleteApp:member];
        }]];
    }
    [self showGlassMenuForIconView:iconView actions:actions];
}

/// 文件夹打开面板照原生参考图：标题在面板上方左对齐大字，面板清透
/// 液态玻璃大圆角，内 3 列大图标+名称、3×3 分页、底部页码点；
/// 背景强模糊但壁纸色彩透出，不压灰不压黑。
- (void)openFolderForIconView:(LCNPAppIconView *)iconView {
    LCNPAppModel *folder = iconView.app;
    if (folder == nil || folder.folderMemberNames.count <= 1 ||
        self.folderOverlayView != nil) {
        return;
    }
    NSArray<LCNPAppModel *> *members = [self folderMembersForApp:folder];
    if (members.count == 0) return;
    [self exitEditMode];

    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.backgroundColor = [UIColor clearColor];
    // 背景层单独淡入：强模糊透壁纸色，再压一层极淡暗色，
    // 照原生打开文件夹时桌面退后、面板浮起的层次。
    UIView *backdrop = [[UIView alloc] initWithFrame:overlay.bounds];
    backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                UIViewAutoresizingFlexibleHeight;
    UIVisualEffectView *blur = LCNPStyleGlass(LCNPCreateLiquidGlassBackdropView());
    blur.frame = backdrop.bounds;
    blur.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                            UIViewAutoresizingFlexibleHeight;
    [backdrop addSubview:blur];
    UIView *dim = [[UIView alloc] initWithFrame:backdrop.bounds];
    dim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.12];
    dim.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                           UIViewAutoresizingFlexibleHeight;
    dim.userInteractionEnabled = NO;
    [backdrop addSubview:dim];
    [overlay addSubview:backdrop];
    // 标题、菜单钮与面板同组，从文件夹图标原位展开/收回。
    UIView *content = [[UIView alloc] initWithFrame:overlay.bounds];
    content.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                               UIViewAutoresizingFlexibleHeight;
    [overlay addSubview:content];
    // content 是全屏透明层，盖在 backdrop 上；关闭手势若只挂
    // backdrop，面板外空白会被 content 截获、永远点不到 backdrop。
    // 手势改挂 content，delegate 只放行面板外空白与面板内非图标
    // 空白，成员图标、标题输入框、三点菜单钮一律不接收。
    UITapGestureRecognizer *blankTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleFolderBackdropTap:)];
    blankTap.delegate = self;
    blankTap.cancelsTouchesInView = NO;
    [content addGestureRecognizer:blankTap];
    self.folderBlankTapGesture = blankTap;

    CGFloat width = CGRectGetWidth(self.view.bounds);
    CGFloat height = CGRectGetHeight(self.view.bounds);
    CGFloat panelWidth = MIN(width - 48.0, 360.0);
    if (width > height) panelWidth = MIN(width - 48.0, 420.0);
    CGFloat panelX = (width - panelWidth) / 2.0;
    NSInteger columns = 3;
    NSInteger rowsPerPage = 3;
    NSInteger perPage = columns * rowsPerPage;
    NSInteger pageCount = (NSInteger)ceil((double)members.count / perPage);
    CGFloat cellWidth = (panelWidth - 36.0) / columns;
    CGFloat cellHeight = 104.0;
    CGFloat gridHeight = rowsPerPage * cellHeight;
    CGFloat panelHeight = 18.0 + gridHeight + 34.0;
    CGFloat titleHeight = 44.0;
    CGFloat totalHeight = titleHeight + 14.0 + panelHeight;
    CGFloat titleY = MAX(self.view.safeAreaInsets.top + 12.0,
                         (height - totalHeight) / 2.0);
    if (titleY + totalHeight > height - self.view.safeAreaInsets.bottom - 8.0) {
        titleY = MAX(self.view.safeAreaInsets.top + 8.0,
                     height - self.view.safeAreaInsets.bottom - 8.0 -
                         totalHeight);
    }
    CGFloat panelY = titleY + titleHeight + 14.0;

    // 标题在面板上方、与面板左内容边对齐，大字白色（点标题改名）。
    UITextField *title = [[UITextField alloc]
        initWithFrame:CGRectMake(panelX + 6.0, titleY,
                                 panelWidth - 64.0, titleHeight)];
    title.text = [self folderDisplayNameForApp:folder];
    title.placeholder = @"文件夹名称";
    title.font = [UIFont systemFontOfSize:32.0 weight:UIFontWeightBold];
    title.textColor = [UIColor whiteColor];
    title.textAlignment = NSTextAlignmentLeft;
    title.returnKeyType = UIReturnKeyDone;
    title.clearButtonMode = UITextFieldViewModeWhileEditing;
    title.autocapitalizationType = UITextAutocapitalizationTypeNone;
    title.autocorrectionType = UITextAutocorrectionTypeNo;
    title.delegate = self;
    title.layer.shadowColor = [UIColor blackColor].CGColor;
    title.layer.shadowOpacity = 0.30;
    title.layer.shadowOffset = CGSizeMake(0, 1);
    title.layer.shadowRadius = 2.0;
    [content addSubview:title];
    self.folderTitleField = title;

    // 重命名/解散收进标题行右侧玻璃圆按钮，不占面板主体。
    UIButton *more = [UIButton buttonWithType:UIButtonTypeSystem];
    more.frame = CGRectMake(panelX + panelWidth - 44.0, titleY + 4.0,
                            36.0, 36.0);
    UIVisualEffectView *moreGlass = LCNPStyleGlass(LCNPCreateFolderLiquidGlassView(LCNPStyleCorner(18.0)));
    moreGlass.frame = more.bounds;
    moreGlass.userInteractionEnabled = NO;
    [more addSubview:moreGlass];
    more.tintColor = [UIColor whiteColor];
    more.accessibilityLabel = @"文件夹菜单";
    [more setImage:[UIImage systemImageNamed:@"ellipsis"]
          forState:UIControlStateNormal];
    // 原生小菜单直接锚三点按钮（贴按钮下方、右对齐），
    // 不走长按图标玻璃菜单，免得锚到桌面文件夹图标跑偏还带克隆。
    __weak typeof(self) weakSelf = self;
    UIAction *dissolveAction =
        [UIAction actionWithTitle:@"解散文件夹"
                            image:[UIImage systemImageNamed:
                                       @"folder.badge.minus"]
                       identifier:nil
                          handler:^(__kindof UIAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            if (strongSelf.folderTitleField.isFirstResponder) {
                [strongSelf commitFolderTitleField:
                    strongSelf.folderTitleField];
                [strongSelf.folderTitleField resignFirstResponder];
            }
            [strongSelf dissolveFolderForApp:folder];
        }];
    // 解散是破坏性操作，菜单里标红（原生口径）。
    dissolveAction.attributes = UIMenuElementAttributesDestructive;
    more.showsMenuAsPrimaryAction = YES;
    more.menu = [UIMenu menuWithTitle:@""
                             children:@[
        [UIAction actionWithTitle:@"重命名文件夹"
                            image:[UIImage systemImageNamed:@"pencil"]
                       identifier:nil
                          handler:^(__kindof UIAction *action) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            if (strongSelf.folderTitleField.isFirstResponder) {
                [strongSelf commitFolderTitleField:
                    strongSelf.folderTitleField];
            }
            [strongSelf.folderTitleField becomeFirstResponder];
            [strongSelf.folderTitleField selectAll:nil];
        }],
        dissolveAction,
    ]];
    [content addSubview:more];

    // 面板阴影单独一层：玻璃视图本身裁切，阴影挂它身上出不来。
    UIView *panelShadow = [[UIView alloc]
        initWithFrame:CGRectMake(panelX, panelY, panelWidth, panelHeight)];
    panelShadow.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    panelShadow.layer.cornerRadius = 40.0;
    panelShadow.layer.cornerCurve = kCACornerCurveContinuous;
    panelShadow.layer.shadowColor = [UIColor blackColor].CGColor;
    panelShadow.layer.shadowOpacity = 0.24;
    panelShadow.layer.shadowRadius = 30.0;
    panelShadow.layer.shadowOffset = CGSizeMake(0, 16);
    panelShadow.layer.shadowPath = [UIBezierPath
        bezierPathWithRoundedRect:panelShadow.bounds
                     cornerRadius:40.0].CGPath;
    panelShadow.userInteractionEnabled = NO;
    [content addSubview:panelShadow];
    UIVisualEffectView *panel = LCNPStyleGlass(LCNPCreateFolderLiquidGlassView(LCNPStyleCorner(40.0)));
    panel.tag = 7002; // 空白关闭手势靠它认面板内非图标空白
    panel.frame = CGRectMake(panelX, panelY, panelWidth, panelHeight);
    [content addSubview:panel];

    UIScrollView *scroll = [[UIScrollView alloc]
        initWithFrame:CGRectMake(18.0, 18.0, panelWidth - 36.0, gridHeight)];
    scroll.tag = 7001;
    scroll.delegate = self;
    scroll.pagingEnabled = YES;
    scroll.showsHorizontalScrollIndicator = NO;
    scroll.showsVerticalScrollIndicator = NO;
    scroll.alwaysBounceHorizontal = pageCount > 1;
    scroll.contentSize = CGSizeMake((panelWidth - 36.0) * pageCount,
                                    gridHeight);
    [panel.contentView addSubview:scroll];

    for (NSInteger index = 0; index < (NSInteger)members.count; index++) {
        LCNPAppModel *member = members[index];
        NSInteger page = index / perPage;
        NSInteger position = index % perPage;
        NSInteger row = position / columns;
        NSInteger column = position % columns;
        LCNPAppIconView *memberView = [[LCNPAppIconView alloc] initWithFrame:
            CGRectMake(page * (panelWidth - 36.0) + column * cellWidth,
                       row * cellHeight, cellWidth, cellHeight)];
        // 成员一律普通应用渲染：代表成员与文件夹共用同一模型对象，
        // folderDisplayName=nil 保证图标/名称是它自己，不是空白文件夹。
        memberView.nativeIconSide = 60.0;
        memberView.folderMembers = @[];
        memberView.folderDisplayName = nil;
        [memberView configureWithApp:member showsLabel:YES];
        [self applyInstallStateToIconView:memberView];
        memberView.onTap = ^(LCNPAppIconView *tapped) {
            if (tapped.installState != nil) {
                [weakSelf handleInstallStateTap:tapped.installState];
                return;
            }
            [weakSelf closeFolderOverlayAnimated:NO];
            [weakSelf launchApp:tapped.app fromRect:CGRectZero];
        };
        memberView.onLongPressGesture =
            ^(LCNPAppIconView *pressed, UIGestureRecognizer *recognizer) {
            [weakSelf handleFolderMemberLongPress:pressed
                                       recognizer:recognizer
                                           folder:folder];
        };
        [scroll addSubview:memberView];
    }

    UIPageControl *pageControl = [[UIPageControl alloc]
        initWithFrame:CGRectMake(0.0, panelHeight - 32.0, panelWidth, 24.0)];
    pageControl.numberOfPages = pageCount;
    pageControl.currentPage = 0;
    pageControl.currentPageIndicatorTintColor = [UIColor whiteColor];
    pageControl.pageIndicatorTintColor =
        [UIColor colorWithWhite:1.0 alpha:0.38];
    pageControl.hidesForSinglePage = YES;
    pageControl.userInteractionEnabled = NO;
    [panel.contentView addSubview:pageControl];
    self.folderPageControl = pageControl;

    [self.view addSubview:overlay];
    [self.view bringSubviewToFront:overlay];
    self.folderOverlayView = overlay;
    self.folderOverlayContentView = content;
    self.folderOverlayBackdropView = backdrop;
    self.folderOverlayIconView = iconView;
    self.scrollView.scrollEnabled = NO;
    if (UIAccessibilityIsReduceMotionEnabled()) {
        backdrop.alpha = 1.0;
        content.alpha = 1.0;
    } else {
        // 锚点钉在所点文件夹图标中心：面板像原生那样从图标
        // 长出来，而不是整屏居中放大。图标不在层级里时退回屏心。
        CGRect iconRect = [iconView convertRect:[iconView iconImageFrameInBounds]
                                         toView:overlay];
        CGPoint anchor = CGPointMake(
            CGRectGetMidX(iconRect) / MAX(1.0, width),
            CGRectGetMidY(iconRect) / MAX(1.0, height));
        if (!isfinite(anchor.x) || !isfinite(anchor.y) ||
            CGRectIsEmpty(iconRect)) {
            anchor = CGPointMake(0.5, 0.5);
        }
        anchor.x = MIN(1.0, MAX(0.0, anchor.x));
        anchor.y = MIN(1.0, MAX(0.0, anchor.y));
        content.layer.anchorPoint = anchor;
        content.layer.position = CGPointMake(anchor.x * width,
                                             anchor.y * height);
        backdrop.alpha = 0.0;
        content.alpha = 0.0;
        content.transform = CGAffineTransformMakeScale(0.78, 0.78);
        [UIView animateWithDuration:0.38 delay:0
             usingSpringWithDamping:0.88 initialSpringVelocity:0.15
                            options:UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            backdrop.alpha = 1.0;
            content.alpha = 1.0;
            content.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
    [self scheduleIconLoading];
}

- (void)handleFolderBackdropTap:(UITapGestureRecognizer *)recognizer {
    [self closeFolderOverlayAnimated:YES];
}

- (NSInteger)rowCountForScrollHeight:(CGFloat)scrollHeight {
    CGFloat factor = [LCNPSettings desktopLayoutDensityFactor];
    NSInteger rows = (NSInteger)floor(scrollHeight / (92.0 * factor));
    if (rows < 3) {
        rows = 3;
    }
    NSInteger maximum = (scrollHeight > 760.0 ? 8 : 6) + (factor < 0.9 ? 2 : (factor < 1.0 ? 1 : 0));
    if (rows > maximum) {
        rows = maximum;
    }
    return rows;
}

- (void)rebuildGridAndDock {
    if (!self.isViewLoaded || CGRectIsEmpty(self.scrollView.frame)) {
        self.needsRebuild = YES;
        return;
    }
    for (LCNPAppIconView *iconView in self.pageIconViews) {
        [iconView removeFromSuperview];
    }
    [self.pageIconViews removeAllObjects];

    CGFloat pageWidth = CGRectGetWidth(self.scrollView.bounds);
    CGFloat pageHeight = CGRectGetHeight(self.scrollView.bounds);
    // 横屏（含 iPad 横屏）按实际宽高自适应：列数随宽度增、
    // 行数随高度减，图标不超格高。iPhone 竖屏几何一字不动，
    // iPad 竖屏（宽 >500）极简桌面同样按宽度算列数。
    BOOL landscape = pageWidth > pageHeight;
    LCNPDesktopLayoutMode layoutMode = [LCNPSettings desktopLayoutMode];
    NSInteger columns;
    NSInteger rows;
    CGFloat originX, originY, itemWidth, itemHeight, pitchX, pitchY;
    CGFloat nativeIconSide = LCNPNativeIconSideForScreenWidth(pageWidth);
    if (layoutMode != LCNPDesktopLayoutModeNative) {
        // iOS 桌面网格几何（边距左右 16/上 12/下 22）：
        // 手机竖屏 2 列、图标 58、间距 14、行距 16、卡高 92；
        // iPad 竖屏（宽 >500）自适应一排 3 列，卡片不再被
        // 拉成一整条（768 宽卡约 236、820 宽卡约 253）。
        CGFloat spacing = 14.0;
        if (MIN(pageWidth, pageHeight) > 500.0) {
            // iPad 大屏自适应（竖/横屏同口径）：列数、卡宽、
            // 卡高、间距全按屏宽与密度算，不写死 3 列、不把
            // 多余高度摊成行间大空隙。密度真改变卡片大小：
            // 舒适卡更高更宽、紧凑一屏多列多行，行间始终留
            // 12pt 以上，图标文字不贴不叠。竖屏至少 3 列。
            NSInteger density = [LCNPSettings desktopLayoutDensity];
            CGFloat margin = LCNPClamp(pageWidth * 0.04, 24.0, 44.0);
            CGFloat targetCardWidth = density == 1 ? 262.0
                                    : density == 2 ? 222.0 : 242.0;
            spacing = density == 1 ? 18.0 : density == 2 ? 12.0 : 15.0;
            itemHeight = density == 1 ? 104.0
                       : density == 2 ? 86.0 : 95.0;
            CGFloat rowGap = density == 1 ? 18.0
                           : density == 2 ? 12.0 : 15.0;
            columns = (NSInteger)llround(
                (pageWidth - margin * 2.0 + spacing) /
                (targetCardWidth + spacing));
            columns = MAX(3, MIN(6, columns));
            originX = margin; originY = 16.0;
            itemWidth = floor((pageWidth - margin * 2.0 -
                               spacing * (columns - 1)) / columns);
            pitchX = itemWidth + spacing;
            CGFloat availableHeight =
                MAX(itemHeight, pageHeight - originY - 18.0);
            rows = (NSInteger)floor(
                (availableHeight + rowGap) / (itemHeight + rowGap));
            rows = MAX(1, MIN(14, rows));
            // 余高只小幅均摊（每行至多 +6），剩下的留底部，
            // 不再把行距拉到几十 pt 让卡片看着稀稀拉拉。
            CGFloat leftover = availableHeight -
                (rows * itemHeight + (rows - 1) * rowGap);
            pitchY = itemHeight + rowGap +
                (rows > 1 ? MIN(6.0, MAX(0.0, leftover) / (rows - 1))
                          : 0.0);
        } else {
        columns = 2;
        itemHeight = 92.0;
        if (landscape) {
            CGFloat targetColumnWidth = 300.0;
            NSInteger wideColumns = (NSInteger)floor(
                (pageWidth - 32.0 + spacing) /
                (targetColumnWidth + spacing));
            columns = MAX(columns, MIN(4, wideColumns));
            if (pageWidth >= 1000.0) columns = MAX(columns, 3);
        }
        CGFloat factor = [LCNPSettings desktopLayoutDensityFactor];
        spacing = MAX(10.0, spacing * factor);
        itemHeight = MAX(84.0, floor(itemHeight * factor));
        CGFloat rowSpacing = MAX(12.0, 16.0 * factor);
        originX = 16.0; originY = 12.0;
        itemWidth = floor((pageWidth - 32.0 -
                           spacing * (columns - 1)) / columns);
        pitchX = itemWidth + spacing;
        CGFloat basePitchY = itemHeight + rowSpacing;
        CGFloat availableHeight = MAX(basePitchY, pageHeight - originY - 22.0);
        rows = (NSInteger)floor((availableHeight + rowSpacing) / basePitchY);
        rows = MAX(1, MIN(12, rows));
        pitchY = availableHeight / (CGFloat)rows;
        if (pitchY < basePitchY) pitchY = basePitchY;
        }
    } else {
        // 极简图标 iPhone 竖屏舒适/标准一排四个、紧凑一排
        // 五个，iPad 竖屏按宽度加列。仅 iPhone 竖屏+标准
        // 密度按 iOS 原生大小间距：图标 60（390 宽左右
        // 边距 30、图标间距 30；375 宽边距/间距 27）；
        // 舒适与横屏保持原几何（基准图标约 72、边距约
        // 18），紧凑单独收列距行距（见下）。Dock 不动。
        // 格宽=步距（含半个间距），标题/点按区随格走；
        // 原点左移半个间距差，使首尾图标外缘正好落在边距上。
        CGFloat iconSide = nativeIconSide;
        CGFloat edgeMargin =
            LCNPNativeEdgeMarginForScreenWidth(pageWidth);
        BOOL largeScreen = MIN(pageWidth, pageHeight) > 500.0;
        BOOL phoneCompactPortrait = NO;
        CGFloat largePitchY = 0.0;
        if (largeScreen) {
            // iPad 大屏自适应（竖/横屏同口径）：列数必须
            // 按密度错开，不能三档同列数。先按屏宽定标准
            // 档列数，舒适少一列、紧凑多一列；图标大小
            // 随密度真变（舒适 80 / 标准 72 / 紧凑 64），
            // 边距随屏宽与密度，间距由屏宽反算均摊；
            // 行数按可用高度与目标行距算，余高只小幅
            // 均摊，不再固定列数、图标挤顶部、下面一大片空。
            // 744–834 竖屏：舒适 5 列、标准 6 列、紧凑
            // 7 列（7 列是紧凑档，舒适不能也挤 7 列）；
            // 1024：7/8/9 列；1180 横屏：8/9/10 列；
            // 1366 横屏：9/10/11 列。
            NSInteger density = [LCNPSettings desktopLayoutDensity];
            iconSide = density == 1 ? 80.0
                     : density == 2 ? 64.0 : 72.0;
            CGFloat targetPitchY = density == 1 ? 140.0
                                 : density == 2 ? 108.0 : 122.0;
            edgeMargin = density == 1
                ? LCNPClamp(pageWidth * 0.055, 34.0, 52.0)
                : density == 2
                ? LCNPClamp(pageWidth * 0.035, 24.0, 40.0)
                : LCNPClamp(pageWidth * 0.04, 26.0, 44.0);
            NSInteger standardColumns = pageWidth < 700.0 ? 5
                                      : pageWidth < 900.0 ? 6
                                      : pageWidth < 1000.0 ? 7
                                      : pageWidth < 1150.0 ? 8
                                      : pageWidth < 1300.0 ? 9 : 10;
            columns = standardColumns +
                (density == 1 ? -1 : density == 2 ? 1 : 0);
            columns = MAX(4, MIN(11, columns));
            CGFloat availableHeight = MAX(targetPitchY, pageHeight - 16.0);
            rows = (NSInteger)floor(availableHeight / targetPitchY);
            rows = MAX(1, MIN(12, rows));
            // 格高底线：图标+图文距+两行标题+行间留白，
            // 紧凑档文字与下一行图标也不叠。
            CGFloat minimumCellHeight = iconSide + 38.0;
            while (rows > 1 &&
                   availableHeight / (CGFloat)rows < minimumCellHeight) {
                rows--;
            }
            CGFloat leftover = availableHeight -
                targetPitchY * (CGFloat)rows;
            largePitchY = targetPitchY +
                MIN(10.0, MAX(0.0, leftover) / (CGFloat)rows);
            if (largePitchY < minimumCellHeight) {
                largePitchY = minimumCellHeight;
            }
        } else if (landscape) {
            // 手机横屏保持原自适应：列数按宽度、行数按高度，
            // 格高不够时图标随格高收小留标题，不重叠。
            columns = (NSInteger)llround(pageWidth / 120.0);
            columns = MAX(4, MIN(10, columns));
            rows = (NSInteger)floor(pageHeight / 96.0);
            rows = MAX(1, MIN(6, rows));
            edgeMargin = LCNPClamp(pageWidth * 0.03, 20.0, 40.0);
            CGFloat cellHeight = pageHeight / (CGFloat)rows;
            iconSide = MIN(iconSide, MAX(48.0, floor(cellHeight - 24.0)));
        } else {
            columns = 4;
            rows = [self rowCountForScrollHeight:pageHeight];
            if ([LCNPSettings desktopLayoutDensity] == 2) {
                // 手机竖屏紧凑必须真紧凑，且分设备档：此前
                // 只把图标收至 62、仍 4 列同边距，省下的
                // 宽度全摊进横向间距（390 宽间距反涨到约
                // 35），行数又被两行标题格高底线压回 5
                // 行、纵向摊到约 115，比舒适还稀。按屏宽
                // 分档定列数与图标，间距由屏宽反算落在约
                // 19–26、边距约 14–17；行数按可用高度与
                // 一排标题格高直接算（不走密度系数行数，
                // 免得 375/393 这类高度被系数压少一行、
                // 行距又摊大）。典型值：375 宽 5 列图标
                // 50、间距约 24，812 高 7 行行距约 78；
                // 390/393 宽 5 列图标 53、间距约 23–24、
                // 7 行行距约 82；402 宽 5 列图标 55、间
                // 距约 24、7 行行距约 85；428/430 宽 6
                // 列图标 50、间距约 19、8 行行距约 82。
                // 长名称单行省略号（见图标标题排版），
                // 文字与下一行图标仍留约 10pt，不叠。
                phoneCompactPortrait = YES;
                if (pageWidth >= 420.0) {
                    columns = 6; iconSide = 50.0;
                } else if (pageWidth >= 402.0) {
                    columns = 5; iconSide = 55.0;
                } else if (pageWidth >= 390.0) {
                    columns = 5; iconSide = 53.0;
                } else if (pageWidth >= 375.0) {
                    columns = 5; iconSide = 50.0;
                } else if (pageWidth >= 360.0) {
                    columns = 5; iconSide = 48.0;
                } else if (pageWidth >= 340.0) {
                    columns = 5; iconSide = 46.0;
                } else {
                    columns = 4; iconSide = 54.0;
                }
                edgeMargin = LCNPClamp(pageWidth * 0.04, 14.0, 18.0);
                rows = (NSInteger)floor(
                    MAX(0.0, pageHeight - 10.0) / (iconSide + 28.0));
                rows = MAX(1, MIN(8, rows));
            } else if ([LCNPSettings desktopLayoutDensity] == 0) {
                // 标准密度原生几何：图标 60，边距随屏宽分档，
                // 间距由屏宽反算（390→30、375→27、430→40）。
                // 行数不变，图标变小后行间留白同步多出来。
                iconSide = pageWidth >= 340.0 ? 60.0 : 54.0;
                edgeMargin = pageWidth >= 430.0 ? 35.0
                           : pageWidth >= 390.0 ? 30.0
                           : pageWidth >= 375.0 ? 27.0
                           : pageWidth >= 340.0 ? 24.0 : 20.0;
            }
        }
        if (!largeScreen &&
            [LCNPSettings desktopLayoutDensity] == 2) {
            if (phoneCompactPortrait) {
                // 手机竖屏紧凑标题单行：格高底线按图标 +
                // 图文距 3 + 一行标题约 15 + 行间留白约
                // 10 反算最多行数，文字不压下一行图标，
                // 行距也不再被可用高度摊大。
                CGFloat minimumCellHeight = iconSide + 28.0;
                NSInteger maximumRows = (NSInteger)floor(
                    MAX(0.0, pageHeight - 10.0) / minimumCellHeight);
                rows = MIN(rows, MAX(1, maximumRows));
            } else {
                // 手机横屏紧凑不能只加行数还保持 72 图标：
                // 格高会被压到标题压住下一行图标。图标收
                // 至 62，并按图标 62 + 图文距 3 + 两行标题
                // 约 29 + 行间留白反算最多行数，保证格高
                // 至少 98、文字与下一行图标之间仍有数 pt
                // 间距。
                iconSide = MIN(iconSide, 62.0);
                CGFloat minimumCellHeight = iconSide + 36.0;
                NSInteger maximumRows = (NSInteger)floor(
                    MAX(0.0, pageHeight - 10.0) / minimumCellHeight);
                rows = MIN(rows, MAX(1, maximumRows));
            }
        }
        CGFloat iconGap = (pageWidth - edgeMargin * 2.0 -
                           iconSide * (CGFloat)columns) /
                          (CGFloat)(columns - 1);
        if (iconGap < 16.0) {
            iconSide = floor((pageWidth - edgeMargin * 2.0 -
                              16.0 * (CGFloat)(columns - 1)) /
                             (CGFloat)columns);
            iconGap = (pageWidth - edgeMargin * 2.0 -
                       iconSide * (CGFloat)columns) /
                      (CGFloat)(columns - 1);
        }
        nativeIconSide = iconSide;
        pitchX = iconSide + iconGap;
        itemWidth = pitchX;
        originX = edgeMargin - iconGap / 2.0;
        // 首行顶部留 10：减号/更新角标探出图标左上 8pt，
        // originY=0 时探出部分被滚动区上沿裁掉显示不完整。
        originY = largeScreen ? 16.0 : 10.0;
        itemHeight = largeScreen ? largePitchY
                                 : (pageHeight - originY) / (CGFloat)rows;
        pitchY = itemHeight;
    }
    NSInteger perPage = columns * rows;
    self.gridColumns = columns;
    self.gridRows = rows;
    self.gridCellWidth = pitchX;
    self.gridCellHeight = pitchY;
    self.gridOriginX = originX;
    self.gridOriginY = originY;
    self.gridItemWidth = itemWidth;
    self.gridItemHeight = itemHeight;
    self.gridNativeIconSide = nativeIconSide;
    NSInteger pageCount = self.apps.count == 0
        ? 1 : (NSInteger)ceil((double)self.apps.count / (double)perPage);
    CGFloat cellWidth = itemWidth;
    CGFloat cellHeight = itemHeight;

    __weak typeof(self) weakSelf = self;
    for (NSInteger index = 0; index < (NSInteger)self.apps.count; index++) {
        LCNPAppModel *app = self.apps[index];
        NSInteger page = index / perPage;
        NSInteger position = index % perPage;
        NSInteger row = position / columns;
        NSInteger column = position % columns;
        LCNPAppIconView *iconView = [[LCNPAppIconView alloc] initWithFrame:
            CGRectMake(page * pageWidth + originX + column * pitchX,
                       originY + row * pitchY, cellWidth, cellHeight)];
        iconView.layoutMode = layoutMode;
        iconView.nativeIconSide = nativeIconSide;
        iconView.isNativeDesktopIcon =
            layoutMode == LCNPDesktopLayoutModeNative;
        if (app.folderMemberNames.count > 1) {
            iconView.folderMembers = [self folderMembersForApp:app];
            iconView.folderDisplayName = [self folderDisplayNameForApp:app];
        }
        [iconView configureWithApp:app showsLabel:YES];
        [self applyInstallStateToIconView:iconView];
        iconView.onTap = ^(LCNPAppIconView *tapped) {
            [weakSelf handleIconTap:tapped];
        };
        iconView.onLongPressGesture = ^(LCNPAppIconView *pressed,
                                        UIGestureRecognizer *recognizer) {
            [weakSelf handleIconLongPress:pressed recognizer:recognizer];
        };
        iconView.onDragGesture = ^(LCNPAppIconView *dragged,
                                   UIGestureRecognizer *recognizer) {
            [weakSelf handleIconDrag:dragged recognizer:recognizer];
        };
        iconView.onMinusTap = ^(LCNPAppIconView *pressed) {
            [weakSelf handleMinusTapForIconView:pressed];
        };
        [self.scrollView addSubview:iconView];
        // 入层后再设编辑态（同 Dock）：编辑中重建时抖动动画挂在
        // 已上屏的层上，不被入层/离屏摘掉。
        iconView.editing = self.editingDesktop;
        [self.pageIconViews addObject:iconView];
    }

    self.scrollView.contentSize = CGSizeMake(pageWidth * pageCount, pageHeight);
    self.pageControl.numberOfPages = pageCount;
    self.emptyLabel.hidden = self.apps.count > 0;

    // restoring 必须在置位前保存：此前置位后又判
    // !didRestorePage 设置 contentOffset，恒假不可达，
    // 存的页码永远恢复不了、冷启动永远回第一页。
    BOOL restoringPage = !self.didRestorePage;
    if (restoringPage) {
        self.didRestorePage = YES;
        NSInteger stored = [[NSUserDefaults standardUserDefaults]
            integerForKey:[LCNPDefaultsPrefix stringByAppendingString:@"currentPage"]];
        self.currentPage = stored;
    }
    if (self.currentPage < 0) {
        self.currentPage = 0;
    }
    if (self.currentPage > pageCount - 1) {
        self.currentPage = pageCount - 1;
    }
    // 刷新保留当前页：只在偏移越界或未对齐整页时纠正，
    // 不把用户已翻到的第二屏拽回第一屏。
    CGFloat maxOffsetX = pageWidth * MAX(0, pageCount - 1);
    CGFloat currentX = self.scrollView.contentOffset.x;
    if (restoringPage) {
        [self.scrollView setContentOffset:
            CGPointMake(self.currentPage * pageWidth, 0.0) animated:NO];
    } else if (currentX < -0.5 || currentX > maxOffsetX + 0.5) {
        [self.scrollView setContentOffset:
            CGPointMake(self.currentPage * pageWidth, 0.0) animated:NO];
    } else if (!self.scrollView.isDragging &&
               !self.scrollView.isDecelerating && pageWidth > 0.0) {
        NSInteger nearestPage = (NSInteger)llround(currentX / pageWidth);
        nearestPage = MIN(MAX(0, nearestPage), pageCount - 1);
        self.currentPage = nearestPage;
        if (fabs(currentX - nearestPage * pageWidth) > 0.5) {
            [self.scrollView setContentOffset:
                CGPointMake(nearestPage * pageWidth, 0.0) animated:NO];
        }
    }
    [self updateCurrentPageFromScroll];
    self.pageControl.currentPage = self.currentPage;

    @try { [self rebuildDock]; } @catch (NSException *exception) {}
    [self updateSearchPillAndPageDotsAnimated:NO];
    [self scheduleIconLoading];
}

#pragma mark 图标分片加载（主线程时间预算）

- (NSArray<LCNPAppIconView *> *)folderOverlayIconViews {
    // 成员格在 overlay→content→panel→contentView→scroll→
    // memberView 深层，固定三层遍历永远够不到；递归栈收集
    // （与 refreshBlueDots 同口径）。
    NSMutableArray<LCNPAppIconView *> *result = [NSMutableArray array];
    if (self.folderOverlayView == nil) return result;
    NSMutableArray<UIView *> *stack = [NSMutableArray
        arrayWithArray:self.folderOverlayView.subviews];
    while (stack.count > 0) {
        UIView *subview = stack.lastObject;
        [stack removeLastObject];
        if ([subview isKindOfClass:[LCNPAppIconView class]]) {
            [result addObject:(LCNPAppIconView *)subview];
        }
        [stack addObjectsFromArray:subview.subviews];
    }
    return result;
}

/// 图标加载：Dock、当前页（含文件夹迷你格成员）与已打开文件夹面板
/// 是首帧可见区，重建同一轮 runloop 内同步预载完再上屏——先命中
/// 磁盘图标缓存（冷启动也直接真图标），没有才同步生成并回写磁盘，
/// 首帧不再全屏紫色占位逐个填。其余页随后分片加载：私有
/// generateIconForBundleURL 没有可后台调用的证据，生成仍留主线程，
/// 每批约 12ms 预算、批间隔约一帧让出 runloop，滚动/拖动中整批
/// 推迟，不跟触摸抢主线程。
- (void)scheduleIconLoading {
    self.iconLoadToken += 1;
    NSUInteger token = self.iconLoadToken;

    NSMutableArray<LCNPAppModel *> *queue = [NSMutableArray array];
    NSMutableSet<NSString *> *queued = [NSMutableSet set];
    void (^enqueue)(LCNPAppModel *) = ^(LCNPAppModel *app) {
        // 安装中占位格图标走源 iconURL 缓存，不走已装包图标生成。
        if (app == nil || app.customIconImage != nil ||
            [app.folderName hasPrefix:@"__LCNPInstalling__"] ||
            [app cachedIconImage] != nil) {
            return;
        }
        if (app.folderName.length > 0) {
            if ([queued containsObject:app.folderName]) {
                return;
            }
            [queued addObject:app.folderName];
        }
        [queue addObject:app];
    };

    for (LCNPAppModel *app in [self dockDisplayApps]) {
        enqueue(app);
        for (LCNPAppModel *member in [self folderMembersForApp:app]) {
            enqueue(member);
        }
    }
    NSInteger perPage = self.gridColumns > 0 && self.gridRows > 0
        ? self.gridColumns * self.gridRows
        : 4 * [self rowCountForScrollHeight:
            CGRectGetHeight(self.scrollView.bounds)];
    if (perPage > 0 && self.apps.count > 0) {
        NSInteger start = self.currentPage * perPage;
        if (start < 0) {
            start = 0;
        }
        if (start < (NSInteger)self.apps.count) {
            NSInteger end = MIN(start + perPage, (NSInteger)self.apps.count);
            for (NSInteger index = start; index < end; index++) {
                enqueue(self.apps[index]);
                // 当前页文件夹的迷你格也是首帧可见区，成员一并优先。
                NSArray<LCNPAppModel *> *members =
                    [self folderMembersForApp:self.apps[index]];
                NSInteger limit = MIN((NSInteger)members.count, 9);
                for (NSInteger memberIndex = 0;
                     memberIndex < limit; memberIndex++) {
                    enqueue(members[memberIndex]);
                }
            }
        }
    }
    for (LCNPAppIconView *memberView in
         [self folderOverlayIconViews]) {
        enqueue(memberView.app);
    }
    // 首帧可见区到此为止：队列前段同步预载，其余分片。
    NSUInteger priorityCount = queue.count;
    for (LCNPAppModel *app in self.apps) {
        enqueue(app);
        for (LCNPAppModel *member in [self folderMembersForApp:app]) {
            enqueue(member);
        }
    }

    if (queue.count == 0) {
        // 全部已缓存：重建时 configureWithApp 已按缓存上图，
        // 不再全量遍历格子刷新一遍。
        return;
    }

    // 一次性建「应用键 -> 显示它的格子」索引（只收本轮待加载的键）：
    // 之后每批只刷本批格子，不再每批遍历全部桌面/Dock/文件夹格。
    // 文件夹格同时挂在前 9 个成员键下，任一成员图标到了就刷迷你网格
    // 与智能取色（取色样本是第一个成员，refreshIconFromCache 内处理）。
    NSMutableSet<NSString *> *queuedKeys = [NSMutableSet set];
    for (LCNPAppModel *app in queue) {
        NSString *key = [self iconLoadKeyForApp:app];
        if (key.length > 0) [queuedKeys addObject:key];
    }
    NSMutableDictionary<NSString *,
        NSMutableArray<LCNPAppIconView *> *> *mutableViewsByKey =
        [NSMutableDictionary dictionary];
    void (^indexView)(LCNPAppIconView *) = ^(LCNPAppIconView *view) {
        if (view == nil) return;
        NSMutableSet<NSString *> *keys = [NSMutableSet set];
        NSString *ownKey = [self iconLoadKeyForApp:view.app];
        if (ownKey.length > 0) [keys addObject:ownKey];
        if (view.folderDisplayName != nil) {
            NSInteger limit = MIN((NSInteger)view.folderMembers.count, 9);
            for (NSInteger index = 0; index < limit; index++) {
                NSString *memberKey =
                    [self iconLoadKeyForApp:view.folderMembers[index]];
                if (memberKey.length > 0) [keys addObject:memberKey];
            }
        }
        for (NSString *key in keys) {
            if (![queuedKeys containsObject:key]) continue;
            NSMutableArray<LCNPAppIconView *> *views =
                mutableViewsByKey[key];
            if (views == nil) {
                views = [NSMutableArray array];
                mutableViewsByKey[key] = views;
            }
            if (![views containsObject:view]) [views addObject:view];
        }
    };
    for (LCNPAppIconView *view in self.pageIconViews) indexView(view);
    for (LCNPAppIconView *view in self.dockIconViews) indexView(view);
    for (LCNPAppIconView *memberView in
         [self folderOverlayIconViews]) {
        indexView(memberView);
    }
    NSDictionary<NSString *, NSArray<LCNPAppIconView *> *> *viewsByKey =
        [mutableViewsByKey copy];

    // 首帧同步预载可见区：本方法在重建同一轮 runloop 里调用，
    // 还没渲染，先把 Dock/当前页/文件夹面板图标备齐并刷上格子，
    // 首帧就是真图标。磁盘命中只是解码小图；磁盘没有才同步生成
    // （生成后回写磁盘，下次冷启动直接命中）。总预算 0.6 秒封顶，
    // 超出的留给分片加载，防应用极多时桌面迟迟不上屏。
    if (priorityCount > 0) {
        NSTimeInterval preloadStart = CACurrentMediaTime();
        NSMutableSet<NSString *> *loadedKeys = [NSMutableSet set];
        NSMutableIndexSet *doneIndexes = [NSMutableIndexSet indexSet];
        NSUInteger limit = MIN(priorityCount, queue.count);
        for (NSUInteger index = 0; index < limit; index++) {
            if (index > 0 &&
                CACurrentMediaTime() - preloadStart >= 0.6) {
                break;
            }
            LCNPAppModel *app = queue[index];
            @try {
                if (![app preloadIconFromDiskCache]) {
                    (void)[app iconImage];
                }
            } @catch (NSException *exception) {
                // 单个图标失败不挡其余图标，占位图继续显示。
            }
            [doneIndexes addIndex:index];
            NSString *key = [self iconLoadKeyForApp:app];
            if (key.length > 0) [loadedKeys addObject:key];
        }
        if (doneIndexes.count > 0) {
            [queue removeObjectsAtIndexes:doneIndexes];
        }
        if (loadedKeys.count > 0) {
            [self refreshIconViewsForLoadedKeys:loadedKeys
                                     viewsByKey:viewsByKey];
        }
    }
    if (queue.count == 0) {
        return;
    }

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf loadNextIconBatchWithToken:token
                                       queue:queue
                                  viewsByKey:viewsByKey];
    });
}

/// 图标加载的格子匹配键：folderName 为主（桌面/Dock/文件夹成员可能是
/// 不同模型对象，靠它对齐）；缺失时退应用包路径，仍没有返回 nil
/// （该应用照常生成，只是没有格子可定向刷新，等下次重建上图）。
- (NSString *)iconLoadKeyForApp:(LCNPAppModel *)app {
    if (app == nil) return nil;
    if (app.folderName.length > 0) return app.folderName;
    if (app.appURL.path.length > 0) {
        return [@"url:" stringByAppendingString:app.appURL.path];
    }
    return nil;
}

- (void)loadNextIconBatchWithToken:(NSUInteger)token
                             queue:(NSMutableArray<LCNPAppModel *> *)queue
                        viewsByKey:(NSDictionary<NSString *,
                                        NSArray<LCNPAppIconView *> *> *)viewsByKey {
    if (token != self.iconLoadToken) {
        // 已有新一轮调度（重建/开文件夹）：旧队列与旧格子索引整批作废，
        // 不生成、不刷新，防旧批次覆盖新桌面。
        return;
    }
    __weak typeof(self) weakSelf = self;
    void (^scheduleNextBatch)(void) = ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(0.016 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf loadNextIconBatchWithToken:token
                                           queue:queue
                                      viewsByKey:viewsByKey];
        });
    };
    // 触摸优先：翻页滚动/惯性/编辑拖动中整批推迟，等手停了再生成，
    // 不在滑动帧里插入图标生成抢主线程。
    if (self.scrollView.isDragging || self.scrollView.isDecelerating ||
        self.dragCloneView != nil) {
        if (queue.count > 0) scheduleNextBatch();
        return;
    }
    // 时间预算截断：每批主线程约 ≤12ms（单个图标生成不可打断，
    // 至少处理一个保证队列推进，超时在下一个之前让出）；另设每批
    // 至多 12 个键的硬上限。旧口径 8ms 预算加 50ms 空等，冷启动
    // 20 个图标要逐个填约 1.7 秒，现可见区已同步预载、其余也提速。
    NSTimeInterval batchStart = CACurrentMediaTime();
    NSInteger generated = 0;
    NSInteger scanned = 0;
    NSMutableSet<NSString *> *loadedKeys = [NSMutableSet set];
    while (queue.count > 0 && loadedKeys.count < 12) {
        if ((generated > 0 || scanned >= 16) &&
            CACurrentMediaTime() - batchStart >= 0.012) {
            break;
        }
        LCNPAppModel *app = queue.firstObject;
        [queue removeObjectAtIndex:0];
        scanned += 1;
        NSString *key = [self iconLoadKeyForApp:app];
        if ([app cachedIconImage] != nil) {
            // 已被别的路径生成好：不用再生成，但格子可能还挂占位图，
            // 仍登记本批定向刷新。
            if (key.length > 0) [loadedKeys addObject:key];
            continue;
        }
        @try {
            // 其余页也先命中磁盘缓存，解码小图比重新生成快。
            if (![app preloadIconFromDiskCache]) {
                (void)[app iconImage];
            }
        } @catch (NSException *exception) {
            // 单个图标失败不挡其余图标，占位图继续显示。
        }
        generated += 1;
        if (key.length > 0) [loadedKeys addObject:key];
    }
    if (loadedKeys.count > 0) {
        [self refreshIconViewsForLoadedKeys:loadedKeys
                                 viewsByKey:viewsByKey];
    }
    if (queue.count > 0) {
        scheduleNextBatch();
    }
}

/// 只刷新本批图标涉及的格子（桌面/Dock/文件夹迷你格/文件夹面板），
/// 同一格被多个成员键命中只刷一次；刷新前核对格子仍显示该应用或
/// 其文件夹成员，防索引建好后格子已换应用时串格。
/// refreshIconFromCache 内部照旧换真图标并更新智能取色，不动取色逻辑。
- (void)refreshIconViewsForLoadedKeys:(NSSet<NSString *> *)loadedKeys
                           viewsByKey:(NSDictionary<NSString *,
                                        NSArray<LCNPAppIconView *> *> *)viewsByKey {
    NSMutableSet<LCNPAppIconView *> *refreshed = [NSMutableSet set];
    for (NSString *key in loadedKeys) {
        for (LCNPAppIconView *view in viewsByKey[key] ?: @[]) {
            if ([refreshed containsObject:view]) continue;
            BOOL matches =
                [[self iconLoadKeyForApp:view.app] isEqualToString:key];
            if (!matches && view.folderDisplayName != nil) {
                NSInteger limit =
                    MIN((NSInteger)view.folderMembers.count, 9);
                for (NSInteger index = 0; index < limit && !matches;
                     index++) {
                    matches = [[self iconLoadKeyForApp:
                        view.folderMembers[index]] isEqualToString:key];
                }
            }
            if (!matches) continue;
            [refreshed addObject:view];
            [view refreshIconFromCache];
        }
    }
}

#pragma mark Dock

- (void)rebuildDock {
    @try {
        for (LCNPAppIconView *iconView in self.dockIconViews) {
            [iconView removeFromSuperview];
        }
        [self.dockIconViews removeAllObjects];
        NSArray<LCNPAppModel *> *dockApps = [self dockDisplayApps];
        CGFloat dockWidth = CGRectGetWidth(self.dockView.bounds);
        CGFloat dockHeight = CGRectGetHeight(self.dockView.bounds);
        if (dockWidth <= 0.0 || dockHeight <= 0.0) {
            return;
        }
        CGFloat slotWidth = dockWidth / 4.0;
        __weak typeof(self) weakSelf = self;
        for (NSInteger index = 0; index < (NSInteger)dockApps.count; index++) {
            LCNPAppModel *app = dockApps[index];
            LCNPAppIconView *iconView = [[LCNPAppIconView alloc]
                initWithFrame:CGRectMake(index * slotWidth, 0.0,
                                         slotWidth, dockHeight)];
            iconView.nativeIconSide = 60.0;
            if (app.folderMemberNames.count > 1) {
                iconView.folderMembers = [self folderMembersForApp:app];
                iconView.folderDisplayName =
                    [self folderDisplayNameForApp:app];
            }
            [iconView configureWithApp:app showsLabel:NO];
            [self applyInstallStateToIconView:iconView];
            [iconView refreshIconFromCache];
            iconView.userInteractionEnabled = YES;
            iconView.onTap = ^(LCNPAppIconView *tapped) {
                [weakSelf handleIconTap:tapped];
            };
            iconView.onLongPressGesture =
                ^(LCNPAppIconView *pressed, UIGestureRecognizer *recognizer) {
                [weakSelf handleIconLongPress:pressed recognizer:recognizer];
            };
            iconView.onDragGesture =
                ^(LCNPAppIconView *dragged, UIGestureRecognizer *recognizer) {
                [weakSelf handleIconDrag:dragged recognizer:recognizer];
            };
            iconView.onMinusTap = ^(LCNPAppIconView *tapped) {
                [weakSelf handleMinusTapForIconView:tapped];
            };
            [self.dockView.contentView addSubview:iconView];
            // 入层后再设编辑态，抖动动画挂在已上屏的层上；
            // 商店/设置同普通应用抖动可拖，只是无减号不可删。
            iconView.editing = self.editingDesktop;
            [self.dockIconViews addObject:iconView];
        }
    } @catch (NSException *exception) {
    }
}

/// 分页滚动开关统一重算：搜索层/文件夹层/拖动/切页任一状态变化后都调用，
/// 不能只靠下一次 layout——搜索层隐藏后若不重跑 layout，scrollEnabled
/// 会残留 NO，表现为圆点变回搜索后左右滑不动。
- (void)updateDesktopScrollEnabled {
    if (self.scrollView == nil) return;
    self.searchOverlayView.userInteractionEnabled =
        !self.searchOverlayView.hidden;
    BOOL enabled = self.dragCloneView == nil && self.selectedTab == 0 &&
        self.searchOverlayView.hidden && self.folderOverlayView == nil;
    self.scrollView.scrollEnabled = enabled;
    self.scrollView.panGestureRecognizer.enabled =
        enabled;
}

- (void)saveCurrentPage {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setInteger:self.currentPage
                  forKey:[LCNPDefaultsPrefix stringByAppendingString:@"currentPage"]];
    // 不 synchronize：系统会自动落盘，同步刷盘挡启动动画。
}

- (void)updateCurrentPageFromScroll {
    CGFloat pageWidth = CGRectGetWidth(self.scrollView.bounds);
    if (pageWidth <= 0) {
        return;
    }
    NSInteger page = (NSInteger)lround(self.scrollView.contentOffset.x / pageWidth);
    NSInteger maximum = MAX(0, self.pageControl.numberOfPages - 1);
    page = MAX(0, MIN(page, maximum));
    self.currentPage = page;
    self.pageControl.currentPage = page;
}

- (void)updateSearchPillAndPageDotsAnimated:(BOOL)animated {
    BOOL searchEnabled = [LCNPSettings searchEnabled];
    BOOL multiplePages = self.pageControl.numberOfPages > 1;
    void (^changes)(void) = ^{
        if (!searchEnabled) {
            self.searchPillView.alpha = 0.0;
            self.searchPillView.hidden = YES;
            self.searchPillView.userInteractionEnabled = NO;
            self.pageControl.alpha = multiplePages ? 1.0 : 0.0;
            self.pageControl.userInteractionEnabled = multiplePages;
        } else {
            self.pageControl.alpha = 0.0;
            self.pageControl.userInteractionEnabled = NO;
            self.searchPillView.hidden = NO;
            self.searchPillView.userInteractionEnabled = YES;
            self.searchPillView.alpha = 1.0;
            self.searchPillView.transform = CGAffineTransformIdentity;
        }
    };
    if (animated && !UIAccessibilityIsReduceMotionEnabled()) {
        [UIView animateWithDuration:0.22 delay:0
            options:UIViewAnimationOptionAllowUserInteraction |
                    UIViewAnimationOptionBeginFromCurrentState
            animations:changes completion:^(BOOL finished) {
            [self updateDesktopScrollEnabled];
        }];
    } else {
        changes();
    }
    // 搜索恢复的当下就解锁分页，不等动画完成/layout。
    [self updateDesktopScrollEnabled];
}
- (void)showPageDotsForPaging {
    if (self.pageControl.numberOfPages <= 1 ||
        ![LCNPSettings searchEnabled]) {
        [self updateSearchPillAndPageDotsAnimated:NO];
        return;
    }
    self.searchRestoreToken += 1;
    // 先断搜索胶囊点按、开圆点点按，再淡入淡出：同槽点圆点切页，
    // 不能落到还没藏起的搜索胶囊上误开搜索层锁死滚动。
    self.searchPillView.userInteractionEnabled = NO;
    self.pageControl.userInteractionEnabled = YES;
    [self.contentView bringSubviewToFront:self.searchPillView];
    [self.contentView bringSubviewToFront:self.pageControl];
    [UIView animateWithDuration:0.18 delay:0
        options:UIViewAnimationOptionAllowUserInteraction |
                UIViewAnimationOptionBeginFromCurrentState
        animations:^{
        self.searchPillView.alpha = 0.0;
        self.pageControl.alpha = 1.0;
    } completion:^(BOOL finished) {
        if (self.pageControl.alpha > 0.5) {
            self.searchPillView.hidden = YES;
            self.searchPillView.userInteractionEnabled = NO;
        }
        [self updateDesktopScrollEnabled];
    }];
    [self updateDesktopScrollEnabled];
}
- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView {
    if (scrollView != self.scrollView) return;
    [self showPageDotsForPaging];
}
- (void)restoreSearchPillSoon {
    NSUInteger token = ++self.searchRestoreToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (token != self.searchRestoreToken ||
            self.scrollView.isDragging || self.scrollView.isDecelerating) return;
        [self updateSearchPillAndPageDotsAnimated:YES];
    });
}
- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (scrollView.tag == 7001) {
        CGFloat pageWidth = CGRectGetWidth(scrollView.bounds);
        if (pageWidth > 0) {
            NSInteger page = (NSInteger)lround(
                scrollView.contentOffset.x / pageWidth);
            page = MAX(0, MIN(page, self.folderPageControl.numberOfPages - 1));
            self.folderPageControl.currentPage = page;
        }
        return;
    }
    if (scrollView == self.scrollView) {
        [self updateCurrentPageFromScroll];
        // willBeginDragging 偶尔不来（图标手势接管后滚动等）时，
        // 只要正在拖/减速就把搜索变圆点，不靠单一回调。
        if ((scrollView.isDragging || scrollView.isDecelerating) &&
            self.pageControl.alpha < 1.0) {
            [self showPageDotsForPaging];
        }
    }
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    if (scrollView == self.scrollView) {
        [self updateCurrentPageFromScroll];
        [self saveCurrentPage];
        [self restoreSearchPillSoon];
    }
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView
                  willDecelerate:(BOOL)decelerate {
    if (scrollView == self.scrollView && !decelerate) {
        [self updateCurrentPageFromScroll];
        [self saveCurrentPage];
        [self restoreSearchPillSoon];
    }
}

- (void)scrollViewDidEndScrollingAnimation:(UIScrollView *)scrollView {
    if (scrollView == self.scrollView) {
        [self updateCurrentPageFromScroll];
        [self saveCurrentPage];
        [self restoreSearchPillSoon];
    }
}

- (void)handlePageControlChanged:(UIPageControl *)sender {
    CGFloat pageWidth = CGRectGetWidth(self.scrollView.bounds);
    if (pageWidth <= 0) return;
    self.currentPage = sender.currentPage;
    [self showPageDotsForPaging];
    [self updateDesktopScrollEnabled];
    [self.scrollView setContentOffset:CGPointMake(sender.currentPage * pageWidth, 0.0)
                             animated:YES];
    [self saveCurrentPage];
    [self restoreSearchPillSoon];
}

- (CGRect)frameInWindowForIconView:(LCNPAppIconView *)iconView {
    if (iconView == nil || self.view.window == nil) {
        return CGRectZero;
    }
    CGRect frame = [iconView convertRect:[iconView iconImageFrameInBounds] toView:nil];
    CGRect windowBounds = self.view.window.bounds;
    if (CGRectIsEmpty(frame) || !CGRectIntersectsRect(frame, windowBounds)) {
        return CGRectZero;
    }
    return frame;
}

- (CGRect)iconFrameForApp:(LCNPAppModel *)app {
    if (app == nil) {
        return CGRectZero;
    }
    for (LCNPAppIconView *iconView in self.pageIconViews) {
        if ([iconView.app.folderName isEqualToString:app.folderName]) {
            CGRect frame = [self frameInWindowForIconView:iconView];
            if (!CGRectIsEmpty(frame)) {
                return frame;
            }
            break;
        }
    }
    for (LCNPAppIconView *iconView in self.dockIconViews) {
        if ([iconView.app.folderName isEqualToString:app.folderName]) {
            return [self frameInWindowForIconView:iconView];
        }
    }
    return CGRectZero;
}

- (CGRect)dockFrameInWindow {
    if (self.view.window == nil || self.dockView == nil) {
        return CGRectZero;
    }
    return [self.dockView convertRect:self.dockView.bounds toView:nil];
}

#pragma mark 长按菜单

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    if (gestureRecognizer == self.folderBlankTapGesture) {
        if (self.folderOverlayView == nil ||
            self.folderOverlayContentView == nil) {
            return NO;
        }
        // 面板外空白命中全屏 content 本身；面板内空白命中面板/
        // 分页 scroll（tag 7002/7001）或其玻璃子层。成员图标与
        // 控件（标题输入框、三点菜单钮）在祖先链上先被认出并
        // 挡掉，保证点应用打开、长按菜单、改名都不受影响；
        // 分页滑动时 tap 自然失败，不抢 scroll 的 pan。
        BOOL inPanelBlank = NO;
        UIView *view = touch.view;
        while (view != nil && view != self.folderOverlayContentView) {
            if ([view isKindOfClass:[LCNPAppIconView class]] ||
                [view isKindOfClass:[UIControl class]]) {
                return NO;
            }
            if (view.tag == 7001 || view.tag == 7002) {
                inPanelBlank = YES;
            }
            view = view.superview;
        }
        return touch.view == self.folderOverlayContentView || inPanelBlank;
    }
    // 搜索层淡出被打断时 hidden 可能残留 NO（alpha 已 0、触摸已断）：
    // 自愈成真隐藏，否则空白长按被永久挡掉、长按桌面不抖动。
    if (!self.searchOverlayView.hidden &&
        self.searchOverlayView.alpha < 0.01 &&
        !self.searchOverlayView.userInteractionEnabled) {
        self.searchOverlayView.hidden = YES;
        [self updateDesktopScrollEnabled];
    }
    if (!self.searchOverlayView.hidden || self.selectedTab != 0) {
        return NO;
    }
    if (gestureRecognizer == self.editBlankTapGesture) {
        // 点空白退出编辑：只在编辑中、且没在拖动时接收。
        if (!self.editingDesktop || self.dragCloneView != nil) {
            return NO;
        }
    }
    // 编辑中空白长按也接收：编辑标志残留但抖动动画已被前台恢复/
    // 重建摘掉时，长按空白负责把全部抖动重启（见 handleBlankLongPress），
    // 不能在这里挡掉，否则表现为长按桌面所有软件不跳动。
    UIView *view = touch.view;
    while (view != nil && view != self.view) {
        if ([view isKindOfClass:[LCNPAppIconView class]] ||
            [view isKindOfClass:[UIControl class]] ||
            view == self.searchPillView || view == self.appCountView ||
            view == self.dockView ||
            view == self.pageControl ||
            view == self.folderOverlayView) {
            return NO;
        }
        view = view.superview;
    }
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:
        (UIGestureRecognizer *)otherGestureRecognizer {
    // 空白长按与分页 pan 并行：手指微动时 pan 先识别会把长按打失败，
    // 表现为长按空白不抖动；长按成立进编辑，左右滑仍走翻页。
    if ([gestureRecognizer isKindOfClass:
            [UILongPressGestureRecognizer class]] &&
        (gestureRecognizer.view == self.view ||
         gestureRecognizer.view == self.scrollView) &&
        otherGestureRecognizer == self.scrollView.panGestureRecognizer) {
        return YES;
    }
    // 其余分页滚动与图标手势不并行：左右滑优先翻页。
    return NO;
}

#pragma mark 长按玻璃菜单（原生液态玻璃，选项保持原有）

/// 菜单项字典：title / symbol / destructive / checked / handler。
- (void)showGlassMenuForIconView:(LCNPAppIconView *)iconView
                         actions:(NSArray<NSDictionary *> *)actions {
    [self dismissLongPressMenuAnimated:NO];
    if (actions.count == 0) return;
    UIView *overlay = [[UIView alloc] initWithFrame:self.view.bounds];
    overlay.backgroundColor = [UIColor clearColor];
    // 原生口径：桌面整层盖一层变暗（不模糊），选中图标克隆
    // 浮在暗层之上从暗变亮带阴影，菜单紧贴图标上方小间距。
    UIView *backdrop = [[UIView alloc] initWithFrame:overlay.bounds];
    backdrop.tag = 7301; // 收起反向动画按 tag 取回各层
    backdrop.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.28];
    backdrop.alpha = 0.0;
    backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                UIViewAutoresizingFlexibleHeight;
    [overlay addSubview:backdrop];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleGlassMenuBackdropTap:)];
    [backdrop addGestureRecognizer:tap];

    // overlay 是 self.view 的子视图，锚点必须换算到 self.view
    // 坐标；用 window 坐标会让菜单整体偏移、压住图标。
    CGRect iconFrame = [iconView convertRect:[iconView iconImageFrameInBounds]
                                      toView:self.view];
    // 当前图标克隆原位浮在暗层之上，先随桌面一起暗、再变亮放大。
    // 外层容器只承载阴影（不裁剪），内层图标按原图标圆角裁剪；
    // 同一层既裁剪又投影会把阴影裁掉，不裁剪图标图又是正方形。
    // 圆角一律按图标边长比例（原生 0.225），不分桌面/Dock/卡片，
    // 免得非原生标记时克隆退回小圆角看着像正方形。
    CGFloat cloneRadius = CGRectGetWidth(iconFrame) * 0.225;
    UIView *clone = [[UIView alloc] initWithFrame:iconFrame];
    clone.backgroundColor = [UIColor clearColor];
    clone.clipsToBounds = NO;
    clone.layer.masksToBounds = NO;
    clone.userInteractionEnabled = NO;
    clone.tag = 7302;
    // 阴影单独一层圆角黑底承载：外层容器 clear 又无内容时
    // layer 阴影在真机上不显形，必须有实底圆角层投影；
    // 黑底与图标同框同圆角，被图标盖住，只露投影。
    UIView *cloneShadow = [[UIView alloc] initWithFrame:clone.bounds];
    cloneShadow.backgroundColor = [UIColor blackColor];
    cloneShadow.layer.cornerRadius = cloneRadius;
    cloneShadow.layer.cornerCurve = kCACornerCurveContinuous;
    cloneShadow.layer.shadowColor = [UIColor blackColor].CGColor;
    cloneShadow.layer.shadowOpacity = 0.50;
    cloneShadow.layer.shadowRadius = 20.0;
    cloneShadow.layer.shadowOffset = CGSizeMake(0, 12);
    cloneShadow.layer.shadowPath = [UIBezierPath
        bezierPathWithRoundedRect:cloneShadow.bounds
                     cornerRadius:cloneRadius].CGPath;
    cloneShadow.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                   UIViewAutoresizingFlexibleHeight;
    cloneShadow.userInteractionEnabled = NO;
    cloneShadow.tag = 7305;
    [clone addSubview:cloneShadow];
    UIImageView *cloneIcon = [[UIImageView alloc] initWithFrame:clone.bounds];
    cloneIcon.image = [iconView currentIconImage] ?:
        [iconView.app cachedIconImage] ?: [iconView.app iconImage];
    cloneIcon.contentMode = UIViewContentModeScaleAspectFill;
    cloneIcon.clipsToBounds = YES;
    cloneIcon.layer.cornerRadius = cloneRadius;
    cloneIcon.layer.cornerCurve = kCACornerCurveContinuous;
    cloneIcon.layer.masksToBounds = YES;
    // 显式圆角 mask 双保险：只靠 cornerRadius 时图标图四角
    // 在真机上仍露方角，mask 按圆角路径硬裁。
    CAShapeLayer *cloneMask = [CAShapeLayer layer];
    cloneMask.path = [UIBezierPath
        bezierPathWithRoundedRect:cloneIcon.bounds
                     cornerRadius:cloneRadius].CGPath;
    cloneIcon.layer.mask = cloneMask;
    cloneIcon.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                 UIViewAutoresizingFlexibleHeight;
    cloneIcon.userInteractionEnabled = NO;
    [clone addSubview:cloneIcon];
    // 变亮层：先盖一层与桌面同浓度的暗色（图标从暗起步），
    // 弹出时暗层渐退，图标由暗变亮。
    UIView *highlight = [[UIView alloc] initWithFrame:clone.bounds];
    highlight.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.28];
    highlight.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                 UIViewAutoresizingFlexibleHeight;
    highlight.userInteractionEnabled = NO;
    highlight.layer.cornerRadius = cloneRadius;
    highlight.layer.cornerCurve = kCACornerCurveContinuous;
    highlight.layer.masksToBounds = YES;
    CAShapeLayer *highlightMask = [CAShapeLayer layer];
    highlightMask.path = [UIBezierPath
        bezierPathWithRoundedRect:highlight.bounds
                     cornerRadius:cloneRadius].CGPath;
    highlight.layer.mask = highlightMask;
    highlight.alpha = 1.0;
    highlight.tag = 7304;
    [clone addSubview:highlight];
    // 克隆图标同样带白色光泽，与桌面原图标一致；盖在暗层
    // 之上，变亮时边缘光不被压暗。文件夹只留边缘光。
    LCNPIconGlossView *cloneGloss =
        [[LCNPIconGlossView alloc] initWithFrame:clone.bounds];
    cloneGloss.glossCornerRadius = cloneRadius;
    cloneGloss.sheenEnabled = iconView.folderDisplayName == nil;
    cloneGloss.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                  UIViewAutoresizingFlexibleHeight;
    [clone addSubview:cloneGloss];
    [overlay addSubview:clone];

    CGFloat width = CGRectGetWidth(self.view.bounds);
    // 照 iOS 原生长按菜单收小：宽 240、行高 44；全部项完整
    // 显示，不设滚动、不露滚动条（原 264×56 整体偏大）。
    CGFloat panelWidth = MIN(width - 32.0, 240.0);
    CGFloat rowHeight = 44.0;
    // 横向贴图标对齐（原生口径）：图标在左半屏菜单左缘对齐图标左缘，
    // 在右半屏右缘对齐图标右缘，不居中悬空。
    CGFloat panelX = CGRectGetMidX(iconFrame) <= width / 2.0
        ? CGRectGetMinX(iconFrame)
        : CGRectGetMaxX(iconFrame) - panelWidth;
    panelX = LCNPClamp(panelX, 16.0, MAX(16.0, width - panelWidth - 16.0));
    // 纵向灵活应变：优先在图标上方弹出，与放大后的图标只留约 3
    // 小间距；上方空间装不下全部项时（如上面几排软件）改到图标
    // 下面显示，不再硬塞上方压住选中图标。上下都装不下时选
    // 空间大的一侧并缩小行高塞进该侧，全部项一次显示全、
    // 不滚动，且菜单绝不遮挡选中图标、图标完整露出。
    CGFloat cloneScale = 1.10;
    CGRect scaledIconFrame = CGRectInset(
        iconFrame,
        -CGRectGetWidth(iconFrame) * (cloneScale - 1.0) / 2.0,
        -CGRectGetHeight(iconFrame) * (cloneScale - 1.0) / 2.0);
    CGFloat gap = 3.0;
    CGFloat topLimit = 8.0;
    CGFloat bottomLimit = CGRectGetHeight(self.view.bounds) - 8.0;
    CGFloat aboveBottom = CGRectGetMinY(scaledIconFrame) - gap;
    CGFloat aboveSpace = MAX(0.0, aboveBottom - topLimit);
    CGFloat belowTop = CGRectGetMaxY(scaledIconFrame) + gap;
    CGFloat belowSpace = MAX(0.0, bottomLimit - belowTop);
    CGFloat preferredPanelHeight =
        rowHeight * (CGFloat)actions.count + 12.0;
    BOOL placeAbove;
    if (preferredPanelHeight <= aboveSpace) {
        placeAbove = YES;
    } else if (preferredPanelHeight <= belowSpace) {
        placeAbove = NO;
    } else {
        placeAbove = aboveSpace >= belowSpace;
    }
    CGFloat availableSpace = placeAbove ? aboveSpace : belowSpace;
    if (actions.count > 0 && preferredPanelHeight > availableSpace) {
        // 缩行高精确塞进所选一侧，保证不越界、不压图标。
        rowHeight = MAX(20.0,
            floor((availableSpace - 12.0) / (CGFloat)actions.count));
        if (rowHeight * (CGFloat)actions.count + 12.0 > availableSpace) {
            rowHeight = (availableSpace - 12.0) / (CGFloat)actions.count;
        }
    }
    CGFloat panelHeight = rowHeight * (CGFloat)actions.count + 12.0;
    CGFloat panelY = placeAbove ? aboveBottom - panelHeight : belowTop;
    panelY = LCNPClamp(panelY, topLimit,
                       MAX(topLimit, bottomLimit - panelHeight));

    UIVisualEffectView *panel = LCNPStyleGlass(LCNPCreateLiquidGlassView(LCNPStyleCorner(28.0)));
    // 缩放锚点落在靠图标一侧，菜单像从图标处长出来（原生口径）。
    CGFloat anchorX = panelWidth > 0.0
        ? LCNPClamp((CGRectGetMidX(iconFrame) - panelX) / panelWidth,
                    0.0, 1.0)
        : 0.5;
    CGFloat anchorY = placeAbove ? 1.0 : 0.0;
    panel.layer.anchorPoint = CGPointMake(anchorX, anchorY);
    panel.frame = CGRectMake(panelX, panelY, panelWidth, panelHeight);
    panel.layer.shadowColor = [UIColor blackColor].CGColor;
    panel.layer.shadowOpacity = 0.24;
    panel.layer.shadowRadius = 24.0;
    panel.layer.shadowOffset = CGSizeMake(0, 10);
    panel.tag = 7303;
    [overlay addSubview:panel];

    // 普通容器承载全部行，不滚动、没有滚动条。
    UIView *menuContent = [[UIView alloc]
        initWithFrame:CGRectMake(0.0, 6.0, panelWidth, panelHeight - 12.0)];
    [panel.contentView addSubview:menuContent];

    __weak typeof(self) weakSelf = self;
    for (NSInteger index = 0; index < (NSInteger)actions.count; index++) {
        NSDictionary *action = actions[index];
        BOOL destructive = [action[@"destructive"] boolValue];
        UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
        row.frame = CGRectMake(6.0, index * rowHeight,
                               panelWidth - 12.0, rowHeight);
        row.tag = index;
        row.accessibilityLabel = action[@"title"];
        CGFloat symbolHeight = MIN(24.0, rowHeight - 10.0);
        UIImageView *symbolView = [[UIImageView alloc]
            initWithFrame:CGRectMake(14.0, (rowHeight - symbolHeight) / 2.0,
                                     26.0, symbolHeight)];
        symbolView.contentMode = UIViewContentModeScaleAspectFit;
        symbolView.tintColor = destructive ? [UIColor systemRedColor]
                                           : [UIColor labelColor];
        UIImageSymbolConfiguration *configuration =
            [UIImageSymbolConfiguration
                configurationWithPointSize:(rowHeight < 40.0 ? 18.0 : 20.0)
                                    weight:UIImageSymbolWeightRegular];
        symbolView.image =
            [UIImage systemImageNamed:action[@"symbol"] ?: @"app"
                    withConfiguration:configuration];

        symbolView.userInteractionEnabled = NO;
        [row addSubview:symbolView];
        UILabel *label = [[UILabel alloc]
            initWithFrame:CGRectMake(52.0, 0.0, panelWidth - 92.0,
                                     rowHeight)];
        label.text = action[@"title"];
        label.font = [UIFont systemFontOfSize:(rowHeight < 40.0 ? 15.0 : 17.0)];
        label.textColor = destructive ? [UIColor systemRedColor]
                                      : [UIColor labelColor];
        label.numberOfLines = 1;
        label.lineBreakMode = NSLineBreakByTruncatingTail;
        label.userInteractionEnabled = NO;
        [row addSubview:label];
        if ([action[@"checked"] boolValue]) {
            UILabel *check = [[UILabel alloc]
                initWithFrame:CGRectMake(panelWidth - 38.0, 0.0, 24.0,
                                         rowHeight)];
            check.text = @"✓";
            check.font = [UIFont systemFontOfSize:(rowHeight < 40.0 ? 15.0 : 17.0)
                                           weight:UIFontWeightSemibold];
            check.textColor = [UIColor systemBlueColor];
            check.textAlignment = NSTextAlignmentCenter;
            check.userInteractionEnabled = NO;
            [row addSubview:check];
        }
        if (index < (NSInteger)actions.count - 1) {
            UIView *separator = [[UIView alloc] initWithFrame:
                CGRectMake(52.0, rowHeight - 0.5, panelWidth - 64.0, 0.5)];
            separator.backgroundColor =
                [UIColor colorWithWhite:0.0 alpha:0.10];
            separator.userInteractionEnabled = NO;
            [row addSubview:separator];
        }
        void (^handler)(void) = action[@"handler"];
        [row addAction:[UIAction actionWithHandler:
            ^(__kindof UIAction *uiAction) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            // 长按手指未松开时的触摸不算点菜单行（防拖动误判
            // 第一行「编辑主屏幕」），菜单留着等松手后点。
            if (strongSelf.longPressTouchActive) return;
            [strongSelf dismissLongPressMenuAnimated:YES];
            if (handler != nil) handler();
        }] forControlEvents:UIControlEventTouchUpInside];
        [menuContent addSubview:row];
    }

    [self.view addSubview:overlay];
    [self.view bringSubviewToFront:overlay];
    self.longPressMenuOverlayView = overlay;
    // 原生触感：菜单浮起时一记轻震（同 iOS 长按预览）。
    [[[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    if (UIAccessibilityIsReduceMotionEnabled()) {
        backdrop.alpha = 1.0;
        clone.transform = CGAffineTransformMakeScale(cloneScale, cloneScale);
        highlight.alpha = 0.0;
    } else {
        // 原生过渡：桌面暗层渐入，当前图标暗层渐退由暗变亮、
        // 放大浮起、阴影渐显；菜单晚 50ms 从靠图标一侧锚点弹簧
        // 长出来（缩小+贴近图标起步，展开到定位，轻微过冲）。
        panel.alpha = 0.0;
        panel.transform = CGAffineTransformConcat(
            CGAffineTransformMakeScale(0.80, 0.80),
            CGAffineTransformMakeTranslation(0.0, placeAbove ? 14.0 : -14.0));
        clone.transform = CGAffineTransformIdentity;
        cloneShadow.layer.shadowOpacity = 0.0;
        panel.layer.shadowOpacity = 0.0;
        CABasicAnimation *cloneShadowAnim =
            [CABasicAnimation animationWithKeyPath:@"shadowOpacity"];
        cloneShadowAnim.fromValue = @0.0;
        cloneShadowAnim.toValue = @0.50;
        cloneShadowAnim.duration = 0.35;
        [cloneShadow.layer addAnimation:cloneShadowAnim
                                 forKey:@"lcnpMenuShadow"];
        cloneShadow.layer.shadowOpacity = 0.50;
        CABasicAnimation *panelShadow =
            [CABasicAnimation animationWithKeyPath:@"shadowOpacity"];
        panelShadow.fromValue = @0.0;
        panelShadow.toValue = @0.24;
        panelShadow.duration = 0.40;
        panelShadow.beginTime = CACurrentMediaTime() + 0.05;
        panelShadow.fillMode = kCAFillModeBackwards;
        [panel.layer addAnimation:panelShadow forKey:@"lcnpMenuShadow"];
        panel.layer.shadowOpacity = 0.24;
        [UIView animateWithDuration:0.38 delay:0
             usingSpringWithDamping:0.78 initialSpringVelocity:0.25
                            options:UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            // 桌面变暗，图标由暗变亮放大浮起（中心不动）。
            backdrop.alpha = 1.0;
            clone.transform = CGAffineTransformMakeScale(cloneScale, cloneScale);
            highlight.alpha = 0.0;
        } completion:nil];
        [UIView animateWithDuration:0.42 delay:0.05
             usingSpringWithDamping:0.80 initialSpringVelocity:0.35
                            options:UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            panel.alpha = 1.0;
            panel.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
}

- (void)handleGlassMenuBackdropTap:(UITapGestureRecognizer *)recognizer {
    if (self.longPressTouchActive) return;
    [self dismissLongPressMenuAnimated:YES];
}

- (void)dismissLongPressMenuAnimated:(BOOL)animated {
    [self dismissLongPressMenuAnimated:animated hideClone:NO];
}

- (void)dismissLongPressMenuAnimated:(BOOL)animated hideClone:(BOOL)hideClone {
    UIView *overlay = self.longPressMenuOverlayView;
    if (overlay == nil) return;
    self.longPressMenuOverlayView = nil;
    if (animated && !UIAccessibilityIsReduceMotionEnabled()) {
        // 收起走弹出反向：菜单缩回靠图标一侧锚点并贴近图标
        // 淡出、图标克隆重新变暗落回原大小、桌面暗层渐退。
        // 打断弹出动画时从当前状态接续。
        UIView *backdrop = nil;
        UIView *clone = nil;
        UIView *panel = nil;
        for (UIView *subview in overlay.subviews) {
            if (subview.tag == 7301) backdrop = subview;
            else if (subview.tag == 7302) clone = subview;
            else if (subview.tag == 7303) panel = subview;
        }
        BOOL placeAbove = panel != nil && clone != nil &&
            CGRectGetMidY(panel.frame) < CGRectGetMidY(clone.frame);
        if (hideClone) {
            // 转拖动时拖动克隆已接管图标：菜单克隆立刻摘掉，
            // 只让菜单面板/暗层丝滑收起，原位不留重复图标。
            [clone removeFromSuperview];
            clone = nil;
        }
        void (^fadeShadow)(UIView *) = ^(UIView *layered) {
            if (layered == nil) return;
            CABasicAnimation *shadow =
                [CABasicAnimation animationWithKeyPath:@"shadowOpacity"];
            shadow.fromValue = @(layered.layer.shadowOpacity);
            shadow.toValue = @0.0;
            shadow.duration = 0.24;
            [layered.layer addAnimation:shadow forKey:@"lcnpMenuShadow"];
            layered.layer.shadowOpacity = 0.0;
        };
        fadeShadow([clone viewWithTag:7305]);
        fadeShadow(panel);
        [UIView animateWithDuration:0.24 delay:0
             usingSpringWithDamping:0.90 initialSpringVelocity:0.1
                            options:UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            backdrop.alpha = 0.0;
            [clone viewWithTag:7304].alpha = 1.0;
            clone.transform = CGAffineTransformIdentity;
            panel.alpha = 0.0;
            panel.transform = CGAffineTransformConcat(
                CGAffineTransformMakeScale(0.80, 0.80),
                CGAffineTransformMakeTranslation(
                    0.0, placeAbove ? 14.0 : -14.0));
        } completion:^(BOOL finished) {
            [overlay removeFromSuperview];
        }];
    } else {
        [overlay removeFromSuperview];
    }
}

#pragma mark 长按应用：删除 / 编辑拖动

/// 长按应用先出原生玻璃菜单（原有选项不变，只换玻璃样式）；
/// 菜单里「编辑主屏幕」才进全部抖动。长按后直接拖动也进编辑拖动。
/// 长按空白才直接全部抖动编辑。编辑中长按拖动，背景不模糊。
- (void)handleIconLongPress:(LCNPAppIconView *)iconView
                 recognizer:(UIGestureRecognizer *)recognizer {
    @try {
        if (iconView == nil || iconView.app == nil || self.launching ||
            self.folderOverlayView != nil) {
            return;
        }
        if (recognizer.state == UIGestureRecognizerStateBegan) {
            self.longPressTouchActive = YES;
        } else if (recognizer.state == UIGestureRecognizerStateEnded ||
                   recognizer.state == UIGestureRecognizerStateCancelled ||
                   recognizer.state == UIGestureRecognizerStateFailed) {
            // 下一帧再清：同一次触摸的抬起事件先全部派发完，
            // 菜单行接不到这次抬起；之后的新点按正常生效。
            __weak typeof(self) weakSelf = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                weakSelf.longPressTouchActive = NO;
            });
        }
        // 下载/安装中不进拖动、不能删应用/挪位；长按只出
        // 取消更新菜单（照原生），安装中不给取消防装一半。
        if (iconView.installState != nil) {
            if (recognizer.state == UIGestureRecognizerStateBegan &&
                !self.editingDesktop) {
                self.longPressMenuStartPoint =
                    [recognizer locationInView:self.view];
                [self showInstallStateMenuForIconView:iconView];
            }
            return;
        }
        CGPoint point = [recognizer locationInView:self.view];
        if (recognizer.state == UIGestureRecognizerStateBegan) {
            if (self.editingDesktop) {
                [self beginDragForIconView:iconView atPoint:point];
            } else {
                self.longPressMenuStartPoint = point;
                [self showLongPressDeleteSheetForIconView:iconView];
            }
            return;
        }
        if (recognizer.state == UIGestureRecognizerStateChanged) {
            if (self.dragCloneView != nil) {
                [self updateDragAtPoint:point];
            } else if (self.longPressMenuOverlayView != nil &&
                       hypot(point.x - self.longPressMenuStartPoint.x,
                             point.y - self.longPressMenuStartPoint.y) > 8.0) {
                // 长按后拖动：丝滑收菜单，同时进全部抖动编辑并
                // 直接拖这个图标（同点编辑主屏幕，其余减号+抖动）。
                // 菜单克隆立刻摘掉防原位重复；拖动偏移按长按
                // 起点算并立刻跟手，图标不先卡住再跳一截。
                [self dismissLongPressMenuAnimated:YES hideClone:YES];
                self.deferEditRebuild = YES;
                [self enterEditMode];
                self.deferEditRebuild = NO;
                [self beginDragForIconView:iconView
                                   atPoint:self.longPressMenuStartPoint];
                [self updateDragAtPoint:point];
            }
        } else if (recognizer.state == UIGestureRecognizerStateEnded ||
                   recognizer.state == UIGestureRecognizerStateCancelled ||
                   recognizer.state == UIGestureRecognizerStateFailed) {
            if (self.dragCloneView != nil &&
                (self.dragSourceIconView == iconView ||
                 [self.draggingApp.folderName
                     isEqualToString:iconView.app.folderName])) {
                [self endDragAtPoint:point
                           cancelled:recognizer.state !=
                                       UIGestureRecognizerStateEnded];
            }
            // 菜单阶段松手：菜单留着，点选项/点空白处理。
        }
    } @catch (NSException *exception) {
        [self cancelDrag];
        if (recognizer.state == UIGestureRecognizerStateBegan &&
            !self.editingDesktop && self.longPressMenuOverlayView == nil) {
            // 菜单构建异常时给最小可用菜单，长按绝不无反应。
            __weak typeof(self) weakSelf = self;
            NSMutableArray<NSDictionary *> *fallbackActions =
                [NSMutableArray array];
            [fallbackActions addObject:[self
                glassMenuActionWithTitle:@"编辑主屏幕"
                symbol:@"apps.iphone" destructive:NO handler:^{
                [weakSelf enterEditMode];
            }]];
            if (!iconView.app.isPluginPseudoApp &&
                iconView.app.folderMemberNames.count <= 1) {
                [fallbackActions addObject:[self
                    glassMenuActionWithTitle:@"删除应用"
                    symbol:@"trash" destructive:YES handler:^{
                    [weakSelf confirmDeleteApp:iconView.app];
                }]];
            }
            [self showGlassMenuForIconView:iconView
                                   actions:fallbackActions];
        }
    }
}

- (NSDictionary *)glassMenuActionWithTitle:(NSString *)title
                                    symbol:(NSString *)symbol
                               destructive:(BOOL)destructive
                                   handler:(void (^)(void))handler {
    return @{
        @"title": title ?: @"",
        @"symbol": symbol ?: @"app",
        @"destructive": @(destructive),
        @"handler": handler ?: ^{},
    };
}

- (BOOL)safeIsGuestRunningForApp:(LCNPAppModel *)app {
    // 客体管理器异常/方法缺失绝不能吞掉长按菜单（运行 #27 长按没反应根因）。
    @try {
        return [[LCNPGuestManager sharedManager] isGuestRunningForApp:app];
    } @catch (NSException *exception) {
        return NO;
    }
}

- (void)showLongPressDeleteSheetForIconView:(LCNPAppIconView *)iconView {
    LCNPAppModel *app = iconView.app;
    if (app == nil || self.presentedViewController != nil ||
        self.folderOverlayView != nil) {
        return;
    }
    BOOL isFolder = app.folderMemberNames.count > 1;
    NSMutableArray<NSDictionary *> *actions = [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    // 编辑主屏幕放菜单最上面（视频/大哥口径）。
    [actions addObject:[self glassMenuActionWithTitle:@"编辑主屏幕"
        symbol:@"apps.iphone" destructive:NO handler:^{
        [weakSelf enterEditMode];
    }]];
    if (isFolder) {
        [actions addObject:[self glassMenuActionWithTitle:@"打开文件夹"
            symbol:@"folder" destructive:NO handler:^{
            [weakSelf exitEditMode];
            [weakSelf openFolderForIconView:iconView];
        }]];
        [actions addObject:[self glassMenuActionWithTitle:@"重命名文件夹"
            symbol:@"pencil" destructive:NO handler:^{
            [weakSelf renameFolderForApp:app];
        }]];
        [actions addObject:[self glassMenuActionWithTitle:@"解散文件夹"
            symbol:@"folder.badge.minus" destructive:NO handler:^{
            [weakSelf dissolveFolderForApp:app];
        }]];
        [actions addObject:[self glassMenuActionWithTitle:@"删除文件夹内全部应用"
            symbol:@"trash" destructive:YES handler:^{
            [weakSelf confirmDeleteFolder:app];
        }]];
    } else if (app.isPluginSettings) {
        [actions addObject:[self glassMenuActionWithTitle:@"打开设置"
            symbol:@"gearshape" destructive:NO handler:^{
            [weakSelf exitEditMode];
            [weakSelf selectTab:3];
        }]];
    } else if (app.isPluginAppStore) {
        [actions addObject:[self glassMenuActionWithTitle:@"打开 App 更新"
            symbol:@"arrow.down.circle" destructive:NO handler:^{
            [weakSelf exitEditMode];
            [weakSelf selectTab:4];
        }]];
    } else if (app.isPluginSources) {
        [actions addObject:[self glassMenuActionWithTitle:@"打开源"
            symbol:@"books.vertical.fill" destructive:NO handler:^{
            [weakSelf exitEditMode];
            [weakSelf selectTab:1];
        }]];
    } else if (app.isPluginModules) {
        [actions addObject:[self glassMenuActionWithTitle:@"打开模块"
            symbol:@"puzzlepiece.extension.fill" destructive:NO handler:^{
            [weakSelf exitEditMode];
            [weakSelf selectTab:2];
        }]];
    } else {
        if ([self safeIsGuestRunningForApp:app]) {
            [actions addObject:[self glassMenuActionWithTitle:@"关闭应用"
                symbol:@"xmark.circle" destructive:YES handler:^{
                [weakSelf closeRunningApp:app];
            }]];
        }
        [actions addObject:[self glassMenuActionWithTitle:@"应用设置"
            symbol:@"gear" destructive:NO handler:^{
            [weakSelf presentAppSettingsForApp:app];
        }]];
        // LC 原生菜单原有选项一并保留（容器/数据/主屏幕/设置）。
        NSString *selectedContainer =
            [LCNPEnv selectedContainerFolderNameForApp:app];
        NSArray<NSDictionary *> *containers = [LCNPEnv containersForApp:app];
        // 打开数据文件夹排在重命名上面（大哥口径）。
        if (app.isFromPrivateDirectory && selectedContainer.length > 0) {
            [actions addObject:[self glassMenuActionWithTitle:@"打开数据文件夹"
                symbol:@"folder" destructive:NO handler:^{
                [weakSelf openDataFolderForApp:app
                                     container:selectedContainer];
            }]];
        }
        [self addCustomizationActionsTo:actions app:app closeFolder:NO];
        if (containers.count > 1) {
            for (NSDictionary *container in containers) {
                NSString *folder = container[@"folderName"];
                NSMutableDictionary *action = [[self
                    glassMenuActionWithTitle:
                        [NSString stringWithFormat:@"容器：%@",
                            container[@"name"] ?: folder ?: @""]
                    symbol:@"shippingbox" destructive:NO handler:^{
                    [LCNPEnv setSelectedContainerFolderName:folder
                                                     forApp:app];
                }] mutableCopy];
                action[@"checked"] =
                    @([folder isEqualToString:selectedContainer]);
                [actions addObject:action];
            }
        }
        // LC 原版隐藏选项：普通应用「隐藏应用」，双击解锁后显示的
        // 隐藏应用「解锁隐藏应用」（取消隐藏并解锁）。
        if (app.isHidden) {
            [actions addObject:[self glassMenuActionWithTitle:@"解锁隐藏应用"
                symbol:@"eye.fill" destructive:NO handler:^{
                [weakSelf unhideHiddenApp:app];
            }]];
        } else {
            [actions addObject:[self glassMenuActionWithTitle:@"隐藏应用"
                symbol:@"eye.slash" destructive:NO handler:^{
                [weakSelf hideAppFromDesktop:app];
            }]];
        }
        // 删除应用排最后，走原删除确认。
        [actions addObject:[self glassMenuActionWithTitle:@"删除应用"
            symbol:@"trash" destructive:YES handler:^{
            [weakSelf confirmDeleteApp:app];
        }]];
    }
    [self showGlassMenuForIconView:iconView actions:actions];
}

- (void)ensureDefaultMultitaskLaunchForApp:(LCNPAppModel *)app {
    @try {
        NSDictionary *info = [LCNPEnv appInfoDictionaryForApp:app];
        NSInteger specified = [info[@"MultitaskSpecified"] integerValue];
        if (specified == 1 || [info[@"classicMode"] boolValue]) {
            return; // 尊重明确的单应用经典/非多任务选择
        }
        // 官方最新版读 standard 的 LCLaunchInMultitaskMode /
        // LCLaunchMultitaskMaximized、应用组的 LCMultitaskMode；
        // 旧版/二合一读域可能不同。统一多域兜底写：多任务开、
        // 最大化开、虚拟窗口（原生窗口客体不归插件桌面/切换卡管，
        // 未最大化小窗四周会露出 LC 原版列表看着像回原版）。
        [LCNPEnv ensureMultitaskLaunchDefaultsWithVirtualWindow:YES];
        // 客体创建前预置原生坞折叠：标题栏首帧不露、灰坞不出现。
        [[LCNPGuestManager sharedManager] suppressNativeMultitaskChrome];
    } @catch (NSException *exception) {
        // 写不下也不挡启动。
    }
}

- (void)closeRunningApp:(LCNPAppModel *)app {
    CGRect frame = [self iconFrameForApp:app];
    BOOL handled = [[LCNPGuestManager sharedManager]
        closeGuestForApp:app
               iconFrame:frame
              completion:^{
        [[LCNPDesktopManager sharedManager] refreshApps];
    }];
    if (!handled) {
        [self showMessage:@"没有找到运行中的应用窗口"];
    }
}

- (void)openDataFolderForApp:(LCNPAppModel *)app
                   container:(NSString *)containerFolder {
    @try {
        // 与删除路径同一白名单：容器名必须是单个路径分量，
        // 含 ../ 的名字不拼路径、不打开目录外位置。
        if (![self isSafeContainerFolderName:containerFolder]) {
            [self showMessage:@"数据文件夹未创建"];
            return;
        }
        NSString *documents = [NSSearchPathForDirectoriesInDomains(
            NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        if (documents.length == 0) {
            [self showMessage:@"数据文件夹未创建"];
            return;
        }
        NSString *path = [documents stringByAppendingPathComponent:
            [NSString stringWithFormat:@"Data/Application/%@", containerFolder]];
        NSString *encodedPath = [path stringByAddingPercentEncodingWithAllowedCharacters:
            [NSCharacterSet URLPathAllowedCharacterSet]];
        NSURL *url = [NSURL URLWithString:
            [NSString stringWithFormat:@"shareddocuments://%@", encodedPath]];
        if (url == nil) {
            [self showMessage:@"数据文件夹未创建"];
            return;
        }
        [[UIApplication sharedApplication] openURL:url
                                           options:@{}
                                 completionHandler:^(BOOL success) {
            if (!success) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self showMessage:@"数据文件夹未创建"];
                });
            }
        }];
    } @catch (NSException *exception) {
        [self showMessage:@"打开数据文件夹失败"];
    }
}

#pragma mark 长按重命名 / 换图标

- (void)addCustomizationActionsTo:(NSMutableArray<NSDictionary *> *)actions
                              app:(LCNPAppModel *)app
                      closeFolder:(BOOL)closeFolder {
    if (app == nil || app.isPluginPseudoApp ||
        app.folderMemberNames.count > 1) {
        return;
    }
    __weak typeof(self) weakSelf = self;
    [actions addObject:[self glassMenuActionWithTitle:@"重命名"
        symbol:@"pencil" destructive:NO handler:^{
        if (closeFolder) [weakSelf closeFolderOverlayAnimated:NO];
        [weakSelf renameApp:app];
    }]];
    [actions addObject:[self glassMenuActionWithTitle:@"更换图标"
        symbol:@"photo" destructive:NO handler:^{
        if (closeFolder) [weakSelf closeFolderOverlayAnimated:NO];
        [weakSelf changeIconForApp:app];
    }]];
    if (app.customDisplayName.length > 0) {
        [actions addObject:[self glassMenuActionWithTitle:@"恢复默认名称"
            symbol:@"textformat" destructive:NO handler:^{
            if (closeFolder) [weakSelf closeFolderOverlayAnimated:NO];
            if ([LCNPEnv setCustomDisplayName:nil forApp:app]) {
                [weakSelf refreshAfterCustomizationForApp:app];
            } else {
                [weakSelf showMessage:@"恢复默认名称失败，请重试"];
            }
        }]];
    }
    if (app.hasUserCustomIcon) {
        [actions addObject:[self glassMenuActionWithTitle:@"恢复默认图标"
            symbol:@"app.badge" destructive:NO handler:^{
            if (closeFolder) [weakSelf closeFolderOverlayAnimated:NO];
            if ([LCNPEnv setCustomIconImage:nil forApp:app]) {
                [weakSelf refreshAfterCustomizationForApp:app];
            } else {
                [weakSelf showMessage:@"恢复默认图标失败，请重试"];
            }
        }]];
    }
}

- (void)refreshAfterCustomizationForApp:(LCNPAppModel *)app {
    // 缩略图/染色缓存键带图标版本，旧键自然失效；这里再清一份
    // 搜索缩略图，免得搜索页还露旧图。整桌面重建同步
    // 桌面/Dock/文件夹预览，当前页不跳（applyApps 保留页码）。
    [self.thumbnailCache removeAllObjects];
    // allApps 不含未显示的隐藏应用：合并 hiddenApps 再重建，
    // 防临时显示的隐藏应用改名/换图标后其余隐藏记录被冲掉。
    NSMutableArray<LCNPAppModel *> *all = [NSMutableArray
        arrayWithArray:self.allApps ?: self.apps ?: @[]];
    for (LCNPAppModel *candidate in self.hiddenApps ?: @[]) {
        if (![all containsObject:candidate]) [all addObject:candidate];
    }
    [self applyApps:all];
    if (self.searchOverlayView != nil &&
        !self.searchOverlayView.hidden) {
        [self refreshSearchResults];
    }
}

- (void)renameApp:(LCNPAppModel *)app {
    [self renameApp:app attempt:0];
}

- (void)renameApp:(LCNPAppModel *)app attempt:(NSInteger)attempt {
    if (app == nil || app.isPluginPseudoApp) {
        return;
    }
    if (self.presentedViewController != nil) {
        // 菜单/弹窗还在退场时点重命名：等它退完再弹，
        // 不静默吞掉第一次点按（表现为点了没反应）。
        if (attempt < 3) {
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(0.30 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [weakSelf renameApp:app attempt:attempt + 1];
            });
        }
        return;
    }
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"重命名应用"
                         message:[NSString stringWithFormat:
                             @"原名称：%@\n只改插件桌面显示，"
                             @"不改应用本身。清空恢复默认名称。",
                             app.displayName ?: @"应用"]
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    __block BOOL committed = NO;
    void (^commit)(void) = ^{
        if (committed) return;
        committed = YES;
        weakSelf.pendingRenameTextField = nil;
        weakSelf.pendingRenameCommit = nil;
        NSString *name = [alert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        // 超长名桌面也只露一截，封顶 60 字防存档/标签被撑爆。
        if (name.length > 60) {
            name = [name substringToIndex:
                [name rangeOfComposedCharacterSequencesForRange:
                    NSMakeRange(0, 60)].length];
        }
        if ([LCNPEnv setCustomDisplayName:name forApp:app]) {
            [weakSelf refreshAfterCustomizationForApp:app];
            // 弹窗退场后再补一次重建：退场动画期间的重建
            // 偶尔没上屏，新名要当场看得见，不等下次刷新。
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf refreshAfterCustomizationForApp:app];
            });
        } else {
            [weakSelf showMessage:@"重命名失败，请重试"];
        }
    };
    self.pendingRenameCommit = commit;
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = app.effectiveDisplayName;
        field.placeholder = app.displayName ?: @"应用名称";
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        field.returnKeyType = UIReturnKeyDone;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.delegate = weakSelf;
        weakSelf.pendingRenameTextField = field;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel
      handler:^(UIAlertAction *action) {
        committed = YES;
        weakSelf.pendingRenameTextField = nil;
        weakSelf.pendingRenameCommit = nil;
    }]];
    if (app.customDisplayName.length > 0) {
        [alert addAction:[UIAlertAction actionWithTitle:@"恢复默认"
            style:UIAlertActionStyleDefault
          handler:^(UIAlertAction *action) {
            committed = YES;
            weakSelf.pendingRenameTextField = nil;
            weakSelf.pendingRenameCommit = nil;
            if ([LCNPEnv setCustomDisplayName:nil forApp:app]) {
                [weakSelf refreshAfterCustomizationForApp:app];
            } else {
                [weakSelf showMessage:@"恢复默认名称失败，请重试"];
            }
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
        style:UIAlertActionStyleDefault
      handler:^(UIAlertAction *action) {
        commit();
    }]];
    [self presentViewController:alert animated:YES completion:^{
        // 呈现完成后再全选：太早 selectAll 时输入框还没成
        // 第一响应者，选中会被丢掉，第一次改名容易改错位。
        dispatch_async(dispatch_get_main_queue(), ^{
            UITextField *field = alert.textFields.firstObject;
            [field becomeFirstResponder];
            [field selectAll:nil];
        });
    }];
}

- (void)changeIconForApp:(LCNPAppModel *)app {
    if (app == nil || app.isPluginPseudoApp ||
        self.presentedViewController != nil) {
        return;
    }
    self.pendingCustomIconApp = app;
    self.customIconPickGeneration += 1;
    PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
    config.selectionLimit = 1;
    config.filter = [PHPickerFilter imagesFilter];
    config.preferredAssetRepresentationMode =
        PHPickerConfigurationAssetRepresentationModeCompatible;
    PHPickerViewController *picker =
        [[PHPickerViewController alloc] initWithConfiguration:config];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

/// 选图居中方形裁切、缩到 512：图标格本身方形圆角，
/// 长图不拉伸、超出部分裁掉，与原生图标口径一致。
- (UIImage *)squareCustomIconFromImage:(UIImage *)image {
    if (image == nil || image.size.width <= 0 ||
        image.size.height <= 0) {
        return nil;
    }
    CGFloat side = 512.0;
    UIGraphicsImageRendererFormat *format =
        [[UIGraphicsImageRendererFormat alloc] init];
    format.scale = 1.0;
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc]
        initWithSize:CGSizeMake(side, side) format:format];
    return [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *context) {
        CGFloat scale = MAX(side / image.size.width,
                            side / image.size.height);
        CGSize drawSize = CGSizeMake(image.size.width * scale,
                                     image.size.height * scale);
        [image drawInRect:CGRectMake((side - drawSize.width) / 2.0,
                                     (side - drawSize.height) / 2.0,
                                     drawSize.width, drawSize.height)];
    }];
}

- (void)finishCustomIconPickForApp:(LCNPAppModel *)app
                        generation:(NSUInteger)generation
                             image:(UIImage *)image {
    if (generation != self.customIconPickGeneration ||
        self.pendingCustomIconApp != app) {
        return;
    }
    self.pendingCustomIconApp = nil;
    UIImage *square = [self squareCustomIconFromImage:image];
    if (square == nil ||
        ![LCNPEnv setCustomIconImage:square forApp:app]) {
        [self showMessage:@"更换图标失败，请换一张图片重试"];
        return;
    }
    [self refreshAfterCustomizationForApp:app];
}

- (void)picker:(PHPickerViewController *)picker
didFinishPicking:(NSArray<PHPickerResult *> *)results {
    LCNPAppModel *app = self.pendingCustomIconApp;
    NSUInteger generation = self.customIconPickGeneration;
    NSItemProvider *provider = results.firstObject.itemProvider;
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (app == nil || provider == nil) {
        // 取消选图：清掉待选状态，不动原图标。
        if (generation == self.customIconPickGeneration) {
            self.pendingCustomIconApp = nil;
        }
        return;
    }
    __weak typeof(self) weakSelf = self;
    // 静态图优先拿原始数据自己解码（同自定义背景口径），
    // 拿不到再退回 loadObject 兜底一次。
    [provider loadDataRepresentationForTypeIdentifier:UTTypeImage.identifier
        completionHandler:^(NSData *data, NSError *error) {
        UIImage *image = data.length > 0
            ? [UIImage imageWithData:data] : nil;
        if (image != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf finishCustomIconPickForApp:app
                                          generation:generation
                                               image:image];
            });
            return;
        }
        if (![provider canLoadObjectOfClass:[UIImage class]]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf finishCustomIconPickForApp:app
                                          generation:generation
                                               image:nil];
            });
            return;
        }
        [provider loadObjectOfClass:[UIImage class]
                  completionHandler:^(id<NSItemProviderReading> object,
                                      NSError *loadError) {
            UIImage *loaded = [object isKindOfClass:[UIImage class]]
                ? (UIImage *)object : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf finishCustomIconPickForApp:app
                                          generation:generation
                                               image:loaded];
            });
        }];
    }];
}

- (void)confirmDeleteFolder:(LCNPAppModel *)folder {
    if (self.presentedViewController != nil) return;
    NSArray<LCNPAppModel *> *members = [self folderMembersForApp:folder];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"删除文件夹内全部应用？"
                         message:[NSString stringWithFormat:
                             @"文件夹内共 %ld 个应用。保留数据只删"
                             @"应用包体，容器数据与钥匙串保留，"
                             @"重装同包名可认回；删除应用和数据"
                             @"无法撤销。",
                             (long)members.count]
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保留数据删除"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        for (LCNPAppModel *member in members) {
            [weakSelf deleteApp:member keepData:YES];
        }
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"删除应用和数据"
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        for (LCNPAppModel *member in members) {
            [weakSelf deleteApp:member keepData:NO];
        }
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmDeleteApp:(LCNPAppModel *)app {
    if (app.isPluginPseudoApp) return;
    if (app == nil || self.presentedViewController != nil) {
        return;
    }
    if (app.folderMemberNames.count > 1) {
        [self confirmDeleteFolder:app];
        return;
    }
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:
                                     @"删除「%@」？",
                                     app.effectiveDisplayName ?: @"应用"]
                         message:@"保留数据只删应用包体，容器数据与"
                                 @"钥匙串保留，重装同包名可认回；"
                                 @"删除应用和数据无法撤销。"
                  preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保留数据删除"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [weakSelf deleteApp:app keepData:YES];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"删除应用和数据"
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [weakSelf deleteApp:app keepData:NO];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (BOOL)isSafeAppURLForDeletion:(NSURL *)appURL {
    if (appURL == nil || !appURL.isFileURL) return NO;
    NSString *path = appURL.path.stringByStandardizingPath;
    if (![path.pathExtension isEqualToString:@"app"] ||
        path.length < 10) {
        return NO;
    }
    NSMutableArray<NSString *> *roots = [NSMutableArray array];
    NSURL *privateURL = [LCNPEnv privateApplicationsURL];
    NSURL *sharedURL = [LCNPEnv sharedApplicationsURL];
    if (privateURL != nil) [roots addObject:privateURL.path];
    if (sharedURL != nil) [roots addObject:sharedURL.path];
    for (NSString *root in roots) {
        NSString *standardRoot = root.stringByStandardizingPath;
        if ([path hasPrefix:[standardRoot stringByAppendingString:@"/"]]) {
            return YES;
        }
    }
    return NO;
}

// 源管理删等旧入口走全删口径不变；桌面弹窗才给保留数据选项。
- (void)deleteApp:(LCNPAppModel *)app {
    [self deleteApp:app keepData:NO];
}

- (void)deleteApp:(LCNPAppModel *)app keepData:(BOOL)keepData {
    if (app.isPluginPseudoApp) return;
    if (app == nil) return;
    // 运行中先真关闭，再删文件，避免客体占着目录删一半。
    // closeGuestForApp 的 completion 不代表真关：closeWindow 失败时
    // 客体层只隐藏客体（hiddenFallback）也回调。handled=NO 或回调后
    // 复查仍在运行（确认不了已真关）一律中止删除，绝不直删文件。
    // 菜单删、文件夹批量删、源管理删（deleteInstalledAppFromSourceManager）
    // 都汇到这里，一处守住全部入口。
    if ([self safeIsGuestRunningForApp:app]) {
        __weak typeof(self) weakSelf = self;
        __block BOOL closeCallbackFired = NO;
        BOOL handled = NO;
        @try {
            handled = [[LCNPGuestManager sharedManager]
                closeGuestForApp:app
                       iconFrame:[self iconFrameForApp:app]
                      completion:^{
                closeCallbackFired = YES;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(0.35 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    [weakSelf verifyGuestClosedThenDeleteApp:app attempts:1
                                        keepData:keepData];
                });
            }];
        } @catch (NSException *exception) {
            handled = NO;
        }
        if (!handled) {
            [self showMessage:@"删除已取消：应用正在运行且未能关闭，"
                              @"请先关闭应用再删除"];
        } else {
            // 客体层隐藏兜底（未真关）时可能不回调 completion：
            // 超时未回调就主动复查，真关了照删、仍在运行中止并提示，
            // 不让删除静默没下文。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(3.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (!closeCallbackFired) {
                    [weakSelf verifyGuestClosedThenDeleteApp:app attempts:1
                                        keepData:keepData];
                }
            });
        }
        return;
    }
    [self performDeleteApp:app keepData:keepData];
}

// 关闭回调后复查客体是否已真关：真关后视图摘除可能稍有延迟，
// 短暂重试；仍在运行（含 closeWindow 失败仅隐藏的兜底状态）或
// 超时确认不了，就中止删除并提示，绝不带运行中客体删文件。
- (void)verifyGuestClosedThenDeleteApp:(LCNPAppModel *)app
                              attempts:(NSInteger)attempts
                              keepData:(BOOL)keepData {
    if (app == nil || app.isPluginPseudoApp) return;
    if (![self safeIsGuestRunningForApp:app]) {
        [self performDeleteApp:app keepData:keepData];
        return;
    }
    if (attempts >= 6) {
        [self showMessage:@"删除已取消：应用未能完全关闭，"
                          @"请先关闭应用再删除"];
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf verifyGuestClosedThenDeleteApp:app
                                        attempts:attempts + 1
                                        keepData:keepData];
    });
}

// 容器名白名单：必须是单个路径分量。挡空、非字符串、"."、".."、
// 含 "/"（含 "../" 穿越）与 NUL。"." 若放行，拼出的数据目录就是
// Data/Application 根目录本身，删数据会整根误删全部容器。
- (BOOL)isSafeContainerFolderName:(id)folderName {
    if (![folderName isKindOfClass:[NSString class]]) return NO;
    NSString *name = (NSString *)folderName;
    if (name.length == 0 ||
        [name isEqualToString:@"."] ||
        [name isEqualToString:@".."] ||
        [name containsString:@"/"] ||
        [name containsString:@"\0"]) {
        return NO;
    }
    return YES;
}

// 容器数据目录：名过白名单后，标准化路径的父目录必须正好等于
// 标准化的数据根目录，否则返回 nil（防符号链接式/相对分量绕过）。
- (NSURL *)safeDataURLForContainerFolderName:(NSString *)folderName
                                        root:(NSURL *)root {
    if (root == nil || ![self isSafeContainerFolderName:folderName]) {
        return nil;
    }
    NSURL *dataURL = [root URLByAppendingPathComponent:folderName
                                            isDirectory:YES];
    NSString *standardRoot = root.path.stringByStandardizingPath;
    NSString *standardData = dataURL.path.stringByStandardizingPath;
    if (standardRoot.length == 0 ||
        ![standardData.stringByDeletingLastPathComponent
            isEqualToString:standardRoot]) {
        return nil;
    }
    return [NSURL fileURLWithPath:standardData isDirectory:YES];
}

- (void)performDeleteApp:(LCNPAppModel *)app keepData:(BOOL)keepData {
    if (app.isPluginPseudoApp) return;
    @try {
        // 容器信息在 LCAppInfo.plist 里，必须删应用目录前先取。
        NSArray<NSDictionary *> *containers =
            [LCNPEnv containersForApp:app];
        if (![self isSafeAppURLForDeletion:app.appURL]) {
            [self showMessage:@"删除失败：应用路径异常，请回 LC 原生界面删除"];
            return;
        }
        NSFileManager *fileManager = [NSFileManager defaultManager];
        NSError *error = nil;
        if ([fileManager fileExistsAtPath:app.appURL.path] &&
            ![fileManager removeItemAtURL:app.appURL error:&error]) {
            [self showMessage:@"删除失败，请回 LC 原生界面删除"];
            return;
        }
        if (keepData) {
            // 保留数据：只删 .app 包体（含包内 LCAppInfo.plist），
            // 私有/共享两处容器数据目录与钥匙串全保留，
            // 重装同包名认回。桌面落位/排序等插件存值照常清理。
            [self cleanupAfterDeletingApp:app];
            [self showMessage:@"应用已删除，数据已保留，"
                              @"重装同包名可认回"];
            return;
        }
        // 删数据：私有 Documents/Data/Application 与共享
        // LiveContainer/Data/Application 两处都清（容器名校验防路径穿越）。
        NSMutableArray<NSURL *> *dataRoots = [NSMutableArray array];
        NSURL *documents = [[fileManager
            URLsForDirectory:NSDocumentDirectory
                   inDomains:NSUserDomainMask] firstObject];
        if (documents != nil) {
            [dataRoots addObject:[documents
                URLByAppendingPathComponent:@"Data/Application"
                                isDirectory:YES]];
        }
        id appGroupPath = LCNPCallObjectClassMethod(@"LCSharedUtils",
                                                    @"appGroupPath");
        NSURL *groupURL = nil;
        if ([appGroupPath isKindOfClass:[NSURL class]]) {
            groupURL = (NSURL *)appGroupPath;
        } else if ([appGroupPath isKindOfClass:[NSString class]]) {
            groupURL = [NSURL fileURLWithPath:(NSString *)appGroupPath];
        }
        if (groupURL != nil) {
            [dataRoots addObject:[groupURL
                URLByAppendingPathComponent:@"LiveContainer/Data/Application"
                                isDirectory:YES]];
        }
        BOOL dataFailed = NO;
        for (NSDictionary *container in containers) {
            // 容器名先过白名单（挡 "."/".."/空/含 "/"），不过的
            // 不删数据、不清钥匙串，只记部分数据未删干净提示用户。
            if (![container isKindOfClass:[NSDictionary class]] ||
                ![self isSafeContainerFolderName:container[@"folderName"]]) {
                dataFailed = YES;
                continue;
            }
            NSString *folderName = container[@"folderName"];
            for (NSURL *root in dataRoots) {
                NSURL *dataURL =
                    [self safeDataURLForContainerFolderName:folderName
                                                       root:root];
                if (dataURL == nil) {
                    dataFailed = YES;
                    continue;
                }
                if ([fileManager fileExistsAtPath:dataURL.path] &&
                    ![fileManager removeItemAtURL:dataURL error:&error]) {
                    dataFailed = YES;
                }
            }
            // 钥匙串残留走 LC 私有清理（防御调用，失败无害）；
            // 传参同样只用过白名单校验的容器名。
            if (![self isSafeContainerFolderName:folderName]) continue;
            Class utilsClass = NSClassFromString(@"LCUtils");
            SEL keychainSelector =
                NSSelectorFromString(@"removeAppKeychainWithDataUUID:");
            if (LCNPClassMethodSignatureMatches(utilsClass, keychainSelector,
                                                "v@:@")) {
                ((void (*)(id, SEL, id))objc_msgSend)(
                    (id)utilsClass, keychainSelector, folderName);
            }
        }
        [self cleanupAfterDeletingApp:app];
        if (dataFailed) {
            [self showMessage:@"应用已删除，但部分数据没删干净，"
                              @"可在 LC 数据管理里清理"];
        }
    } @catch (NSException *exception) {
        [self showMessage:@"删除失败，请回 LC 原生界面删除"];
    }
}

- (void)cleanupAfterDeletingApp:(LCNPAppModel *)app {
    NSString *folderName = app.folderName ?: @"";
    // 文件夹成员/代表清理：剩一个成员自动解散，代表被删换代表。
    NSMutableDictionary *map = [NSMutableDictionary
        dictionaryWithDictionary:[self folderMap]];
    for (NSString *key in [map allKeys]) {
        NSMutableArray *members = [NSMutableArray arrayWithArray:map[key]];
        if (![members containsObject:folderName]) continue;
        [members removeObject:folderName];
        [map removeObjectForKey:key];
        if (members.count > 1) {
            NSString *newKey = [members containsObject:key]
                ? key : members.firstObject;
            map[newKey] = members;
            if (![newKey isEqualToString:key]) {
                [self moveFolderNameFromKey:key toKey:newKey];
            }
            if (![newKey isEqualToString:key]) {
                // 代表被删换代表：customOrder 同步换名，
                // 文件夹不跳桌面尾部（下方删 folderName 的
                // 排序清理删的是已删代表名，不影响新代表）。
                [self replaceCustomOrderName:key withName:newKey];
                NSMutableArray *dockNames = [NSMutableArray
                    arrayWithArray:self.dockOrderNames ?: @[]];
                NSInteger dockIndex =
                    (NSInteger)[dockNames indexOfObject:key];
                if (dockIndex != NSNotFound) {
                    if (![dockNames containsObject:newKey]) {
                        [dockNames
                            replaceObjectAtIndex:(NSUInteger)dockIndex
                                      withObject:newKey];
                    } else {
                        [dockNames
                            removeObjectAtIndex:(NSUInteger)dockIndex];
                    }
                    self.dockOrderNames = dockNames;
                }
            }
        } else {
            [self removeFolderNameForKey:key];
            [self replaceCustomOrderName:key
                                withName:members.firstObject];
        }
    }
    [self saveFolderMap:map];
    // 自定义名称/图标一并清：同 folderName 重装不串旧设置。
    [LCNPEnv setCustomDisplayName:nil forApp:app];
    [LCNPEnv setCustomIconImage:nil forApp:app];
    // Dock / 自定义排序 / 最近打开 / 选中容器一并清。
    NSMutableArray *dockNames = [NSMutableArray
        arrayWithArray:self.dockOrderNames ?: @[]];
    [dockNames removeObject:folderName];
    self.dockOrderNames = dockNames;
    [self saveDockOrder];
    NSMutableArray *order = [NSMutableArray
        arrayWithArray:LCNPCustomOrderFolderNames()];
    [order removeObject:folderName];
    LCNPSaveCustomOrderNames(order);
    NSUserDefaults *standard = [NSUserDefaults standardUserDefaults];
    NSMutableArray *recent = [NSMutableArray
        arrayWithArray:LCNPRecentFolderNames()];
    [recent removeObject:folderName];
    [standard setObject:recent forKey:
        [LCNPDefaultsPrefix stringByAppendingString:@"recentApps"]];
    [standard synchronize];
    NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
    [defaults removeObjectForKey:[LCNPDefaultsPrefix
        stringByAppendingFormat:@"selectedContainer.%@", folderName]];
    [defaults synchronize];

    NSMutableArray<LCNPAppModel *> *hidden =
        [NSMutableArray arrayWithArray:self.hiddenApps ?: @[]];
    [hidden removeObject:app];
    self.hiddenApps = hidden;
    [self.revealedHiddenNames removeObject:[self hiddenAppKey:app]];
    NSMutableArray<LCNPAppModel *> *all =
        [NSMutableArray arrayWithArray:self.allApps ?: @[]];
    [all removeObject:app];
    // 同 folderName 的重复模型也清掉。
    for (LCNPAppModel *candidate in [all copy]) {
        if ([candidate.folderName isEqualToString:folderName]) {
            [all removeObject:candidate];
        }
    }
    [self closeFolderOverlayAnimated:NO];
    [self applyApps:all];
    [[LCNPDesktopManager sharedManager] refreshApps];
}

#pragma mark 应用设置（LC 设置页复刻，走 LCAppInfo 数据）

- (void)presentAppSettingsForApp:(LCNPAppModel *)app {
    if (self.presentedViewController != nil) {
        return;
    }
    LCNPAppSettingsViewController *settings =
        [[LCNPAppSettingsViewController alloc] initWithApp:app];
    __weak typeof(self) weakSelf = self;
    settings.onChanged = ^{
        [[LCNPDesktopManager sharedManager] refreshApps];
        [weakSelf rebuildGridAndDock];
    };
    UINavigationController *navigation =
        [[UINavigationController alloc] initWithRootViewController:settings];
    navigation.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:navigation animated:YES completion:nil];
}

- (void)enterEditMode {
    if (self.editingDesktop || self.launching) {
        return;
    }
    @try {
        [self dismissLongPressMenuAnimated:NO];
        self.editingDesktop = YES;
        // 顶部无按钮，网格不下移，图标原地进编辑。
        // 编辑中也能左右滑翻页（空白处滑动；按图标拖动走图标拖动/边缘翻页）。
        [self updateDesktopScrollEnabled];
        // 先给现有图标挂编辑态并立刻提交：长按成立减号与抖动同一帧
        // 出来（原生就是默认立刻抖）。保存排序/重建都排在后面，
        // 不能堵在抖动前面让人等几秒。
        for (LCNPAppIconView *iconView in self.pageIconViews) {
            iconView.editing = YES;
        }
        for (LCNPAppIconView *iconView in self.dockIconViews) {
            iconView.editing = YES;
        }
        [CATransaction flush];
        // 首次进编辑就把当前顺序冻成自定义排序，之后新应用追加末尾。
        if (LCNPCustomOrderFolderNames().count == 0) {
            LCNPSaveCustomOrder(self.apps);
        }
        [self saveDockOrder];
        UIImpactFeedbackGenerator *feedback =
            [[UIImpactFeedbackGenerator alloc]
                initWithStyle:UIImpactFeedbackStyleLight];
        [feedback impactOccurred];

        // Dock 格子若因 bounds 为零/刷新被清掉才重建：无条件重建会
        // 把刚挂上的抖动动画整批换掉重来。重建出的新格子在重建
        // 内部已按 editingDesktop 设编辑态，下面再全量补一遍兜底。
        BOOL rebuilt = NO;
        if (self.needsRebuild && !self.deferEditRebuild) {
            self.needsRebuild = NO;
            rebuilt = YES;
            @try { [self rebuildGridAndDock]; }
            @catch (NSException *exception) {}
        } else if (self.dockIconViews.count == 0 &&
                   !self.deferEditRebuild) {
            rebuilt = YES;
            @try { [self rebuildDock]; } @catch (NSException *exception) {}
        }
        if (rebuilt) {
            for (LCNPAppIconView *iconView in self.pageIconViews) {
                iconView.editing = YES;
            }
            for (LCNPAppIconView *iconView in self.dockIconViews) {
                iconView.editing = YES;
            }
        }
        // 下一帧只补挂被系统摘掉动画的格子：重建/离屏可能摘动画，
        // 保证全部页 + Dock 一起抖；已在抖的不重启，免得相位跳变。
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf == nil || !strongSelf.editingDesktop) return;
            for (LCNPAppIconView *iconView in strongSelf.pageIconViews) {
                if ([iconView.layer animationForKey:@"LCNPJiggle"] == nil) {
                    iconView.editing = YES;
                }
            }
            for (LCNPAppIconView *iconView in strongSelf.dockIconViews) {
                if ([iconView.layer animationForKey:@"LCNPJiggle"] == nil) {
                    iconView.editing = YES;
                }
            }
        });
    } @catch (NSException *exception) {
        // 进编辑异常不崩；已进编辑态就保住抖动只补挂一遍，
        // 不整段退编辑（表现为长按桌面所有软件不跳动）。
        if (self.editingDesktop) {
            for (LCNPAppIconView *iconView in self.pageIconViews) {
                iconView.editing = YES;
            }
            for (LCNPAppIconView *iconView in self.dockIconViews) {
                iconView.editing = YES;
            }
        } else {
            [self exitEditMode];
        }
    }
}

- (void)exitEditMode {
    if (!self.editingDesktop) {
        return;
    }
    [self cancelDrag];
    self.editingDesktop = NO;
    [self updateDesktopScrollEnabled];
    for (LCNPAppIconView *iconView in self.pageIconViews) {
        iconView.editing = NO;
        iconView.alpha = 1.0;
    }
    for (LCNPAppIconView *iconView in self.dockIconViews) {
        iconView.editing = NO;
    }
    LCNPSaveCustomOrder(self.apps);
    [self saveDockOrder];
    if (self.needsRebuild) {
        self.needsRebuild = NO;
        [self rebuildGridAndDock];
    }
}

- (void)handleMinusTapForIconView:(LCNPAppIconView *)iconView {
    LCNPAppModel *app = iconView.app;
    if (app.isPluginPseudoApp) return;
    if (app == nil || self.presentedViewController != nil) {
        return;
    }
    UIImpactFeedbackGenerator *feedback =
        [[UIImpactFeedbackGenerator alloc]
            initWithStyle:UIImpactFeedbackStyleLight];
    [feedback impactOccurred];

    // 减号 = 删除确认（真删应用+数据），桌面与 Dock 一致。
    if (app.folderMemberNames.count > 1) {
        [self showLongPressDeleteSheetForIconView:iconView];
    } else {
        [self confirmDeleteApp:app];
    }
}

#pragma mark 编辑拖动换位（含跨页边缘翻页）

- (void)handleIconDrag:(LCNPAppIconView *)iconView
            recognizer:(UIGestureRecognizer *)recognizer {
    @try {
        if (!self.editingDesktop) {
            return;
        }
        CGPoint point = [recognizer locationInView:self.view];
        if (recognizer.state == UIGestureRecognizerStateBegan) {
            [self beginDragForIconView:iconView atPoint:point];
        } else if (recognizer.state == UIGestureRecognizerStateChanged) {
            [self updateDragAtPoint:point];
        } else if (recognizer.state == UIGestureRecognizerStateEnded ||
                   recognizer.state == UIGestureRecognizerStateCancelled ||
                   recognizer.state == UIGestureRecognizerStateFailed) {
            [self endDragAtPoint:point
                       cancelled:recognizer.state !=
                                   UIGestureRecognizerStateEnded];
        }
    } @catch (NSException *exception) {
        [self cancelDrag];
    }
}

- (NSArray<LCNPAppIconView *> *)allDragIconViews {
    NSMutableArray *views = [NSMutableArray array];
    for (LCNPAppIconView *view in self.pageIconViews) {
        if (![views containsObject:view]) [views addObject:view];
    }
    for (LCNPAppIconView *view in self.dockIconViews) {
        if (![views containsObject:view]) [views addObject:view];
    }
    return views;
}

- (NSInteger)indexOfApp:(LCNPAppModel *)app
                inArray:(NSArray<LCNPAppModel *> *)array {
    for (NSInteger index = 0; index < (NSInteger)array.count; index++) {
        if ([array[index].folderName isEqualToString:app.folderName]) {
            return index;
        }
    }
    return NSNotFound;
}

- (CGRect)dockSlotFrameInDockForIndex:(NSInteger)index {
    CGFloat dockWidth = CGRectGetWidth(self.dockView.bounds);
    CGFloat dockHeight = CGRectGetHeight(self.dockView.bounds);
    CGFloat slotWidth = dockWidth / 4.0;
    return CGRectMake(index * slotWidth, 0.0, slotWidth, dockHeight);
}

/// 按预览数组实时让位：其余图标弹簧滑到新位置，原位只留空位，
/// 被拖图标本体隐藏、只有克隆跟手，不再重叠出两个。
- (void)layoutDragPreviewAnimated {
    [self layoutDragPreviewAnimatedWithGrid:self.dragPreviewGridApps ?: self.apps
                                       dock:self.dragPreviewDockApps ?: @[]];
}

/// 按指定数组布局但不改已存的换位预览：文件夹候选期间画面回原始
/// 布局让目标回到克隆下方，未武装松手仍可按已存预览换位。
- (void)layoutDragPreviewAnimatedWithGrid:(NSArray<LCNPAppModel *> *)grid
                                     dock:(NSArray<LCNPAppModel *> *)dock {
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.32 delay:0
         usingSpringWithDamping:0.85 initialSpringVelocity:0.2
                        options:UIViewAnimationOptionBeginFromCurrentState |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        for (LCNPAppIconView *view in [strongSelf allDragIconViews]) {
            if (view == strongSelf.dragSourceIconView) {
                view.alpha = 0.0;
                continue;
            }
            NSInteger gridIndex = [strongSelf indexOfApp:view.app
                                                 inArray:grid];
            NSInteger dockIndex = [strongSelf indexOfApp:view.app
                                                 inArray:dock];
            UIView *targetSuperview = nil;
            CGRect targetFrame = CGRectZero;
            BOOL showsLabel = YES;
            if (gridIndex != NSNotFound) {
                targetSuperview = strongSelf.scrollView;
                targetFrame =
                    [strongSelf cellFrameInScrollForIndex:gridIndex];
                showsLabel = YES;
            } else if (dockIndex != NSNotFound) {
                targetSuperview = strongSelf.dockView.contentView;
                targetFrame =
                    [strongSelf dockSlotFrameInDockForIndex:dockIndex];
                showsLabel = NO;
            } else {
                view.alpha = 0.0;
                continue;
            }
            view.alpha = view == strongSelf.folderCandidateView
                ? (strongSelf.folderArmed ? 0.78 : 0.90) : 1.0;
            // Dock↔桌面互拖样式同步：进网格用网格卡片样式、进 Dock
            // 用无标签原生图标，商店/设置与普通应用一致换位。
            view.layoutMode = showsLabel
                ? [LCNPSettings desktopLayoutMode]
                : LCNPDesktopLayoutModeNative;
            // 图标大小随落点同步：桌面极简格约 72，拖进 Dock
            // 回到 Dock 固定 60（不动 Dock 几何），反之亦然。
            view.isNativeDesktopIcon = showsLabel &&
                view.layoutMode == LCNPDesktopLayoutModeNative;
            view.nativeIconSide = view.isNativeDesktopIcon
                ? (strongSelf.gridNativeIconSide > 0.0
                       ? strongSelf.gridNativeIconSide
                       : LCNPNativeIconSideForScreenWidth(
                             CGRectGetWidth(strongSelf.scrollView.bounds)))
                : 60.0;
            view.showsLabel = showsLabel;
            if (view.superview != targetSuperview) {
                CGRect converted = [view convertRect:view.bounds
                                              toView:targetSuperview];
                [view removeFromSuperview];
                [targetSuperview addSubview:view];
                view.frame = converted;
            }
            view.frame = targetFrame;
        }
    } completion:nil];
}

- (BOOL)dragPreviewChangedToGrid:(NSArray<LCNPAppModel *> *)grid
                            dock:(NSArray<LCNPAppModel *> *)dock {
    NSMutableArray *oldNames = [NSMutableArray array];
    NSMutableArray *newNames = [NSMutableArray array];
    for (LCNPAppModel *app in self.dragPreviewGridApps ?: @[]) {
        [oldNames addObject:app.folderName ?: @""];
    }
    [oldNames addObject:@"|"];
    for (LCNPAppModel *app in self.dragPreviewDockApps ?: @[]) {
        [oldNames addObject:app.folderName ?: @""];
    }
    for (LCNPAppModel *app in grid) {
        [newNames addObject:app.folderName ?: @""];
    }
    [newNames addObject:@"|"];
    for (LCNPAppModel *app in dock) {
        [newNames addObject:app.folderName ?: @""];
    }
    return ![oldNames isEqualToArray:newNames];
}

- (void)restoreDragSourceEditingAppearance:(LCNPAppIconView *)iconView {
    if (iconView == nil) return;
    iconView.hiddenForDrag = NO;
    iconView.minusButton.hidden = !self.editingDesktop ||
        iconView.app.isPluginPseudoApp || iconView.installState != nil;
    if (self.editingDesktop) {
        [iconView stopJiggle];
        [iconView startJiggle];
    }
}

- (void)updateFolderCandidateHighlightAnimated:(BOOL)animated {
    LCNPAppIconView *candidate = self.folderCandidateView;
    if (candidate == nil) return;
    UIView *highlight = self.folderCandidateHighlightView;
    if (highlight == nil) {
        highlight = [[UIView alloc] initWithFrame:CGRectZero];
        highlight.userInteractionEnabled = NO;
        highlight.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.20];
        highlight.layer.borderColor =
            [UIColor colorWithWhite:1.0 alpha:0.85].CGColor;
        highlight.layer.borderWidth = 2.0;
        highlight.layer.shadowColor = [UIColor blackColor].CGColor;
        highlight.layer.shadowOpacity = 0.22;
        highlight.layer.shadowRadius = 8.0;
        highlight.layer.shadowOffset = CGSizeMake(0.0, 3.0);
        highlight.alpha = 0.0;
        self.folderCandidateHighlightView = highlight;
        [self.view addSubview:highlight];
    }
    CGRect iconFrame = [candidate iconImageFrameInBounds];
    CGFloat side = MAX(CGRectGetWidth(iconFrame),
                       CGRectGetHeight(iconFrame));
    if (side <= 0.0) side = 60.0;
    CGFloat boxSide = side + 14.0;
    CGRect target = CGRectMake(self.folderCandidateCenter.x - boxSide / 2.0,
                               self.folderCandidateCenter.y - boxSide / 2.0,
                               boxSide, boxSide);
    highlight.layer.cornerRadius = boxSide * 0.28;
    [self.view bringSubviewToFront:highlight];
    if (self.dragCloneView != nil) {
        [self.view bringSubviewToFront:self.dragCloneView];
    }
    void (^changes)(void) = ^{
        highlight.frame = target;
        highlight.alpha = 1.0;
        highlight.transform = self.folderArmed
            ? CGAffineTransformMakeScale(1.08, 1.08)
            : CGAffineTransformIdentity;
        highlight.backgroundColor = [UIColor colorWithWhite:1.0
            alpha:self.folderArmed ? 0.34 : 0.20];
    };
    if (animated && !UIAccessibilityIsReduceMotionEnabled()) {
        [UIView animateWithDuration:0.22 delay:0
             usingSpringWithDamping:0.78 initialSpringVelocity:0.30
                            options:UIViewAnimationOptionBeginFromCurrentState |
                                    UIViewAnimationOptionAllowUserInteraction
                         animations:changes completion:nil];
    } else {
        changes();
    }
}

- (void)beginDragForIconView:(LCNPAppIconView *)iconView atPoint:(CGPoint)point {
    if (self.dragCloneView != nil || iconView.app == nil ||
        iconView.installState != nil) {
        return;
    }
    // 进编辑可能重建网格换掉图标视图：拖旧视图会让新视图
    // 原位显形重复。先换成当前在屏的同应用视图再拖。
    if (![[self allDragIconViews] containsObject:iconView]) {
        for (LCNPAppIconView *view in [self allDragIconViews]) {
            if ([view.app.folderName
                    isEqualToString:iconView.app.folderName]) {
                iconView = view;
                break;
            }
        }
    }
    self.scrollView.scrollEnabled = NO;
    // 原生：被拖的当前软件没有减号、本身不抖；其余软件减号+抖动。
    // 其余图标若减号/抖动被重建或离屏摘掉，拖动开始这一帧补齐，
    // 保证一拖就是完整编辑页效果（已正常的格子不重启免相位跳变）。
    for (LCNPAppIconView *view in [self allDragIconViews]) {
        if (view == iconView || view.hiddenForDrag) continue;
        BOOL needsMinus = !view.app.isPluginPseudoApp &&
            view.installState == nil && view.minusButton.hidden;
        BOOL needsJiggle =
            [view.layer animationForKey:@"LCNPJiggle"] == nil;
        if (!view.editing || needsMinus || needsJiggle) {
            view.editing = YES;
        }
    }
    // 快照前摘掉减号/抖动。必须 afterScreenUpdates:YES 先把
    // 「无减号」刷上屏再快照：用 NO 会截到上一帧已渲染的
    // 减号，克隆跟手时左上角就带着减号（真机已见）。
    iconView.hiddenForDrag = YES;
    iconView.minusButton.hidden = YES;
    [iconView stopJiggle];
    iconView.transform = CGAffineTransformIdentity;
    iconView.alpha = 1.0;
    [iconView layoutIfNeeded];
    UIView *clone = [iconView snapshotViewAfterScreenUpdates:YES];
    if (clone == nil) {
        [self restoreDragSourceEditingAppearance:iconView];
        [self updateDesktopScrollEnabled];
        return;
    }
    CGRect cellFrame = [iconView convertRect:iconView.bounds toView:self.view];
    clone.frame = cellFrame;
    clone.layer.shadowColor = [UIColor blackColor].CGColor;
    clone.layer.shadowOpacity = 0.35;
    clone.layer.shadowRadius = 16.0;
    clone.layer.shadowOffset = CGSizeMake(0.0, 10.0);
    clone.userInteractionEnabled = NO;
    [self.view addSubview:clone];
    self.dragCloneView = clone;
    self.dragSourceIconView = iconView;
    self.draggingApp = iconView.app;
    self.dragTouchOffset = CGPointMake(point.x - CGRectGetMidX(cellFrame),
                                       point.y - CGRectGetMidY(cellFrame));
    self.dragStartPoint = point;
    self.dragMovedDistance = 0.0;
    self.dragOriginalGridApps = [self.apps copy] ?: @[];
    self.dragOriginalDockApps = [[self dockDisplayApps] copy] ?: @[];
    self.dragPreviewGridApps = self.dragOriginalGridApps;
    self.dragPreviewDockApps = self.dragOriginalDockApps;
    self.lastEdgeFlipTime = 0;
    [self clearFolderCandidate];
    // 原位隐藏只留空位，克隆跟手，避免重叠出两个图标。
    iconView.alpha = 0.0;
    UIImpactFeedbackGenerator *feedback =
        [[UIImpactFeedbackGenerator alloc]
            initWithStyle:UIImpactFeedbackStyleMedium];
    [feedback impactOccurred];

    [UIView animateWithDuration:0.22 delay:0.0
         usingSpringWithDamping:0.8 initialSpringVelocity:0.3
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        clone.transform = CGAffineTransformMakeScale(1.12, 1.12);
        clone.alpha = 0.96;
    } completion:nil];
}

- (NSInteger)dragTargetIndexAtPoint:(CGPoint)point {
    NSInteger columns = MAX(1, self.gridColumns);
    NSInteger rows = MAX(1, self.gridRows);
    CGFloat pageWidth = CGRectGetWidth(self.scrollView.bounds);
    if (pageWidth <= 0 || self.gridCellWidth <= 0 ||
        self.gridCellHeight <= 0) {
        return -1;
    }
    CGFloat contentX = point.x - CGRectGetMinX(self.scrollView.frame) +
        self.scrollView.contentOffset.x;
    CGFloat contentY = point.y - CGRectGetMinY(self.scrollView.frame);
    NSInteger page = (NSInteger)floor(contentX / pageWidth);
    NSInteger pageCount = MAX(1, self.pageControl.numberOfPages);
    page = MAX(0, MIN(page, pageCount - 1));
    CGFloat pageLocalX = contentX - page * pageWidth;
    // 插入位按槽位中心算（原生手感）：克隆中心没越过目标槽位
    // 中心，目标不让位逃走，用户叠在目标上停住能进文件夹候选；
    // 越过中心才插入到目标另一侧、目标让位换位。旧公式按格
    // 边界算，一进目标格目标就被挤走一格，叠住的永远是空位，
    // 文件夹判定再怎么调都武装不了。
    CGFloat itemWidth = self.gridItemWidth > 0
        ? self.gridItemWidth : self.gridCellWidth;
    NSInteger column = (NSInteger)floor(
        (pageLocalX - self.gridOriginX - itemWidth / 2.0) /
        self.gridCellWidth) + 1;
    // 行按所在行带选（行带边界即相邻行中心的中点），列插入
    // 按槽位中心选；行也用中心插入公式会整体错位一行。
    NSInteger row = (NSInteger)floor(
        (contentY - self.gridOriginY) / self.gridCellHeight);
    column = MAX(0, MIN(column, columns));
    row = MAX(0, MIN(row, rows - 1));
    NSInteger insertion = page * columns * rows + row * columns + column;
    // 上面算的是原始布局坐标的插入位；预览数组已摘掉被拖应用，
    // 插入位在它原位之后时要减一，否则停在自己原位都会错位一格。
    NSInteger originalIndex = self.draggingApp != nil
        ? [self indexOfApp:self.draggingApp
                   inArray:self.dragOriginalGridApps ?: @[]]
        : NSNotFound;
    if (originalIndex != NSNotFound && insertion > originalIndex) {
        insertion -= 1;
    }
    return insertion;
}

- (CGRect)cellFrameInScrollForIndex:(NSInteger)index {
    NSInteger columns = MAX(1, self.gridColumns);
    NSInteger rows = MAX(1, self.gridRows);
    NSInteger perPage = columns * rows;
    CGFloat pageWidth = CGRectGetWidth(self.scrollView.bounds);
    NSInteger page = perPage > 0 ? index / perPage : 0;
    NSInteger position = perPage > 0 ? index % perPage : 0;
    NSInteger row = position / columns;
    NSInteger column = position % columns;
    return CGRectMake(page * pageWidth + self.gridOriginX +
                          column * self.gridCellWidth,
                      self.gridOriginY + row * self.gridCellHeight,
                      self.gridItemWidth > 0 ? self.gridItemWidth
                                             : self.gridCellWidth,
                      self.gridItemHeight > 0 ? self.gridItemHeight
                                              : self.gridCellHeight);
}

/// 被拖图标的图标中心（克隆是整格快照，格中心比图标中心低约 20pt，
/// 用格中心判定会永远偏离目标图标中心）。
- (CGPoint)dragIconCenter {
    UIView *clone = self.dragCloneView;
    if (clone == nil) return CGPointZero;
    LCNPAppIconView *source = self.dragSourceIconView;
    if (source == nil) return clone.center;
    CGRect iconFrame = [source iconImageFrameInBounds];
    CGFloat scale = fabs(clone.transform.a) > 0.01 ? fabs(clone.transform.a) : 1.0;
    return CGPointMake(clone.center.x +
        (CGRectGetMidX(iconFrame) - CGRectGetWidth(source.bounds) / 2.0) * scale,
        clone.center.y +
        (CGRectGetMidY(iconFrame) - CGRectGetHeight(source.bounds) / 2.0) * scale);
}

- (LCNPAppIconView *)dragIconViewForApp:(LCNPAppModel *)app {
    for (LCNPAppIconView *view in [self allDragIconViews]) {
        if (view != self.dragSourceIconView &&
            [view.app.folderName isEqualToString:app.folderName]) {
            return view;
        }
    }
    return nil;
}

/// 目标在拖动开始时原始槽位的图标中心。只认原始槽位，绝不追
/// 让位预览挤走后的实际位置：预览一让位目标就逃开一格，用户
/// 叠在它原位置停住时判定圈里没有目标，停再久也武装不了；
/// 追着挤走后的图标跑，候选身份/中心又随预览反复变，停留
/// 计时被反复重置。原生判定认的是槽位：拖到目标槽位中心区
/// 停住成文件夹，拖过槽位边缘/缝隙则让位换位。
/// 中心按原始区（网格/Dock）与当前桌面布局几何现算，不用目标
/// 视图当前 bounds/图标框——预览中它可能已被挪到另一区并换了
/// 样式，拿当前框算原始中心会偏。
- (CGPoint)originalIconCenterForApp:(LCNPAppModel *)app isDock:(BOOL)isDock {
    if (isDock) {
        NSInteger index = [self indexOfApp:app
                                   inArray:self.dragOriginalDockApps ?: @[]];
        if (index == NSNotFound) return CGPointMake(-1000.0, -1000.0);
        CGRect slot = [self dockSlotFrameInDockForIndex:index];
        CGRect frame = [self.dockView.contentView convertRect:slot
                                                       toView:self.view];
        // Dock 图标 60、无标题、整组居中，中心即槽位中心。
        return CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
    }
    NSInteger index = [self indexOfApp:app
                               inArray:self.dragOriginalGridApps ?: @[]];
    if (index == NSNotFound) return CGPointMake(-1000.0, -1000.0);
    CGRect cell = [self cellFrameInScrollForIndex:index];
    CGRect frame = [self.scrollView convertRect:cell toView:self.view];
    switch ([LCNPSettings desktopLayoutMode]) {
        case LCNPDesktopLayoutModeSanHeYiGrid: {
            CGFloat side = LCNPClamp(CGRectGetHeight(frame) - 34.0, 48.0, 64.0);
            return CGPointMake(CGRectGetMinX(frame) + 14.0 + side / 2.0,
                               CGRectGetMidY(frame));
        }
        case LCNPDesktopLayoutModeNative:
        default: {
            CGFloat pageWidth = CGRectGetWidth(self.scrollView.bounds);
            CGFloat iconSide = self.gridNativeIconSide > 0.0
                ? self.gridNativeIconSide
                : LCNPNativeIconSideForScreenWidth(pageWidth);
            CGFloat iconTop = MAX(2.0,
                (CGRectGetHeight(frame) - iconSide - 19.0) / 2.0);
            return CGPointMake(CGRectGetMidX(frame),
                               CGRectGetMinY(frame) + iconTop + iconSide / 2.0);
        }
    }
}

/// 文件夹候选：被拖图标中心进入目标判定区才算。双锚点取近者：
/// 目标原始槽位中心 + 让位预览后目标可见图标中心。只认原始槽位
/// 时，让位一触发目标就被挤走一格，用户自然追着可见图标叠，
/// 叠准了判定圈里却没有目标（原位是空位），停再久也不武装；
/// 只认可见位置时，目标随预览反复逃，候选身份/中心跟着漂。
/// 双锚点下叠原位停住、追可见图标停住都认同一目标，候选身份
/// 按应用稳定，停留计时不因锚点切换重置。
/// 判定区取步距约 0.34 倍（椭圆）：中心叠准大半才进候选，
/// 是否成文件夹由停住判定决定（见 updateDragAtPoint），
/// 划过/换位途中不停照常换位，不易误成文件夹。
- (LCNPAppIconView *)folderCandidateAtPoint:(CGPoint)point
                                     center:(CGPoint *)outCenter {
    CGFloat radiusX = MIN(42.0, MAX(30.0, self.gridCellWidth * 0.34));
    CGFloat radiusY = MIN(42.0, MAX(30.0, self.gridCellHeight * 0.34));
    LCNPAppIconView *candidate = nil;
    CGPoint candidateCenter = CGPointZero;
    CGFloat bestDistance = 1.0;
    NSMutableArray<LCNPAppModel *> *apps = [NSMutableArray array];
    [apps addObjectsFromArray:self.dragOriginalGridApps ?: @[]];
    [apps addObjectsFromArray:self.dragOriginalDockApps ?: @[]];
    for (LCNPAppModel *app in apps) {
        if (app == nil ||
            [app.folderName isEqualToString:self.draggingApp.folderName] ||
            [app.folderName hasPrefix:@"__LCNPInstalling__"]) {
            continue;
        }
        LCNPAppIconView *view = [self dragIconViewForApp:app];
        if (view == nil) continue;
        BOOL isDock = [self indexOfApp:app
                               inArray:self.dragOriginalDockApps ?: @[]] !=
            NSNotFound &&
            [self indexOfApp:app
                     inArray:self.dragOriginalGridApps ?: @[]] == NSNotFound;
        CGPoint anchors[2];
        anchors[0] = [self originalIconCenterForApp:app isDock:isDock];
        CGRect visibleIcon = [view convertRect:[view iconImageFrameInBounds]
                                        toView:self.view];
        anchors[1] = CGPointMake(CGRectGetMidX(visibleIcon),
                                 CGRectGetMidY(visibleIcon));
        for (NSInteger i = 0; i < 2; i++) {
            CGPoint center = anchors[i];
            if (center.x < -500.0 || center.y < -500.0) continue;
            CGFloat distance = hypot((point.x - center.x) / radiusX,
                                     (point.y - center.y) / radiusY);
            if (distance >= bestDistance) continue;
            bestDistance = distance;
            candidate = view;
            candidateCenter = center;
        }
    }
    if (candidate != nil) {
        self.folderCandidateRadii = CGPointMake(radiusX, radiusY);
        if (outCenter != NULL) *outCenter = candidateCenter;
    }
    return candidate;
}

- (void)clearFolderCandidate {
    UIView *highlight = self.folderCandidateHighlightView;
    self.folderCandidateHighlightView = nil;
    if (highlight != nil) {
        [UIView animateWithDuration:0.18 delay:0
                            options:UIViewAnimationOptionBeginFromCurrentState |
                                    UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            highlight.alpha = 0.0;
            highlight.transform = CGAffineTransformMakeScale(0.94, 0.94);
        } completion:^(BOOL finished) {
            [highlight removeFromSuperview];
        }];
    }
    LCNPAppIconView *candidate = self.folderCandidateView;
    if (candidate != nil) {
        [UIView animateWithDuration:0.20 delay:0
             usingSpringWithDamping:0.85 initialSpringVelocity:0.2
                            options:UIViewAnimationOptionBeginFromCurrentState |
                                    UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            candidate.alpha = 1.0;
            candidate.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
    self.folderCandidateView = nil;
    self.folderCandidateCenter = CGPointZero;
    self.folderCandidateRadii = CGPointZero;
    self.folderArmed = NO;
    self.folderCandidateSince = 0;
    self.folderCandidateEntryPoint = CGPointZero;
    self.folderCandidateToken++;
}

/// 候选停留 0.60 秒武装。区内微抖不重置、不抑制目标；
/// 大幅移动（>30pt，换位途中）重置计时，须叠准停稳才
/// 武装，避免慢慢拖动换位误成文件夹。拖出判定区取消。
- (void)scheduleFolderArmForCandidate:(LCNPAppIconView *)candidate {
    NSInteger token = ++self.folderCandidateToken;
    __weak typeof(self) weakSelf = self;
    __weak LCNPAppIconView *weakCandidate = candidate;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.60 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        LCNPAppIconView *c = weakCandidate;
        if (strongSelf == nil || c == nil ||
            strongSelf.folderCandidateToken != token ||
            strongSelf.folderCandidateView != c ||
            strongSelf.dragCloneView == nil ||
            strongSelf.draggingApp == nil ||
            strongSelf.folderArmed) {
            return;
        }
        CGPoint ctr = strongSelf.folderCandidateCenter;
        CGPoint last = strongSelf.lastDragPoint;
        CGFloat rx = MAX(1.0, strongSelf.folderCandidateRadii.x + 8.0);
        CGFloat ry = MAX(1.0, strongSelf.folderCandidateRadii.y + 8.0);
        if (hypot((last.x - ctr.x) / rx,
                  (last.y - ctr.y) / ry) > 1.0) return;
        strongSelf.folderArmed = YES;
        // 原生手感：叠准停稳后目标明显放大动画，看到动画
        // 松手才建文件夹；未出现此动画绝不建（见松手判定）。
        [UIView animateWithDuration:0.28 delay:0
             usingSpringWithDamping:0.72 initialSpringVelocity:0.35
                            options:UIViewAnimationOptionBeginFromCurrentState |
                                    UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            c.alpha = 0.82;
        } completion:nil];
        [strongSelf updateFolderCandidateHighlightAnimated:YES];
        // 克隆叠在原始槽位时画面回原始布局，目标滑回克隆正
        // 下方；克隆叠的是让位后可见目标时保持当前布局，
        // 不把目标从克隆下方抽走（松手判定认当前锚点）。
        BOOL isDock = [strongSelf indexOfApp:c.app
                                     inArray:strongSelf.dragOriginalDockApps ?: @[]] != NSNotFound &&
            [strongSelf indexOfApp:c.app
                           inArray:strongSelf.dragOriginalGridApps ?: @[]] == NSNotFound;
        CGPoint originalCenter =
            [strongSelf originalIconCenterForApp:c.app isDock:isDock];
        CGFloat distOriginal = hypot(last.x - originalCenter.x,
                                     last.y - originalCenter.y);
        CGFloat distAnchor = hypot(last.x - ctr.x, last.y - ctr.y);
        if (distOriginal <= distAnchor + 1.0) {
            [strongSelf layoutDragPreviewAnimatedWithGrid:
                            strongSelf.dragOriginalGridApps ?: @[]
                                                     dock:
                            strongSelf.dragOriginalDockApps ?: @[]];
        }
        [[[UIImpactFeedbackGenerator alloc]
            initWithStyle:UIImpactFeedbackStyleMedium]
            impactOccurred];
    });
}

- (void)updateDragAtPoint:(CGPoint)point {
    UIView *clone = self.dragCloneView;
    if (clone == nil || self.draggingApp == nil) {
        return;
    }
    clone.center = CGPointMake(point.x - self.dragTouchOffset.x,
                               point.y - self.dragTouchOffset.y);
    self.dragMovedDistance = MAX(self.dragMovedDistance,
        hypot(point.x - self.dragStartPoint.x,
              point.y - self.dragStartPoint.y));

    // 拖到左右边缘停留翻页（节流）。
    CGFloat width = CGRectGetWidth(self.view.bounds);
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSInteger pageCount = MAX(1, self.pageControl.numberOfPages);
    if (CGRectContainsPoint(self.scrollView.frame, clone.center) &&
        now - self.lastEdgeFlipTime > 0.65) {
        NSInteger targetPage = self.currentPage;
        if (point.x < 36.0 && self.currentPage > 0) {
            targetPage = self.currentPage - 1;
        } else if (point.x > width - 36.0 &&
                   self.currentPage < pageCount - 1) {
            targetPage = self.currentPage + 1;
        }
        if (targetPage != self.currentPage) {
            self.lastEdgeFlipTime = now;
            self.currentPage = targetPage;
            self.pageControl.currentPage = targetPage;
            [self.scrollView setContentOffset:CGPointMake(
                targetPage * CGRectGetWidth(self.scrollView.bounds), 0.0)
                                     animated:YES];
            [self saveCurrentPage];
            [self clearFolderCandidate];
            [self showPageDotsForPaging];
            [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];

        }
    }

    // 原生拖叠：叠上目标判定区进候选（双锚点，见
    // folderCandidateAtPoint），画面冻结在当前让位布局、目标
    // 微放大提示；停留 0.60 秒武装，松手成文件夹。区内微抖
    // 不重置、大幅移动重置计时；拖出判定区取消候选、恢复换位；
    // 快速划过停留不足不武装。未武装松手按已存换位预览落位。
    CGPoint dragPoint = [self dragIconCenter];
    self.lastDragPoint = dragPoint;
    CGPoint candidateCenter = CGPointZero;
    LCNPAppIconView *candidate =
        [self folderCandidateAtPoint:dragPoint center:&candidateCenter];
    BOOL hadFolderCandidate = self.folderCandidateView != nil;
    if (candidate != nil) {
        if (self.folderCandidateView != candidate) {
            [self clearFolderCandidate];
            self.folderCandidateView = candidate;
            self.folderCandidateCenter = candidateCenter;
            self.folderCandidateSince =
                [NSDate timeIntervalSinceReferenceDate];
            self.folderCandidateEntryPoint = dragPoint;
            self.folderArmed = NO;
            // 刚叠上先轻微放大提示候选，停稳后才进入明显
            // 放大的武装动画；只有武装动画出现松手才建文件夹。
            [UIView animateWithDuration:0.22 delay:0
                 usingSpringWithDamping:0.80 initialSpringVelocity:0.25
                                options:UIViewAnimationOptionBeginFromCurrentState |
                                        UIViewAnimationOptionAllowUserInteraction
                             animations:^{
                candidate.alpha = 0.92;
            } completion:nil];
            // 移动到另一个软件上先出现选中框，停稳武装后才合成文件夹。
            [self updateFolderCandidateHighlightAnimated:YES];
            [self scheduleFolderArmForCandidate:candidate];
        } else {
            // 同一候选：更新锚点；微抖计时连续累计，大幅移动
            // 说明还在换位途中，重置停留须重新停稳才武装。
            self.folderCandidateCenter = candidateCenter;
            [self updateFolderCandidateHighlightAnimated:NO];
            if (!self.folderArmed &&
                hypot(dragPoint.x - self.folderCandidateEntryPoint.x,
                      dragPoint.y - self.folderCandidateEntryPoint.y) > 30.0) {
                self.folderCandidateEntryPoint = dragPoint;
                self.folderCandidateSince =
                    [NSDate timeIntervalSinceReferenceDate];
                [self scheduleFolderArmForCandidate:candidate];
            }
        }
        if (self.folderArmed) {
            // 已武装：冻结布局，目标稳定不动等松手成文件夹；
            // 拖出判定区后 candidate 变 nil 自然解除。
            return;
        }
        // 未武装：往下照常算换位预览存着，但不布局（画面冻结，
        // 目标不逃），停留够时计时武装。
    } else if (hadFolderCandidate) {
        [self clearFolderCandidate];
    }

    // 让位判定用克隆格中心（图标中心偏上，上下拖会一早一晚不对称）；
    // 文件夹候选仍用图标中心。计算预览：网格/Dock 换位、进出 Dock。
    CGPoint reorderPoint = clone.center;
    NSMutableArray<LCNPAppModel *> *gridWithout = [NSMutableArray array];
    for (LCNPAppModel *app in self.dragOriginalGridApps) {
        if (![app.folderName isEqualToString:self.draggingApp.folderName]) {
            [gridWithout addObject:app];
        }
    }
    NSMutableArray<LCNPAppModel *> *dockWithout = [NSMutableArray array];
    for (LCNPAppModel *app in self.dragOriginalDockApps) {
        if (![app.folderName isEqualToString:self.draggingApp.folderName]) {
            [dockWithout addObject:app];
        }
    }
    NSArray<LCNPAppModel *> *previewGrid = self.dragOriginalGridApps;
    NSArray<LCNPAppModel *> *previewDock = self.dragOriginalDockApps;
    CGRect dockFrame = [self.dockView convertRect:self.dockView.bounds
                                           toView:self.view];
    BOOL overDock = [LCNPSettings dockEnabled] && !self.dockView.hidden &&
        CGRectContainsPoint(CGRectInset(dockFrame, -6.0, -12.0),
                            reorderPoint);
    if (overDock) {
        CGFloat slotWidth = CGRectGetWidth(dockFrame) / 4.0;
        // Dock 同网格：越过槽位中心才插入另一侧，叠住停留
        // 先进文件夹候选，目标不提前逃走。
        NSInteger dockIndex = slotWidth > 0
            ? (NSInteger)floor((reorderPoint.x -
                                CGRectGetMinX(dockFrame)) / slotWidth +
                               0.5)
            : 0;
        // 同网格：插入位在被拖应用 Dock 原位之后时减一，
        // 停在自己原位不算换位。
        NSInteger originalDockIndex =
            [self indexOfApp:self.draggingApp
                     inArray:self.dragOriginalDockApps ?: @[]];
        if (originalDockIndex != NSNotFound &&
            dockIndex > originalDockIndex) {
            dockIndex -= 1;
        }
        dockIndex = MAX(0, MIN(dockIndex, (NSInteger)dockWithout.count));
        if (dockWithout.count >= 4) {
            dockIndex = MIN(dockIndex, 3);
        }
        NSMutableArray *newDock = [NSMutableArray arrayWithArray:dockWithout];
        [newDock insertObject:self.draggingApp
                      atIndex:(NSUInteger)dockIndex];
        NSMutableArray *newGrid = [NSMutableArray arrayWithArray:gridWithout];
        if (newDock.count > 4) {
            LCNPAppModel *overflow = newDock.lastObject;
            [newDock removeLastObject];
            if (![overflow.folderName
                    isEqualToString:self.draggingApp.folderName]) {
                NSInteger originalIndex = [self indexOfApp:self.draggingApp
                                                   inArray:self.dragOriginalGridApps];
                NSInteger insertIndex = originalIndex == NSNotFound
                    ? (NSInteger)newGrid.count
                    : MIN(originalIndex, (NSInteger)newGrid.count);
                [newGrid insertObject:overflow
                              atIndex:(NSUInteger)insertIndex];
            }
        }
        previewGrid = newGrid;
        previewDock = newDock;
    } else if (CGRectContainsPoint(
                   CGRectInset(self.scrollView.frame, 0.0, -12.0),
                   reorderPoint)) {
        NSInteger targetIndex = [self dragTargetIndexAtPoint:reorderPoint];
        if (targetIndex >= 0) {
            targetIndex = MAX(0, MIN(targetIndex,
                                     (NSInteger)gridWithout.count));
            NSMutableArray *newGrid =
                [NSMutableArray arrayWithArray:gridWithout];
            [newGrid insertObject:self.draggingApp
                          atIndex:(NSUInteger)targetIndex];
            previewGrid = newGrid;
            previewDock = dockWithout;
        }
    }
    BOOL previewChanged =
        [self dragPreviewChangedToGrid:previewGrid dock:previewDock];
    if (previewChanged) {
        self.dragPreviewGridApps = previewGrid;
        self.dragPreviewDockApps = previewDock;
    }
    if (candidate == nil && (previewChanged || hadFolderCandidate)) {
        [self layoutDragPreviewAnimated];
        if (previewChanged) {
            [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
        }
    }
}

- (CGRect)dragCloneTargetFrame {
    NSInteger dockIndex = [self indexOfApp:self.draggingApp
                                   inArray:self.dragPreviewDockApps ?: @[]];
    if (dockIndex != NSNotFound) {
        CGRect slot = [self dockSlotFrameInDockForIndex:dockIndex];
        return [self.dockView.contentView convertRect:slot toView:self.view];
    }
    NSInteger gridIndex = [self indexOfApp:self.draggingApp
                                   inArray:self.dragPreviewGridApps ?: @[]];
    if (gridIndex != NSNotFound) {
        CGRect cell = [self cellFrameInScrollForIndex:gridIndex];
        return [self.scrollView convertRect:cell toView:self.view];
    }
    return self.dragCloneView.frame;
}

- (void)commitFolderDropWithTarget:(LCNPAppModel *)target
                            moving:(LCNPAppModel *)moving {
    NSMutableDictionary *map = [NSMutableDictionary
        dictionaryWithDictionary:[self folderMap]];
    NSMutableArray<NSString *> *members = [NSMutableArray array];
    NSArray<NSString *> *targetMembers =
        map[target.folderName] ?: @[target.folderName];
    NSArray<NSString *> *movingMembers =
        map[moving.folderName] ?: @[moving.folderName];
    for (NSString *name in targetMembers) {
        if (![members containsObject:name]) [members addObject:name];
    }
    for (NSString *name in movingMembers) {
        if (![members containsObject:name]) [members addObject:name];
    }
    // 成员从其他文件夹摘出，避免一应用多文件夹。
    for (NSString *key in [map allKeys]) {
        if ([key isEqualToString:target.folderName]) continue;
        NSMutableArray *names = [NSMutableArray arrayWithArray:map[key]];
        [names removeObjectsInArray:members];
        if (names.count > 1) {
            map[key] = names;
        } else {
            [map removeObjectForKey:key];
            if ([key isEqualToString:moving.folderName]) {
                // 目标已有名优先；目标没名才继承被合并文件夹的名。
                [self moveFolderNameFromKey:key toKey:target.folderName];
            } else {
                [self removeFolderNameForKey:key];
            }
        }
    }
    map[target.folderName] = members;
    [self saveFolderMap:map];

    NSMutableArray *dockNames = [NSMutableArray
        arrayWithArray:self.dockOrderNames ?: @[]];
    [dockNames removeObject:moving.folderName];
    self.dockOrderNames = dockNames;
    [self saveDockOrder];
    NSMutableArray *order = [NSMutableArray array];
    for (LCNPAppModel *app in self.dragOriginalGridApps) {
        if (![app.folderName isEqualToString:moving.folderName]) {
            [order addObject:app.folderName];
        }
    }
    LCNPSaveCustomOrderNames(order);
    [self applyApps:self.allApps ?: self.apps];
}

- (void)endDragAtPoint:(CGPoint)point cancelled:(BOOL)cancelled {
    UIView *clone = self.dragCloneView;
    LCNPAppIconView *source = self.dragSourceIconView;
    if (clone == nil) {
        return;
    }
    // 松手点与最后一次 Changed 可能差一截，按松手点同步克隆再判定。
    clone.center = CGPointMake(point.x - self.dragTouchOffset.x,
                               point.y - self.dragTouchOffset.y);
    self.lastDragPoint = [self dragIconCenter];
    BOOL armedInRange = NO;
    // 只认已出现的武装放大动画：停留时间到了但动画还没触发
    // 就松手，只换位不建文件夹，和原生一致。
    if (!cancelled && self.folderArmed &&
        self.folderCandidateView != nil) {
        CGPoint iconCenter = [self dragIconCenter];
        CGPoint ctr = self.folderCandidateCenter;
        CGFloat rx = MAX(1.0, self.folderCandidateRadii.x + 8.0);
        CGFloat ry = MAX(1.0, self.folderCandidateRadii.y + 8.0);
        armedInRange = hypot((iconCenter.x - ctr.x) / rx,
                             (iconCenter.y - ctr.y) / ry) <= 1.0;
    }
    if (armedInRange && self.folderCandidateView.app != nil &&
        self.draggingApp != nil) {
        LCNPAppModel *target = self.folderCandidateView.app;
        LCNPAppModel *moving = self.draggingApp;
        CGRect targetFrame = [self.folderCandidateView
            convertRect:self.folderCandidateView.bounds toView:self.view];
        [self clearFolderCandidate];
        self.dragCloneView = nil;
        self.dragSourceIconView = nil;
        self.draggingApp = nil;
        [self updateDesktopScrollEnabled];
        __weak typeof(self) weakSelf = self;
        [UIView animateWithDuration:0.28 delay:0
             usingSpringWithDamping:0.86 initialSpringVelocity:0.2
                            options:UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            clone.transform = CGAffineTransformMakeScale(0.72, 0.72);
            clone.frame = targetFrame;
            clone.alpha = 0.0;
        } completion:^(BOOL finished) {
            [clone removeFromSuperview];
            source.alpha = 1.0;
            [weakSelf restoreDragSourceEditingAppearance:source];
            [weakSelf commitFolderDropWithTarget:target moving:moving];
        }];
        return;
    }
    if (self.folderCandidateView != nil) {
        [self clearFolderCandidate];
    }
    NSArray<LCNPAppModel *> *previewGrid = cancelled
        ? self.dragOriginalGridApps : self.dragPreviewGridApps;
    NSArray<LCNPAppModel *> *previewDock = cancelled
        ? self.dragOriginalDockApps : self.dragPreviewDockApps;
    self.dragPreviewGridApps = previewGrid;
    self.dragPreviewDockApps = previewDock;
    CGRect targetFrame = [self dragCloneTargetFrame];
    self.dragCloneView = nil;
    self.dragSourceIconView = nil;
    LCNPAppModel *moving = self.draggingApp;
    self.draggingApp = nil;
    [self updateDesktopScrollEnabled];
    if (!cancelled) {
        // 松手落位持久化：Dock 顺序与网格顺序分别保存。
        NSMutableArray *dockNames = [NSMutableArray array];
        for (LCNPAppModel *app in previewDock ?: @[]) {
            [dockNames addObject:app.folderName];
        }
        self.dockOrderNames = dockNames;
        [self saveDockOrder];
        NSMutableArray *order = [NSMutableArray array];
        for (LCNPAppModel *app in previewGrid ?: @[]) {
            [order addObject:app.folderName];
        }
        LCNPSaveCustomOrderNames(order);
    }
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.30 delay:0
         usingSpringWithDamping:0.85 initialSpringVelocity:0.2
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        clone.transform = CGAffineTransformIdentity;
        clone.frame = targetFrame;
        clone.alpha = 1.0;
    } completion:^(BOOL finished) {
        [clone removeFromSuperview];
        source.alpha = 1.0;
        [weakSelf restoreDragSourceEditingAppearance:source];
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        if (!cancelled) {
            // 按已保存的网格/Dock 顺序重建，落位与预览一致。
            [strongSelf applyApps:strongSelf.allApps ?: strongSelf.apps];
        } else {
            strongSelf.dragPreviewGridApps = strongSelf.dragOriginalGridApps;
            strongSelf.dragPreviewDockApps = strongSelf.dragOriginalDockApps;
            [strongSelf rebuildGridAndDock];
        }
        (void)moving;
    }];
}

- (void)cancelDrag {
    UIView *clone = self.dragCloneView;
    LCNPAppIconView *source = self.dragSourceIconView;
    self.dragCloneView = nil;
    self.dragSourceIconView = nil;
    self.draggingApp = nil;
    [self updateDesktopScrollEnabled];
    [clone removeFromSuperview];
    source.alpha = 1.0;
    [self restoreDragSourceEditingAppearance:source];
    [self clearFolderCandidate];
    if (clone != nil) {
        [self rebuildGridAndDock];
    }
}

/// 长按桌面空白处进抖动编辑模式（同 iOS 原生）。
/// 编辑态顶部不放按钮，点空白退出编辑。
- (void)handleBlankLongPress:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan || self.launching ||
        self.selectedTab != 0) {
        return;
    }
    if (!self.searchOverlayView.hidden &&
        self.searchOverlayView.alpha < 0.01 &&
        !self.searchOverlayView.userInteractionEnabled) {
        self.searchOverlayView.hidden = YES;
        [self updateDesktopScrollEnabled];
    }
    if (!self.searchOverlayView.hidden) {
        return;
    }
    if (self.editingDesktop) {
        // 已在编辑态却不抖：抖动动画被前台恢复/重建摘掉而标志残留。
        // 全量重挂编辑态重启抖动（页面全部页 + Dock），不退编辑。
        for (LCNPAppIconView *iconView in self.pageIconViews) {
            iconView.editing = YES;
        }
        for (LCNPAppIconView *iconView in self.dockIconViews) {
            iconView.editing = YES;
        }
        return;
    }
    [self enterEditMode];
}

- (void)showMessage:(NSString *)message {
    [self showMessage:message attempt:0];
}

- (void)showMessage:(NSString *)message attempt:(NSInteger)attempt {
    if (self.presentedViewController != nil) {
        // 长按菜单等 sheet 还在消失动画中时提示会被吞，延迟重试几次再放弃。
        if (attempt < 4) {
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(0.35 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [weakSelf showMessage:message attempt:attempt + 1];
            });
        }
        return;
    }
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:LCNPDisplayName
                                            message:message
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                              style:UIAlertActionStyleDefault
                                            handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark 进应用放大动画

/// 桌面更新中点按统一按 jobID 直达任务（不经包名/版本/文件夹
/// 反查条目，同包名多份不串任务）：下载/排队/准备点按暂停、
/// 已暂停再点继续；待发送/等待确认点按暂停派发等待
/// （不打失败，图标变播放+「暂停」），已暂停派发再点继续。
/// 取消更新走长按菜单，不靠再点一次进度（与播放图标一致）。
- (void)handleInstallStateTap:(NSDictionary *)state {
    NSString *kind = state[@"kind"] ?: @"";
    if (![kind isEqualToString:@"downloading"] &&
        ![kind isEqualToString:@"preparing"] &&
        ![kind isEqualToString:@"queued"] &&
        ![kind isEqualToString:@"paused"] &&
        ![kind isEqualToString:@"installing"]) {
        return;
    }
    NSString *jobID = state[@"jobID"];
    if (jobID.length == 0) return;
    LCNPSourcesViewController *sources =
        [self ensureSourcesViewController];
    (void)sources.view;
    [sources toggleUpdateJobID:jobID];
    [self refreshDesktopInstallStates];
    __weak typeof(self) weakSelf = self;
    for (NSNumber *delay in @[@0.4, @1.2]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)([delay doubleValue] *
                                               NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf refreshDesktopInstallStates];
        });
    }
}

- (void)cancelInstallState:(NSDictionary *)state {
    NSString *jobID = state[@"jobID"];
    if (jobID.length == 0) return;
    LCNPSourcesViewController *sources =
        [self ensureSourcesViewController];
    (void)sources.view;
    [sources cancelUpdateJobID:jobID];
    [self refreshDesktopInstallStates];
}

/// 更新中长按菜单照原生：只有「取消更新」，
/// 不给删除/编辑/拖动。等待确认已交宿主安装，不给取消
/// （不弹菜单，避免装一半强停装成残包/第二份）；
/// 待发送还没交宿主、已暂停派发可取消。
- (void)showInstallStateMenuForIconView:(LCNPAppIconView *)iconView {
    NSDictionary *state = iconView.installState;
    if (state == nil) return;
    NSString *kind = state[@"kind"] ?: @"";
    BOOL cancellable = [kind isEqualToString:@"downloading"] ||
        [kind isEqualToString:@"preparing"] ||
        [kind isEqualToString:@"queued"] ||
        [kind isEqualToString:@"paused"] ||
        ([kind isEqualToString:@"installing"] &&
         ([state[@"dispatchState"] isEqualToString:@"deferred"] ||
          [state[@"dispatchState"]
              isEqualToString:@"pausedDispatch"]));
    NSMutableArray<NSDictionary *> *actions = [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    if (cancellable) {
        [actions addObject:[self glassMenuActionWithTitle:@"取消更新"
            symbol:@"xmark.circle" destructive:YES handler:^{
            [weakSelf closeFolderOverlayAnimated:NO];
            [weakSelf cancelInstallState:state];
        }]];
    }
    if (actions.count == 0) return;
    [self showGlassMenuForIconView:iconView actions:actions];
}

- (void)handleIconTap:(LCNPAppIconView *)iconView {
    @try {
        if (iconView.app == nil || self.editingDesktop) {
            return;
        }
        if (iconView.app.folderMemberNames.count > 1) {
            [self openFolderForIconView:iconView];
            return;
        }
        if (iconView.installState != nil) {
            [self handleInstallStateTap:iconView.installState];
            return;
        }
        if (iconView.app.isPluginSettings) {
            [self selectTab:3];
            return;
        }
        if (iconView.app.isPluginAppStore) {
            [self selectTab:4];
            return;
        }
        if (iconView.app.isPluginSources) {
            [self selectTab:1];
            return;
        }
        if (iconView.app.isPluginModules) {
            [self selectTab:2];
            return;
        }
        CGRect frame = [self frameInWindowForIconView:iconView];
        if (CGRectIsEmpty(frame)) {
            frame = [iconView convertRect:[iconView iconImageFrameInBounds] toView:nil];
        }
        [self launchApp:iconView.app fromRect:frame];
    } @catch (NSException *exception) {
        // 点图标异常绝不带崩宿主，复位启动状态回桌面。
        [self resetLaunchVisualsAnimated:YES];
        [[LCNPDesktopManager sharedManager] reclaimKeyWindow];
    }
}

- (void)scheduleLaunchGuardTimeoutForToken:(NSUInteger)token {
    // 防重入标记兜底清除：3 秒与动画路径兜底同口径。客体
    // 正常出现回桌面时 clearLaunchVisuals 先清并递增 token，
    // 这里自动失效；启动失败路径当场清，不等超时。
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf != nil &&
            strongSelf.launchToken == token &&
            strongSelf.launchCloneView == nil) {
            strongSelf.launching = NO;
        }
    });
}

- (void)launchApp:(LCNPAppModel *)app fromRect:(CGRect)iconFrame {
    [self launchApp:app fromRect:iconFrame directly:NO];
}

- (void)launchApp:(LCNPAppModel *)app
         fromRect:(CGRect)iconFrame
         directly:(BOOL)directly {
    if (app == nil || self.launching) {
        return;
    }
    if (app.isPluginPseudoApp) {
        [self closeFolderOverlayAnimated:NO];
        [self hideSearchOverlay];
        [self selectTab:app.isPluginAppStore ? 4
            : (app.isPluginSources ? 1
            : (app.isPluginModules ? 2 : 3))];
        return;
    }
    // 三条冷启动路径（动画/直接进/关动画）与保活恢复统一
    // 防重入：此前只有动画路径置 launching，直接进/关动画
    // 时客体出现前连点会重复启动、重复 minimize。
    self.launching = YES;
    self.launchToken += 1;
    NSUInteger launchGuardToken = self.launchToken;
    [self closeFolderOverlayAnimated:NO];
    if (self.editingDesktop) {
        [self exitEditMode];
    }
    // 直接进不用图标位置做展开起点，不必反查图标帧。
    if (!directly && CGRectIsEmpty(iconFrame)) {
        iconFrame = [self iconFrameForApp:app];
    }
    if (!directly && CGRectIsEmpty(iconFrame)) {
        CGRect dockFrame = [self dockFrameInWindow];
        CGFloat fallbackSide = 60.0;
        iconFrame = CGRectMake(CGRectGetMidX(dockFrame) - fallbackSide / 2.0,
                               CGRectGetMidY(dockFrame) - fallbackSide / 2.0,
                               fallbackSide, fallbackSide);
    }

    // 插件主动进应用：先解除回首页桌面锁定并清最小化标记，
    // 轮询随后按真实前台客体藏桌面。
    [[LCNPDesktopManager sharedManager] prepareForGuestLaunch:app];
    // 已在前台的原客体直接带回，不重复 launch；已最小化保活的原客体
    // 恢复原客体（直接进不播展开动画），不走 launch URL、不重启。
    if ([[LCNPGuestManager sharedManager]
            activateRunningGuestForApp:app
                             iconFrame:iconFrame
                              directly:directly ||
                                  LCNPLaunchAnimationStyle() == 2]) {
        [[LCNPGuestManager sharedManager]
            minimizeVisibleGuestsExceptApp:app];
        [[LCNPDesktopManager sharedManager] noteAppLaunched:app];
        [self saveCurrentPage];
        [self scheduleLaunchGuardTimeoutForToken:launchGuardToken];
        return;
    }
    [[LCNPGuestManager sharedManager] minimizeVisibleGuestsExceptApp:app];
    if ([[LCNPGuestManager sharedManager] restoreHiddenGuestForApp:app
                                                          iconFrame:iconFrame
                                                           directly:directly ||
                                      LCNPLaunchAnimationStyle() == 2]) {
        [[LCNPDesktopManager sharedManager] noteAppLaunched:app];
        [self saveCurrentPage];
        [self scheduleLaunchGuardTimeoutForToken:launchGuardToken];
        return;
    }

    [self ensureDefaultMultitaskLaunchForApp:app];
    if ([LCNPEnv launchURLForFolderName:app.folderName] == nil) {
        self.launching = NO;
        [self showMessage:@"启动失败，请回 LC 原生界面重试"];
        return;
    }

    UIWindow *window = self.view.window;
    if (window == nil) {
        self.launching = NO;
        [self showMessage:@"启动失败，请回 LC 原生界面重试"];
        return;
    }

    if (directly || LCNPLaunchAnimationStyle() == 2) {
        // 直接进（切换卡/竖列）或进应用动画关掉：不做放大克隆，
        // 直接启动（仍先把 key 还给 LC 原生窗口）。
        [self saveCurrentPage];
        [[LCNPDesktopManager sharedManager] resignKeyToNativeWindow];
        [self scheduleLaunchGuardTimeoutForToken:launchGuardToken];
        __weak typeof(self) weakSelf = self;
        [LCNPEnv launchAppWithFolderName:app.folderName
                              completion:^(BOOL success) {
            if (success) {
                [[LCNPDesktopManager sharedManager] noteAppLaunched:app];
            } else {
                if (weakSelf.launchToken == launchGuardToken) {
                    weakSelf.launching = NO;
                }
                if (![[LCNPGuestManager sharedManager]
                        hasVisibleGuestWindow]) {
                    [[LCNPDesktopManager sharedManager]
                        showDesktopAfterGuestDismissed];
                }
                [[LCNPDesktopManager sharedManager] reclaimKeyWindow];
                [weakSelf showMessage:@"启动失败，请回 LC 原生界面重试"];
            }
        }];
        return;
    }

    self.launchRevealDeferred = NO;
    NSUInteger token = launchGuardToken;
    [self saveCurrentPage];

    // 3 秒兜底从点图标启动动画开始计时（面容锁拦截、openURL completion 不回等情况
    // 都能恢复桌面，不卡在放大画面）；客体正常出现时会先复位并递增 token，兜底自动失效。
    __weak typeof(self) weakSelfForFallback = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelfForFallback) fallbackSelf = weakSelfForFallback;
        if (fallbackSelf == nil || fallbackSelf.launchToken != token) {
            return;
        }
        [fallbackSelf resetLaunchVisualsAnimated:
            [[LCNPDesktopManager sharedManager] isDesktopVisible]];
    });

    // 打开：窗口从图标位置弹出、四周扩大到全屏；启动底色随
    // 窗口展开，图标只在原尺寸短暂出现并快速淡出，绝不拉伸。
    [self.launchCloneView removeFromSuperview];
    // 淡入淡出：全屏启动层交叉淡入盖桌面，不做图标展开；
    // 原生展开参数与路径一字不改。
    BOOL fadeStyle = LCNPLaunchAnimationStyle() == 1 &&
        !UIAccessibilityIsReduceMotionEnabled();
    UIView *clone = [[UIView alloc] initWithFrame:
        fadeStyle ? window.bounds : iconFrame];
    clone.backgroundColor = LCNPAverageColorForImage([app iconImage]);
    clone.clipsToBounds = YES;
    clone.alpha = fadeStyle ? 0.0 : 1.0;
    clone.layer.cornerRadius = fadeStyle ? 0.0
        : CGRectGetWidth(iconFrame) * 0.225;
    clone.layer.cornerCurve = kCACornerCurveContinuous;
    // 不挂 shadow：clipsToBounds 下阴影本就被裁掉，留着只增加
    // 展开逐帧的离屏渲染负担。
    clone.userInteractionEnabled = NO;
    clone.tag = LCNPLaunchCloneTag;
    UIImageView *cloneIcon = [[UIImageView alloc] initWithFrame:clone.bounds];
    cloneIcon.image = [app iconImage];
    cloneIcon.contentMode = UIViewContentModeScaleAspectFill;
    cloneIcon.clipsToBounds = YES;
    cloneIcon.layer.cornerRadius = CGRectGetWidth(iconFrame) * 0.225;
    cloneIcon.layer.cornerCurve = kCACornerCurveContinuous;
    // 图标固定原尺寸居中：窗口四周扩大时它不跟随拉伸，
    // 只在小尺寸停留一瞬后淡出，展开的是窗口与启动底色。
    LCNPOpenEffectParams openParams = LCNPOpenEffectParamsCurrent();
    cloneIcon.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
                                 UIViewAutoresizingFlexibleRightMargin |
                                 UIViewAutoresizingFlexibleTopMargin |
                                 UIViewAutoresizingFlexibleBottomMargin;
    cloneIcon.tag = 2001;
    // 启动克隆带同一层白色光泽，与桌面图标无缝衔接；
    // 挂在 cloneIcon 内，随图标一起淡出，不留在全屏窗口上。
    LCNPIconGlossView *launchGloss =
        [[LCNPIconGlossView alloc] initWithFrame:cloneIcon.bounds];
    launchGloss.glossCornerRadius = CGRectGetWidth(cloneIcon.bounds) * 0.225;
    launchGloss.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                   UIViewAutoresizingFlexibleHeight;
    [cloneIcon addSubview:launchGloss];
    [clone addSubview:cloneIcon];
    [window addSubview:clone];
    self.launchCloneView = clone;

    __weak typeof(self) weakSelf = self;
    // 展开动画先上屏，启动推迟到下一轮 runloop：openURL/让 key
    // 的同步开销不吃掉动画头几帧，点下即动、不断帧。
    dispatch_async(dispatch_get_main_queue(), ^{
    [[LCNPDesktopManager sharedManager] resignKeyToNativeWindow];
    [LCNPEnv launchAppWithFolderName:app.folderName
                          completion:^(BOOL success) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil || strongSelf.launchToken != token) {
            return;
        }
        if (!success) {
            if (![[LCNPGuestManager sharedManager]
                    hasVisibleGuestWindow]) {
                [[LCNPDesktopManager sharedManager]
                    showDesktopAfterGuestDismissed];
            }
            [[LCNPDesktopManager sharedManager] reclaimKeyWindow];
            [strongSelf reverseLaunchAnimationToRect:iconFrame];
            [strongSelf showMessage:@"启动失败，请回 LC 原生界面重试"];
            return;
        }
        [[LCNPDesktopManager sharedManager] noteAppLaunched:app];
    }];
    });
    // 客体出现轮询：首查避开动画起步帧，之后 0.1 秒一查；
    // 查到客体也不立刻藏桌面，由 deferLaunchReveal 等展开
    // 走完再淡出交接，轮询本身不再抢动画主线程帧。
    for (NSInteger step = 1; step <= 14; step++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)((0.12 + step * 0.10) * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) pollSelf = weakSelf;
            if (pollSelf != nil && pollSelf.launchToken == token &&
                pollSelf.launching) {
                [[LCNPGuestManager sharedManager] pollNow];
            }
        });
    }
    // C 打开效果：弹簧弹出四周扩大，圆角同程收平。先提交
    // 起始帧再挂动画，避免克隆首帧未上屏就跳到展开中段。
    [clone layoutIfNeeded];
    [CATransaction flush];
    self.launchAnimationStartTime =
        [NSProcessInfo processInfo].systemUptime;
    if (fadeStyle) {
        // 桌面淡出、启动层淡入交叉过渡约 0.30 秒；动画速度
        // 倍率走窗口 layer.speed 自动叠加。客体就绪后
        // deferLaunchReveal 再淡出启动层露客体，不闪黑。
        [UIView animateWithDuration:0.30 delay:0.0
                            options:UIViewAnimationOptionCurveEaseInOut |
                                    UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            clone.alpha = 1.0;
            weakSelf.contentView.alpha = 0.0;
        } completion:nil];
        return;
    }
    LCNPAnimateLaunchCornerRadius(clone, 0.0,
                                  openParams.duration,
                                  openParams.damping);
    [UIView animateWithDuration:openParams.iconFadeDuration
                          delay:openParams.iconFadeDelay
                        options:UIViewAnimationOptionCurveEaseOut |
                                UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        cloneIcon.alpha = 0.0;
        cloneIcon.transform = CGAffineTransformMakeScale(
            openParams.iconScale, openParams.iconScale);
    } completion:nil];
    void (^expandBlock)(void) = ^{
        clone.frame = window.bounds;
        clone.transform = CGAffineTransformIdentity;
        CGAffineTransform zoom = CGAffineTransformMakeScale(
            openParams.desktopScale, openParams.desktopScale);
        weakSelf.contentView.transform = zoom;
        weakSelf.wallpaperView.transform = zoom;
        weakSelf.contentView.alpha = openParams.desktopAlpha;
        weakSelf.wallpaperView.alpha = [LCNPSettings wallpaperOpacity];
    };
    [UIView animateWithDuration:openParams.duration
                          delay:0.0
         usingSpringWithDamping:openParams.damping
          initialSpringVelocity:openParams.velocity
                        options:UIViewAnimationOptionBeginFromCurrentState |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:expandBlock completion:nil];
}

- (BOOL)deferLaunchRevealWithCompletion:(void (^)(void))completion {
    if (!self.launching || self.launchCloneView == nil ||
        self.launchRevealDeferred) {
        return self.launchRevealDeferred;
    }
    self.launchRevealDeferred = YES;
    NSUInteger token = self.launchToken;
    UIView *clone = self.launchCloneView;
    LCNPOpenEffectParams openParams = LCNPOpenEffectParamsCurrent();
    NSTimeInterval elapsed =
        [NSProcessInfo processInfo].systemUptime -
        self.launchAnimationStartTime;
    // 等展开基本走完（留末段 0.04 秒与淡出重叠），再把
    // 全屏克隆淡出露底下已就绪的客体，不再半路硬切。
    NSTimeInterval wait = LCNPLaunchAnimationStyle() == 1
        ? MAX(0.0, 0.30 - elapsed)
        : MAX(0.0, openParams.duration - elapsed - 0.04);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(wait * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil || strongSelf.launchToken != token) {
            return;
        }
        [UIView animateWithDuration:0.14 delay:0.0
                            options:UIViewAnimationOptionCurveEaseOut |
                                    UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            clone.alpha = 0.0;
        } completion:^(BOOL finished) {
            if (completion != nil) completion();
        }];
    });
    return YES;
}

- (void)reverseLaunchAnimationToRect:(CGRect)iconFrame {
    UIView *clone = self.launchCloneView;
    UIView *cloneIcon = [clone viewWithTag:2001];
    if (LCNPLaunchAnimationStyle() == 1 && clone != nil &&
        CGRectGetWidth(clone.bounds) > CGRectGetWidth(iconFrame) * 2.0) {
        // 淡入淡出启动失败：启动层淡出、桌面淡回，不缩回图标。
        __weak typeof(self) weakSelf = self;
        [UIView animateWithDuration:0.25 delay:0.0
                            options:UIViewAnimationOptionCurveEaseInOut |
                                    UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            clone.alpha = 0.0;
            weakSelf.contentView.alpha = 1.0;
            weakSelf.wallpaperView.alpha =
                [LCNPSettings wallpaperOpacity];
        } completion:^(BOOL finished) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            [clone removeFromSuperview];
            if (strongSelf != nil &&
                strongSelf.launchCloneView == clone) {
                strongSelf.launchCloneView = nil;
                strongSelf.launching = NO;
            }
        }];
        return;
    }
    // 图标中后段淡回（延后 0.10 秒、0.28 秒 EaseOut），与缩回
    // 弹簧末段对齐，不早不晚；放大倍率在下方同一弹簧里同步收回。
    [UIView animateWithDuration:0.28
                          delay:0.10
                        options:UIViewAnimationOptionCurveEaseOut |
                                UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        cloneIcon.alpha = 1.0;
    } completion:nil];
    __weak typeof(self) weakSelf = self;
    // 反向镜像展开：0.42 秒、阻尼 0.84、初速 0.2 弹簧缩回图标
    // 位置，圆角同弹簧连续收回图标半径，桌面缩放/alpha 同步恢复。
    LCNPAnimateLaunchCornerRadius(clone,
                                  CGRectGetWidth(iconFrame) * 0.225,
                                  0.42, 0.84);
    [UIView animateWithDuration:0.42
                          delay:0.0
         usingSpringWithDamping:0.84
          initialSpringVelocity:0.2
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        clone.frame = iconFrame;
        clone.transform = CGAffineTransformIdentity;
        clone.layer.borderWidth = 0.0;
        cloneIcon.frame = CGRectMake(0, 0, CGRectGetWidth(iconFrame),
                                     CGRectGetHeight(iconFrame));
        cloneIcon.transform = CGAffineTransformIdentity;
        weakSelf.contentView.transform = CGAffineTransformIdentity;
        weakSelf.contentView.alpha = 1.0;
        weakSelf.wallpaperView.transform = CGAffineTransformIdentity;
        weakSelf.wallpaperView.alpha = [LCNPSettings wallpaperOpacity];
    } completion:^(BOOL finished) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        [clone removeFromSuperview];
        if (strongSelf != nil && strongSelf.launchCloneView == clone) {
            strongSelf.launchCloneView = nil;
            strongSelf.launching = NO;
        }
    }];
}

- (void)clearLaunchVisualsImmediately {
    // 回桌面必清：递增 token 让启动回调/兜底失效，属性与按标记
    // 扫到的孤儿克隆一并移除，不等动画 completion。
    self.launchToken += 1;
    self.launching = NO;
    self.launchRevealDeferred = NO;
    UIView *clone = self.launchCloneView;
    self.launchCloneView = nil;
    [clone.layer removeAllAnimations];
    [clone removeFromSuperview];
    for (UIView *host in @[self.view.window ?: [NSNull null],
                           self.view ?: [NSNull null]]) {
        if (![host isKindOfClass:[UIView class]]) continue;
        for (UIView *subview in [host.subviews copy]) {
            if (subview.tag == LCNPLaunchCloneTag) {
                [subview.layer removeAllAnimations];
                [subview removeFromSuperview];
            }
        }
    }
    [self.contentView.layer removeAllAnimations];
    [self.wallpaperView.layer removeAllAnimations];
    self.contentView.transform = CGAffineTransformIdentity;
    self.contentView.alpha = 1.0;
    self.contentView.hidden = self.selectedTab != 0;
    self.wallpaperView.transform = CGAffineTransformIdentity;
    self.wallpaperView.alpha = [LCNPSettings wallpaperOpacity];
}

- (void)resetLaunchVisualsAnimated:(BOOL)animated {
    if (!animated) {
        [self clearLaunchVisualsImmediately];
        return;
    }
    self.launchToken += 1;
    UIView *clone = self.launchCloneView;
    self.launchCloneView = nil;
    self.launching = NO;
    if (clone == nil) {
        [self clearLaunchVisualsImmediately];
        return;
    }
    __weak typeof(self) weakSelf = self;
    // 兜底复位与展开/缩回同手感：轻弹簧恢复桌面缩放与 alpha
    // （含壁纸 alpha，展开时压到 0.80 这里必须一并回 1.0）。
    [UIView animateWithDuration:0.38
                          delay:0.0
         usingSpringWithDamping:0.86
          initialSpringVelocity:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        clone.alpha = 0.0;
        weakSelf.contentView.transform = CGAffineTransformIdentity;
        weakSelf.contentView.alpha = 1.0;
        weakSelf.wallpaperView.transform = CGAffineTransformIdentity;
        weakSelf.wallpaperView.alpha = [LCNPSettings wallpaperOpacity];
    } completion:^(BOOL finished) {
        [clone removeFromSuperview];
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [clone removeFromSuperview];
    });
}

#pragma mark 搜索

- (void)setupSearchOverlay {
    UIVisualEffectView *overlay = LCNPStyleGlass(LCNPCreateLiquidGlassBackdropView());
    overlay.hidden = YES;
    overlay.alpha = 0.0;
    [self.view addSubview:overlay];
    self.searchOverlayView = overlay;

    // 灰色蒙版压暗背景：浅色壁纸上白字才看得清；只加搜索页，
    // 文件夹/切换器同款玻璃背景不动。蒙版在最底，不挡触摸。
    UIView *dimView = [[UIView alloc] initWithFrame:overlay.bounds];
    dimView.backgroundColor = [UIColor colorWithWhite:0.22 alpha:0.46];
    dimView.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                               UIViewAutoresizingFlexibleHeight;
    dimView.userInteractionEnabled = NO;
    [overlay.contentView addSubview:dimView];

    self.searchTextField = [[UITextField alloc] initWithFrame:CGRectZero];
    self.searchTextField.attributedPlaceholder =
        [[NSAttributedString alloc] initWithString:@"搜索应用"
                                        attributes:@{
        NSForegroundColorAttributeName:
            [UIColor colorWithWhite:1.0 alpha:0.72],
        NSFontAttributeName: [UIFont systemFontOfSize:16.0],
    }];
    self.searchTextField.font = [UIFont systemFontOfSize:16.0];
    self.searchTextField.textColor = [UIColor whiteColor];
    self.searchTextField.tintColor = [UIColor whiteColor];
    self.searchTextField.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    LCNPApplyLiquidGlassEdge(self.searchTextField, LCNPStyleCorner(12.0));
    self.searchTextField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12, 1)];
    self.searchTextField.leftViewMode = UITextFieldViewModeAlways;
    self.searchTextField.returnKeyType = UIReturnKeySearch;
    self.searchTextField.autocorrectionType = UITextAutocorrectionTypeNo;
    self.searchTextField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.searchTextField.delegate = self;
    [self.searchTextField addTarget:self
                             action:@selector(handleSearchTextChanged:)
                   forControlEvents:UIControlEventEditingChanged];
    [overlay.contentView addSubview:self.searchTextField];

    self.searchCancelButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.searchCancelButton setTitle:@"取消" forState:UIControlStateNormal];
    [self.searchCancelButton setTitleColor:[UIColor whiteColor]
                                  forState:UIControlStateNormal];
    self.searchCancelButton.titleLabel.font = [UIFont systemFontOfSize:16.0];
    [self.searchCancelButton addTarget:self
                                action:@selector(hideSearchOverlay)
                      forControlEvents:UIControlEventTouchUpInside];
    [overlay.contentView addSubview:self.searchCancelButton];

    self.searchTableView = [[UITableView alloc] initWithFrame:CGRectZero
                                                        style:UITableViewStylePlain];
    self.searchTableView.backgroundColor = [UIColor clearColor];
    self.searchTableView.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    self.searchTableView.dataSource = self;
    self.searchTableView.delegate = self;
    self.searchTableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [self.searchTableView registerClass:[UITableViewCell class]
                 forCellReuseIdentifier:@"LCNPSearchCell"];
    [overlay.contentView addSubview:self.searchTableView];
}

- (void)layoutSearchOverlay {
    if (self.searchOverlayView == nil) {
        return;
    }
    CGRect bounds = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGFloat width = CGRectGetWidth(bounds);
    CGFloat top = safe.top + 12.0;
    CGFloat cancelWidth = 56.0;
    self.searchTextField.frame = CGRectMake(16.0, top,
                                            width - 16.0 - cancelWidth - 8.0, 38.0);
    self.searchCancelButton.frame = CGRectMake(width - cancelWidth - 8.0, top,
                                               cancelWidth, 38.0);
    CGFloat tableY = top + 50.0;
    self.searchTableView.frame = CGRectMake(0.0, tableY, width,
                                            CGRectGetHeight(bounds) - tableY);
}

- (void)handleSearchPillTap {
    if (self.launching) {
        return;
    }
    self.searchTextField.text = @"";
    [self refreshSearchResults];
    self.searchOverlayView.hidden = NO;
    self.searchOverlayView.userInteractionEnabled = YES;
    [self.view bringSubviewToFront:self.searchOverlayView];
    [self updateDesktopScrollEnabled];
    [UIView animateWithDuration:0.25 delay:0
        options:UIViewAnimationOptionAllowUserInteraction |
                UIViewAnimationOptionBeginFromCurrentState
        animations:^{
        self.searchOverlayView.alpha = 1.0;
    } completion:nil];
    [self.searchTextField becomeFirstResponder];
}

- (void)hideSearchOverlay {
    [self.searchTextField resignFirstResponder];
    if (self.searchOverlayView.hidden) {
        [self updateDesktopScrollEnabled];
        return;
    }
    // 先断触摸再淡出；隐藏完成当下解锁分页，不能等下一次 layout。
    self.searchOverlayView.userInteractionEnabled = NO;
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.22 delay:0
        options:UIViewAnimationOptionAllowUserInteraction |
                UIViewAnimationOptionBeginFromCurrentState
        animations:^{
        weakSelf.searchOverlayView.alpha = 0.0;
    } completion:^(BOOL finished) {
        if (finished && weakSelf.searchOverlayView.alpha < 0.01) {
            weakSelf.searchOverlayView.hidden = YES;
        }
        [weakSelf updateDesktopScrollEnabled];
    }];
}

- (void)handleSearchTextChanged:(UITextField *)sender {
    [self refreshSearchResults];
}

- (void)refreshSearchResults {
    NSString *query = [self.searchTextField.text
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    // 搜索覆盖全部应用（含 Dock 与文件夹成员），不只当前网格。
    NSArray<LCNPAppModel *> *searchable = self.allApps ?: self.apps;
    if (query.length == 0) {
        self.searchResults = searchable;
    } else {
        NSMutableArray<LCNPAppModel *> *matches = [NSMutableArray array];
        for (LCNPAppModel *app in searchable) {
            // 改名后新名原名都能搜到。
            BOOL matched =
                [app.effectiveDisplayName rangeOfString:query
                    options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [app.displayName rangeOfString:query
                    options:NSCaseInsensitiveSearch].location != NSNotFound;
            if (matched) {
                [matches addObject:app];
            }
        }
        self.searchResults = matches;
    }
    [self.searchTableView reloadData];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    if (textField == self.pendingRenameTextField &&
        self.pendingRenameCommit != nil) {
        // 重命名弹窗按键盘「完成」= 点「好」：先收弹窗再提交，
        // 不让改完名按完成却没反应、还要再改一次。
        void (^commit)(void) = self.pendingRenameCommit;
        [self dismissViewControllerAnimated:YES completion:^{
            commit();
        }];
        return NO;
    }
    [textField resignFirstResponder];
    return YES;
}

- (void)textFieldDidBeginEditing:(UITextField *)textField {
    if (textField == self.folderTitleField) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [textField selectAll:nil];
        });
    }
}

- (void)textFieldDidEndEditing:(UITextField *)textField {
    if (textField == self.folderTitleField) {
        [self commitFolderTitleField:textField];
    }
}

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.searchResults.count;
}

- (CGFloat)tableView:(UITableView *)tableView
heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return 56.0;
}

- (UIImage *)thumbnailForApp:(LCNPAppModel *)app {
    if (app == nil) {
        return nil;
    }
    NSString *thumbnailKey = app.folderName.length > 0
        ? [NSString stringWithFormat:@"%@|%.0f|%@|%@|%.0f",
              app.folderName, app.customIconVersion,
              app.versionString ?: @"", app.buildVersion ?: @"",
              app.installationDate.timeIntervalSince1970] : nil;
    UIImage *cached = thumbnailKey.length > 0
        ? [self.thumbnailCache objectForKey:thumbnailKey] : nil;
    if (cached != nil) {
        return cached;
    }
    CGSize size = CGSizeMake(40.0, 40.0);
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    UIImage *icon = [app iconImage] ?: [app placeholderIconImage];
    UIImage *thumbnail = [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *context) {
        CGRect rect = CGRectMake(0.0, 0.0, size.width, size.height);
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect
                                                        cornerRadius:9.0];
        [path addClip];
        [icon drawInRect:rect];
    }];
    if (thumbnail != nil && thumbnailKey.length > 0) {
        [self.thumbnailCache setObject:thumbnail
                                forKey:thumbnailKey];
    }
    return thumbnail;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell =
        [tableView dequeueReusableCellWithIdentifier:@"LCNPSearchCell"
                                        forIndexPath:indexPath];
    if (indexPath.row < 0 ||
        indexPath.row >= (NSInteger)self.searchResults.count) {
        cell.textLabel.text = nil;
        cell.imageView.image = nil;
        return cell;
    }
    LCNPAppModel *app = self.searchResults[indexPath.row];
    cell.backgroundColor = [UIColor clearColor];
    cell.textLabel.text = app.effectiveDisplayName;
    cell.textLabel.textColor = [UIColor whiteColor];
    cell.textLabel.font = [UIFont systemFontOfSize:16.0];
    cell.imageView.image = [self thumbnailForApp:app];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    // 搜索行同桌面口径：蓝点=已装未打开，红角标=有可用
    // 更新，两者可并存（蓝点在左、角标在右）。
    NSInteger searchBadgeCount = LCNPAvailableUpdateCountForApp(app);
    if (app.hasUpdatedBlueDot || searchBadgeCount > 0) {
        CGFloat accessoryWidth = (app.hasUpdatedBlueDot &&
                                  searchBadgeCount > 0) ? 34.0 : 20.0;
        UIView *accessory = [[UIView alloc] initWithFrame:
            CGRectMake(0.0, 0.0, accessoryWidth, 20.0)];
        CGFloat badgeX = accessoryWidth - 20.0;
        if (app.hasUpdatedBlueDot) {
            UIView *dot = [[UIView alloc] initWithFrame:
                CGRectMake(searchBadgeCount > 0 ? 0.0 : 6.0, 6.0,
                           8.0, 8.0)];
            dot.backgroundColor = [UIColor systemBlueColor];
            dot.layer.cornerRadius = 4.0;
            [accessory addSubview:dot];
        }
        if (searchBadgeCount > 0) {
            UILabel *badge = [[UILabel alloc] initWithFrame:
                CGRectMake(badgeX, 1.0, 20.0, 18.0)];
            badge.font = [UIFont systemFontOfSize:12.0
                                           weight:UIFontWeightSemibold];
            badge.textColor = [UIColor whiteColor];
            badge.textAlignment = NSTextAlignmentCenter;
            badge.backgroundColor = [UIColor systemRedColor];
            badge.layer.cornerRadius = 9.0;
            badge.clipsToBounds = YES;
            badge.text = searchBadgeCount > 99 ? @"99+"
                : [NSString stringWithFormat:@"%ld",
                      (long)searchBadgeCount];
            [accessory addSubview:badge];
        }
        cell.accessoryView = accessory;
    } else {
        cell.accessoryView = nil;
    }
    UIView *selectedBackground = [[UIView alloc] initWithFrame:cell.bounds];
    selectedBackground.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    cell.selectedBackgroundView = selectedBackground;
    return cell;
}

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row < 0 ||
        indexPath.row >= (NSInteger)self.searchResults.count) {
        return;
    }
    LCNPAppModel *app = self.searchResults[indexPath.row];
    NSDictionary *installState = [self installStateForApp:app];
    if (installState != nil) {
        [self handleInstallStateTap:installState];
        return;
    }
    CGRect iconFrame = [self iconFrameForApp:app];
    if (CGRectIsEmpty(iconFrame)) {
        UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
        if (cell != nil) {
            CGRect cellFrame = [cell convertRect:cell.bounds toView:nil];
            iconFrame = CGRectMake(CGRectGetMinX(cellFrame) + 16.0,
                                   CGRectGetMidY(cellFrame) - 20.0, 40.0, 40.0);
        }
    }
    [self hideSearchOverlay];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf launchApp:app fromRect:iconFrame];
    });
}

@end

#pragma mark - 逃生口浮动按钮

@interface LCNPEscapeViewController : LCNPSceneRootViewController
@property (nonatomic, copy) void (^onTap)(void);
/// 常驻逃生胶囊重套全局玻璃/通透度/圆角（设置变更即时跟随）。
- (void)applyGlassStyle;
@end

@interface LCNPEscapeViewController ()
@property (nonatomic, strong) UIVisualEffectView *pillView;
@property (nonatomic, assign) CGPoint panStartCenter;
@property (nonatomic, assign) CGPoint panStartScreenPoint;
@property (nonatomic, assign) BOOL didDrag;
@end

@implementation LCNPEscapeViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];

    UIVisualEffectView *pill = LCNPStyleGlass(LCNPCreateLiquidGlassView(LCNPStyleCorner(20.0)));
    // 回 LC 原生界面后的切换桌面按钮改蓝色：蓝 tint 放在玻璃内容层
    // （模糊之上、高光描边之下），白字不变，原生浅色界面上也看得清。
    pill.contentView.backgroundColor =
        [[UIColor systemBlueColor] colorWithAlphaComponent:0.92];
    pill.frame = self.view.bounds;
    pill.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                            UIViewAutoresizingFlexibleHeight;
    pill.userInteractionEnabled = NO;
    self.pillView = pill;
    [self.view addSubview:pill];

    UILabel *label = [[UILabel alloc] initWithFrame:self.view.bounds];
    label.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                             UIViewAutoresizingFlexibleHeight;
    label.text = @"桌面";
    label.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    label.textColor = [UIColor whiteColor];
    label.textAlignment = NSTextAlignmentCenter;
    label.userInteractionEnabled = NO;
    [self.view addSubview:label];

    self.view.isAccessibilityElement = YES;
    self.view.accessibilityLabel = @"回到桌面";
    self.view.accessibilityTraits = UIAccessibilityTraitButton;

    UITapGestureRecognizer *tap =
        [[UITapGestureRecognizer alloc] initWithTarget:self
                                                action:@selector(handleTap)];
    [self.view addGestureRecognizer:tap];
    UIPanGestureRecognizer *pan =
        [[UIPanGestureRecognizer alloc] initWithTarget:self
                                                action:@selector(handlePan:)];
    [self.view addGestureRecognizer:pan];
}

- (void)applyGlassStyle {
    // 基准与创建处一致（圆角 20、底色 alpha 0.05、带描边）；
    // contentView 蓝 tint 不动。
    LCNPReapplyGlassStyle(self.pillView, 20.0, 0.05, YES);
}

- (void)handleTap {
    if (self.didDrag) {
        // 刚拖动完的这次点按不算点击，复位后吞掉，避免拖完误触回桌面。
        self.didDrag = NO;
        return;
    }
    if (self.onTap != nil) {
        self.onTap();
    }
}

- (void)handlePan:(UIPanGestureRecognizer *)recognizer {
    UIWindow *window = self.view.window;
    if (window == nil) {
        return;
    }
    if (recognizer.state == UIGestureRecognizerStateBegan) {
        self.panStartCenter = window.center;
        CGPoint location = [recognizer locationInView:nil];
        self.panStartScreenPoint = CGPointMake(window.frame.origin.x + location.x,
                                               window.frame.origin.y + location.y);
        self.didDrag = NO;
    } else if (recognizer.state == UIGestureRecognizerStateChanged) {
        // 用屏幕坐标算位移，避免窗口移动时坐标系跟着跑。
        CGPoint location = [recognizer locationInView:nil];
        CGPoint screenPoint = CGPointMake(window.frame.origin.x + location.x,
                                          window.frame.origin.y + location.y);
        CGPoint translation = CGPointMake(screenPoint.x - self.panStartScreenPoint.x,
                                          screenPoint.y - self.panStartScreenPoint.y);
        if (fabs(translation.x) > 6.0 || fabs(translation.y) > 6.0) {
            self.didDrag = YES;
        }
        CGRect screenBounds = window.windowScene.coordinateSpace.bounds;
        if (CGRectIsEmpty(screenBounds)) {
            screenBounds = [UIScreen mainScreen].bounds;
        }
        CGFloat halfWidth = CGRectGetWidth(window.frame) / 2.0;
        CGFloat halfHeight = CGRectGetHeight(window.frame) / 2.0;
        CGFloat centerX = self.panStartCenter.x + translation.x;
        CGFloat centerY = self.panStartCenter.y + translation.y;
        centerX = MAX(halfWidth + 4.0,
                      MIN(centerX, CGRectGetWidth(screenBounds) - halfWidth - 4.0));
        centerY = MAX(halfHeight + 40.0,
                      MIN(centerY, CGRectGetHeight(screenBounds) - halfHeight - 20.0));
        window.center = CGPointMake(centerX, centerY);
    } else if (recognizer.state == UIGestureRecognizerStateEnded ||
               recognizer.state == UIGestureRecognizerStateCancelled ||
               recognizer.state == UIGestureRecognizerStateFailed) {
        if (self.didDrag) {
            // tap 手势若紧跟着触发会被 handleTap 吞掉并复位；若 tap 没触发，
            // 延迟复位，避免下一次正常点击被误吞。
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(0.35 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                weakSelf.didDrag = NO;
            });
        }
    }
}

@end

#pragma mark - 桌面管理器

typedef NS_ENUM(NSInteger, LCNPDesktopMode) {
    LCNPDesktopModeVisible = 0,
    LCNPDesktopModeAutoHiddenByGuest,
    LCNPDesktopModeUnderGuest,
    LCNPDesktopModeHiddenToNative,
};

@interface LCNPDesktopManager ()
@property (nonatomic, strong) UIWindow *desktopWindow;
@property (nonatomic, strong) LCNPDesktopViewController *desktopViewController;
@property (nonatomic, strong) UIWindow *escapeWindow;
@property (nonatomic, assign) LCNPDesktopMode mode;
@property (nonatomic, assign) BOOL installRequested;
@property (nonatomic, assign) BOOL observingActive;
@property (nonatomic, assign) BOOL scanning;
@property (nonatomic, assign) BOOL pendingRefresh;
@property (nonatomic, copy) NSString *lastRefreshSignature;
/// 单击回首页/设置/逃生回桌面后锁定：轮询即使误判客体仍可见，
/// 也不能藏掉插件桌面露出 LC 原生列表。插件主动进应用/回原生时解除。
@property (nonatomic, assign) BOOL homeDesktopPinned;
- (void)startObservingActiveIfNeeded;
- (void)handleDidBecomeActive;
- (void)showDesktopFromEscape;
- (void)activateNativeWindow;
- (void)showEscapeWindow;
- (void)consumePendingTabIfNeeded;
- (BOOL)consumePendingHomeDesktopIfNeeded;
- (void)forceShowDesktopSelectingTab:(NSInteger)tab;
- (void)clearLaunchVisuals;
- (void)launchAppFromFloatingDock:(LCNPAppModel *)app
                         directly:(BOOL)directly;
@end

@implementation LCNPDesktopManager

+ (instancetype)sharedManager {
    static LCNPDesktopManager *manager = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        manager = [[LCNPDesktopManager alloc] init];
        manager.mode = LCNPDesktopModeVisible;
    });
    return manager;
}

- (BOOL)isDesktopVisible {
    return self.desktopWindow != nil && !self.desktopWindow.hidden &&
           (self.mode == LCNPDesktopModeVisible ||
            self.mode == LCNPDesktopModeUnderGuest);
}

- (void)installDesktop {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            self.installRequested = YES;
            [self startObservingActiveIfNeeded];
            if (self.desktopWindow != nil) {
                if ([self consumePendingHomeDesktopIfNeeded]) {
                    return;
                }
                if (self.mode == LCNPDesktopModeVisible) {
                    [self clearLaunchVisuals];
                    [self.desktopWindow makeKeyAndVisible];
                }
                [self consumePendingTabIfNeeded];
                [self refreshApps];
                return;
            }
            UIWindowScene *scene = [LCNPEnv foregroundWindowScene];
            if (scene == nil ||
                scene.activationState != UISceneActivationStateForegroundActive) {
                // 等 UIApplicationDidBecomeActiveNotification 再试。
                return;
            }
            // LC 主窗口还没建好时绝不抢先建桌面 key window：
            // 官方多任务坞按 connectedScenes.first.windows.first
            // 取窗并强解包 rootViewController，桌面抢成第一窗口
            // 会让客体窗口挂错层级甚至带崩宿主（新系统场景时序不同）。
            BOOL hostWindowReady = NO;
            for (UIWindow *candidate in scene.windows) {
                if (candidate.rootViewController != nil &&
                    candidate.rootViewController.view != nil &&
                    candidate.windowLevel == UIWindowLevelNormal) {
                    hostWindowReady = YES;
                    break;
                }
            }
            if (!hostWindowReady) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(0.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    if (self.desktopWindow == nil) [self installDesktop];
                });
                return;
            }
            LCNPDesktopViewController *viewController =
                [[LCNPDesktopViewController alloc] init];
            UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
            LCNPApplyAppearanceModeToWindow(window);
            window.frame = scene.coordinateSpace.bounds;
            window.windowLevel = UIWindowLevelNormal + 1.0;
            window.backgroundColor = [UIColor blackColor];
            window.rootViewController = viewController;
            self.desktopViewController = viewController;
            self.desktopWindow = window;
            self.mode = LCNPDesktopModeVisible;
            [window makeKeyAndVisible];
            if ([self consumePendingHomeDesktopIfNeeded]) {
                return;
            }
            [self consumePendingTabIfNeeded];
            [self refreshApps];
        } @catch (NSException *exception) {
            // 桌面装不上也不能影响宿主。
        }
    });
}

- (void)startObservingActiveIfNeeded {
    if (self.observingActive) {
        return;
    }
    self.observingActive = YES;
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(handleDidBecomeActive)
               name:UIApplicationDidBecomeActiveNotification
             object:nil];
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(handleDidBecomeActive)
               name:UIApplicationWillEnterForegroundNotification
             object:nil];
}

- (void)handleDidBecomeActive {
    if (!self.installRequested) {
        return;
    }
    if (self.desktopWindow == nil) {
        [self installDesktop];
        return;
    }
    if ([self consumePendingHomeDesktopIfNeeded]) {
        return;
    }
    // 切回 LC：先清变换强制重建网格/Dock，再重扫刷新，
    // 避免切走期间尺寸变化/动画残留导致桌面错位重叠。
    if (self.mode == LCNPDesktopModeVisible) {
        @try {
            [self.desktopViewController prepareForForegroundReturn];
        } @catch (NSException *exception) {
        }
        // 前台恢复必回桌面：原版窗口可能在后台期间被顶成 key/盖住桌面。
        if (![[LCNPGuestManager sharedManager] hasVisibleGuestWindow]) {
            [self clearLaunchVisuals];
            self.desktopWindow.windowLevel = UIWindowLevelNormal + 1.0;
            self.desktopWindow.alpha = 1.0;
            [self.desktopWindow makeKeyAndVisible];
        }
    } else if (self.mode == LCNPDesktopModeAutoHiddenByGuest ||
               self.mode == LCNPDesktopModeUnderGuest) {
        // 客体在后台已关/最小化、轮询没赶上：前台当场恢复，不等下一轮。
        if (![[LCNPGuestManager sharedManager] hasVisibleGuestWindow]) {
            [self showDesktopAfterGuestDismissed];
            return;
        }
    }
    [self refreshApps];
}

- (void)refreshApps {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.scanning) {
            self.pendingRefresh = YES;
            return;
        }
        self.scanning = YES;
        // 目录解析涉及私有 API，在主线程取好；后台只做文件/plist 扫描建模，不碰 UIKit/图标。
        NSURL *privateURL = [LCNPEnv privateApplicationsURL];
        NSURL *sharedURL = [LCNPEnv sharedApplicationsURL];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSArray<LCNPAppModel *> *apps = @[];
            @try {
                apps = [LCNPEnv scanAppsWithPrivateApplicationsURL:privateURL
                                               sharedApplicationsURL:sharedURL];
            } @catch (NSException *exception) {
                apps = @[];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                self.scanning = NO;
                @try {
                    // 扫描期间刚改的名以最新存档为准重套一遍，
                    // 旧扫描模型落地不能把新名冲回原名。
                    [LCNPEnv applyAppCustomizationsToApps:apps];
                    NSMutableString *signature =
                        [NSMutableString string];
                    for (LCNPAppModel *app in apps) {
                        [signature appendFormat:
                            @"%@|%@|%@|%@|%@|%@|%d|%@|%.0f|%@|%@|%.3f;",
                            app.folderName ?: @"",
                            app.bundleId ?: @"",
                            app.originalBundleId ?: @"",
                            app.versionString ?: @"",
                            app.buildVersion ?: @"",
                            app.displayName ?: @"",
                            app.isHidden ? 1 : 0,
                            app.dataUUID ?: @"",
                            app.installationDate.timeIntervalSince1970,
                            app.customDisplayName ?: @"",
                            app.customIconPath ?: @"",
                            app.customIconVersion];
                    }
                    if (self.lastRefreshSignature != nil &&
                        [self.lastRefreshSignature
                            isEqualToString:signature] &&
                        self.desktopViewController.allApps.count > 0) {
                        // 名单/版本/隐藏/自定义未变：不 applyApps
                        // 整桌面重建。回桌面完成后的重扫常只因
                        // lastLaunched 变化，旧路会在动画尾部再
                        // 重排一遍图标/光泽/玻璃，表现为轻微掉帧。
                    } else {
                        self.lastRefreshSignature = [signature copy];
                        [self.desktopViewController applyApps:apps fromScan:YES];
                    }
                } @catch (NSException *exception) {
                    // 刷新失败保持旧列表。
                }
                if (self.pendingRefresh) {
                    self.pendingRefresh = NO;
                    [self refreshApps];
                }
            });
        });
    });
}

- (void)applyModuleSettings {
    void (^apply)(void) = ^{
        @try {
            [self.desktopViewController applyModuleSettings];
            if ([self.escapeWindow.rootViewController
                    isKindOfClass:[LCNPEscapeViewController class]]) {
                [(LCNPEscapeViewController *)
                    self.escapeWindow.rootViewController
                    applyGlassStyle];
            }
            [[LCNPFloatingBallManager sharedManager] applyEnabledSetting];
        } @catch (NSException *exception) {
            // 开关生效异常不崩。
        }
    };
    // 主线程选布局就同步重建，不 async 拖到下一轮 runloop。
    if ([NSThread isMainThread]) apply();
    else dispatch_async(dispatch_get_main_queue(), apply);
}

- (void)applyWallpaperOpacity {
    void (^apply)(void) = ^{
        @try {
            [self.desktopViewController applyWallpaperOpacity];
        } @catch (NSException *exception) {
        }
    };
    if ([NSThread isMainThread]) apply();
    else dispatch_async(dispatch_get_main_queue(), apply);
}

- (void)noteAppLaunched:(LCNPAppModel *)app {
    @try {
        LCNPRecordRecentFolderName(app.folderName);
        // 打开一次清蓝点并记当前版本（持久化）。
        LCNPMarkAppOpenedForUpdates(app);
        [self.desktopViewController refreshBlueDots];
    } @catch (NSException *exception) {
        // 记最近打开失败不影响已启动的应用。
    }
}

- (CGRect)iconFrameForApp:(LCNPAppModel *)app {
    return [self.desktopViewController iconFrameForApp:app];
}

- (CGRect)iconFrameForGuestBundleId:(NSString * _Nullable)bundleId
                              title:(NSString * _Nullable)title
                           dataUUID:(NSString * _Nullable)dataUUID {
    for (LCNPAppModel *app in self.desktopViewController.allApps ?: @[]) {
        BOOL hasBundlePair = bundleId.length > 0 && app.bundleId.length > 0;
        BOOL hasUUIDPair = dataUUID.length > 0 && app.dataUUID.length > 0;
        // 双方都有 bundleId/dataUUID 且不一致，直接判不匹配，标题不能翻案（防同名关错应用）。
        if ((hasBundlePair && ![app.bundleId isEqualToString:bundleId]) ||
            (hasUUIDPair && ![app.dataUUID isEqualToString:dataUUID])) {
            continue;
        }
        BOOL matched = NO;
        if (hasBundlePair || hasUUIDPair) {
            // 走到这里说明可比的强标识都一致（不一致已在上面排除）。
            matched = YES;
        } else if (title.length > 0 &&
                   ([app.displayName isEqualToString:title] ||
                    [app.folderName isEqualToString:title])) {
            // 强标识缺失时才用标题兜底。
            matched = YES;
        }
        if (matched) {
            return [self.desktopViewController iconFrameForApp:app];
        }
    }
    return CGRectZero;
}

- (CGRect)dockFrame {
    return [self.desktopViewController dockFrameInWindow];
}

#pragma mark 悬浮球回调

- (void)consumePendingTabIfNeeded {
    // 桌面还没建时不消费：先删键再 selectTab 会把切页意图
    // 吞掉（消息发给 nil）。保留键，installDesktop 建好
    // 桌面后再消费（与 pendingHomeDesktop 的守卫一致）。
    if (self.desktopViewController == nil) return;
    NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
    NSString *key = [LCNPDefaultsPrefix stringByAppendingString:@"pendingTab"];
    id pending = [defaults objectForKey:key];
    if ([pending isKindOfClass:[NSNumber class]]) {
        [defaults removeObjectForKey:key];
        [defaults synchronize];
        [self.desktopViewController selectTab:[pending integerValue]];
    }
}

- (void)prepareForGuestLaunch:(LCNPAppModel *)app {
    // 同步解除锁定：不能 dispatch 后再清，否则轮询可能先藏桌面/误判。
    self.homeDesktopPinned = NO;
    [[LCNPGuestManager sharedManager] noteGuestLaunchForApp:app];
}

- (void)clearLaunchVisuals {
    @try {
        [self.desktopViewController clearLaunchVisualsImmediately];
    } @catch (NSException *exception) {
    }
}

- (void)forceShowDesktopSelectingTab:(NSInteger)tab {
    [self clearLaunchVisuals];
    self.homeDesktopPinned = YES;
    self.mode = LCNPDesktopModeVisible;
    self.escapeWindow.hidden = YES;
    self.desktopWindow.windowLevel = UIWindowLevelNormal + 1.0;
    [self.desktopWindow makeKeyAndVisible];
    [self.desktopViewController selectTab:tab];
    // 回桌面/设置动画已完成才恢复桌面方向：iPhone 竖屏、
    // iPad 全方向。克隆收回中途不旋转，免几何错位加重掉帧。
    [LCNPEnv requestDesktopInterfaceOrientations];
    [self.desktopViewController maybePresentVersionNoticeIfNeeded];
    [self refreshApps];
}

- (BOOL)consumePendingHomeDesktopIfNeeded {
    if (self.desktopWindow == nil) return NO;
    @try {
        NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
        NSString *key = [LCNPDefaultsPrefix
            stringByAppendingString:@"pendingHomeDesktop"];
        if (![defaults boolForKey:key]) return NO;
        [defaults removeObjectForKey:key];
        [defaults synchronize];
        // 经典回首页 selected=ui 后原生列表在底下：强制露插件桌面并锁定，
        // 再消费 pendingTab（设置入口时切到设置页）。
        [self forceShowDesktopSelectingTab:0];
        [self consumePendingTabIfNeeded];
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

- (void)prepareDesktopForGuestReturn {
    // 同步露并锁定插件桌面（主线程调用时当场生效，绝不 dispatch 延后，
    // 否则客体缩小先露 LC 原生列表）。桌面在 LC 主窗口之上、
    // 快照过渡层之下，动画全程只露插件桌面。
    self.homeDesktopPinned = YES;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self prepareDesktopForGuestReturn];
        });
        return;
    }
    @try {
        if (self.desktopWindow == nil) {
            NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
            [defaults setBool:YES forKey:[LCNPDefaultsPrefix
                stringByAppendingString:@"pendingHomeDesktop"]];
            [defaults synchronize];
            [self installDesktop];
            return;
        }
        [self clearLaunchVisuals];
        self.mode = LCNPDesktopModeVisible;
        self.escapeWindow.hidden = YES;
        self.desktopWindow.windowLevel = UIWindowLevelNormal + 1.0;
        self.desktopWindow.alpha = 1.0;
        self.desktopWindow.hidden = NO;
        [self.desktopViewController selectTab:0];
        [self.desktopWindow layoutIfNeeded];
        [self.desktopViewController.view layoutIfNeeded];
    } @catch (NSException *exception) {
    }
}

- (BOOL)prepareDesktopForNativeGuestDismissal {
    if (self.mode == LCNPDesktopModeHiddenToNative) {
        return NO;
    }
    [self prepareDesktopForGuestReturn];
    return YES;
}

- (void)showDesktopFromFloatingBall {
    self.homeDesktopPinned = YES;
    if ([NSThread isMainThread] && self.desktopWindow != nil) {
        [self forceShowDesktopSelectingTab:0];
        [self consumePendingTabIfNeeded];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            if (self.desktopWindow == nil) {
                NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
                [defaults setBool:YES forKey:[LCNPDefaultsPrefix
                    stringByAppendingString:@"pendingHomeDesktop"]];
                [defaults synchronize];
                [self installDesktop];
                return;
            }
            [self forceShowDesktopSelectingTab:0];
            [self consumePendingTabIfNeeded];
        } @catch (NSException *exception) {
        }
    });
}

- (void)showSettingsFromFloatingBall {
    self.homeDesktopPinned = YES;
    if ([NSThread isMainThread] && self.desktopWindow != nil) {
        [self forceShowDesktopSelectingTab:3];
        [self consumePendingTabIfNeeded];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            if (self.desktopWindow == nil) {
                NSUserDefaults *defaults = [LCNPEnv pluginDefaults];
                [defaults setBool:YES forKey:[LCNPDefaultsPrefix
                    stringByAppendingString:@"pendingHomeDesktop"]];
                [defaults setInteger:3 forKey:[LCNPDefaultsPrefix
                    stringByAppendingString:@"pendingTab"]];
                [defaults synchronize];
                [self installDesktop];
                return;
            }
            [self forceShowDesktopSelectingTab:3];
            [self consumePendingTabIfNeeded];
        } @catch (NSException *exception) {
        }
    });
}

- (NSArray<LCNPAppModel *> *)installedAppsForSwitcherIconLookup {
    @try {
        NSMutableArray<LCNPAppModel *> *result = [NSMutableArray array];
        for (LCNPAppModel *app in self.desktopViewController.allApps ?: @[]) {
            // 全部已安装真实应用只作图标/名称匹配表，不生成卡片；
            // 卡片数据源只有已打开/运行中的客体状态。
            if (app.folderName.length > 0 && !app.isPluginPseudoApp) {
                [result addObject:app];
            }
        }
        return result;
    } @catch (NSException *exception) {
        return @[];
    }
}

- (void)launchAppFromFloatingDock:(LCNPAppModel *)app {
    [self launchAppFromFloatingDock:app directly:NO];
}

- (void)launchAppDirectlyFromSwitcherOrDock:(LCNPAppModel *)app {
    [self launchAppFromFloatingDock:app directly:YES];
}

- (void)launchAppFromFloatingDock:(LCNPAppModel *)app
                         directly:(BOOL)directly {
    [self prepareForGuestLaunch:app];
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            if (app == nil || self.desktopViewController == nil) return;
            if (directly) {
                // 切换卡/竖列点进：不查图标帧、不播打开动画，
                // 保活客体直接露全屏，冷启动直接拉起。
                [self.desktopViewController launchApp:app
                                             fromRect:CGRectZero
                                             directly:YES];
                return;
            }
            // 不先藏桌面：保活客体快照在桌面之上放大恢复，
            // 其余前台客体在底下收起，全程不露 LC 原生列表。
            CGRect frame = [self.desktopViewController iconFrameForApp:app];
            [self.desktopViewController launchApp:app fromRect:frame];
        } @catch (NSException *exception) {
        }
    });
}

- (void)deleteInstalledAppFromSourceManager:(LCNPAppModel *)app {
    if (app == nil || app.isPluginPseudoApp) return;
    [self.desktopViewController deleteApp:app];
}

#pragma mark 显隐与逃生口

- (void)guestVisibilityChanged:(BOOL)guestVisible {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.homeDesktopPinned &&
            self.mode != LCNPDesktopModeHiddenToNative) {
            // 回首页已锁定插件桌面：minimize 异步隐藏期间/误判客体可见时
            // 绝不藏桌面，否则只剩 LC 原生列表页。
            [self clearLaunchVisuals];
            self.mode = LCNPDesktopModeVisible;
            self.escapeWindow.hidden = YES;
            self.desktopWindow.hidden = NO;
            return;
        }
        if (self.mode == LCNPDesktopModeHiddenToNative) {
            // 逃生期间不抢回桌面，只同步浮动按钮显隐。
            self.escapeWindow.hidden = guestVisible;
            return;
        }
        if (guestVisible) {
            // 打开展开动画未完时客体先可见：等展开走完、克隆
            // 淡出后再藏桌面交接，不半路截断动画硬切到客体。
            if (self.mode == LCNPDesktopModeVisible &&
                [self.desktopViewController
                    deferLaunchRevealWithCompletion:^{
                    [self clearLaunchVisuals];
                    self.mode = LCNPDesktopModeAutoHiddenByGuest;
                    self.desktopWindow.alpha = 1.0;
                    self.desktopWindow.hidden = YES;
                    [[LCNPGuestManager sharedManager]
                        applyOrientationForVisibleGuest];
                }]) {
                return;
            }
            // 不管当前模式（UnderGuest/AutoHidden 也一样）客体一可见
            // 就清进应用克隆，否则回桌面时白雾还盖在桌面窗口上。
            [self clearLaunchVisuals];
            if (self.mode == LCNPDesktopModeVisible) {
                self.mode = LCNPDesktopModeAutoHiddenByGuest;
                self.desktopWindow.hidden = YES;
                [[LCNPGuestManager sharedManager]
                    applyOrientationForVisibleGuest];
            }
            // UnderGuest 是上滑过程中主动露出的，不藏、不旋转。
        } else {
            if (self.mode == LCNPDesktopModeAutoHiddenByGuest ||
                self.mode == LCNPDesktopModeUnderGuest ||
                (self.mode == LCNPDesktopModeVisible &&
                 (self.desktopWindow.hidden ||
                  self.desktopWindow.alpha <= 0.01))) {
                [self showDesktopAfterGuestDismissed];
            } else if (self.mode == LCNPDesktopModeVisible) {
                // 桌面已露着但克隆残留（快速回桌面抢在轮询前）：
                // 不走 show 路径也要当场清白雾。
                [self clearLaunchVisuals];
                if (!self.desktopViewController.launching) {
                    [LCNPEnv requestDesktopInterfaceOrientations];
                }
            }
        }
    });
}

- (void)showDesktopUnderGuestWindow:(UIWindow *)guestWindow {
    if (self.mode == LCNPDesktopModeHiddenToNative ||
        self.desktopWindow == nil) {
        return;
    }
    // 同步显示在 LC 主窗口之上（Normal+1）、快照过渡层（Normal+2）
    // 之下；绝不压到客体窗口之下，否则恢复动画露 LC 原生列表。
    [self clearLaunchVisuals];
    self.mode = LCNPDesktopModeUnderGuest;
    self.desktopWindow.windowLevel = UIWindowLevelNormal + 1.0;
    self.desktopWindow.alpha = 1.0;
    self.desktopWindow.hidden = NO;
    [self.desktopWindow layoutIfNeeded];
    (void)guestWindow;
}

- (void)showDesktopAfterGuestDismissed {
    if (self.homeDesktopPinned &&
        self.mode != LCNPDesktopModeHiddenToNative &&
        self.desktopWindow != nil) {
        [self forceShowDesktopSelectingTab:0];
        [self consumePendingTabIfNeeded];
        return;
    }
    if (self.mode == LCNPDesktopModeHiddenToNative) {
        self.escapeWindow.hidden = NO;
        return;
    }
    // 真从客体回桌面（曾藏起/压在客体下/窗口不可见）必清克隆；
    // 桌面本就露着时多半是启动失败反向动画在播，保留让它缩回图标。
    if (self.mode != LCNPDesktopModeVisible ||
        self.desktopWindow.hidden ||
        self.desktopWindow.alpha <= 0.01) {
        [self clearLaunchVisuals];
    }
    self.mode = LCNPDesktopModeVisible;
    self.desktopWindow.windowLevel = UIWindowLevelNormal + 1.0;
    self.desktopWindow.alpha = 1.0;
    self.desktopWindow.hidden = NO;
    if (self.desktopWindow != nil) {
        [self.desktopWindow makeKeyAndVisible];
    }
    [self consumePendingTabIfNeeded];
    [LCNPEnv requestDesktopInterfaceOrientations];
    [self.desktopViewController maybePresentVersionNoticeIfNeeded];
    [self refreshApps];
}

- (void)guestReturnedToForeground {
    self.homeDesktopPinned = NO;
    if (self.mode == LCNPDesktopModeHiddenToNative) {
        self.escapeWindow.hidden = YES;
        return;
    }
    self.mode = LCNPDesktopModeAutoHiddenByGuest;
    [self.desktopViewController resetLaunchVisualsAnimated:NO];
    self.desktopWindow.hidden = YES;
}

- (void)hideDesktopToNativeInterface {
    self.homeDesktopPinned = NO;
    @try {
        [[LCNPGuestManager sharedManager] clearMinimizedMarks];
    } @catch (NSException *exception) {
        // 客体状态清理失败也不能挡住回 LC 原生界面，更不能闪退。
    }
    self.mode = LCNPDesktopModeHiddenToNative;
    @try {
        [self.desktopViewController resetLaunchVisualsAnimated:NO];
    } @catch (NSException *exception) {
    }
    self.desktopWindow.hidden = YES;
    [LCNPEnv releaseInterfaceOrientationRestriction];
    [self showEscapeWindow];
    [self activateNativeWindow];
}

- (void)showAppUpdatesPageAfterInstall {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            if (self.desktopWindow == nil) return;
            if (self.mode == LCNPDesktopModeHiddenToNative) {
                // 官方 LC 安装时藏过桌面：装完回插件商店页，
                // 不把人留在 LC 原生界面靠逃生按钮找回。
                [self forceShowDesktopSelectingTab:4];
            } else {
                // 二合一原地装完、桌面没藏：人在商店/源页哪页就
                // 留哪页，只重扫刷新最近更新，不强制切页跳走。
                [self refreshApps];
            }
        } @catch (NSException *exception) {
        }
    });
}

- (void)showDesktopForManualImportInstallProgress {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            if (self.desktopWindow == nil) return;
            // 用户若已进客体，不为安装进度把人从应用里拽回桌面；
            // 下载页/原生界面两种落点都回插件桌面看图标进度。
            if (self.mode == LCNPDesktopModeAutoHiddenByGuest ||
                self.mode == LCNPDesktopModeUnderGuest) {
                return;
            }
            [self forceShowDesktopSelectingTab:0];
            [self.desktopViewController refreshDesktopInstallStates];
        } @catch (NSException *exception) {
        }
    });
}

- (UIViewController *)installPromptPresentingViewController {
    @try {
        if (self.desktopWindow == nil ||
            self.mode != LCNPDesktopModeVisible ||
            self.desktopWindow.hidden) {
            return nil;
        }
        [self.desktopWindow makeKeyWindow];
        UIViewController *top = self.desktopWindow.rootViewController;
        while (top.presentedViewController != nil &&
               ![top.presentedViewController
                   isKindOfClass:[UIAlertController class]]) {
            top = top.presentedViewController;
        }
        if (top == nil || top.view.window != self.desktopWindow) {
            return nil;
        }
        return top;
    } @catch (NSException *exception) {
        return nil;
    }
}

- (void)showDesktopFromEscape {
    [self clearLaunchVisuals];
    self.homeDesktopPinned = YES;
    self.mode = LCNPDesktopModeVisible;
    self.escapeWindow.hidden = YES;
    self.desktopWindow.windowLevel = UIWindowLevelNormal + 1.0;
    if (self.desktopWindow != nil) {
        [self.desktopWindow makeKeyAndVisible];
    }
    [LCNPEnv requestDesktopInterfaceOrientations];
    [self.desktopViewController maybePresentVersionNoticeIfNeeded];
    [self refreshApps];
}

- (void)resignKeyToNativeWindow {
    [self activateNativeWindow];
}

- (void)reclaimKeyWindow {
    @try {
        if (self.desktopWindow != nil && !self.desktopWindow.hidden &&
            self.mode == LCNPDesktopModeVisible) {
            [self.desktopWindow makeKeyWindow];
        }
    } @catch (NSException *exception) {
        // 拿不回 key 也不影响桌面显示。
    }
}

- (void)activateNativeWindow {
    @try {
        UIWindow *fallback = nil;
        for (UIWindow *window in [LCNPEnv allWindows]) {
            if (window == self.desktopWindow || window == self.escapeWindow) {
                continue;
            }
            if (window.hidden || window.alpha <= 0.01 ||
                window.rootViewController == nil) {
                continue;
            }
            // 优先 LC 原生主窗口（normal 层级、全屏），别把 key 给客体/浮窗。
            if (window.windowLevel == UIWindowLevelNormal &&
                CGRectGetWidth(window.bounds) >=
                    CGRectGetWidth([UIScreen mainScreen].bounds) - 1.0) {
                [window makeKeyWindow];
                return;
            }
            if (fallback == nil) {
                fallback = window;
            }
        }
        [fallback makeKeyWindow];
    } @catch (NSException *exception) {
        // 找不到就让系统自己切。
    }
}

- (void)showEscapeWindow {
    @try {
        if (self.escapeWindow != nil) {
            if ([self.escapeWindow.rootViewController
                    isKindOfClass:[LCNPEscapeViewController class]]) {
                [(LCNPEscapeViewController *)
                    self.escapeWindow.rootViewController
                    applyGlassStyle];
            }
            self.escapeWindow.hidden = NO;
            return;
        }
        UIWindowScene *scene = [LCNPEnv foregroundWindowScene];
        if (scene == nil) {
            scene = self.desktopWindow.windowScene;
        }
        if (scene == nil) {
            return;
        }
        CGRect screenBounds = scene.coordinateSpace.bounds;
        CGFloat width = 76.0;
        CGFloat height = 40.0;
        UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
        LCNPApplyAppearanceModeToWindow(window);
        window.frame = CGRectMake(CGRectGetWidth(screenBounds) - width - 14.0,
                                  CGRectGetHeight(screenBounds) * 0.72,
                                  width, height);
        window.windowLevel = UIWindowLevelNormal + 2.0;
        window.backgroundColor = [UIColor clearColor];
        LCNPEscapeViewController *viewController =
            [[LCNPEscapeViewController alloc] init];
        __weak typeof(self) weakSelf = self;
        viewController.onTap = ^{
            [weakSelf showDesktopFromEscape];
        };
        window.rootViewController = viewController;
        self.escapeWindow = window;
        window.hidden = NO;
    } @catch (NSException *exception) {
        // 逃生按钮创建失败时至少桌面已隐藏，原生界面可用。
    }
}

@end
